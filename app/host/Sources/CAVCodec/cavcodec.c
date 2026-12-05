#include "cavcodec.h"

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct cav_encoder {
    AVCodecContext *ctx;
    AVBufferRef *device;
    AVFrame *frame;    // NV12 for VA-API, YUV420P for x264/x265
    AVFrame *surface;  // the VA-API frame it's uploaded into
    AVPacket *packet;
    struct SwsContext *sws;
    uint8_t *out;
    int out_capacity;
    int64_t pts;
    int hardware;
};

static void describe(int code, const char *what, char *error, int size) {
    char reason[128];
    av_strerror(code, reason, sizeof reason);
    snprintf(error, size, "%s: %s", what, reason);
}

static void configure(AVCodecContext *ctx, int width, int height, int fps, int bitrate) {
    ctx->width = width;
    ctx->height = height;
    ctx->time_base = (AVRational){1, fps};
    ctx->framerate = (AVRational){fps, 1};
    // Keyframes when asked (a new viewer, a decoder error), else rarely.
    ctx->gop_size = fps * 60;
    ctx->max_b_frames = 0;
    ctx->bit_rate = bitrate;
    ctx->rc_max_rate = bitrate;
    ctx->rc_buffer_size = bitrate / 2;
    ctx->colorspace = AVCOL_SPC_BT709;
    ctx->color_primaries = AVCOL_PRI_BT709;
    ctx->color_trc = AVCOL_TRC_BT709;
    ctx->color_range = AVCOL_RANGE_MPEG;
    ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
}

// One VA-API device for the whole process, shared by every encoder. Mesa's
// driver starts a set of threads for each device it opens and keeps them
// after the device is closed, so opening one per stream (each viewer, each
// reconnect) piled up thousands of threads until the server stopped answering.
static pthread_mutex_t shared_lock = PTHREAD_MUTEX_INITIALIZER;
static AVBufferRef *shared_device;
static char shared_path[256];

static int vaapi_device(AVBufferRef **out, const char *device) {
    const char *path = device ? device : "";
    pthread_mutex_lock(&shared_lock);
    int r = 0;
    if (!shared_device || strcmp(shared_path, path) != 0) {
        AVBufferRef *opened = NULL;
        r = av_hwdevice_ctx_create(&opened, AV_HWDEVICE_TYPE_VAAPI, device, NULL, 0);
        if (r >= 0) {
            av_buffer_unref(&shared_device);
            shared_device = opened;
            snprintf(shared_path, sizeof shared_path, "%s", path);
        }
    }
    if (r >= 0) *out = av_buffer_ref(shared_device);
    pthread_mutex_unlock(&shared_lock);
    return r < 0 ? r : (*out ? 0 : AVERROR(ENOMEM));
}

static int open_vaapi(cav_encoder *e, int hevc, int width, int height, int fps, int bitrate, const char *device,
                      char *error, int size) {
    const AVCodec *codec = avcodec_find_encoder_by_name(hevc ? "hevc_vaapi" : "h264_vaapi");
    if (!codec) { snprintf(error, size, "no %s in this libavcodec", hevc ? "hevc_vaapi" : "h264_vaapi"); return -1; }
    int r = vaapi_device(&e->device, device);
    if (r < 0) { describe(r, "VA-API device", error, size); return -1; }
    AVBufferRef *frames = av_hwframe_ctx_alloc(e->device);
    if (!frames) { snprintf(error, size, "VA-API frames: out of memory"); return -1; }
    AVHWFramesContext *fc = (AVHWFramesContext *)frames->data;
    fc->format = AV_PIX_FMT_VAAPI;
    fc->sw_format = AV_PIX_FMT_NV12;
    fc->width = width;
    fc->height = height;
    fc->initial_pool_size = 4;
    if ((r = av_hwframe_ctx_init(frames)) < 0) { av_buffer_unref(&frames); describe(r, "VA-API frames", error, size); return -1; }
    e->ctx = avcodec_alloc_context3(codec);
    configure(e->ctx, width, height, fps, bitrate);
    e->ctx->pix_fmt = AV_PIX_FMT_VAAPI;
    e->ctx->hw_frames_ctx = frames;
    e->ctx->profile = hevc ? AV_PROFILE_HEVC_MAIN : AV_PROFILE_H264_HIGH;
    // One frame in flight: each packet comes back before the next frame goes in.
    av_opt_set_int(e->ctx->priv_data, "async_depth", 1, 0);
    av_opt_set(e->ctx->priv_data, "rc_mode", "VBR", 0);
    if ((r = avcodec_open2(e->ctx, codec, NULL)) < 0) { describe(r, codec->name, error, size); return -1; }
    e->surface = av_frame_alloc();
    e->hardware = 1;
    return 0;
}

