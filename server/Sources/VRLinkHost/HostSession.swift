// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Target display timing, predicted head pose, and gaze for rendering the next frame.
public struct FrameTiming {
    /// Target presentation timestamp on the host session clock, in microseconds.
    public var displayTime: Int64
    /// Predicted head pose at `displayTime`.
    public var head: Pose
    /// Display refresh period in seconds.
    public var period: Double
    /// Gaze convergence point in head space, if available, used to position foveal tiles.
    public var gaze: Vec3?
}

/// Manages an active SVL streaming session for one headset (host counterpart to `StreamSession`; see
/// docs/svl-transport/, docs/svl-values/, and docs/svl-video/).
///
/// `HostService` drives packet reception and periodic ticks on the network thread. The rendering/encoding
/// thread calls `waitForFrame()` to pace frame generation, renders for the returned pose, and submits the
/// encoded access unit via `send(frame:timing:layout:fovea:)`.
public final class HostSession {
    public struct Options {
        /// Maximum display refresh rate in Hz to request from the client's supported rates.
        public var maxRefreshHz: Float = 90
        /// Lead time in seconds before `displayTime` when `waitForFrame()` wakes up to begin rendering and
        /// encoding (SteamVR typically settles around 20 ms with a hardware encoder).
        public var lead: Double = 0.035
        /// Extrapolate the head pose to `displayTime` using client-reported linear and angular velocities.
        public var predictHead = true
        /// Minimum and maximum video bitrate in bits per second (`targetBitrate`).
        public var bitrate = BitrateController.Limits(lowest: 3_000_000, highest: 30_000_000)
        public init() {}
    }

    public let token: String
    public let deviceName: String
    public var options: Options
    public var onLog: ((String) -> Void)?
    /// Called on the network thread when the client sends a goodbye element.
    public var onEnded: (() -> Void)?
    /// Called on the network thread with ordered 16-bit little-endian PCM chunks from the client's microphone.
    public var onMicrophone: ((_ pcm: Bytes, _ sampleRate: Int, _ channels: Int) -> Void)?

    private let socket: UDPSocket
    private let started = Uptime.nanoseconds

    /// Protects outgoing socket state (`SVLLink` framing, sequence counter, peer endpoint, and byte count).
    private let sendLock = NSLock()
    private var link: SVLLink
    private var sequence: UInt16 = 0
    private var peer: (host: String, port: UInt16)?
    private var bytesSent = 0

    /// Protects session state shared between the network thread and the frame-submission thread.
    private let lock = NSLock()
    private var clock = ClockOffset()
    private var input: ClientInput?
    private var client = ClientDescription()
    private var keyframeWanted = true
    private var ended = false
    private var hz: Float = 0
    private var adoptedAt: UInt64 = 0
    private var lastHeard: UInt64 = 0
    private var lossSeenAt: UInt64 = 0
    private var videoSince: UInt64 = 0
    private var lastSlot: Int64?
    private var nextFrameID: UInt16 = 0
    private var framesSent: UInt32 = 0
    private var keyframesSent = 0
    private var packetsSent = 0
    private var sent: [UInt16: (head: Bytes, packets: [Bytes], bookends: Int)] = [:]
    private var sentAt = [(id: UInt16, time: Int32)](repeating: (0, 0), count: HostSession.framesRemembered)
    private var recordTurn = 0
    private var skeletons: [HandSkeleton?] = [nil, nil]
    private var eyes: EyeState?
    private var bitrate: BitrateController
    private var audio = AudioSender()
    private var hapticSequence: UInt16 = 0
    private var lastHaptic = Bytes(repeating: 0, count: HostSession.hapticRecordSize)
    private var hapticToRepeat: Bytes?

