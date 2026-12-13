// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import VRLinkCore

/// Implements the host side of the Steam Remote Play broadcast protocol (docs/remoteplay/), handling
/// discovery replies, PIN-masked X25519 pairing, challenge/proof verification, and session string delivery.
public final class RemotePlayHost {
    // ERemoteDeviceAuthorizationResult and ERemoteDeviceStreamingResult values used by the host.
    enum Result {
        static let success: UInt64 = 0, unauthorized: UInt64 = 1, failed: UInt64 = 3, busy: UInt64 = 4, inProgress: UInt64 = 5
    }
    static let streamInterfaceSteamVR: UInt64 = 4
    /// Timeout for an unanswered PIN prompt, matching the client's 5-minute pairing timeout.
    static let pairingLifetime: TimeInterval = 300

    public var onLog: ((String) -> Void)?
    /// Called on the responder thread when a client initiates pairing and displays a PIN; submit it via `enter(pin:)`.
    public var onPINWanted: ((_ deviceName: String) -> Void)?
    /// Called when an active pairing prompt finishes (`paired == true`), is canceled, or expires.
    public var onPairingEnded: ((_ deviceName: String, _ paired: Bool) -> Void)?
    /// Called when a paired client passes the proof challenge and requests a VR stream. Return an `sArgs`
    /// session string (`~0~<port>~0,0,0~~~~<token>`, docs/remoteplay/session-request.md), or nil to reply busy.
    public var onSessionWanted: ((_ deviceID: UInt64, _ deviceName: String) -> String?)?

    public let identity: HostIdentity
    public let hostname: String
    public let port: UInt16
    private let socket: UDPSocket
    private let lock = NSLock()
    private var running = false
    private var enteredPIN: String?

    private struct Pairing {
        var device: UInt64
        var name: String
        var maskedKey: Bytes
        var began = Date()
        /// Derived shared secret and serialized response datagram once a PIN has been entered.
        var secret: Bytes?
        var answer: Bytes?
    }
    private var pairing: Pairing?

    private struct Grant {
        var request: UInt64
        var challenge: Bytes
        var answer: Bytes?
    }
    private var grants: [UInt64: Grant] = [:]

    /// Binds UDP `port` (default 27036), returning nil if the port is already in use (for example, by Steam).
    public init?(identity: HostIdentity, hostname: String, port: UInt16 = 27036) {
        guard let socket = UDPSocket(localPort: port) else { return nil }
        self.socket = socket
        self.identity = identity
        self.hostname = hostname
        self.port = port
    }

    public func start() {
        lock.lock()
        running = true
        lock.unlock()
        let thread = Thread { [self] in run() }
        thread.name = "remote-play-host"
        thread.start()
    }

    public func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    /// Submits the 4-digit PIN shown on the headset. Safe to call from any thread.
    public func enter(pin: String) {
        lock.lock()
        enteredPIN = pin
        lock.unlock()
    }

    private func run() {
        while true {
            lock.lock()
            let keepGoing = running, pin = enteredPIN
            enteredPIN = nil
            lock.unlock()
            if !keepGoing { break }
            if let pin { finishPairing(pin: pin) }
            if let pending = pairing, Date().timeIntervalSince(pending.began) > RemotePlayHost.pairingLifetime {
                pairing = nil
                onPairingEnded?(pending.name, false)
            }
            guard let packet = socket.receiveFromEndpoint(timeout: 0.2),
                  let message = Broadcast.parse(packet.bytes), message.clientID != identity.clientID else { continue }
            handle(type: message.type, body: message.body, device: message.clientID, from: (packet.sender, packet.port))
        }
    }

    private typealias Endpoint = (host: String, port: UInt16)
    private var pairingEndpoint: Endpoint?

    private func send(_ type: UInt64, _ body: ProtoWriter, to peer: Endpoint) {
        socket.send(Broadcast.datagram(deviceID: identity.clientID, type: type, body: body.bytes, instanceID: identity.instanceID),
                    host: peer.host, port: peer.port)
    }

    private static func idBytes(_ id: UInt64) -> Bytes {
        var out = Bytes()
        out.append(integer: id)
        return out
    }

