// swift-tools-version: 6.0

import PackageDescription

// No third-party dependencies: CoreSimulator and SimulatorKit are private
// frameworks loaded at runtime with dlopen, and HTTP/WebSocket is built on
// BSD sockets.
//
// On Linux the host drives x86Sim phones (agent-sim) instead of Xcode's
// simulators: the macOS-only sources stay out, and `Linux/` stands in for
// them with the same types (see "Linux" in the README).

#if os(Linux)
// SimBridge keeps what doesn't touch Apple's frameworks; Linux/ adds the rest.
let bridgeExclude = [
    "LICENSE-baguette", "LICENSE-sim-use",
    "Accessibility.swift", "CollapsedChildrenRecovery.swift", "HIDInput.swift", "JPEGEncoder.swift",
    "Orientation.swift", "Runtime.swift", "ScreenCapture.swift", "Simulators.swift", "VideoEncoder.swift",
    "VideoFrameScaler.swift",
]
let hostExclude = [
    "Chrome.swift", "Device3D.swift", "Device3DSkin.swift", "DeviceSession.swift", "Foldable.swift", "Guest.swift",
    "InputSurface.swift",
]
let bridgeLinker: [LinkerSetting] = []
// H.264 and HEVC through libavcodec (VA-API, else x264/x265): needs
// libavcodec-dev, libavutil-dev and libswscale-dev to build.
let bridgeDependencies: [Target.Dependency] = ["CAVCodec"]
let linuxTargets: [Target] = [
    .target(
        name: "CAVCodec",
        linkerSettings: [.linkedLibrary("avcodec"), .linkedLibrary("avutil"), .linkedLibrary("swscale")]
    ),
]
#else
let bridgeExclude = ["LICENSE-baguette", "LICENSE-sim-use", "Linux"]
let hostExclude = ["Linux"]
let bridgeLinker: [LinkerSetting] = [
    .linkedFramework("IOSurface"),
    .linkedFramework("CoreVideo"),
    .linkedFramework("ImageIO"),
    .linkedFramework("VideoToolbox"),
    .linkedFramework("CoreMedia"),
    .linkedFramework("CoreImage"),
]
let bridgeDependencies: [Target.Dependency] = []
let linuxTargets: [Target] = []
#endif

let package = Package(
    name: "SimAgentationHost",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "sim-agentation", targets: ["sim-agentation"]),
        .library(name: "SimBridge", targets: ["SimBridge"]),
    ],
    targets: linuxTargets + [
        .target(
            name: "SimBridge",
            dependencies: bridgeDependencies,
            exclude: bridgeExclude,
            linkerSettings: bridgeLinker
        ),
        .executableTarget(
            name: "sim-agentation",
            dependencies: ["SimBridge"],
            exclude: hostExclude
        ),
    ]
)