    // Network thread only.
    private let values = ValueTransport()
    private var lastValueTick: UInt64 = 0
    private var lastReset: UInt16?
    private var clientInstance: Bytes?
    private var rateAsked: Float = 0
    private var nextReport: UInt64 = 0
    private var posesHeard = 0, datagramsHeard = 0, framesDecoded = 0, packetsResent = 0
    private var lastDecoded: UInt16?
    private var arrival: (sum: Double, count: Int) = (0, 0)
    private var described = false
    private var microphone = MicrophoneReceiver()
    private var worstReceived = 100.0, peakDelay = 0.0

    /// Number of recent frames retained in the retransmit buffer.
    static let framesRemembered = 16
    /// Seconds without incoming client packets before pausing video output.
    static let silenceLimit: Double = 3
    /// Default display refresh rate in Hz if the client does not advertise supported rates.
    static let fallbackHz: Float = 72
    /// Duration in seconds to include Q parity packets after stream startup or detected packet loss.
    static let secondParitySeconds: Double = 10
    static let valueTransportInterval: UInt64 = 5_000_000
    static let largestValueTransportMessage = 1000
    static let hapticRecordSize = 19
    static let bitrateGrace: UInt64 = 4_000_000_000
    /// Maximum age in nanoseconds of an eye-tracking sample before falling back to center-axis foveation.
    static let gazeLifetime: UInt64 = 250_000_000

    init?(token: String, deviceName: String, socket: UDPSocket, options: Options) {
        guard let link = SVLLink(token: token) else { return nil }
        self.token = token
        self.deviceName = deviceName
        self.link = link
        self.socket = socket
        self.options = options
        bitrate = BitrateController(limits: options.bitrate)
        typealias ID = DeviceProfile.ValueID
        var instance = Bytes(), one = Bytes(), decay = Bytes(), timeout = Bytes()
        instance.append(integer: UInt64.random(in: 1...UInt64.max))
        one.append(integer: UInt32(1))
        decay.append(integer: UInt32(ClockOffset.peakDecay))
        timeout.append(integer: UInt32(30))
        // Publish initial host values matching SteamVR (docs/svl-values/startup-exchange.md), omitting the
        // QoS flag that causes vrlink to recreate its UDP socket.
        values.publish(ID.hostInstance, instance)
        values.publish(0x1A, one)            // unguided retransmit requests allowed
        values.publish(0x1C, decay)          // ping peak decay
        values.publish(0x27, timeout)        // client inactivity timeout in seconds
        values.publish(0x2E, [1])            // enable hand tracking
        var audioParity = Bytes()
        audioParity.append(integer: UInt32(3))
        values.publish(0x19, audioParity)    // enable audio XOR parity for fixed and variable packets
        // Publish SteamVR's default audio jitter-buffer parameters (docs/svl-audio/jitter-buffer.md).
        var jitter: Bytes = [1, 1, 1]
        for value: UInt32 in [50, 25, 15, 20, 7, 500, 500, 2, 50, 10, 5] { jitter.append(integer: value) }
        values.publish(0x26, jitter)
    }

    // MARK: Frame Loop & Media API

    /// Elapsed session time in microseconds used for outgoing host timestamps.
    public func now() -> Int64 { Int64((Uptime.nanoseconds - started) / 1000) }
    private func now32() -> Int32 { Int32(truncatingIfNeeded: now()) }

    public var description: ClientDescription {
        lock.lock()
        defer { lock.unlock() }
        return client
    }

    /// Most recent head and hand pose message from the client, or nil before the first pose arrives.
    public var latestInput: ClientInput? {
        lock.lock()
        defer { lock.unlock() }
        return input
    }

    /// Most recent hand-tracking skeleton for `side`, or nil if no sample arrived within the last 500 ms.
    public func skeleton(_ side: Side) -> HandSkeleton? {
        lock.lock()
        defer { lock.unlock() }
        guard let skeleton = skeletons[side.rawValue], Uptime.nanoseconds &- skeleton.received < 500_000_000 else { return nil }
        return skeleton
    }