    private func handle(type: UInt64, body: ProtoMessage, device: UInt64, from peer: Endpoint) {
        switch type {
        case Broadcast.discovery:
            send(Broadcast.status, status(), to: peer)
        case Broadcast.authorizationRequest:
            authorize(body, device: device, from: peer)
        case Broadcast.authorizationConfirmed:
            guard let pending = pairing, pending.device == device, let secret = pending.secret else { return }
            pairing = nil
            let paired = body.varint(1) ?? Result.failed == Result.success
            if paired { identity.pair(device: device, name: pending.name, secret: secret) }
            onLog?(paired ? "paired with \(pending.name)" : "\(pending.name) did not accept the pairing (wrong PIN?)")
            onPairingEnded?(pending.name, paired)
        case Broadcast.authorizationCancel:
            guard let pending = pairing, pending.device == device else { return }
            pairing = nil
            onLog?("\(pending.name) canceled pairing")
            onPairingEnded?(pending.name, false)
        case Broadcast.streamingRequest:
            streamingRequest(body, device: device, from: peer)
        case Broadcast.proofResponse:
            proofResponse(body, device: device, from: peer)
        case Broadcast.streamingCancel:
            grants[device] = nil
        default:
            break
        }
    }

    /// Builds `CMsgRemoteClientBroadcastStatus` (docs/remoteplay/discovery.md) advertising VR Link support.
    private func status() -> ProtoWriter {
        var user = ProtoWriter()
        // Populate a synthetic individual SteamID64 so clients can key the pairing secret by (clientID, steamID).
        user.fixed64(1, 0x0110_0001_0000_0000 | (identity.clientID & 0xFFFF_FFFF))
        user.varint(2, 0)
        var body = ProtoWriter()
        body.varint(1, 8)                    // version
        body.varint(2, 6)                    // min_version
        body.varint(3, UInt64(port))         // connect_port
        body.string(4, hostname)
        body.varint(6, 2)                    // enabled_services: game streaming
        body.bytes(9, user.bytes)
        body.varint(11, 1)                   // euniverse: public
        body.varint(12, UInt64(max(0, Date().timeIntervalSince1970)))
        body.varint(26, 1)                   // vr_link_caps: available
        return body
    }

    // MARK: Pairing

    private func authorize(_ body: ProtoMessage, device: UInt64, from peer: Endpoint) {
        guard let maskedKey = body.bytes(4), maskedKey.count == 32 else {
            // Ticket-only pairing requires Valve's backend; we only support PIN-masked X25519 key exchange.
            var answer = ProtoWriter()
            answer.varint(1, Result.failed)
            return send(Broadcast.authorizationResponse, answer, to: peer)
        }
        if let pending = pairing, pending.device != device {
            var answer = ProtoWriter()
            answer.varint(1, Result.busy)
            return send(Broadcast.authorizationResponse, answer, to: peer)
        }
        pairingEndpoint = peer
        if let pending = pairing, pending.maskedKey == maskedKey {
            // Clients retransmit authorizationRequest every 3 seconds until they receive a final response.
            if let answer = pending.answer {
                socket.send(answer, host: peer.host, port: peer.port)
            } else {
                var answer = ProtoWriter()
                answer.varint(1, Result.inProgress)
                send(Broadcast.authorizationResponse, answer, to: peer)
            }
            return
        }
        // Start a new pairing attempt (or restart if the client generated a new key and PIN).
        let name = body.string(2) ?? "headset"
        pairing = Pairing(device: device, name: name, maskedKey: maskedKey)
        onLog?("\(name) requested pairing")
        onPINWanted?(name)
        var answer = ProtoWriter()
        answer.varint(1, Result.inProgress)
        send(Broadcast.authorizationResponse, answer, to: peer)
    }

    /// Unmasks the client's X25519 public key using `pin`, derives the shared secret, and encrypts the
    /// client's device ID as proof.
    private func finishPairing(pin: String) {
        guard var pending = pairing, pending.answer == nil, let peer = pairingEndpoint else { return }
        let exchange = SteamCrypto.KeyExchange()
        guard let secret = exchange.sharedSecret(maskedPeerKey: pending.maskedKey, pin: pin),
              let token = SteamCrypto.encrypt(RemotePlayHost.idBytes(pending.device), key: secret) else { return }
        var answer = ProtoWriter()
        answer.varint(1, Result.success)
        answer.bytes(3, exchange.maskedPublicKey(pin: pin))
        answer.bytes(4, token)
        let datagram = Broadcast.datagram(deviceID: identity.clientID, type: Broadcast.authorizationResponse, body: answer.bytes,
                                          instanceID: identity.instanceID)
        pending.secret = secret
        pending.answer = datagram
        pairing = pending
        socket.send(datagram, host: peer.host, port: peer.port)
    }

