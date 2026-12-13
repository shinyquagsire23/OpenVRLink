// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore
import VRLinkHost

// Standalone Steam VR Link test host.
//
// Handles Remote Play discovery and PIN pairing, then streams a CPU-rendered stereo test scene over SVL.

setlinebuf(stdout)

func log(_ text: String) {
    let time = Date().timeIntervalSince1970
    print(String(format: "%02d:%02d:%06.3f  ", Int(time / 3600) % 24, Int(time / 60) % 60, time.truncatingRemainder(dividingBy: 60)) + text)
}

var options = HostService.Options()
var encoderNames = VideoEncoder.preferred
var encoderOptions: String?
var tileWidth = 768
var megabits = 30.0, lowestMegabits = 3.0
var arrangement = VideoLayout.Arrangement.stacked
var foveaScale: Float = 2
var tone = false
var offerAddress: String?

let usage = """
    usage: openvrlink-host [options]
      --name <text>                hostname shown to clients (default: system hostname)
      --port <n>                   OpenVRLink discovery UDP port (default \(Broadcast.openVRLinkPort))
      --not-as-steam               do not bind Steam's discovery port (27036) when available
      --stream-port <n>            SVL streaming UDP port (default 10400, or \(HostService.ownStreamPort) alongside Steam)
      --encrypt                    encrypt the SVL stream with AES-128
      --encoder <name>             libavcodec encoder name (default: first available of \(VideoEncoder.preferred.joined(separator: ", ")))
      --encoder-options <k=v,...>  comma-separated private options passed to libavcodec
      --size <pixels>              per-tile width in pixels (default \(tileWidth))
      --bitrate <Mbit/s>           maximum video bitrate (default \(Int(megabits)))
      --min-bitrate <Mbit/s>       minimum fallback video bitrate (default \(Int(lowestMegabits)))
      --layout <name>              video layout: stacked (default, 4 vertical tiles with foveation),
                                   grid (2x2 tiles with foveation), or plain (2 full-view tiles)
      --fovea <factor>             foveal pixel density multiplier relative to base view (default 2)
      --tone                       play a test stereo tone once per second
      --max-rate <Hz>              maximum display refresh rate to request from the client (default 90)
      --lead <ms>                  frame render lead time before target display refresh (default 35)
      --no-prediction              render using the latest head pose without velocity prediction
      --data <file>                path to pairing state file (default \(HostIdentity.defaultPath.path))
      --offer <address>            start a session immediately and print an sArgs string for <address>
                                   (for use with steam://vr_connection_ready/<string>)
    """

var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    func value<T: LosslessStringConvertible>() -> T {
        guard let text = arguments.popFirst(), let value = T(text) else {
            print("\(argument) needs a value\n" + usage)
            exit(2)
        }
        return value
    }
    switch argument {
    case "--name": options.hostname = value()
    case "--port": options.openVRLinkPort = value()
    case "--not-as-steam": options.steamPort = nil
    case "--stream-port": options.streamPort = value() as UInt16
    case "--encrypt": options.encrypt = true
    case "--encoder": encoderNames = [value()]
    case "--encoder-options": encoderOptions = value() as String
    case "--size": tileWidth = max(128, value() / 16 * 16)
    case "--bitrate": megabits = value()
    case "--min-bitrate": lowestMegabits = value()
    case "--fovea": foveaScale = value()
    case "--tone": tone = true
    case "--layout":
        switch value() as String {
        case "stacked": arrangement = .stacked
        case "grid": arrangement = .grid
        case "plain": arrangement = .baseOnly
        default:
            print(usage)
            exit(2)
        }
    case "--max-rate": options.session.maxRefreshHz = value()
    case "--lead": options.session.lead = (value() as Double) / 1000
    case "--no-prediction": options.session.predictHead = false
    case "--data": options.identityPath = URL(fileURLWithPath: value() as String)
    case "--offer": offerAddress = value() as String
    default:
        print(usage)
        exit(argument == "--help" ? 0 : 2)
    }
}

options.session.bitrate = BitrateController.Limits(lowest: Int(lowestMegabits * 1_000_000), highest: Int(megabits * 1_000_000))

guard let service = HostService(options: options) else {
    log("failed to bind UDP port \(options.openVRLinkPort) or stream port (is another openvrlink-host running?)")
    exit(1)
}
service.onLog = log
service.onPINWanted = { name in log("\(name) wants to pair; type the 4-digit PIN shown on the headset and press Return") }
service.onPairingEnded = { name, paired in if !paired { log("pairing with \(name) ended") } }
service.start()
log("\"\(options.hostname)\" listening on UDP \(options.openVRLinkPort)"
    + (service.answersAsSteam ? " and \(Broadcast.port)" : options.steamPort != nil ? " (UDP 27036 in use by Steam; only OpenVRLink clients will discover this host)" : "")
    + ", streaming on UDP \(service.streamPort)")

