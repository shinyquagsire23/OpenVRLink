// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Helpers for SVL audio framing (docs/svl-audio/). Both downlink and uplink carry 16-bit PCM in
/// packets of up to 1024 bytes, grouped into two data packets followed by an XOR parity packet.
enum AudioPackets {
    static let largest = 1024
    /// `(channels - 1) | (rate / 10) << 2`.
    static func formatWord(sampleRate: Int, channels: Int) -> UInt16 { UInt16(channels - 1) | UInt16(sampleRate / 10) << 2 }

    static func xor(_ a: Bytes, _ b: Bytes) -> Bytes {
        var out = a.count >= b.count ? a : b
        let other = a.count >= b.count ? b : a
        for index in other.indices { out[index] ^= other[index] }
        return out
    }
}

/// Splits outgoing 48 kHz stereo PCM into SVL audio packets with XOR parity (host counterpart to `AudioReceiver`).
struct AudioSender {
    static let format = AudioPackets.formatWord(sampleRate: PlaybackBuffer.sampleRate, channels: PlaybackBuffer.channels)
    private var sequence: UInt16 = 0
    private var first: Bytes?
    private var pending = Bytes()

    /// Appends interleaved 48 kHz stereo samples and returns any complete SVL audio elements. Leftover
    /// samples are buffered for the next call so packets are always full.
    mutating func packets(for samples: UnsafeBufferPointer<Int16>) -> [SVLElement] {
        samples.withMemoryRebound(to: UInt8.self) { pending.append(contentsOf: $0) }
        var out: [SVLElement] = []
        while pending.count >= AudioPackets.largest {
            let payload = Bytes(pending.prefix(AudioPackets.largest))
            pending.removeFirst(AudioPackets.largest)
            out.append(SVLElement(.audioVariable, id: sequence, index: AudioSender.format, value: payload))
            sequence &+= 1
            guard let a = first else {
                first = payload
                continue
            }
            // Data packets store the format word in `index`; parity packets store the shorter data packet's byte length.
            out.append(SVLElement(.audioVariable, id: sequence, index: UInt16(min(a.count, payload.count)), value: AudioPackets.xor(a, payload)))
            sequence &+= 1
            if sequence == 0xFFFF { sequence = 0 }       // wrap at a multiple of 3 so 3-packet groups stay aligned
            first = nil
        }
        return out
    }
}

/// Reassembles incoming microphone packets in order and recovers single packet losses via XOR parity
/// (host counterpart to `MicrophoneUplink`).
struct MicrophoneReceiver {
    private var group = -1
    private var a: Bytes?, b: Bytes?, parity: (payload: Bytes, shorter: Int)?
    private var aGiven = false, bGiven = false
    private(set) var sampleRate = MicrophoneFormat.sampleRate, channels = 1
    private(set) var rebuilt = 0, lost = 0

    /// Processes an incoming audio element and returns any in-order PCM chunks ready for delivery.
    mutating func accept(_ element: SVLElement) -> [Bytes] {
        var out: [Bytes] = []
        let number = Int(element.id) / 3, position = Int(element.id) % 3
        if number != group {
            // Flush any remaining packet from the previous group and count missing packets as lost.
            if group >= 0 {
                if !aGiven { lost += 1 }
                if !bGiven { if let b { out.append(b) } else { lost += 1 } }
            }
            group = number
            a = nil; b = nil; parity = nil
            aGiven = false; bGiven = false
        }
        let payload = Bytes(element.value)
        if position < 2 {
            sampleRate = Int(element.index >> 2) * 10
            channels = Int(element.index & 3) + 1
            if position == 0 { a = payload } else { b = payload }
        } else {
            parity = (payload, element.kind == .audioVariable ? Int(element.index) : payload.count)
        }
        func rebuild(from other: Bytes, _ parity: (payload: Bytes, shorter: Int)) -> Bytes {
            let length = other.count == parity.payload.count ? parity.shorter : parity.payload.count
            return Bytes(AudioPackets.xor(parity.payload, other).prefix(length))
        }
        if !aGiven {
            if a == nil, let b, let parity {
                a = rebuild(from: b, parity)
                rebuilt += 1
            }
            if let a {
                out.append(a)
                aGiven = true
            }
        }
        if aGiven, !bGiven {
            if b == nil, let a, let parity {
                b = rebuild(from: a, parity)
                rebuilt += 1
            }
            if let b {
                out.append(b)
                bGiven = true
            }
        }
        return out
    }
}
