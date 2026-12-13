// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Pose and input state for one hand or controller reported by the client (docs/svl-tracking-input/controllers.md).
public struct HandState {
    /// OpenXR grip pose of a controller, or wrist pose of a tracked hand, in play space.
    public var grip: TrackedPose
    /// Device-from-grip offset requested by the client.
    public var deviceOffset: Pose
    /// True when the pose is fully tracked (`PackedPose.stateValid`).
    public var valid: Bool
    /// True for optical hand tracking rather than a physical controller (buttons and axes then carry gesture state).
    public var isTrackedHand: Bool
    /// Raw button bitmask (for Touch-style controllers: lower button, upper button, menu, thumbstick click).
    public var clicks: UInt64
    public var touches: UInt64
    public var trigger: Float, stickX: Float, stickY: Float, squeeze: Float

    /// Final device pose computed by applying `deviceOffset` to `grip`.
    public var device: Pose { grip.pose.placing(deviceOffset) }
}

/// Decoded fixed-layout SVL pose message from the client (docs/svl-tracking-input/poses.md). Timestamps use the client's clock.
public struct ClientInput {
    public var head: TrackedPose
    /// `[left, right]`; nil when a hand or controller is inactive.
    public var hands: [HandState?]
    public var sampleTime: Int32
    /// Client timestamp of the upcoming display refresh for the next frame.
    public var targetTime: Int32
    public var frameCounter: Int32
    /// `Uptime.nanoseconds` when the message arrived.
    public var received: UInt64

    static let headOffset = 0x60, handOffsets = [0xB8, 0x110], inputOffsets = [0x28, 0x44]
    static let size = 0x168

    /// Parses the fixed header and poses of an SVL pose message, returning nil if truncated or version-mismatched.
    init?(_ message: Bytes, received: UInt64) {
        guard message.count >= ClientInput.size, message[0] == PoseMessage.protocolVersion,
              let head = ClientInput.pose(message, at: ClientInput.headOffset) else { return nil }
        self.head = head.tracked
        sampleTime = message.integer(at: 0x0C)
        targetTime = message.integer(at: 0x10)
        frameCounter = message.integer(at: 0x14)
        self.received = received
        hands = (0..<2).map { hand in
            guard let pose = ClientInput.pose(message, at: ClientInput.handOffsets[hand]) else { return nil }
            let input = ClientInput.inputOffsets[hand]
            func axis(_ offset: Int) -> Float { Float(Int8(bitPattern: message[input + offset])) / 127 }
            return HandState(grip: pose.tracked, deviceOffset: pose.offset, valid: pose.valid, isTrackedHand: message[input + 16] == 1,
                             clicks: message.integer(at: input), touches: message.integer(at: input + 8),
                             trigger: axis(17), stickX: axis(18), stickY: axis(19), squeeze: axis(20))
        }
    }

    /// Parses a `PackedPose_t` entry, returning nil when the device state byte is 0 (disconnected).
    private static func pose(_ message: Bytes, at start: Int) -> (tracked: TrackedPose, offset: Pose, valid: Bool)? {
        let state = message[start + PackedPose.trackingResultOffset + 2]
        guard state != 0 else { return nil }
        func vector(_ offset: Int) -> Vec3 {
            Vec3(message.float(at: start + offset), message.float(at: start + offset + 4), message.float(at: start + offset + 8))
        }
        func turn(_ offset: Int) -> [Float] {
            let q = (0..<4).map { message.float(at: start + offset + 4 * $0) }
            let length = q.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return length > 1e-6 && length.isFinite ? q.map { $0 / length } : [1, 0, 0, 0]
        }
        var tracked = TrackedPose(pose: Pose(position: vector(0x00), quaternion: turn(0x0C)))
        tracked.linearVelocity = vector(0x1C)
        tracked.angularVelocity = vector(0x28)
        return (tracked, Pose(position: vector(0x38), quaternion: turn(0x44)), state == PackedPose.stateValid)
    }
}

/// Device properties received from the client over the value transport (docs/svl-values/). Fields remain
/// nil until the corresponding value arrives.
public struct ClientDescription {
    /// Per-eye frusta as tangents, `[left, right]`.
    public var eyeFrusta: [Frustum]?
    /// Eye poses in head space, `[left, right]`.
    public var eyesInHead: [Pose]?
    /// Supported display refresh rates in Hz.
    public var refreshRates: [Float] = []
    /// Per-eye display panel resolution reported by the client.
    public var displayPixels: (width: Int, height: Int)?
    /// Client version string (`qvlclient;<system>;<version>`).
    public var version: String?
    public var manufacturer: String?, model: String?
    /// Reported controller or hand model names for `[left, right]`.
    public var handModels: [String?] = [nil, nil]

