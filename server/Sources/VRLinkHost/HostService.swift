// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Coordinates Remote Play discovery/pairing responders and the UDP SVL streaming socket for a single
/// active headset.
///
/// `HostService` always listens on `Broadcast.openVRLinkPort` (27136). When Steam is not using port 27036,
/// it also binds 27036 and streams from 10400 so stock Steam Link clients can connect; otherwise it leaves
/// Steam's ports untouched and streams from 10600.
public final class HostService {
    public struct Options {
        /// Hostname advertised during discovery.
        public var hostname = ProcessInfo.processInfo.hostName
        /// Alternate Remote Play discovery port probed by OpenVRLink clients.
        public var openVRLinkPort = Broadcast.openVRLinkPort
        /// Standard Steam Remote Play port (27036) to bind if available, or nil to skip it.
        public var steamPort: UInt16? = Broadcast.port
        /// UDP port used for SVL streaming. Defaults to 10400 when port 27036 is also bound, or 10600 when
        /// running alongside Steam.
        public var streamPort: UInt16?
        /// Enables AES-128 stream encryption (`AES0` token) instead of checksum-only framing (`MID0`).
        public var encrypt = false
        public var identityPath = HostIdentity.defaultPath
        public var session = HostSession.Options()
        public init() {}
    }

    public static let steamVRStreamPort: UInt16 = 10400, ownStreamPort: UInt16 = 10600

    public let options: Options
    /// Active Remote Play responders (the OpenVRLink port first, followed by Steam's port if bound).
    public let responders: [RemotePlayHost]
    /// Bound UDP port for SVL streaming.
    public let streamPort: UInt16
    /// True if this host also bound Steam's Remote Play port (27036).
    public var answersAsSteam: Bool { responders.count > 1 }
    public var onLog: ((String) -> Void)? {
        didSet { responders.forEach { $0.onLog = onLog } }
    }
    /// Called when a client starts pairing and displays a 4-digit PIN; supply the PIN via `enter(pin:)`.
    public var onPINWanted: ((_ deviceName: String) -> Void)? {
        didSet { responders.forEach { $0.onPINWanted = onPINWanted } }
    }
    public var onPairingEnded: ((_ deviceName: String, _ paired: Bool) -> Void)? {
        didSet { responders.forEach { $0.onPairingEnded = onPairingEnded } }
    }
    /// Called when a session token is issued to a paired client. Poll `HostSession.wantsVideo` to wait for SVL traffic.
    public var onSession: ((HostSession) -> Void)?

    private let socket: UDPSocket
    private let lock = NSLock()
    private var current: HostSession?
    private var running = false

    /// Initializes the Remote Play responders and SVL UDP socket, returning nil if the OpenVRLink port or
    /// stream port cannot be bound.
    public init?(options: Options = Options()) {
        let identity = HostIdentity(path: options.identityPath)
        guard let own = RemotePlayHost(identity: identity, hostname: options.hostname, port: options.openVRLinkPort) else { return nil }
        let asSteam = options.steamPort.flatMap { RemotePlayHost(identity: identity, hostname: options.hostname, port: $0) }
        let port = options.streamPort ?? (asSteam != nil ? HostService.steamVRStreamPort : HostService.ownStreamPort)
        guard let socket = UDPSocket(localPort: port) else { return nil }
        self.options = options
        responders = [own] + (asSteam.map { [$0] } ?? [])
        streamPort = port
        self.socket = socket
        for responder in responders { responder.onSessionWanted = { [weak self] _, name in self?.open(for: name) } }
    }

    /// Submits the 4-digit PIN displayed on the client to complete pairing.
    public func enter(pin: String) { responders.forEach { $0.enter(pin: pin) } }

    /// Currently active streaming session, if any.
    public var session: HostSession? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func start() {
        lock.lock()
        running = true
        lock.unlock()
        responders.forEach { $0.start() }
        let thread = Thread { [self] in run() }
        thread.name = "svl-host"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func stop() {
        responders.forEach { $0.stop() }
        lock.lock()
        running = false
        lock.unlock()
    }

    /// Creates a new SVL session with a fresh random key, replacing any previous session, and returns its
    /// session string (`sArgs`).
    ///
    /// You can also call this directly when delegating pairing to Steam: prepend the host's IP address to
    /// the returned string and pass it to `steam://vr_connection_ready/<string>`.
    public func open(for deviceName: String) -> String? {
        var generator = SystemRandomNumberGenerator()
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let text = key.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let token = (options.encrypt ? "AES0" : "MID0") + text
        guard let session = HostSession(token: token, deviceName: deviceName, socket: socket, options: options.session) else { return nil }
        session.onLog = onLog
        lock.lock()
        current = session
        lock.unlock()
        onSession?(session)
        // Leading '~' tells the client to prepend the IP address of the host that answered the session request.
        return "~0~\(streamPort)~0,0,0~~~~\(token)"
    }

    private func run() {
        while true {
            lock.lock()
            let keepGoing = running, session = current
            lock.unlock()
            if !keepGoing { break }
            if let packet = socket.receiveFromEndpoint(timeout: 0.002) {
                if let echo = LinkProbe.reply(to: packet.bytes) {
                    socket.send(echo, host: packet.sender, port: packet.port)
                } else if !LinkProbe.isProbe(packet.bytes) {
                    _ = session?.receive(packet.bytes, from: (packet.sender, packet.port))
                }
            }
            session?.tick()
        }
    }
}
