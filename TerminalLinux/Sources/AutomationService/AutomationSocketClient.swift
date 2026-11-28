//
//  AutomationSocketClient.swift
//  TerminalLinux
//
//  The client half of TerminalCore's `KeroAutomationSocketServer.exchange`
//  at c8401e4, with the checks a client on Linux has to make first.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore

/// One request to the automation socket and its answer, the way the
/// `terminal` command sends them: the same NDJSON line and framing as
/// TerminalCore's `exchange`, so either server reads it.
///
/// Not TerminalCore's own `exchange`, because a request carries a bearer
/// token and the command finds the socket in its environment — anything
/// that could set one variable could point it at a listener of its own and
/// collect the token, or answer with forged results. So before a byte is
/// written:
/// - **the socket's directory** must be private to this user
///   (`AutomationRuntimeDirectory.isPrivate`): a real directory, this
///   user's, closed to everyone else. The app only ever listens in one; a
///   socket anywhere else is not the app's.
/// - **the peer** must be this user, as the kernel reports it
///   (`SO_PEERCRED`) once connected — the server makes the same check of
///   its clients. The directory check alone could be raced by whoever owns
///   one of its parents; the peer cannot be faked.
///
/// `nonisolated`: the command runs it with no main actor in sight.
public nonisolated enum AutomationSocketClient {
    /// Why no request was sent, or no answer came.
    public enum Failure: Error, CustomStringConvertible, Equatable {
        /// The socket's directory is missing, not a directory, someone
        /// else's, or open to others.
        case untrustedDirectory(String)
        /// The process listening there is another user's.
        case untrustedPeer(String, uid: UInt32)
        /// The connection or the exchange on it failed.
        case transport(String)

        public var description: String {
            switch self {
            case .untrustedDirectory(let path):
                "refusing the automation socket \(path): its directory is not private to this user"
            case .untrustedPeer(let path, let uid):
                "refusing the automation socket \(path): it is served by user \(uid), not this user"
            case .transport(let message):
                message
            }
        }
    }

    /// TerminalCore's limit on one message, either way, so the command and
    /// the app agree on what is too large.
    public static let maximumMessageBytes = 1_048_576

    /// Sends `request` to the socket at `path` and returns the answer.
    public static func exchange(
        path: String, request: KeroAutomationRequest, timeout: TimeInterval = 5
    ) throws -> KeroAutomationResponse {
        try exchange(path: path, request: request, timeout: timeout, directoryUID: geteuid(), peerUID: geteuid())
    }

    /// The same, trusting a directory of `directoryUID`'s and a peer that
    /// is `peerUID` — both this user outside the tests, which use a uid
    /// that is not theirs to stand in for another user's.
    static func exchange(
        path: String, request: KeroAutomationRequest, timeout: TimeInterval, directoryUID: uid_t, peerUID: uid_t
    ) throws -> KeroAutomationResponse {
        let directory = AutomationRuntimeDirectory(url: URL(fileURLWithPath: path).deletingLastPathComponent())
        guard directory.isPrivate(uid: directoryUID) else { throw Failure.untrustedDirectory(path) }

        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        guard descriptor >= 0 else { throw transport("Could not create the automation socket", errno) }
        defer { close(descriptor) }
        try setTimeouts(descriptor, timeout)

        let address: (value: sockaddr_un, length: socklen_t)
        do {
            address = try AutomationSocketServer.address(for: path)
        } catch {
            throw Failure.transport(String(describing: error))
        }
        var value = address.value
        let connected = withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, address.length) }
        }
        guard connected == 0 else { throw transport("Could not connect to Terminal automation", errno) }
        // Before the request — and its token — is written.
        guard let peer = AutomationSocketServer.peer(of: descriptor) else {
            throw transport("Could not identify the process behind the automation socket", errno)
        }
        guard peer.uid == peerUID else { throw Failure.untrustedPeer(path, uid: peer.uid) }

        var line: Data
        do {
            line = try AutomationSocketServer.encoder.encode(request)
        } catch {
            throw Failure.transport("Could not encode the automation request: \(error)")
        }
        line.append(0x0A)
        try line.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = send(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    throw transport("Could not send the automation request", errno)
                }
            }
        }
        shutdown(descriptor, Int32(SHUT_WR))

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while response.count <= maximumMessageBytes {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                let start = response.count
                response.append(buffer, count: count)
                if response[start...].contains(0x0A) { break }
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw transport("Could not read Terminal's automation response", errno)
            }
        }
        if let newline = response.firstIndex(of: 0x0A) { response = response[..<newline] }
        guard response.count <= maximumMessageBytes else {
            throw Failure.transport("Terminal returned an oversized automation response.")
        }
        guard !response.isEmpty else {
            throw Failure.transport("Terminal closed the automation connection without a response.")
        }
        do {
            return try JSONDecoder().decode(KeroAutomationResponse.self, from: Data(response))
        } catch {
            throw Failure.transport("Terminal returned an unreadable automation response: \(error.localizedDescription)")
        }
    }

    private static func transport(_ what: String, _ code: Int32) -> Failure {
        .transport("\(what): \(String(cString: strerror(code))).")
    }

    /// Bounds every read and write, as TerminalCore's client does.
    private static func setTimeouts(_ descriptor: Int32, _ timeout: TimeInterval) throws {
        let seconds = max(timeout, 0.001)
        let whole = floor(seconds)
        var value = timeval(tv_sec: Int(whole), tv_usec: Int((seconds - whole) * 1_000_000))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            guard setsockopt(descriptor, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw transport("setsockopt", errno)
            }
        }
    }
}
