// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CVideoEncoder
import Foundation
import VRLinkCore

/// Swift wrapper around `CVideoEncoder` configured for zero-frame-delay streaming.
final class VideoEncoder {
    let name: String
    let width: Int, height: Int
    private(set) var bitrate: Int
    private let encoder: OpaquePointer

    /// Default encoder search order: platform hardware encoders first, preferring HEVC over H.264.
    static var preferred: [String] {
        #if os(macOS)
        return ["hevc_videotoolbox", "libx265", "h264_videotoolbox", "libx264"]
        #else
        return ["hevc_nvenc", "libx265", "h264_nvenc", "libx264", "libopenh264"]
        #endif
    }

    /// Opens the first working encoder in `names`, logging initialization errors for any skipped encoders.
    init?(names: [String], width: Int, height: Int, fps: Int, bitrate: Int, options: String?, log: (String) -> Void) {
        for name in names {
            var error = [CChar](repeating: 0, count: 256)
            if let opened = ovrl_encoder_open(name, Int32(width), Int32(height), Int32(fps), Int64(bitrate), options, &error, Int32(error.count)) {
                encoder = opened
                self.name = name
                self.width = width
                self.height = height
                self.bitrate = bitrate
                return
            }
            log("encoder \(name): \(String(cString: error))")
        }
        return nil
    }

    deinit { ovrl_encoder_close(encoder) }

    /// Updates the encoder bitrate live if supported, returning false if the encoder must be reopened.
    func follow(bitrate new: Int) -> Bool {
        guard ovrl_encoder_set_bitrate(encoder, Int64(new)) == 1 else { return false }
        bitrate = new
        return true
    }

    /// Encodes a YUV 4:2:0 frame, returning nil on error or if the encoder did not emit a packet.
    func encode(y: UnsafePointer<UInt8>, u: UnsafePointer<UInt8>, v: UnsafePointer<UInt8>, keyframe: Bool) -> Bytes? {
        var out: UnsafePointer<UInt8>?
        var size: Int32 = 0, isKeyframe: Int32 = 0
        let result = ovrl_encoder_encode(encoder, y, Int32(width), u, Int32(width / 2), v, Int32(width / 2), keyframe ? 1 : 0,
                                         &out, &size, &isKeyframe)
        guard result == 0, let out, size > 0 else { return nil }
        return Bytes(UnsafeBufferPointer(start: out, count: Int(size)))
    }
}