    // MARK: Session requests

    /// Looks up the shared secret for `device`. If `authorizationConfirmed` was dropped on the network, a
    /// valid encrypted device token on the subsequent `streamingRequest` also finalizes pairing.
    private func secret(for device: UInt64, token: Bytes?) -> Bytes? {
        let id = RemotePlayHost.idBytes(device)
        if let pending = pairing, pending.device == device, let secret = pending.secret, let token,
           SteamCrypto.decrypt(token, key: secret) == id {
            pairing = nil
            identity.pair(device: device, name: pending.name, secret: secret)
            onLog?("paired with \(pending.name)")
            onPairingEnded?(pending.name, true)
            return secret
        }
        guard let secret = identity.secret(forDevice: device) else { return nil }
        if let token, SteamCrypto.decrypt(token, key: secret) != id { return nil }
        return secret
    }

    private func refuse(_ request: UInt64, _ result: UInt64, to peer: Endpoint) {
        var answer = ProtoWriter()
        answer.varint(1, request)
        answer.varint(2, result)
        send(Broadcast.streamingResponse, answer, to: peer)
    }

    private func streamingRequest(_ body: ProtoMessage, device: UInt64, from peer: Endpoint) {
        guard let request = body.varint(1) else { return }
        guard secret(for: device, token: body.bytes(7) ?? []) != nil else { return refuse(request, Result.unauthorized, to: peer) }
        // Reject flat Remote Play requests; this host only serves SteamVR Link sessions.
        guard body.varint(20) == RemotePlayHost.streamInterfaceSteamVR else { return refuse(request, Result.failed, to: peer) }
        if let grant = grants[device], grant.request == request {
            if let answer = grant.answer { socket.send(answer, host: peer.host, port: peer.port) }
            else { challenge(grant, to: peer) }
            return
        }
        var generator = SystemRandomNumberGenerator()
        let grant = Grant(request: request, challenge: (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) })
        grants[device] = grant
        challenge(grant, to: peer)
    }

    private func challenge(_ grant: Grant, to peer: Endpoint) {
        var proof = ProtoWriter()
        proof.bytes(1, grant.challenge)
        proof.varint(2, grant.request)
        proof.bool(3, false)                 // update_secret
        send(Broadcast.proofRequest, proof, to: peer)
    }

    private func proofResponse(_ body: ProtoMessage, device: UInt64, from peer: Endpoint) {
        guard var grant = grants[device], body.varint(2) == grant.request, grant.answer == nil,
              let secret = secret(for: device, token: nil) else { return }
        guard let response = body.bytes(1), SteamCrypto.decrypt(response, key: secret) == grant.challenge else {
            grants[device] = nil
            return refuse(grant.request, Result.unauthorized, to: peer)
        }
        let name = identity.name(ofDevice: device) ?? "headset"
        var generator = SystemRandomNumberGenerator()
        let sessionKey = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        guard let session = onSessionWanted?(device, name),
              let wrappedKey = SteamCrypto.encrypt(sessionKey, key: secret),
              let wrappedSession = SteamCrypto.encrypt(Bytes(session.utf8), key: sessionKey) else {
            grants[device] = nil
            return refuse(grant.request, Result.busy, to: peer)
        }
        var answer = ProtoWriter()
        answer.varint(1, grant.request)
        answer.varint(2, Result.success)
        answer.varint(3, 0)                  // port: unused for VR
        answer.bytes(4, wrappedKey)
        answer.varint(6, 0)                  // transport: none
        answer.string(7, "")                 // relay_server
        answer.string(8, wrappedSession.hex) // cert: the session string, for VR
        let datagram = Broadcast.datagram(deviceID: identity.clientID, type: Broadcast.streamingResponse, body: answer.bytes,
                                          instanceID: identity.instanceID)
        grant.answer = datagram
        grants[device] = grant
        socket.send(datagram, host: peer.host, port: peer.port)
        onLog?("started session for \(name)")
    }
}
