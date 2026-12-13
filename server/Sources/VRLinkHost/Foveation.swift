// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Tile layout of an encoded video frame (docs/svl-video/frame-layout.md). Each tile measures
/// `tileWidth` x `tileHeight` pixels. Base tiles cover each eye's full frustum, while optional foveal
/// tiles cover a smaller region around the gaze at `foveaScale` times the pixel density.
public struct VideoLayout: Equatable {
    public enum Arrangement: Equatable {
        /// Two base tiles stacked vertically (left eye above right eye), without foveation.
        case baseOnly
        /// Four tiles stacked vertically (left fovea, left base, right fovea, right base), matching SteamVR.
        case stacked
        /// Two rows (left eye on top), each with the base tile on the left and the foveal tile on the right.
        case grid
    }

    public var tileWidth, tileHeight: Int
    public var arrangement: Arrangement
    /// Pixel density multiplier of the foveal tile relative to the base tile on each axis (for example,
    /// 2.0 covers half the width and height at twice the angular resolution).
    public var foveaScale: Float

    public init(tileWidth: Int, tileHeight: Int, arrangement: Arrangement = .baseOnly, foveaScale: Float = 2) {
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.arrangement = arrangement
        self.foveaScale = max(1.01, foveaScale)
    }

    public var atlasWidth: Int { arrangement == .grid ? tileWidth * 2 : tileWidth }
    public var atlasHeight: Int { arrangement == .stacked ? tileHeight * 4 : tileHeight * 2 }
    public var hasFovea: Bool { arrangement != .baseOnly }

    /// Top-left pixel coordinate of a tile within the encoded video frame.
    public func origin(eye: Int, fovea: Bool) -> (x: Int, y: Int) {
        switch arrangement {
        case .baseOnly: return (0, eye * tileHeight)
        case .stacked: return (0, (eye * 2 + (fovea ? 0 : 1)) * tileHeight)
        case .grid: return (fovea ? tileWidth : 0, eye * tileHeight)
        }
    }

    /// Top-left pixel offset of a foveal tile within a virtual full-frustum image of size
    /// `virtualWidth` x `virtualHeight` rendered at foveal pixel density.
    public struct Inset: Equatable {
        public var x, y, virtualWidth, virtualHeight: Int
    }

    /// Per-eye foveal tile insets (for frame metadata) and projection frusta for a single frame.
    public struct Fovea: Equatable {
        public var insets: [Inset]
        public var frusta: [Frustum]

        public static func == (a: Fovea, b: Fovea) -> Bool { a.insets == b.insets }
    }

    /// Computes per-eye foveal insets and frusta centered on `gaze` (in head space: +x right, +y up,
    /// +z back), or centered on the optical axis when `gaze` is nil. Returns nil when foveation is disabled.
    public func fovea(frusta: [Frustum], eyesInHead: [Pose], lookingAt gaze: Vec3?) -> Fovea? {
        guard hasFovea else { return nil }
        var insets: [Inset] = [], views: [Frustum] = []
        for (eye, base) in frusta.prefix(2).enumerated() {
            let virtualWidth = Int((Float(tileWidth) * foveaScale).rounded()), virtualHeight = Int((Float(tileHeight) * foveaScale).rounded())
            var across: Float = 0, upward: Float = 0
            if let gaze, eye < eyesInHead.count {
                // Transform gaze into eye space; ignore points at or behind the eye.
                let seen = eyesInHead[eye].local(gaze)
                if seen.z > 0.05 {
                    across = seen.x / seen.z
                    upward = seen.y / seen.z
                }
            }
            let column = (across - base.left) / (base.right - base.left) * Float(virtualWidth)
            let row = (base.up - upward) / (base.up - base.down) * Float(virtualHeight)
            let inset = Inset(x: max(0, min(virtualWidth - tileWidth, Int(column.rounded()) - tileWidth / 2)),
                              y: max(0, min(virtualHeight - tileHeight, Int(row.rounded()) - tileHeight / 2)),
                              virtualWidth: virtualWidth, virtualHeight: virtualHeight)
            insets.append(inset)
            views.append(frustum(of: inset, base: base))
        }
        return Fovea(insets: insets, frusta: views)
    }

    /// Reconstructs the exact projection frustum for an integer-aligned foveal inset, matching
    /// `FrameMetadata.foveaFrustum` on the client.
    public func frustum(of inset: Inset, base: Frustum) -> Frustum {
        let rowsAboveCenter = base.up * Float(inset.virtualHeight) / (base.up - base.down)
        let columnsRightOfCenter = base.right * Float(inset.virtualWidth) / (base.right - base.left)
        let leftColumn = Float(inset.x) - Float(inset.virtualWidth) + columnsRightOfCenter
        return Frustum(left: base.right * leftColumn / columnsRightOfCenter,
                       right: base.right * (leftColumn + Float(tileWidth)) / columnsRightOfCenter,
                       down: base.up * (rowsAboveCenter - (Float(inset.y) + Float(tileHeight))) / rowsAboveCenter,
                       up: base.up * (rowsAboveCenter - Float(inset.y)) / rowsAboveCenter)
    }
}