    /// Most recent eye-gaze and facial expression state, or nil if none has arrived.
    public var latestEyes: EyeState? {
        lock.lock()
        defer { lock.unlock() }
        return eyes
    }

    /// Current target video encoding bitrate in bits per second, adjusted dynamically within `Options.bitrate`.
    public var targetBitrate: Int {
        lock.lock()
        defer { lock.unlock() }
        return bitrate.target
    }

    public func setBitrateLimits(_ limits: BitrateController.Limits) {
        lock.lock()
        bitrate.setLimits(limits)
        lock.unlock()
    }

    /// Sends a controller haptic pulse. Each packet carries both the new pulse and the previous pulse and
    /// is transmitted twice so a single dropped datagram does not lose a vibration; the client deduplicates
    /// by sequence number.
    public func vibrate(_ side: Side, frequency: Float, seconds: Float, amplitude: Float) {
        lock.lock()
        hapticSequence = hapticSequence == UInt16.max ? 1 : hapticSequence + 1
        var record = Bytes()
        record.append(float: frequency)
        record.append(float: seconds)
        record.append(float: max(0, min(1, amplitude)))
        record.append(integer: now32())              // start time on the host clock
        record.append(integer: hapticSequence)
        record.append(UInt8(side.rawValue))
        let message = record + lastHaptic + [0]
        lastHaptic = record
        hapticToRepeat = message
        lock.unlock()
        transmit([SVLElement(.haptics, value: message)])
    }

    /// Queues interleaved 48 kHz stereo PCM audio samples for playback on the headset. Feed small chunks
    /// continuously as audio is generated; trailing samples short of a full 256-frame packet are buffered
    /// for the next call.
    public func send(audio samples: [Int16]) {
        lock.lock()
        let elements = samples.withUnsafeBufferPointer { audio.packets(for: $0) }
        lock.unlock()
        for element in elements { transmit([element]) }
    }

    /// Negotiated display refresh rate in Hz, or 0 before rate negotiation completes.
    public var refreshHz: Float {
        lock.lock()
        defer { lock.unlock() }
        return hz
    }