static int open_software(cav_encoder *e, int hevc, int width, int height, int fps, int bitrate, char *error, int size) {
    const AVCodec *codec = avcodec_find_encoder_by_name(hevc ? "libx265" : "libx264");
    if (!codec) { snprintf(error, size, "no %s in this libavcodec", hevc ? "libx265" : "libx264"); return -1; }
    e->ctx = avcodec_alloc_context3(codec);
    configure(e->ctx, width, height, fps, bitrate);
    e->ctx->pix_fmt = AV_PIX_FMT_YUV420P;
    av_opt_set(e->ctx->priv_data, "preset", "ultrafast", 0);
    av_opt_set(e->ctx->priv_data, "tune", "zerolatency", 0);
    if (hevc) av_opt_set(e->ctx->priv_data, "x265-params", "log-level=error", 0);
    int r = avcodec_open2(e->ctx, codec, NULL);
    if (r < 0) { describe(r, codec->name, error, size); return -1; }
    return 0;
}

static void release(cav_encoder *e) {
    avcodec_free_context(&e->ctx);
    av_buffer_unref(&e->device);
    av_frame_free(&e->frame);
    av_frame_free(&e->surface);
    av_packet_free(&e->packet);
    sws_freeContext(e->sws);
    e->sws = NULL;
    free(e->out);
    e->out = NULL;
    e->out_capacity = 0;
    e->hardware = 0;
}

cav_encoder *cav_open(int hevc, int width, int height, int fps, int bitrate, int hardware, const char *device,
                      char *error, int error_size) {
    av_log_set_level(AV_LOG_ERROR);
    cav_encoder *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    char hw_error[256] = "";
    int ok = hardware && open_vaapi(e, hevc, width, height, fps, bitrate, device, hw_error, sizeof hw_error) == 0;
    if (!ok) {
        release(e);
        if (open_software(e, hevc, width, height, fps, bitrate, error, error_size) != 0) {
            if (*hw_error) {
                char sw_error[256];
                snprintf(sw_error, sizeof sw_error, "%s", error);
                snprintf(error, error_size, "%s; %s", hw_error, sw_error);
            }
            release(e);
            free(e);
            return NULL;
        }
    }
    e->frame = av_frame_alloc();
    e->frame->format = e->hardware ? AV_PIX_FMT_NV12 : AV_PIX_FMT_YUV420P;
    e->frame->width = width;
    e->frame->height = height;
    e->packet = av_packet_alloc();
    int r = av_frame_get_buffer(e->frame, 0);
    if (r < 0) { describe(r, "frame", error, error_size); release(e); free(e); return NULL; }
    return e;
}

int cav_encode(cav_encoder *e, const uint8_t *bgra, int src_width, int src_height, int stride, int keyframe,
               const uint8_t **out, int *out_size, int *is_keyframe) {
    AVCodecContext *ctx = e->ctx;
    struct SwsContext *sws = sws_getCachedContext(e->sws, src_width, src_height, AV_PIX_FMT_BGRA, ctx->width, ctx->height,
                                                  e->frame->format, SWS_BILINEAR, NULL, NULL, NULL);
    if (!sws) return -1;
    if (sws != e->sws) {
        // BT.709, limited range, as the stream says it is.
        const int *bt709 = sws_getCoefficients(SWS_CS_ITU709);
        sws_setColorspaceDetails(sws, bt709, 1, bt709, 0, 0, 1 << 16, 1 << 16);
        e->sws = sws;
    }
    if (av_frame_make_writable(e->frame) < 0) return -1;
    const uint8_t *planes[1] = {bgra};
    const int strides[1] = {stride};
    sws_scale(sws, planes, strides, 0, src_height, e->frame->data, e->frame->linesize);

    AVFrame *input = e->frame;
    if (e->hardware) {
        av_frame_unref(e->surface);
        if (av_hwframe_get_buffer(ctx->hw_frames_ctx, e->surface, 0) < 0) return -1;
        if (av_hwframe_transfer_data(e->surface, e->frame, 0) < 0) return -1;
        input = e->surface;
    }
    input->pts = e->pts++;
    input->pict_type = keyframe ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    if (keyframe) input->flags |= AV_FRAME_FLAG_KEY; else input->flags &= ~AV_FRAME_FLAG_KEY;
    int r = avcodec_send_frame(ctx, input);
    if (r < 0) return r;
    r = avcodec_receive_packet(ctx, e->packet);
    if (r == AVERROR(EAGAIN)) return 0;
    if (r < 0) return r;
    if (e->packet->size > e->out_capacity) {
        uint8_t *grown = realloc(e->out, e->packet->size);
        if (!grown) { av_packet_unref(e->packet); return -1; }
        e->out = grown;
        e->out_capacity = e->packet->size;
    }
    memcpy(e->out, e->packet->data, e->packet->size);
    *out = e->out;
    *out_size = e->packet->size;
    *is_keyframe = (e->packet->flags & AV_PKT_FLAG_KEY) != 0;
    av_packet_unref(e->packet);
    return 1;
}

const char *cav_name(const cav_encoder *e) { return e->ctx->codec->name; }

void cav_close(cav_encoder *e) {
    if (!e) return;
    release(e);
    free(e);
}