    mutating func take(_ id: UInt8, _ data: Bytes) {
        typealias ID = DeviceProfile.ValueID
        switch id {
        case ID.projection where data.count >= 32:
            eyeFrusta = (0..<2).map { eye in
                Frustum(left: data.float(at: eye * 16), right: data.float(at: eye * 16 + 4),
                        down: data.float(at: eye * 16 + 8), up: data.float(at: eye * 16 + 12))
            }
        case ID.eyeToHead where data.count >= 96:
            // Two row-major 3x4 matrices whose columns are the eye's right, up, and backward axes followed by position.
            eyesInHead = (0..<2).map { eye in
                func column(_ c: Int) -> Vec3 {
                    Vec3(data.float(at: eye * 48 + 4 * c), data.float(at: eye * 48 + 16 + 4 * c), data.float(at: eye * 48 + 32 + 4 * c))
                }
                return Pose(position: column(3), right: column(0), up: column(1), forward: column(2) * -1)
            }
        case ID.availableRates where data.count >= 16:
            let count = min(Int(data.integer(at: 4) as UInt32), (data.count - 16) / 4)
            refreshRates = (0..<count).map { data.float(at: 16 + 4 * $0) }.filter { $0.isFinite && $0 >= 1 && $0 <= 1000 }
        case ID.eyePixels where data.count >= 8:
            displayPixels = (Int(data.integer(at: 0) as UInt32), Int(data.integer(at: 4) as UInt32))
        case ID.versionString:
            version = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        case ID.staticHMD where data.count >= 4 + 4 * 128:
            manufacturer = ClientDescription.string(data, 2)
            model = ClientDescription.string(data, 3)
        case ID.staticController(.left) where data.count >= 4 + 4 * 128:
            handModels[0] = ClientDescription.string(data, 3)
        case ID.staticController(.right) where data.count >= 4 + 4 * 128:
            handModels[1] = ClientDescription.string(data, 3)
        default:
            break
        }
    }

    /// The `index`-th 128-byte string of `VTE_StaticProps_t`.
    private static func string(_ data: Bytes, _ index: Int) -> String {
        String(decoding: data[(4 + index * 128)..<(4 + (index + 1) * 128)].prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Optical hand-tracking skeleton sent alongside the wrist pose (docs/svl-tracking-input/skeleton.md),
/// using SteamVR's 31 parent-relative bones.
public struct HandSkeleton {
    public static let boneCount = 31
    static let messageSize = boneCount * 8 + 3 + 2 * 28

    public var side: Side
    public var tracked: Bool
    /// Root, wrist, 24 finger bones in OpenXR joint order, and 5 auxiliary bones.
    public var bones: [(position: Vec3, orientation: [Float])]
    /// Pinch states for thumb against index, middle, ring, and little finger.
    public var pinches: [Bool]
    public var pointing: Bool
    /// System/menu gesture state.
    public var menu: Bool
    /// Aim ray pose relative to `HandState.device`.
    public var aim: Pose
    /// `Uptime.nanoseconds` when the skeleton message arrived.
    public var received: UInt64

    init?(_ message: Bytes, received: UInt64) {
        guard message.count >= HandSkeleton.messageSize else { return nil }
        bones = (0..<HandSkeleton.boneCount).map { bone in
            let place: UInt32 = message.integer(at: bone * 8), turn: UInt32 = message.integer(at: bone * 8 + 4)
            // Three 10-bit coordinates mapped over +-17.5 cm.
            func axis(_ shift: UInt32) -> Float { (Float(place >> shift & 0x3FF) / 511.5 - 0.0019550342) / 5.714286 - 0.175 }
            // Smallest-three quaternion encoding: the top 2 bits select the largest component (assumed
            // non-negative), and each remaining component uses a sign bit plus a 9-bit magnitude scaled to 1/sqrt(2).
            let largest = Int(turn >> 30)
            var q = [Float](repeating: 0, count: 4), others: Float = 0, shift: UInt32 = 20
            for index in 0..<4 where index != largest {
                let field = turn >> shift & 0x3FF
                let size = Float(field & 0x1FF) / 511 * 0.70710677
                q[index] = field & 0x200 != 0 ? -size : size
                others += size * size
                shift = shift &- 10
            }
            q[largest] = max(0, 1 - others).squareRoot()
            return (Vec3(axis(0), axis(10), axis(20)), q)
        }
        let flags = message[HandSkeleton.boneCount * 8]
        side = flags & 1 == 0 ? .left : .right
        tracked = flags & 2 != 0
        let gestures: UInt16 = message.integer(at: HandSkeleton.boneCount * 8 + 1)
        pinches = (0..<4).map { gestures & 1 << UInt16($0) != 0 }
        menu = gestures & 1 << 4 != 0
        pointing = gestures & 1 << 5 != 0
        let at = HandSkeleton.boneCount * 8 + 3
        aim = Pose(position: Vec3(message.float(at: at), message.float(at: at + 4), message.float(at: at + 8)),
                   quaternion: (0..<4).map { message.float(at: at + 12 + 4 * $0) })
        self.received = received
    }
}

/// Eye gaze and facial expression weights reported by the client (docs/svl-tracking-input/eye-face.md).
public struct EyeState {
    /// Combined 3D gaze convergence point in head space (+x right, +y up, +z back), or nil if unavailable.
    public var gaze: Vec3?
    /// 70 expression weights in `XR_FB_face_tracking2` order, or nil if face tracking is inactive.
    public var expressions: [Float]?
    public var lowerFaceConfidence: Float, upperFaceConfidence: Float
    public var received: UInt64

    init?(_ message: Bytes, received: UInt64) {
        guard message.count >= 25 else { return nil }
        let point = Vec3(message.float(at: 0), message.float(at: 4), message.float(at: 8))
        gaze = message[13] != 0 && point.x.isFinite && point.y.isFinite && point.z.isFinite ? point : nil
        let count = Int(message[14])
        lowerFaceConfidence = message.float(at: 17)
        upperFaceConfidence = message.float(at: 21)
        expressions = message[12] != 0 && count > 0 && message.count >= 25 + 4 * count ? (0..<count).map { message.float(at: 25 + 4 * $0) } : nil
        self.received = received
    }
}
