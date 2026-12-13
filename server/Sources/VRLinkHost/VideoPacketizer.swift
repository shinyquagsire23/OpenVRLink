// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Serializes SVL video frame metadata and descriptors, and splits encoded frames into 1024-byte data and
/// FEC parity packets (docs/svl-video/packets.md).
enum VideoPacketizer {
    static let metadataSize = 0xF0
    /// Frame descriptor payload size in bytes (1024-byte message minus the 8-byte SVL element header).
    static let descriptorSize = 0x3F8
    static let trailerOffset = 0x20 + metadataSize
    /// Host protocol minor version matching current SteamVR builds.
    static let hostVersion: UInt32 = 14
    static let fecMode: UInt8 = 0x20
    static let dataPerGroup = 64, stripesPerGroup = 8
    static let firstParityID = 0x800
    static let near: Float = 0.1, far: Float = 1000

    /// Serializes short-form `TransportFrameMetadata_t` (docs/svl-video/frame-metadata.md).
    static func metadata(presentNumber: UInt32, renderPose pose: Pose, frusta: [Frustum], displayTime: UInt32, layout: VideoLayout,
                         insets: [VideoLayout.Inset]? = nil) -> Bytes {
        var out = Bytes()
        out.append(integer: presentNumber)
        // Row-major 4x4 pose matrix: columns 0..2 hold right, up, and backward axes; column 3 holds position.
        let back = pose.forward * -1
        for row in [[pose.right.x, pose.up.x, back.x, pose.position.x], [pose.right.y, pose.up.y, back.y, pose.position.y],
                    [pose.right.z, pose.up.z, back.z, pose.position.z], [0, 0, 0, 1]] {
            for value in row { out.append(float: value) }
        }
        for frustum in frusta.prefix(2) {
            // Row-major OpenVR projection matrix computed from frustum half-angle tangents.
            let width = frustum.right - frustum.left, height = frustum.up - frustum.down
            let depth = far / (near - far)
            for value in [2 / width, 0, (frustum.right + frustum.left) / width, 0,
                          0, 2 / height, (frustum.up + frustum.down) / height, 0,
                          0, 0, depth, depth * near,
                          0, 0, -1, 0] as [Float] { out.append(float: value) }
        }
        out.append(contentsOf: [0x02, 0x02, 0xCA, 0x00])     // constant in every capture; meaning unknown
        for eye in 0..<2 {
            // When foveation is disabled, the inset spans the full base tile.
            let inset = insets.flatMap { eye < $0.count ? $0[eye] : nil }
                ?? VideoLayout.Inset(x: 0, y: 0, virtualWidth: layout.tileWidth, virtualHeight: layout.tileHeight)
            for value in [inset.x, inset.y, inset.virtualWidth, inset.virtualHeight] { out.append(integer: Int16(clamping: value)) }
        }
        out.append(zeros: 8)
        out.append(integer: displayTime)
        out.append(0)
        out.append(1)                                        // info: valid
        for value in [layout.atlasWidth, layout.atlasHeight, layout.tileWidth, layout.tileHeight] {
            out.append(integer: UInt16(clamping: value))
        }
        out.append(integer: UInt16(0x0200))                  // constant in every capture; no chroma key
        assert(out.count == metadataSize)
        return out
    }

    /// Builds the fixed portion of a frame descriptor preceding the per-bookend trailer.
    static func descriptorHead(txTime: UInt32, peerClock: Int32, frameSize: Int, metadata: Bytes) -> Bytes {
        var out = Bytes()
        out.append(integer: txTime)
        out.append(integer: peerClock)
        out.append(integer: UInt32(frameSize))
        out.append(1)                                        // flag: 1 on every captured frame
        out.append(fecMode)
        out.append(integer: UInt16(0))
        out.append(integer: UInt32.max)
        out.append(0)                                        // bookend index, set per descriptor
        out.append(0)
        out.append(integer: UInt16(metadataSize))
        out.append(integer: hostVersion)
        out.append(integer: UInt32(0))
        out.append(contentsOf: metadata)
        assert(out.count == trailerOffset)
        return out
    }

    /// Builds a complete frame descriptor ("bookend") element with trailing stats records and value-transport data.
    static func descriptor(head: Bytes, frameID: UInt16, group: Int, bookend: Int,
                           records: [(key: String, value: Double, time: Int32)] = [], valueTransport: Bytes = []) -> SVLElement {
        var out = head
        out[0x14] = UInt8(truncatingIfNeeded: bookend)
        out.append(zeros: 12)                                // legacy haptics, read only by clients below minor version 5
        out.append(3)                                        // trailer version
        out.append(UInt8(records.count))
        out.append(0)                                        // timing events
        out.append(UInt8(valueTransport.count))
        for record in records {
            out.append(text: record.key, fieldSize: 20)
            out.append(double: record.value)
            out.append(integer: record.time)
        }
        out.append(contentsOf: valueTransport)
        out.append(zeros: max(0, descriptorSize - out.count))
        return SVLElement(.frameDescriptor, id: frameID, index: UInt16(group), value: out)
    }

    static func packets(of frame: Bytes) -> [Bytes] {
        stride(from: 0, to: frame.count, by: FEC.packetSize).map { Bytes(frame[$0..<min($0 + FEC.packetSize, frame.count)]) }
    }

    enum Step {
        case packet(SVLElement)
        /// Frame descriptor bookend emitted before the first packet and after each group's parity packets.
        case bookend(group: Int)
    }

    /// Interleaves packets into transmission order: within each 64-packet group, data packets are sent
    /// column-first across the 8 FEC stripes so a burst loss hits at most one packet per stripe, followed
    /// by P parity, optional Q parity, and a trailing descriptor bookend.
    static func sendOrder(frameID: UInt16, packets: [Bytes], withQ: Bool) -> [Step] {
        var steps: [Step] = [.bookend(group: 0)]
        let groups = (packets.count + dataPerGroup - 1) / dataPerGroup
        let padding = Bytes(repeating: 0, count: FEC.packetSize)
        for group in 0..<groups {
            for index in 0..<dataPerGroup {
                let id = dataPerGroup * group + index / 8 + (index % 8) * 8
                if id < packets.count { steps.append(.packet(SVLElement(.videoPacket, id: frameID, index: UInt16(id), value: packets[id]))) }
            }
            var q: [SVLElement] = []
            for stripe in 0..<stripesPerGroup {
                let first = (stripesPerGroup * group + stripe) * FEC.dataPerStripe
                if first >= packets.count { break }
                // Pad partial stripes and the final short packet with zeros for FEC parity calculation.
                let data = (first..<first + FEC.dataPerStripe).map { id -> Bytes in
                    guard id < packets.count else { return padding }
                    return packets[id].count == FEC.packetSize ? packets[id] : packets[id] + Bytes(repeating: 0, count: FEC.packetSize - packets[id].count)
                }
                let parity = FEC.encode(data)
                let id = firstParityID + 16 * group + 2 * stripe
                steps.append(.packet(SVLElement(.videoPacket, id: frameID, index: UInt16(id), value: parity.p)))
                q.append(SVLElement(.videoPacket, id: frameID, index: UInt16(id + 1), value: parity.q))
            }
            if withQ { steps.append(contentsOf: q.map { .packet($0) }) }
            steps.append(.bookend(group: group + 1))
        }
        return steps
    }
}
