// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore
import VRLinkHost

/// CPU ray-cast test scene rendered directly into YUV 4:2:0 planes. Draws a checkered floor at y = 0
/// with red (+x) and blue (+z) axis lines, colored spheres for stereo depth cues, a colored skybox grid,
/// and spheres tracking both hands.
struct TestScene {
    struct Ball {
        var center: SIMD3<Float>
        var radius: Float
        var color: SIMD3<Float>
    }

    let layout: VideoLayout
    private(set) var y: [UInt8], u: [UInt8], v: [UInt8]

    init(layout: VideoLayout) {
        self.layout = layout
        y = [UInt8](repeating: 16, count: layout.atlasWidth * layout.atlasHeight)
        u = [UInt8](repeating: 128, count: layout.atlasWidth / 2 * (layout.atlasHeight / 2))
        v = u
    }

    static let fixedBalls = [
        Ball(center: SIMD3(0, 1.2, -2), radius: 0.25, color: SIMD3(1, 0.55, 0.1)),
        Ball(center: SIMD3(-1, 1.0, -1.5), radius: 0.2, color: SIMD3(0.2, 0.85, 0.3)),
        Ball(center: SIMD3(1, 1.5, -2.5), radius: 0.3, color: SIMD3(0.25, 0.45, 1)),
        Ball(center: SIMD3(0, 0.3, 2), radius: 0.3, color: SIMD3(0.8, 0.2, 0.8)),
    ]
    static let light = SIMD3<Float>(0.4, 0.8, 0.45) / (SIMD3<Float>(0.4, 0.8, 0.45) * SIMD3(0.4, 0.8, 0.45)).sum().squareRoot()
    static let haze = SIMD3<Float>(0.5, 0.6, 0.7)

    private static func simd(_ v: Vec3) -> SIMD3<Float> { SIMD3(v.x, v.y, v.z) }

    /// The color seen from `origin` along `direction` (not normalized).
    @inline(__always)
    private static func shade(_ origin: SIMD3<Float>, _ direction: SIMD3<Float>, _ balls: UnsafeBufferPointer<Ball>) -> SIMD3<Float> {
        var nearest = Float.infinity
        var color = SIMD3<Float>(0, 0, 0)
        let a = (direction * direction).sum()
        for ball in balls {
            let offset = origin - ball.center
            let b = (offset * direction).sum()
            let discriminant = b * b - a * ((offset * offset).sum() - ball.radius * ball.radius)
            if discriminant <= 0 { continue }
            let t = (-b - discriminant.squareRoot()) / a
            if t <= 0 || t >= nearest { continue }
            nearest = t
            let normal = (origin + direction * t - ball.center) / ball.radius
            color = ball.color * (0.25 + 0.75 * max(0, (normal * light).sum()))
        }
        if direction.y < 0, origin.y > 0 {
            let t = -origin.y / direction.y
            if t < nearest {
                let x = origin.x + direction.x * t, z = origin.z + direction.z * t
                var floor: SIMD3<Float>
                if abs(z) < 0.02, x > 0 { floor = SIMD3(0.9, 0.1, 0.1) }
                else if abs(x) < 0.02, z > 0 { floor = SIMD3(0.1, 0.2, 0.9) }
                else { floor = SIMD3(repeating: (Int(x.rounded(.down)) + Int(z.rounded(.down))) & 1 == 0 ? 0.55 : 0.3) }
                let far = min(1, t * a.squareRoot() / 40)
                return floor + (haze - floor) * far
            }
        }
        if nearest < .infinity { return color }
        // Colored skybox cube with grid lines on each face.
        let size = SIMD3<Float>(abs(direction.x), abs(direction.y), abs(direction.z))
        let face: SIMD3<Float>, p: Float, q: Float
        if size.x >= size.y, size.x >= size.z {
            face = direction.x > 0 ? SIMD3(1, 0.25, 0.2) : SIMD3(0.2, 0.9, 0.9)
            p = direction.y / size.x; q = direction.z / size.x
        } else if size.y >= size.z {
            face = SIMD3(0.9, 0.9, 0.9)
            p = direction.x / size.y; q = direction.z / size.y
        } else {
            face = direction.z < 0 ? SIMD3(0.95, 0.8, 0.2) : SIMD3(0.3, 0.35, 1)
            p = direction.x / size.z; q = direction.y / size.z
        }
        let lineP = (p + 1) * 4, lineQ = (q + 1) * 4
        let onLine = abs(lineP - lineP.rounded()) < 0.025 || abs(lineQ - lineQ.rounded()) < 0.025
        return face * (onLine ? 1 : 0.18)
    }

    /// Target tile viewport within the YUV frame atlas.
    struct View {
        var eye: Int
        var frustum: Frustum
        var origin: (x: Int, y: Int)
    }

    /// Ray-casts all views into the YUV planes in parallel. `eyes` are in head space.
    mutating func draw(head: Pose, eyes: [Pose], views: [View], balls extra: [Ball], seconds: Double) {
        let width = layout.tileWidth, height = layout.tileHeight, atlasWidth = layout.atlasWidth
        let bob = Ball(center: SIMD3(0.6, 1.2 + 0.3 * Float(sin(seconds * 2)), -1.2), radius: 0.12, color: SIMD3(1, 1, 1))
        let balls = TestScene.fixedBalls + [bob] + extra
        let bands = 16, rowsPerBand = (height + bands - 1) / bands
        y.withUnsafeMutableBufferPointer { yPlane in
            u.withUnsafeMutableBufferPointer { uPlane in
                v.withUnsafeMutableBufferPointer { vPlane in
                    balls.withUnsafeBufferPointer { balls in
                        // Pointers are not Sendable; each band writes its own rows.
                        nonisolated(unsafe) let yBase = yPlane.baseAddress!, uBase = uPlane.baseAddress!, vBase = vPlane.baseAddress!
                        nonisolated(unsafe) let balls = balls
                        DispatchQueue.concurrentPerform(iterations: bands * views.count) { job in
                            let view = views[job / bands], band = job % bands
                            let pose = head.placing(eyes[view.eye]), frustum = view.frustum
                            let origin = TestScene.simd(pose.position), right = TestScene.simd(pose.right)
                            let up = TestScene.simd(pose.up), forward = TestScene.simd(pose.forward)
                            let stepX = (frustum.right - frustum.left) / Float(width), stepY = (frustum.up - frustum.down) / Float(height)
                            for row in band * rowsPerBand..<min(height, (band + 1) * rowsPerBand) {
                                let alongRow = forward + up * (frustum.up - (Float(row) + 0.5) * stepY)
                                let line = yBase + (view.origin.y + row) * atlasWidth + view.origin.x
                                let chroma = (view.origin.y + row) / 2 * (atlasWidth / 2) + view.origin.x / 2
                                for column in 0..<width {
                                    let direction = alongRow + right * (frustum.left + (Float(column) + 0.5) * stepX)
                                    let color = TestScene.shade(origin, direction, balls)
                                    // BT.709, video range.
                                    let luma = 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z
                                    line[column] = UInt8(max(16, min(235, 16 + 219 * luma)))
                                    if row & 1 == 0, column & 1 == 0 {
                                        uBase[chroma + column / 2] = UInt8(max(16, min(240, 128 + 224 * (color.z - luma) / 1.8556)))
                                        vBase[chroma + column / 2] = UInt8(max(16, min(240, 128 + 224 * (color.x - luma) / 1.5748)))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