if let offerAddress, let session = service.open(for: "offered client") {
    log("session string: \(offerAddress)\(session)")
}

// Read pairing PINs from stdin.
let keyboard = Thread {
    while let line = readLine() {
        let pin = line.trimmingCharacters(in: .whitespaces)
        if !pin.isEmpty { service.enter(pin: pin) }
    }
}
keyboard.start()

var scene: TestScene?
var encoder: VideoEncoder?
var encoderRate = 0
var drawing: HostSession?
/// FIFO queue pairing in-flight frames inside the encoder with the `FrameTiming` and `Fovea` they were rendered for.
var inEncoder: [(timing: FrameTiming, fovea: VideoLayout.Fovea?)] = []
let began = Date()
var spent = (drawing: 0.0, encoding: 0.0, sending: 0.0, frames: 0, bytes: 0), nextReport = Date()
var encoderOpened = Date.distantPast
/// Tracks trigger press state per hand so each pull triggers a single haptic pulse.
var pulled = [false, false]

/// Accumulates RMS and peak dBFS levels from incoming microphone PCM for periodic logging.
final class MicrophoneMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var sumOfSquares = 0.0, samples = 0, loudest = 0.0
    func hear(_ pcm: Bytes) {
        lock.lock()
        for index in stride(from: 0, to: pcm.count - 1, by: 2) {
            let sample = Double(Int16(bitPattern: UInt16(pcm[index]) | UInt16(pcm[index + 1]) << 8)) / 32768
            sumOfSquares += sample * sample
            loudest = max(loudest, abs(sample))
        }
        samples += pcm.count / 2
        lock.unlock()
    }
    func take() -> String? {
        lock.lock()
        defer { sumOfSquares = 0; samples = 0; loudest = 0; lock.unlock() }
        guard samples > 0 else { return nil }
        return String(format: "microphone: %.1f s heard, level %.0f dB, peak %.0f dB", Double(samples) / 48000,
                      10 * log10(max(1e-10, sumOfSquares / Double(samples))), 20 * log10(max(1e-5, loudest)))
    }
}
let meter = MicrophoneMeter()

if tone {
    // Emit a 100 ms stereo tone (440 Hz left, 660 Hz right) at the start of every second.
    let sound = Thread {
        var frame = 0
        var next = Date()
        while true {
            next = next.addingTimeInterval(256.0 / 48000)
            if let session = service.session, session.wantsVideo {
                var samples = [Int16](repeating: 0, count: 512)
                for index in 0..<256 {
                    let position = (frame + index) % 48000
                    guard position < 4800 else { continue }
                    let fade = min(1, Double(min(position, 4800 - position)) / 240) * 0.2 * 32767
                    samples[index * 2] = Int16(sin(Double(position) * 2 * .pi * 440 / 48000) * fade)
                    samples[index * 2 + 1] = Int16(sin(Double(position) * 2 * .pi * 660 / 48000) * fade)
                }
                session.send(audio: samples)
            }
            frame += 256
            let wait = next.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) } else if wait < -0.5 { next = Date() }
        }
    }
    sound.name = "tone"
    sound.start()
}