    /// True once a headset is connected and ready to receive video frames.
    public var wantsVideo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isReady
    }

    private var isReady: Bool {
        guard !ended, adoptedAt != 0 else { return false }
        if client.eyeFrusta != nil, hz > 0 { return true }
        // Start streaming after 3 seconds even if the client has not finished sending display properties.
        return Double(Uptime.nanoseconds &- adoptedAt) / 1e9 > 3
    }

    public var hasEnded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }

    /// Atomically consumes and returns true when the encoder must emit an IDR keyframe (on initial
    /// connection or after the client increments its decoder reset counter).
    public func takeKeyframeRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wanted = keyframeWanted
        keyframeWanted = false
        return wanted
    }

    /// Sleeps until it is time to render the next frame, returning the target presentation time, predicted
    /// head pose, and eye gaze. Returns nil immediately if no active client wants video.
    ///
    /// Presentation timestamps phase-lock to the `targetTime` reported in the client's pose messages, or
    /// advance by `period` when clock sync is not yet confident.
    public func waitForFrame() -> FrameTiming? {
        lock.lock()
        guard isReady else {
            lock.unlock()
            return nil
        }
        let rate = Double(hz > 0 ? hz : HostSession.fallbackHz)
        let period = Int64(1_000_000 / rate), lead = Int64(options.lead * 1_000_000)
        let time = now()
        var slot = lastSlot.map { $0 + period } ?? time + lead
        if clock.confident, let input, Uptime.nanoseconds &- input.received < 500_000_000 {
            // Align to the client's reported display refresh phase on the host clock.
            let target = time + Int64((input.targetTime &+ clock.offset) &- Int32(truncatingIfNeeded: time))
            slot = target + Int64((Double(slot - target) / Double(period)).rounded()) * period
        }
        if let lastSlot, slot - lastSlot < period / 2 { slot += period }
        if slot - lead < time { slot += ((time - (slot - lead)) / period + 1) * period }
        lastSlot = slot
        lock.unlock()

        let wait = Double(slot - lead - now()) / 1_000_000
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }

        lock.lock()
        defer { lock.unlock() }
        var head = input?.head ?? TrackedPose(pose: Pose(position: Vec3(0, 1.6, 0), quaternion: [1, 0, 0, 0]))
        if options.predictHead, clock.confident, let input {
            let sampled = input.sampleTime &+ clock.offset
            let ahead = min(0.06, max(0, Double(Int32(truncatingIfNeeded: slot) &- sampled) / 1_000_000))
            head.pose.position = head.pose.position + head.linearVelocity * Float(ahead)
            head.pose = head.pose.turned(by: head.worldAngularVelocity * Float(ahead))
        }
        let gaze = eyes.flatMap { Uptime.nanoseconds &- $0.received < HostSession.gazeLifetime ? $0.gaze : nil }
        return FrameTiming(displayTime: slot, head: head.pose, period: 1 / rate, gaze: gaze)
    }

    /// Packetizes and transmits an encoded Annex B H.264/HEVC access unit rendered for `timing` and
    /// `layout`. Large keyframes are paced across a few milliseconds to avoid overflowing UDP socket buffers.
    ///
    /// When `layout` uses foveation, pass the `fovea` returned by `VideoLayout.fovea(frusta:eyesInHead:lookingAt:)`
    /// for this frame.
    public func send(frame: Bytes, timing: FrameTiming, layout: VideoLayout, fovea: VideoLayout.Fovea? = nil) {
        guard !frame.isEmpty, frame.count <= 0x7FF * FEC.packetSize else { return }
        lock.lock()
        let frameID = nextFrameID
        nextFrameID &+= 1
        framesSent &+= 1
        let time = now32()
        let frusta = client.eyeFrusta ?? [Frustum.symmetric(halfAngleDegrees: 45), Frustum.symmetric(halfAngleDegrees: 45)]
        let metadata = VideoPacketizer.metadata(presentNumber: framesSent, renderPose: timing.head, frusta: frusta,
                                                displayTime: UInt32(truncatingIfNeeded: timing.displayTime), layout: layout,
                                                insets: fovea?.insets)
        let head = VideoPacketizer.descriptorHead(txTime: UInt32(bitPattern: time), peerClock: clock.confident ? clock.offset : 0,
                                                  frameSize: frame.count, metadata: metadata)
        let packets = VideoPacketizer.packets(of: frame)
        let uptime = Uptime.nanoseconds
        if videoSince == 0 { videoSince = uptime }
        let recently = UInt64(HostSession.secondParitySeconds * 1e9)
        let withQ = uptime &- videoSince < recently || (lossSeenAt != 0 && uptime &- lossSeenAt < recently)
        sent[frameID] = (head, packets, 0)
        sent[frameID &- UInt16(HostSession.framesRemembered)] = nil
        sentAt[Int(frameID) % HostSession.framesRemembered] = (frameID, time)
        if AnnexB.keyframeCodec(frame) != nil { keyframesSent += 1 }
        packetsSent += packets.count
        lock.unlock()

        let steps = VideoPacketizer.sendOrder(frameID: frameID, packets: packets, withQ: withQ)
        var burst = 0
        for step in steps {
            switch step {
            case .packet(let element): transmit([element])
            case .bookend(let group): transmit([bookend(frameID, head: head, group: group)])
            }
            // Pace large keyframes across brief sleeps so intermediate UDP buffers do not overflow.
            burst += 1
            if steps.count > 64, burst >= 16 {
                burst = 0
                usleep(250)
            }
        }
    }

    /// Builds a frame descriptor bookend carrying the next batch of rotating host statistics records.
    private func bookend(_ frameID: UInt16, head: Bytes, group: Int) -> SVLElement {
        lock.lock()
        let index = sent[frameID]?.bookends ?? 0
        sent[frameID]?.bookends = index + 1
        let time = now32()
        let all: [(String, Double)] = [
            ("sRXpass", 100), ("sRXerr", 0), ("sPingMS", Double(clock.roundTrip) / 1000), ("sTimeConf", clock.confident ? 400 : 0),
            ("nLayerCount", 1), ("encResets", Double(keyframesSent)),
        ]
        let records = (0..<4).map { offset -> (key: String, value: Double, time: Int32) in
            let record = all[(recordTurn + offset) % all.count]
            return (record.0, record.1, time)
        }
        recordTurn = (recordTurn + 4) % all.count
        lock.unlock()
        return VideoPacketizer.descriptor(head: head, frameID: frameID, group: group, bookend: index, records: records)
    }

    private func transmit(_ elements: [SVLElement]) {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard let peer else { return }
        // Sequence 0xffff is reserved for goodbye datagrams.
        if sequence == 0xFFFF { sequence = 0 }
        let datagram = link.pack(sequence: sequence, elements: elements)
        sequence &+= 1
        bytesSent += datagram.count
        socket.send(datagram, host: peer.host, port: peer.port)
    }

    // MARK: Network Thread

    /// Processes an incoming UDP datagram if its checksum or cipher matches this session.
    func receive(_ datagram: Bytes, from sender: (host: String, port: UInt16)) -> Bool {
        guard let elements = link.unpack(datagram) else { return false }
        let uptime = Uptime.nanoseconds
        datagramsHeard += 1
        // Adopt whichever endpoint most recently sent a valid pose or statistics element (matching SteamVR;
        // see docs/svl-transport/connection-lifecycle.md).
        if elements.contains(where: { $0.kind == .pose || $0.kind == .statistics }) {
            sendLock.lock()
            let known = peer.map { $0 == sender } ?? false
            peer = sender
            sendLock.unlock()
            lock.lock()
            lastHeard = uptime
            if !known {
                adoptedAt = uptime
                keyframeWanted = true
                ended = false
                lastSlot = nil
            }
            lock.unlock()
            if !known { onLog?("\(deviceName) connected from \(sender.host):\(sender.port) (\(link.name))") }
        }
        for element in elements {
            switch element.kind {
            case .pose: pose(Bytes(element.value), uptime: uptime)
            case .statistics: statistics(Bytes(element.value))
            case .frameReport: frameReport(element)
            case .retransmitRequest: resend(element)
            case .goodbye:
                lock.lock()
                let already = ended
                ended = true
                adoptedAt = 0
                lock.unlock()
                sendLock.lock()
                peer = nil
                sendLock.unlock()
                if !already {
                    onLog?("\(deviceName) disconnected")
                    onEnded?()
                }
            case .eyesAndFace:
                guard let state = EyeState(Bytes(element.value), received: uptime) else { break }
                lock.lock()
                eyes = state
                lock.unlock()
            case .hand:
                guard let skeleton = HandSkeleton(Bytes(element.value), received: uptime) else { break }
                lock.lock()
                skeletons[skeleton.side.rawValue] = skeleton
                lock.unlock()
            case .audio, .audioVariable:
                for pcm in microphone.accept(element) { onMicrophone?(pcm, microphone.sampleRate, microphone.channels) }
            default:
                break            // ignore host address lists and unhandled element types
            }
        }
        return true
    }

    private func pose(_ message: Bytes, uptime: UInt64) {
        guard let parsed = ClientInput(message, received: uptime) else { return }
        posesHeard += 1
        let reset: UInt16 = message.integer(at: 0x18)
        lock.lock()
        clock.update(peerTime: message.integer(at: 0x08), peerOffset: message.integer(at: 0x04), localTime: now32())
        input = parsed
        if let lastReset, lastReset != reset { keyframeWanted = true }
        lock.unlock()
        lastReset = reset
        let completed = values.receive(Bytes(message.dropFirst(ClientInput.size)))
        if !completed.isEmpty { valuesCompleted(completed) }
    }

    private func valuesCompleted(_ ids: [UInt8]) {
        typealias ID = DeviceProfile.ValueID
        for id in ids {
            guard let data = values.remote[id]?.data else { continue }
            lock.lock()
            client.take(id, data)
            let rates = client.refreshRates
            lock.unlock()
            switch id {
            case ID.clientInstance:
                // Republish all host values if the client restarted with a new instance ID.
                if let clientInstance, clientInstance != data { values.republishAll() }
                clientInstance = data
            case ID.availableRates:
                // Request the highest supported rate within maxRefreshHz, or the lowest available rate if all exceed it.
                guard let wanted = rates.filter({ $0 <= options.maxRefreshHz + 0.5 }).max() ?? rates.min() else { break }
                if wanted != rateAsked {
                    rateAsked = wanted
                    var value = Bytes()
                    value.append(float: wanted)
                    values.publish(ID.displayRateRequest, value, force: true)
                    onLog?("requested \(wanted) Hz from \(deviceName) (offered: " + rates.map { String(format: "%g", $0) }.joined(separator: ", ") + ")")
                }
                setRate(wanted)
            case ID.requestedFrameTime:
                // Actual display frame interval reported by the client, used to pace waitForFrame().
                let microseconds = data.integer(at: 0) as UInt32
                if microseconds >= 1000, microseconds <= 1_000_000 { setRate(1_000_000 / Float(microseconds)) }
            default:
                break
            }
        }
        lock.lock()
        let description = client
        lock.unlock()
        if !described, let frusta = description.eyeFrusta, description.model != nil, description.version != nil {
            described = true
            let views = frusta.map { String(format: "%.0fx%.0f deg", (atan($0.right) - atan($0.left)) * 180 / .pi, (atan($0.up) - atan($0.down)) * 180 / .pi) }
            onLog?("\(deviceName): \(description.model ?? "") (\(description.version ?? "")), FoV "
                   + views.joined(separator: " / ")
                   + (description.displayPixels.map { ", panels \($0.width)x\($0.height)" } ?? ""))
        }
    }

    private func setRate(_ rate: Float) {
        lock.lock()
        let changed = abs(hz - rate) > 0.5
        hz = rate
        lock.unlock()
        if changed { onLog?(String(format: "streaming at %.1f Hz", rate)) }
    }

    /// Parses client key/value statistics records (docs/svl-values/svlroot-key-value-channel.md) for reception
    /// rate (`cRXpass`) and peak jitter (`cPingAMS`).
    private func statistics(_ message: Bytes) {
        var offset = 0
        while offset + 32 <= message.count {
            let key = String(decoding: message[offset..<offset + 20].prefix { $0 != 0 }, as: UTF8.self)
            let value = Double(bitPattern: message.integer(at: offset + 20))
            if key == "cRXpass" {
                worstReceived = min(worstReceived, value)
                if value < 99.99 {
                    lock.lock()
                    lossSeenAt = Uptime.nanoseconds
                    lock.unlock()
                }
            } else if key == "cPingAMS" {
                peakDelay = max(peakDelay, value)
            }
            offset += 32
        }
    }

    /// Processes `LastVideoPacket_t` frame reports (docs/svl-video/retransmit.md) to track decoded frame
    /// rate and end-to-end frame delivery latency.
    private func frameReport(_ element: SVLElement) {
        if lastDecoded != element.id {
            lastDecoded = element.id
            framesDecoded += 1
        }
        // Compare client frame-completion timestamp (converted to host clock) against frame send start time.
        let accepted: Int32 = element.value.integer(at: 4)
        lock.lock()
        let slot = sentAt[Int(element.index) % HostSession.framesRemembered]
        let offset = clock.offset, confident = clock.confident
        lock.unlock()
        if confident, slot.id == element.index, accepted != 0 {
            let took = Double((accepted &+ offset) &- slot.time) / 1000
            if took > -50, took < 1000 { arrival = (arrival.sum + took, arrival.count + 1) }
        }
    }

    /// Retransmits requested packet IDs for a retained frame (`0xffff` requests a fresh descriptor bookend).
    private func resend(_ element: SVLElement) {
        lock.lock()
        let frame = sent[element.id]
        lossSeenAt = Uptime.nanoseconds
        lock.unlock()
        guard let frame else { return }
        var count = 0
        for offset in stride(from: 0, to: element.value.count - 1, by: 2) {
            let id = Int(element.value.integer(at: offset) as UInt16)
            if id == 0xFFFF {
                transmit([bookend(element.id, head: frame.head, group: 0)])
            } else if id < frame.packets.count {
                transmit([SVLElement(.videoPacket, id: element.id, index: UInt16(id), value: frame.packets[id])])
            }
            count += 1
        }
        packetsResent += count
    }

    /// Periodic maintenance tick: flushes value-transport updates, repeats haptics, checks for client
    /// inactivity, and updates `BitrateController` once per second.
    func tick() {
        let uptime = Uptime.nanoseconds
        lock.lock()
        let adopted = adoptedAt != 0, quiet = Double(uptime &- lastHeard) / 1e9
        lock.unlock()
        guard adopted else { return }
        if quiet > HostSession.silenceLimit {
            lock.lock()
            adoptedAt = 0
            lock.unlock()
            sendLock.lock()
            peer = nil
            sendLock.unlock()
            onLog?("\(deviceName) timed out; waiting for packets")
            return
        }
        if uptime &- lastValueTick >= HostSession.valueTransportInterval {
            lastValueTick = uptime
            let bytes = values.tick(budget: HostSession.largestValueTransportMessage)
            if !bytes.isEmpty { transmit([SVLElement(.valueTransport, value: bytes)]) }
            lock.lock()
            let again = hapticToRepeat
            hapticToRepeat = nil
            lock.unlock()
            if let again { transmit([SVLElement(.haptics, value: again)]) }
        }
        if uptime >= nextReport {
            if nextReport != 0 {
                sendLock.lock()
                let megabits = Double(bytesSent) * 8 / 1_000_000
                bytesSent = 0
                sendLock.unlock()
                var second = BitrateController.Second()
                second.packetsResent = packetsResent
                second.received = worstReceived
                second.arrival = arrival.count > 0 ? arrival.sum / Double(arrival.count) : nil
                second.peakDelay = peakDelay
                lock.lock()
                let roundTrip = Double(clock.roundTrip) / 1000
                second.framePeriod = 1000 / Double(hz > 0 ? hz : HostSession.fallbackHz)
                second.packetsSent = packetsSent
                packetsSent = 0
                // Skip bitrate adjustments during initial decoder startup and clock-sync convergence.
                let settled = videoSince != 0 && uptime &- videoSince > HostSession.bitrateGrace
                let note = settled ? bitrate.update(second) : nil
                lock.unlock()
                if let note { onLog?(note) }
                onLog?(String(format: "%d poses/s in; %.1f Mbit/s out; client decoded %d frames/s", posesHeard, megabits, framesDecoded)
                       + (arrival.count > 0 ? String(format: ", complete %.1f ms after sending began", arrival.sum / Double(arrival.count)) : "")
                       + String(format: "; round trip %.1f ms", roundTrip)
                       + (packetsResent > 0 ? "; \(packetsResent) packets resent" : ""))
            }
            posesHeard = 0
            datagramsHeard = 0
            framesDecoded = 0
            packetsResent = 0
            worstReceived = 100
            peakDelay = 0
            arrival = (0, 0)
            nextReport = uptime + 1_000_000_000
        }
    }
}
