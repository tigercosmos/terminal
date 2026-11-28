//
//  AutomationSocketServer.swift
//  TerminalLinux
//
//  The framing of TerminalCore's `KeroAutomationSocketServer` at c8401e4,
//  with the Linux hardening that server lacks.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore

/// The automation socket: one NDJSON request and one response per
/// connection, the wire format TerminalCore defines (`KeroAutomationRequest`,
/// `KeroAutomationResponse`) and the `terminal` command already speaks
/// through `KeroAutomationSocketServer.exchange`.
///
/// Not TerminalCore's own server, which has no way to see who connected.
/// What this one adds, and why:
/// - **Peer credentials.** Every connection's `SO_PEERCRED` is read before a
///   byte of it is; a peer that is not this user is closed with no answer.
///   The directory already keeps other users out (`AutomationRuntimeDirectory`);
///   this holds even if it did not.
/// - **Close-on-exec.** The listener and every client are opened
///   `SOCK_CLOEXEC`. The app spawns shells; a descriptor without the flag is
///   inherited by every program they run, which could then accept the app's
///   own clients.
/// - **A deadline per request, not per read.** A client that trickles a byte
///   at a time cannot hold a worker longer than `Limits.requestTimeout`, and
///   one that connects and never writes is answered `request_timeout`.
/// - **A bounded number of clients.** Past `Limits.maximumClients` a new
///   connection is answered `busy` and closed at once, so a flood cannot
///   grow threads without end.
///
/// None of this I/O runs on the main thread: the listener has its own queue,
/// each client a worker, and only a request already read and decoded is
/// handed to `handler`, which hops to the main actor. A slow or silent client
/// therefore never stalls the main loop.
///
/// `nonisolated`: everything here runs on its own queues.
public nonisolated final class AutomationSocketServer: @unchecked Sendable {
    /// Who is on the other end, as the kernel reports it.
    public struct Peer: Equatable, Sendable {
        public let pid: Int32
        public let uid: UInt32
        public let gid: UInt32
    }

    public struct Limits: Sendable {
        /// TerminalCore's limit, so the command and the app agree.
        public var maximumRequestBytes = 1_048_576
        /// From accepting a connection to having its whole request.
        public var requestTimeout: TimeInterval = 5
        /// For writing the response; a reader that stops reading is dropped.
        public var responseTimeout: TimeInterval = 5
        public var maximumClients = 16

        public init() {}
    }

    public typealias Handler = @Sendable (
        KeroAutomationRequest, Peer, @escaping @Sendable (KeroAutomationResponse) -> Void
    ) -> Void

    public let path: String
    private let listener: Int32
    private let limits: Limits
    private let allowedUID: UInt32
    private let handler: Handler
    /// Where clients are accepted. Internal so a test can hold it, leaving
    /// clients in the listen backlog.
    let queue = DispatchQueue(label: "com.github.tigercosmos.terminal.automation.listener")
    private let workers = DispatchQueue(
        label: "com.github.tigercosmos.terminal.automation.clients", qos: .userInitiated, attributes: .concurrent
    )
    private let lock = NSLock()
    private var activeClients = 0
    private var source: DispatchSourceRead?
    private var isStopped = false

    /// Binds and listens at `path`, replacing a socket left there — the
    /// caller names it after this process, so whatever is there is a dead
    /// instance's. Anything that is not a socket is refused rather than
    /// removed.
    ///
    /// - Parameter allowedUID: whose connections are served; this user's.
    public init(
        path: String, limits: Limits = Limits(), allowedUID: UInt32 = geteuid(),
        handler: @escaping Handler
    ) throws {
        self.path = path
        self.limits = limits
        self.allowedUID = allowedUID
        self.handler = handler

        var address = try Self.address(for: path)
        let listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        guard listener >= 0 else { throw AutomationError.posix("socket", errno) }
        self.listener = listener
        do {
            // Linux takes a socket's mode at `bind` from the descriptor, so
            // the socket never exists with the umask's looser one.
            fchmod(listener, 0o600)
            switch AutomationRuntimeDirectory.fileType(path) {
            case nil: break
            case S_IFSOCK?: unlink(path)
            default: throw AutomationError.insecure("\(path) exists and is not a socket")
            }
            let bound = withUnsafePointer(to: &address.value) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, address.length) }
            }
            guard bound == 0 else { throw AutomationError.posix("bind \(path)", errno) }
            guard chmod(path, 0o600) == 0 else { throw AutomationError.posix("chmod \(path)", errno) }
            guard listen(listener, 32) == 0 else { throw AutomationError.posix("listen", errno) }
            guard Self.setNonBlocking(listener) else { throw AutomationError.posix("fcntl", errno) }
        } catch {
            close(listener)
            throw error
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAvailableClients() }
        source.setCancelHandler { close(listener) }
        self.source = source
        source.resume()
    }

    deinit {
        stop()
    }

    /// Stops accepting and removes the socket. Idempotent.
    ///
    /// What each client is told:
    /// - a request already read gets its answer — the handler's, which at
    ///   quit is `unavailable`;
    /// - one accepted and waiting for a worker is read and answered by the
    ///   handler the same way, or `unavailable` here if the server is gone
    ///   by then;
    /// - one still in the listen backlog is accepted here, before the
    ///   listener closes, and answered `unavailable` — under its request's
    ///   ID when the request has already arrived, else `unknown`;
    /// - one connecting after this returns finds no socket.
    ///
    /// Nothing here waits: a client that has connected but written nothing
    /// yet is answered at once rather than waited for.
    public func stop() {
        lock.lock()
        let wasStopped = isStopped
        isStopped = true
        let source = self.source
        self.source = nil
        lock.unlock()
        guard !wasStopped else { return }
        // First, so nothing new joins the backlog being emptied.
        unlink(path)
        while true {
            let client = Self.accept4?(listener, nil, nil, Int32(SOCK_CLOEXEC.rawValue) | O_NONBLOCK)
                ?? Self.acceptFallback(listener)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            if let peer = Self.peer(of: client), peer.uid == allowedUID { Self.answerQuitting(client) }
            close(client)
        }
        source?.cancel()
    }

    /// Answers `client` `unavailable` without waiting for it: under the ID of
    /// the request it has already sent, if all of it has arrived.
    static func answerQuitting(_ client: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while data.count < 65_536, !data.contains(0x0A) {
            let count = recv(client, &buffer, buffer.count, Int32(MSG_DONTWAIT))
            if count > 0 {
                data.append(buffer, count: count)
            } else if count < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
        let line = data.firstIndex(of: 0x0A).map { data[..<$0] }
        let id = line.flatMap { try? JSONDecoder().decode(KeroAutomationRequest.self, from: Data($0)) }?.id
        sendNow(.failure(
            id: id.flatMap { $0.utf8.count <= 256 ? $0 : nil } ?? "unknown",
            code: "unavailable", message: "Terminal is quitting."
        ), to: client)
    }

    /// Connections being served now, for the tests.
    public var clientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeClients
    }

    // MARK: - Accepting

    private func acceptAvailableClients() {
        while true {
            let client = Self.accept4?(listener, nil, nil, Int32(SOCK_CLOEXEC.rawValue) | O_NONBLOCK)
                ?? Self.acceptFallback(listener)
            if client < 0 {
                if errno == EINTR { continue }
                return // EAGAIN: drained. Anything else is the next client's problem.
            }
            guard let peer = Self.peer(of: client), peer.uid == allowedUID else {
                close(client)
                continue
            }
            guard claimSlot() else {
                // Best effort and never blocking: a flood is not worth a wait.
                if isStoppedNow {
                    Self.answerQuitting(client)
                } else {
                    Self.sendNow(.failure(id: "unknown", code: "busy", message: "Terminal automation is busy; try again."), to: client)
                }
                close(client)
                continue
            }
            workers.async { [weak self] in
                guard let self else {
                    // Stopped and released before this client's turn.
                    Self.answerQuitting(client)
                    close(client)
                    return
                }
                serve(client, peer: peer)
            }
        }
    }

    private var isStoppedNow: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    private func claimSlot() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped, activeClients < limits.maximumClients else { return false }
        activeClients += 1
        return true
    }

    private func releaseSlot() {
        lock.lock()
        activeClients -= 1
        lock.unlock()
    }

    // MARK: - One client

    private func serve(_ client: Int32, peer: Peer) {
        let request: KeroAutomationRequest
        switch readRequest(from: client) {
        case .success(let decoded):
            request = decoded
        case .failure(let response):
            finish(client, with: response)
            return
        }
        // Held strongly until the answer is written: at quit the service
        // stops and lets go of the server while a request it already read
        // is still to be answered, and that answer — `unavailable` — must
        // reach the client rather than a bare close. A handler answers
        // every request it is given, so nothing is held for ever.
        handler(request, peer) { response in
            self.workers.async { self.finish(client, with: response) }
        }
    }

    private enum ReadOutcome {
        case success(KeroAutomationRequest)
        case failure(KeroAutomationResponse)
    }

    /// The first line the client sends, within the size and time limits.
    private func readRequest(from client: Int32) -> ReadOutcome {
        let deadline = Date().addingTimeInterval(limits.requestTimeout)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        var newline: Int?

        while newline == nil, data.count <= limits.maximumRequestBytes {
            guard Self.wait(for: client, events: Int16(POLLIN), until: deadline) else {
                return .failure(.failure(
                    id: "unknown", code: "request_timeout",
                    message: "The automation request did not arrive in time."
                ))
            }
            let count = read(client, &buffer, buffer.count)
            if count > 0 {
                let start = data.count
                data.append(buffer, count: count)
                newline = data[start...].firstIndex(of: 0x0A)
            } else if count == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return .failure(.failure(
                    id: "unknown", code: "transport_error", message: String(cString: strerror(errno))
                ))
            }
        }

        let line = newline.map { data[..<$0] } ?? data[...]
        guard line.count <= limits.maximumRequestBytes else {
            return .failure(.failure(
                id: "unknown", code: "request_too_large", message: "Automation requests are limited to 1 MiB."
            ))
        }
        do {
            return .success(try JSONDecoder().decode(KeroAutomationRequest.self, from: Data(line)))
        } catch {
            return .failure(.failure(
                id: "unknown", code: "invalid_request",
                message: "Invalid automation request: \(error.localizedDescription)"
            ))
        }
    }

    private func finish(_ client: Int32, with response: KeroAutomationResponse) {
        defer {
            close(client)
            releaseSlot()
        }
        guard var data = try? Self.encoder.encode(response) else { return }
        data.append(0x0A)
        // A client takes no line over a mebibyte (`AutomationSocketClient`,
        // TerminalCore's `exchange`) and would report only that it was
        // oversized. Each untrusted field is bounded where the router builds
        // it; this bounds the whole — a list of very many panes, an error
        // echoing a huge method name — with an answer the client can read.
        if data.count > AutomationSocketClient.maximumMessageBytes,
           var refusal = try? Self.encoder.encode(KeroAutomationResponse.failure(
               id: response.id.utf8.count <= 256 ? response.id : "unknown", code: "response_too_large",
               message: "The answer is larger than 1 MiB. Ask for less, or name one pane."
           )) {
            refusal.append(0x0A)
            data = refusal
        }
        let deadline = Date().addingTimeInterval(limits.responseTimeout)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = send(client, raw.baseAddress!.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK,
                          Self.wait(for: client, events: Int16(POLLOUT), until: deadline) {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: - System calls

    /// The same output as TerminalCore's encoder, so a response reads the
    /// same whichever server sent it.
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Writes a short response without waiting, for a connection that is
    /// about to be closed.
    private static func sendNow(_ response: KeroAutomationResponse, to client: Int32) {
        guard var data = try? encoder.encode(response) else { return }
        data.append(0x0A)
        _ = data.withUnsafeBytes { send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL) | Int32(MSG_DONTWAIT)) }
    }

    /// Waits until `events` are ready on `descriptor` or `deadline` passes.
    private static func wait(for descriptor: Int32, events: Int16, until deadline: Date) -> Bool {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var entry = pollfd(fd: descriptor, events: events, revents: 0)
            let ready = poll(&entry, 1, Int32(min(remaining * 1_000, Double(Int32.max)).rounded(.up)))
            if ready > 0 { return true }
            if ready == 0 { return false }
            if errno != EINTR { return false }
        }
    }

    /// The connecting process, from the kernel — not from anything it sent.
    static func peer(of descriptor: Int32) -> Peer? {
        // `struct ucred` is behind `_GNU_SOURCE`, which Swift's Glibc module
        // does not define; the layout is three 32-bit fields on every Linux.
        var credentials: (Int32, UInt32, UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout.size(ofValue: credentials))
        guard getsockopt(descriptor, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0,
              length == socklen_t(MemoryLayout.size(ofValue: credentials))
        else { return nil }
        return Peer(pid: credentials.0, uid: credentials.1, gid: credentials.2)
    }

    private typealias Accept4 = @convention(c) (
        Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?, Int32
    ) -> Int32

    /// `accept4`, which takes `SOCK_CLOEXEC` atomically — `accept` and then
    /// `fcntl` would leave a moment in which a shell spawned on the main
    /// thread inherits the client. Glibc has it, but Swift's Glibc module
    /// hides it behind `_GNU_SOURCE`, so it is looked up by name.
    private static let accept4: Accept4? = dlsym(nil, "accept4").map { unsafeBitCast($0, to: Accept4.self) }

    /// Never taken on glibc; kept so a C library without `accept4` still
    /// gets close-on-exec, if not atomically.
    private static func acceptFallback(_ listener: Int32) -> Int32 {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return client }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        _ = setNonBlocking(client)
        return client
    }

    private static func setNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL, 0)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    static func address(for path: String) throws -> (value: sockaddr_un, length: socklen_t) {
        let bytes = Array(path.utf8CString)
        var value = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: value.sun_path)
        guard bytes.count <= capacity else {
            throw AutomationError.insecure("the socket path is longer than \(capacity - 1) bytes: \(path)")
        }
        value.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &value.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
                for index in bytes.indices { destination[index] = bytes[index] }
            }
        }
        return (value, socklen_t(MemoryLayout<sa_family_t>.size + bytes.count))
    }
}