while true {
    guard let session = service.session, let timing = session.waitForFrame() else {
        Thread.sleep(forTimeInterval: 0.02)
        continue
    }
    let description = session.description
    let frusta = description.eyeFrusta ?? [Frustum.symmetric(halfAngleDegrees: 45), Frustum.symmetric(halfAngleDegrees: 45)]
    let eyes = description.eyesInHead ?? [DeviceProfile.eye(right: -0.0315), DeviceProfile.eye(right: 0.0315)]
    // Size tiles to match the frustum aspect ratio with square pixels.
    let aspect = (frusta[0].up - frusta[0].down) / max(0.01, frusta[0].right - frusta[0].left)
    let layout = VideoLayout(tileWidth: tileWidth, tileHeight: max(128, Int(Float(tileWidth) * min(2, max(0.5, aspect))) / 16 * 16),
                             arrangement: arrangement, foveaScale: foveaScale)
    let rate = Int((1 / timing.period).rounded())
    var keyframe = session.takeKeyframeRequest()
    // Apply target bitrate updates. Encoders without live bitrate reconfiguration require reopening
    // (which forces an IDR keyframe), so rate-limit reopens to >25% changes at least 3 seconds apart.
    let wanted = session.targetBitrate
    var reopen = encoder == nil || scene?.layout != layout || encoderRate != rate
    if !reopen, let encoder, encoder.bitrate != wanted, !encoder.follow(bitrate: wanted) {
        let change = abs(Double(wanted) / Double(encoder.bitrate) - 1)
        reopen = change > 0.25 && Date().timeIntervalSince(encoderOpened) > 3
    }
    if reopen {
        encoder = nil
        encoder = VideoEncoder(names: encoderNames, width: layout.atlasWidth, height: layout.atlasHeight, fps: rate,
                               bitrate: wanted, options: encoderOptions, log: log)
        guard let encoder else {
            log("no video encoder could be opened")
            exit(1)
        }
        scene = TestScene(layout: layout)
        encoderRate = rate
        encoderOpened = Date()
        inEncoder = []
        keyframe = true
        log(String(format: "encoding \(layout.atlasWidth) x \(layout.atlasHeight) (\(layout.tileWidth) x \(layout.tileHeight) tiles\(layout.hasFovea ? ", full view and sharp" : "")) at \(rate) Hz, %.1f Mbit/s, with \(encoder.name)",
                   Double(wanted) / 1e6))
    }
    if drawing !== session {
        drawing = session
        session.onMicrophone = { pcm, _, _ in meter.hear(pcm) }
        keyframe = true
        inEncoder = []
    }

    var balls: [TestScene.Ball] = []
    for (index, hand) in (session.latestInput?.hands ?? []).enumerated() {
        guard let hand else {
            if index < 2 { pulled[index] = false }
            continue
        }
        // Trigger a short haptic pulse on each new trigger press.
        let pulling = hand.trigger > 0.7
        if pulling, !pulled[index], let side = Side(rawValue: index) { session.vibrate(side, frequency: 160, seconds: 0.08, amplitude: 0.8) }
        pulled[index] = pulling
        let position = hand.device.position, pull = max(hand.trigger, hand.squeeze)
        let color: SIMD3<Float> = index == 0 ? SIMD3(0.3, 0.5, 1) : SIMD3(1, 0.4, 0.3)
        balls.append(TestScene.Ball(center: SIMD3(position.x, position.y, position.z), radius: 0.04 + 0.03 * pull,
                                    color: color + (SIMD3(1, 1, 1) - color) * pull))
    }

    let start = Date()
    // Center foveal tiles on the client's gaze point when available, or along the optical axis otherwise.
    let fovea = layout.fovea(frusta: frusta, eyesInHead: eyes, lookingAt: timing.gaze)
    var views: [TestScene.View] = []
    for eye in 0..<2 {
        views.append(TestScene.View(eye: eye, frustum: frusta[eye], origin: layout.origin(eye: eye, fovea: false)))
        if let fovea { views.append(TestScene.View(eye: eye, frustum: fovea.frusta[eye], origin: layout.origin(eye: eye, fovea: true))) }
    }
    scene!.draw(head: timing.head, eyes: eyes, views: views, balls: balls, seconds: start.timeIntervalSince(began))
    let drawn = Date()
    let frame = scene!.y.withUnsafeBufferPointer { y in
        scene!.u.withUnsafeBufferPointer { u in
            scene!.v.withUnsafeBufferPointer { v in
                encoder!.encode(y: y.baseAddress!, u: u.baseAddress!, v: v.baseAddress!, keyframe: keyframe)
            }
        }
    }
    let encoded = Date()
    inEncoder.append((timing, fovea))
    if let frame {
        let drawn = inEncoder.removeFirst()
        session.send(frame: frame, timing: drawn.timing, layout: layout, fovea: drawn.fovea)
    }
    let done = Date()
    spent.drawing += drawn.timeIntervalSince(start)
    spent.encoding += encoded.timeIntervalSince(drawn)
    spent.sending += done.timeIntervalSince(encoded)
    spent.frames += 1
    spent.bytes += frame?.count ?? 0
    if done >= nextReport {
        if spent.frames > 1 {
            let frames = Double(spent.frames)
            log(String(format: "%d frames: drawing %.1f ms, encoding %.1f ms, sending %.1f ms, %.1f kB each (aiming for %.1f Mbit/s)", spent.frames,
                       spent.drawing / frames * 1000, spent.encoding / frames * 1000, spent.sending / frames * 1000,
                       Double(spent.bytes) / frames / 1000, Double(wanted) / 1e6))
            if let heard = meter.take() { log(heard) }
            if let eyes = session.latestEyes, Date().timeIntervalSince(began) > 0, Uptime.nanoseconds &- eyes.received < 1_000_000_000 {
                if let gaze = eyes.gaze { log(String(format: "eyes on (%.2f, %.2f, %.2f) in head space", gaze.x, gaze.y, gaze.z)) }
                if let face = eyes.expressions { log("face: \(face.count) expression weights, strongest \(face.max() ?? 0)") }
            }
            for side in Side.allCases {
                guard let skeleton = session.skeleton(side) else { continue }
                let gestures = (0..<4).filter { skeleton.pinches[$0] }.map { ["index", "middle", "ring", "little"][$0] + " pinch" } + (skeleton.pointing ? ["pointing"] : [])
                log("\(side == .left ? "left" : "right") hand skeleton: \(skeleton.bones.count) bones, " + (gestures.isEmpty ? "no gesture" : gestures.joined(separator: ", ")))
            }
        }
        spent = (0, 0, 0, 0, 0)
        nextReport = done.addingTimeInterval(5)
    }
}
