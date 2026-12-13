// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Persistent host identity and paired client secrets stored in `host.json`
/// (docs/remoteplay/pairing.md), corresponding to `Identity` on the client.
public final class HostIdentity {
    /// Unique host identifier sent in Remote Play broadcast headers and used by clients to key pairing secrets.
    public let clientID: UInt64
    /// Random per-process ID included in outgoing broadcast headers.
    public let instanceID = UInt64.random(in: 1...UInt64.max)
    public let path: URL

    private let lock = NSLock()
    private var devices: [UInt64: (name: String, secret: Bytes)] = [:]

    public static var defaultPath: URL { DataDirectory.url.appendingPathComponent("host.json") }

    public init(path: URL = HostIdentity.defaultPath) {
        self.path = path
        if let data = try? Data(contentsOf: path),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = json["client_id"] as? NSNumber {
            clientID = id.uint64Value
            for (device, entry) in json["devices"] as? [String: [String: String]] ?? [:] {
                if let id = UInt64(device), let secret = entry["secret"].flatMap({ Bytes(hex: $0) }) {
                    devices[id] = (entry["name"] ?? "", secret)
                }
            }
        } else {
            clientID = UInt64.random(in: 1...UInt64.max)
        }
    }

    public func secret(forDevice id: UInt64) -> Bytes? {
        lock.lock()
        defer { lock.unlock() }
        return devices[id]?.secret
    }

    public func name(ofDevice id: UInt64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return devices[id]?.name
    }

    public func pair(device id: UInt64, name: String, secret: Bytes) {
        lock.lock()
        devices[id] = (name, secret)
        let json: [String: Any] = [
            "client_id": NSNumber(value: clientID),
            "devices": Dictionary(uniqueKeysWithValues: devices.map { (String($0.key), ["name": $0.value.name, "secret": $0.value.secret.hex]) }),
        ]
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) else { return }
        try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}
