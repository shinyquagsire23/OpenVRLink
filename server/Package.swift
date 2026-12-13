// swift-tools-version:5.9
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import PackageDescription

let package = Package(
    name: "OpenVRLinkHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VRLinkHost", targets: ["VRLinkHost"]),
        .executable(name: "openvrlink-host", targets: ["openvrlink-host"]),
    ],
    dependencies: [
        // Reuse VRLinkCore from the client package for shared framing, crypto, value transport, FEC, and math.
        .package(name: "client", path: "../client"),
    ],
    targets: [
        // Host-side Steam VR Link protocol library covering discovery, pairing, session setup, and SVL transport.
        .target(name: "VRLinkHost", dependencies: [.product(name: "VRLinkCore", package: "client")]),
        // System module wrapper for FFmpeg's libavcodec via pkg-config.
        .systemLibrary(name: "CLibAV", pkgConfig: "libavcodec",
                       providers: [.brew(["ffmpeg"]), .apt(["libavcodec-dev", "libavutil-dev"])]),
        // Thin C wrapper around libavcodec so Swift does not need to import FFmpeg macros directly.
        .target(name: "CVideoEncoder", dependencies: ["CLibAV"], linkerSettings: [.linkedLibrary("avutil")]),
        // Standalone test host that renders a CPU test scene and encodes it with libavcodec.
        .executableTarget(name: "openvrlink-host", dependencies: ["VRLinkHost", "CVideoEncoder"]),
        .testTarget(name: "VRLinkHostTests", dependencies: ["VRLinkHost"]),
    ]
)
