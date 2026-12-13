// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
@testable import VRLinkCore
@testable import VRLinkHost
import XCTest

/// End-to-end loopback tests running `VRLinkHost` against `VRLinkCore` (discovery, PIN pairing, session
/// request, video/audio streaming, and tracking).
final class LoopbackTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
        func change(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
    }

    /// Generates synthetic HEVC Annex B bytes so the client can distinguish keyframes from P-frames.
    private func accessUnit(keyframe: Bool, size: Int, seed: UInt8) -> Bytes {
        var out: Bytes = keyframe ? [0, 0, 0, 1, 0x40, 0x01, 0xAA, 0, 0, 0, 1, 0x42, 0x01, 0xBB, 0, 0, 0, 1, 0x44, 0x01, 0xCC, 0, 0, 0, 1, 0x26, 0x01]
                                  : [0, 0, 0, 1, 0x02, 0x01]
        var state = UInt32(seed) &* 2_654_435_761 | 1
        while out.count < size {
            state = state &* 1_664_525 &+ 1_013_904_223
            out.append(UInt8(truncatingIfNeeded: state >> 24) | 0x80)     // avoid accidental start codes
        }
        return out
    }

    private func stream(loss: Double, encrypt: Bool, asSteam: Bool = false, foveated: Bool = true) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ovrl-host-test-\(UInt32.random(in: 0...UInt32.max))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        DataDirectory.elsewhere = folder
        // Use ephemeral random ports so tests never collide with Steam on the local machine or LAN.
        let steamPort = Broadcast.port, usualPort = Broadcast.openVRLinkPort
        Broadcast.port = UInt16.random(in: 30000..<40000)
        Broadcast.openVRLinkPort = UInt16.random(in: 40000..<50000)
        defer { Broadcast.port = steamPort; Broadcast.openVRLinkPort = usualPort }

        var options = HostService.Options()
        options.hostname = "test host"
        options.openVRLinkPort = Broadcast.openVRLinkPort
        options.steamPort = asSteam ? Broadcast.port : nil
        options.streamPort = UInt16.random(in: 50000..<60000)
        options.identityPath = folder.appendingPathComponent("host.json")
        options.encrypt = encrypt
        let service = try XCTUnwrap(HostService(options: options))
        let pin = Box("")
        service.onPINWanted = { _ in service.enter(pin: pin.value) }
        service.start()
        defer { service.stop() }

        // Run the client side of discovery, pairing, and session negotiation.
        let socket = try XCTUnwrap(UDPSocket())
        let identity = Identity()
        let host = try Broadcast.findHost(socket, address: "127.0.0.1", deviceID: identity.deviceID)
        XCTAssertEqual(host.hostname, "test host")
        XCTAssertTrue(host.offersVRLink)
        // Replies come from Steam's port when bound, or from the OpenVRLink port otherwise.
        XCTAssertEqual(host.isOpenVRLinkHost, !asSteam)
        XCTAssertEqual(service.answersAsSteam, asSteam)
        XCTAssertEqual(FoundHost(name: host.hostname, address: host.address, kind: .steam, port: host.isOpenVRLinkHost ? host.port : nil).title,
                       asSteam ? "test host" : "test host (OpenVRLink)")
        XCTAssertThrowsError(try Broadcast.requestSession(socket, host: host, identity: identity, deviceVersion: "test")) { error in
            guard case BroadcastError.notPaired = error else { return XCTFail("an unpaired device got \(error)") }
        }
        XCTAssertTrue(try Broadcast.pair(socket, host: host, identity: identity, deviceName: "test headset", deviceModel: "none") { pin.value = $0 })
        XCTAssertTrue(identity.isPaired(withHost: host.clientID))
        let args = try Broadcast.requestSession(socket, host: host, identity: identity, deviceVersion: "test")
        XCTAssertEqual(args.port, service.streamPort)
        XCTAssertEqual(args.token.hasPrefix("AES"), encrypt)

        var profile = DeviceProfile()
        profile.refreshHz = 72
        profile.otherRefreshRates = [90, 120]
        profile.eyeFrusta = [Frustum(left: -1.2, right: 0.9, down: -1.1, up: 1.0), Frustum(left: -0.9, right: 1.2, down: -1.1, up: 1.0)]
        let client = try XCTUnwrap(StreamSession(args, profile: profile))
        client.simulatedLoss = loss
        let received = Box<[(id: UInt16, data: Bytes, layout: FrameLayout)]>([])
        client.onFrame = { frame in
            received.change { $0.append((frame.frameID, Bytes(frame.data.bytes), frame.layout)) }
            client.frameDecoded(frame.frameID)
        }
        let rateAsked = Box<Float>(0)
        client.onRefreshRateRequested = { rateAsked.value = $0 }
        let headSent = Pose(position: Vec3(0.25, 1.5, -0.5), quaternion: [0.9238795, 0, 0.3826834, 0])    // turned 45 degrees left
        client.setHead(TrackedPose(pose: headSent))
        // Provide full client tracking and audio inputs: left hand skeleton, right controller, gaze, face weights, and mic audio.
        let handSent = TrackedHand.flat(wrist: Pose(position: Vec3(-0.2, 1.2, -0.4), quaternion: [1, 0, 0, 0]), side: .left)
        var controller = ControllerState(grip: TrackedPose(pose: Pose(position: Vec3(0.2, 1.1, -0.3), quaternion: [1, 0, 0, 0])))
        controller.trigger = 1
        controller.upperButton = true
        client.handsProvider = { [.hand(handSent), .controller(controller)] }
        let gazeSent = Vec3(0.3, 0.2, -1)
        client.gazeProvider = { gazeSent }
        var weights = [Float](repeating: 0, count: FaceExpressions.weightCount)
        weights[7] = 0.5
        client.faceProvider = { FaceExpressions(weights: weights) }
        let spoken = (0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let pulses = Box<[HapticPulse]>([])
        client.onHaptic = { pulse in pulses.change { $0.append(pulse) } }
        client.start()
        defer { client.stop(leaving: true) }

        // Wait for the client to finish value-transport setup, then stream 60 frames from the host.
        let session = try XCTUnwrap(service.session)
        let heard = Box(Bytes())
        session.onMicrophone = { pcm, rate, channels in
            XCTAssertEqual(rate, 48000)
            XCTAssertEqual(channels, 1)
            heard.change { $0.append(contentsOf: pcm) }
        }
        let deadline = Date().addingTimeInterval(10)
        while !session.wantsVideo, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(session.wantsVideo, "the host never heard enough from the client to start video")
        XCTAssertEqual(session.refreshHz, 90, accuracy: 0.5)
        XCTAssertEqual(session.description.eyeFrusta?.first?.left ?? 0, -1.2, accuracy: 1e-5)
        XCTAssertEqual(session.description.refreshRates, [72, 90, 120])

        let layout = VideoLayout(tileWidth: 640, tileHeight: 704, arrangement: foveated ? .stacked : .baseOnly, foveaScale: 2.5)
        let played = (0..<2 * 4096).map { Int16(truncatingIfNeeded: $0 &* 37 &- 3000) }
        var foveaSent: VideoLayout.Fovea?
        var sent: [Bytes] = []
        var keyframesAsked = 0
        let sizes = [3000, 900, 1024, 70_000, 12_345, 200_000, 8192]
        for index in 0..<60 {
            guard let timing = session.waitForFrame() else { return XCTFail("the session stopped wanting video") }
            let asked = session.takeKeyframeRequest()
            if asked { keyframesAsked += 1 }
            let frame = accessUnit(keyframe: asked || index == 0, size: sizes[index % sizes.count], seed: UInt8(index))
            sent.append(frame)
            let fovea = layout.fovea(frusta: profile.eyeFrusta, eyesInHead: profile.eyesInHead, lookingAt: timing.gaze)
            if index == 59 { foveaSent = fovea }
            session.send(frame: frame, timing: timing, layout: layout, fovea: fovea)
            if index == 20 {
                // Split audio across two calls to exercise partial-packet buffering.
                session.send(audio: Array(played[..<1500]))
                session.send(audio: Array(played[1500...]))
            }
            // Client microphone uplink starts once video frames arrive.
            if index == 10 { client.microphone.capture(spoken) }
            if index == 30 { session.vibrate(.right, frequency: 160, seconds: 0.08, amplitude: 0.8) }
            if index == 40 { session.vibrate(.left, frequency: 80, seconds: 0.2, amplitude: 0.4) }
        }
        Thread.sleep(forTimeInterval: 0.5)

        let got = received.value
        if loss == 0 {
            XCTAssertEqual(got.count, sent.count)
            XCTAssertEqual(keyframesAsked, 1)
        } else {
            XCTAssertGreaterThan(got.count, sent.count / 2, "error correction and resending should save most frames")
        }
        for frame in got {
            XCTAssertEqual(frame.data, sent[Int(frame.id)], "frame \(frame.id) arrived changed")
        }
        XCTAssertEqual(got.map(\.id), got.map(\.id).sorted())
        let shown = try XCTUnwrap(got.last?.layout)
        XCTAssertEqual(shown.eyePixels.0, 640)
        XCTAssertEqual(shown.eyePixels.1, 704)
        XCTAssertEqual(shown.views.count, 2)
        XCTAssertEqual(shown.views[0].tiles.count, foveated ? 2 : 1)
        if foveated {
            // Verify that the foveal tile tracks the client's gaze and matches the client's reconstructed frustum.
            let fovea = try XCTUnwrap(foveaSent)
            XCTAssertEqual(fovea.insets[0].virtualWidth, 1600)
            for eye in 0..<2 {
                let drawn = fovea.frusta[eye], placed = try XCTUnwrap(shown.views[eye].sharp).frustum
                XCTAssertEqual(drawn.left, placed.left, accuracy: 1e-5)
                XCTAssertEqual(drawn.right, placed.right, accuracy: 1e-5)
                XCTAssertEqual(drawn.up, placed.up, accuracy: 1e-5)
                XCTAssertEqual(drawn.down, placed.down, accuracy: 1e-5)
                // Gaze projected into eye space should sit near the center of the foveal frustum.
                let seen = profile.eyesInHead[eye].local(gazeSent)
                XCTAssertEqual((drawn.left + drawn.right) / 2, seen.x / seen.z, accuracy: 0.01)
                XCTAssertEqual((drawn.up + drawn.down) / 2, seen.y / seen.z, accuracy: 0.01)
            }
        }
        // Verify that rendered eye positions match the head pose combined with eye-to-head offsets.
        let eye = headSent.placing(profile.eyesInHead[0]).position, drawn = shown.views[0].eye.position
        XCTAssertEqual(drawn.x, eye.x, accuracy: 1e-4)
        XCTAssertEqual(drawn.y, eye.y, accuracy: 1e-4)
        XCTAssertEqual(drawn.z, eye.z, accuracy: 1e-4)
        XCTAssertEqual(shown.views[0].eye.forward.x, headSent.forward.x, accuracy: 1e-4)

        let input = try XCTUnwrap(session.latestInput)
        XCTAssertEqual(input.head.pose.position.z, -0.5, accuracy: 1e-5)
        XCTAssertEqual(input.head.pose.forward.x, headSent.forward.x, accuracy: 1e-5)
        // Left hand uses optical hand tracking; right hand uses a controller.
        let left = try XCTUnwrap(input.hands[0]), right = try XCTUnwrap(input.hands[1])
        XCTAssertTrue(left.isTrackedHand)
        XCTAssertFalse(right.isTrackedHand)
        XCTAssertEqual(right.trigger, 1, accuracy: 0.01)
        XCTAssertEqual(right.clicks, 2)
        XCTAssertEqual(right.grip.pose.position.x, 0.2, accuracy: 1e-5)
        let skeleton = try XCTUnwrap(session.skeleton(.left))
        XCTAssertNil(session.skeleton(.right))
        XCTAssertTrue(skeleton.tracked)
        XCTAssertEqual(skeleton.pinches, [false, false, false, false])
        let bones = handSent.bones(.left)
        XCTAssertEqual(skeleton.bones.count, bones.count)
        for (got, sentBone) in zip(skeleton.bones, bones) {
            XCTAssertEqual(got.position.x, sentBone.position.x, accuracy: 0.0005)
            XCTAssertEqual(got.position.y, sentBone.position.y, accuracy: 0.0005)
            XCTAssertEqual(got.position.z, sentBone.position.z, accuracy: 0.0005)
            // Quaternions q and -q represent the same rotation.
            let dot = zip(got.orientation, sentBone.orientation).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            XCTAssertEqual(abs(dot), 1, accuracy: 0.001)
        }
        // Eyes and face.
        let eyes = try XCTUnwrap(session.latestEyes)
        XCTAssertEqual(eyes.gaze?.x ?? 0, 0.3, accuracy: 1e-6)
        XCTAssertEqual(eyes.expressions?.count, 70)
        XCTAssertEqual(eyes.expressions?[7] ?? 0, 0.5, accuracy: 1e-6)
        if loss == 0 {
            // Verify haptic deduplication (each pulse is transmitted twice and piggybacked on the next message).
            XCTAssertEqual(pulses.value.map(\.side), [.right, .left])
            XCTAssertEqual(pulses.value.first?.amplitude ?? 0, 0.8, accuracy: 1e-6)
            XCTAssertEqual(pulses.value.last?.frequency ?? 0, 80, accuracy: 1e-6)
            // Verify downlink PCM audio matches what was sent.
            var output = [Int16](repeating: 0, count: 2000)
            output.withUnsafeMutableBufferPointer { client.audio.read(into: $0) }
            XCTAssertEqual(output, Array(played[..<2000]))
        }
        // Verify uplink microphone PCM (including parity recovery under packet loss).
        if loss == 0 { XCTAssertEqual(heard.value, spoken) } else { XCTAssertFalse(heard.value.isEmpty) }
        XCTAssertEqual(rateAsked.value, 90)
    }

    func testPairConnectAndStream() throws { try stream(loss: 0, encrypt: false) }
    func testEncryptedStream() throws { try stream(loss: 0, encrypt: true) }
    func testStreamAsSteam() throws { try stream(loss: 0, encrypt: false, asSteam: true, foveated: false) }
    func testStreamWithLoss() throws { try stream(loss: 0.03, encrypt: false) }

    func testDescriptorReadsBackOnTheClient() {
        let pose = Pose(position: Vec3(1, 2, 3), quaternion: [0.7071068, 0, 0.7071068, 0])
        let frusta = [Frustum(left: -1.3, right: 0.8, down: -1.1, up: 0.9), Frustum(left: -0.8, right: 1.3, down: -1.1, up: 0.9)]
        let layout = VideoLayout(tileWidth: 1024, tileHeight: 1120)
        let metadata = VideoPacketizer.metadata(presentNumber: 9, renderPose: pose, frusta: frusta, displayTime: 123_456, layout: layout)
        let head = VideoPacketizer.descriptorHead(txTime: 1000, peerClock: -55, frameSize: 4321, metadata: metadata)
        let element = VideoPacketizer.descriptor(head: head, frameID: 7, group: 2, bookend: 3, records: [("sRXpass", 100, 5)], valueTransport: [1, 2, 3, 4])
        XCTAssertEqual(element.value.count, 0x3F8)
        let read = FrameDescriptor(element)
        XCTAssertEqual(read.frameID, 7)
        XCTAssertEqual(read.txTime, 1000)
        XCTAssertEqual(read.hostClockOffset, -55)
        XCTAssertEqual(read.frameSize, 4321)
        XCTAssertEqual(read.hostVersion, 14)
        XCTAssertEqual(read.fecMode, 0x20)
        XCTAssertEqual(read.valueTransportBytes, [1, 2, 3, 4])
        XCTAssertEqual(read.metadata.displayTime, 123_456)
        XCTAssertEqual(read.metadata.arrangement, .baseOnly)
        XCTAssertEqual([read.metadata.atlasWidth, read.metadata.atlasHeight, read.metadata.tileWidth, read.metadata.tileHeight], [1024, 2240, 1024, 1120])
        XCTAssertEqual(read.metadata.renderPose.position.y, 2, accuracy: 1e-6)
        XCTAssertEqual(read.metadata.renderPose.forward.x, pose.forward.x, accuracy: 1e-6)
        XCTAssertEqual(read.metadata.keyColor, 0)
        // Verify frustum tangent reconstruction from the OpenVR projection matrix (docs/svl-video/frame-metadata.md).
        let m = (0..<16).map { metadata.float(at: 0x44 + 4 * $0) }
        XCTAssertEqual((m[2] - 1) / m[0], -1.3, accuracy: 1e-5)
        XCTAssertEqual((m[2] + 1) / m[0], 0.8, accuracy: 1e-5)
        XCTAssertEqual((m[6] + 1) / m[5], 0.9, accuracy: 1e-5)
        XCTAssertEqual((m[6] - 1) / m[5], -1.1, accuracy: 1e-5)
    }

    func testBitrateFollowsTheLink() {
        var controller = BitrateController(limits: .init(lowest: 2_000_000, highest: 20_000_000))
        XCTAssertEqual(controller.target, 12_000_000)
        var good = BitrateController.Second()
        good.arrival = 3
        for _ in 0..<30 { _ = controller.update(good) }
        XCTAssertEqual(controller.target, 20_000_000)
        var lossy = good
        lossy.packetsResent = 12
        XCTAssertNotNil(controller.update(lossy))
        XCTAssertEqual(controller.target, 14_000_000)
        var late = good
        late.arrival = 3 + 11.1          // one full frame period above baseline
        _ = controller.update(late)
        XCTAssertEqual(controller.target, 9_800_000)
        // Loss recovered by FEC or a single second of jitter should not reduce bitrate.
        var repaired = good
        repaired.packetsSent = 2000
        repaired.packetsResent = 6
        repaired.received = 96
        XCTAssertNil(controller.update(repaired))
        var delayed = good
        delayed.peakDelay = 40
        XCTAssertNil(controller.update(delayed))
        XCTAssertEqual(controller.target, 10_684_000)      // two clean seconds trigger one AIMD step up
        for _ in 0..<20 { _ = controller.update(delayed) }
        XCTAssertEqual(controller.target, 2_000_000)
        // Bitrate only increases after two consecutive clean seconds.
        _ = controller.update(good)
        XCTAssertEqual(controller.target, 2_000_000)
        _ = controller.update(good)
        XCTAssertGreaterThan(controller.target, 2_000_000)
    }

    func testMicrophoneParity() {
        // Drop the second packet of a pair (shorter than the first) and recover it from the XOR parity packet.
        let a = Bytes((0..<1024).map { UInt8(truncatingIfNeeded: $0) }), b = Bytes((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        var receiver = MicrophoneReceiver()
        let format = AudioPackets.formatWord(sampleRate: 48000, channels: 1)
        XCTAssertEqual(receiver.accept(SVLElement(.audioVariable, id: 0, index: format, value: a)), [a])
        XCTAssertEqual(receiver.accept(SVLElement(.audioVariable, id: 2, index: 300, value: AudioPackets.xor(a, b))), [b])
        XCTAssertEqual(receiver.rebuilt, 1)
        XCTAssertEqual(receiver.channels, 1)
    }

    func testSendOrder() {
        // 150 packets span 3 groups (64 + 64 + 22), with the last group covering 3 stripes.
        let packets = VideoPacketizer.packets(of: Bytes(repeating: 7, count: 149 * 1024 + 10))
        XCTAssertEqual(packets.count, 150)
        XCTAssertEqual(packets.last?.count, 10)
        let steps = VideoPacketizer.sendOrder(frameID: 1, packets: packets, withQ: true)
        var names: [String] = []
        for step in steps {
            switch step {
            case .bookend(let group): names.append("B\(group)")
            case .packet(let element): names.append(element.index < 0x800 ? "d\(element.index)" : "p\(element.index - 0x800)")
            }
        }
        XCTAssertEqual(Array(names.prefix(4)), ["B0", "d0", "d8", "d16"])
        XCTAssertEqual(Array(names[65..<82]), (0..<8).map { "p\($0 * 2)" } + (0..<8).map { "p\($0 * 2 + 1)" } + ["B1"])
        XCTAssertEqual(Array(names.suffix(8)), ["d143", "p32", "p34", "p36", "p33", "p35", "p37", "B3"])
        XCTAssertEqual(names.filter { $0.hasPrefix("d") }.count, 150)
    }
}
