// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Adjusts the target video encoding bitrate using additive-increase, multiplicative-decrease (AIMD)
/// based on client packet loss and frame arrival latency.
public struct BitrateController {
    public struct Limits: Equatable {
        /// Bits per second.
        public var lowest: Int, highest: Int
        public init(lowest: Int, highest: Int) {
            self.lowest = max(250_000, min(lowest, highest))
            self.highest = max(self.lowest, highest)
        }
    }

    /// Link metrics aggregated over a one-second interval.
    public struct Second {
        /// Total video packets sent and the number of retransmit requests (packets not recovered by FEC).
        public var packetsSent = 0, packetsResent = 0
        /// Client-reported datagram reception percentage (`cRXpass`).
        public var received = 100.0
        /// Average time in milliseconds from sending a frame's first packet to full frame assembly on the client.
        public var arrival: Double?
        /// Client display refresh period in milliseconds.
        public var framePeriod = 11.1
        /// Client-reported peak packet jitter above baseline transit delay (`cPingAMS`), in milliseconds.
        public var peakDelay = 0.0
        public init() {}
    }

    public private(set) var limits: Limits
    /// Current target encoding bitrate in bits per second.
    public private(set) var target: Int
    private var goodSeconds = 0, delayedSeconds = 0
    private var quietest: Double?

    static let backOff = 0.7, climb = 1.08
    /// Consecutive clean seconds required before increasing the bitrate.
    static let patience = 2
    /// Maximum allowed increase in frame arrival time above the minimum observed baseline, in frame periods.
    static let lateShare = 0.75
    /// Peak packet delay threshold (in frame periods). Two consecutive seconds above this threshold indicate
    /// network queueing rather than a single clock-sync spike.
    static let delayedPeriods = 2.0
    /// Thresholds for unrecovered loss: reduce bitrate when retransmissions exceed `resentShare` (and
    /// `fewestResent`) or overall reception drops below `leastReceived`.
    static let resentShare = 0.01, fewestResent = 3, leastReceived = 90.0

    public init(limits: Limits) {
        self.limits = limits
        // Start at 60% of the maximum bitrate and ramp up if the link stays clean.
        target = max(limits.lowest, min(limits.highest, limits.highest * 6 / 10))
    }

    public mutating func setLimits(_ new: Limits) {
        limits = new
        target = max(new.lowest, min(new.highest, target))
    }

    /// Updates the target bitrate from the past second's metrics, returning a log message when a notable change occurs.
    public mutating func update(_ second: Second) -> String? {
        if let arrival = second.arrival { quietest = min(quietest ?? arrival, arrival) }
        var trouble: String?
        delayedSeconds = second.peakDelay > second.framePeriod * BitrateController.delayedPeriods ? delayedSeconds + 1 : 0
        if second.packetsResent > max(BitrateController.fewestResent, Int(Double(second.packetsSent) * BitrateController.resentShare)) {
            trouble = "\(second.packetsResent) packets lost beyond repair"
        } else if second.received < BitrateController.leastReceived {
            trouble = String(format: "only %.0f%% of packets arriving", second.received)
        } else if let arrival = second.arrival, let quietest, arrival > quietest + second.framePeriod * BitrateController.lateShare {
            trouble = String(format: "frames taking %.0f ms to arrive", arrival)
        } else if delayedSeconds >= 2 {
            trouble = String(format: "packets delayed %.0f ms", second.peakDelay)
        }
        let before = target
        if let trouble {
            goodSeconds = 0
            target = max(limits.lowest, Int(Double(target) * BitrateController.backOff))
            return target == before ? nil : String(format: "bitrate down to %.1f Mbit/s: %@", Double(target) / 1e6, trouble)
        }
        goodSeconds += 1
        guard goodSeconds >= BitrateController.patience, target < limits.highest else { return nil }
        goodSeconds = 0
        target = min(limits.highest, Int(Double(target) * BitrateController.climb) + 100_000)
        return target == limits.highest ? String(format: "bitrate back up to its limit, %.1f Mbit/s", Double(target) / 1e6) : nil
    }
}
