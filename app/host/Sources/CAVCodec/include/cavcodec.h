// H.264 and HEVC for the Linux host through libavcodec: VA-API on the GPU
// when there is one, else libx264 or libx265 on the CPU. A thin C layer
// so Swift doesn't touch libavcodec's structs.
#ifndef CAVCODEC_H
#define CAVCODEC_H

#include <stdint.h>

typedef struct cav_encoder cav_encoder;

/// An encoder for `width` × `height` (even) frames. `hevc` picks HEVC over
/// H.264. `device` is a VA-API render node, or NULL for the first one;
/// `hardware` 0 skips VA-API. NULL on failure, with the reason in `error`.
cav_encoder *cav_open(int hevc, int width, int height, int fps, int bitrate, int hardware, const char *device,
                      char *error, int error_size);

/// Encodes one BGRA frame of `src_width` × `src_height`, rows `stride`
/// bytes apart, scaled to the encoder's size. 1 with a packet in `out`
/// (Annex B, valid until the next call), 0 without one yet, < 0 on error.
int cav_encode(cav_encoder *encoder, const uint8_t *bgra, int src_width, int src_height, int stride, int keyframe,
               const uint8_t **out, int *out_size, int *is_keyframe);

/// "h264_vaapi", "libx264", …
const char *cav_name(const cav_encoder *encoder);

void cav_close(cav_encoder *encoder);

#endif
