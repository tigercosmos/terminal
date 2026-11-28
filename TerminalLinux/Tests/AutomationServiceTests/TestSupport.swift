//
//  TestSupport.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import WorkspaceModel

@testable import AutomationService

/// A terminal with no terminal: what the router reads and writes, scripted.
/// The shell counts as started and idle — child and foreground PID agree —
/// unless a test says otherwise.
final class FakeTerminalSurface: TerminalPaneSurface {
    var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    var hasFocus = false
    var childPID: Int32? = 4_000_000
    var foregroundPID: Int32? = 4_000_000
    var hasSelection = false
    /// What the screen shows, and what the screen and scrollback export as.
    var visibleText: String? = ""
    var scrollback: String?
    /// Runs inside every export, on the main actor: a test makes reads
    /// cost time, or notes when each ran.
    var onExport: (() -> Void)?

    private(set) var sentText: [String] = []
    private(set) var pastes: [String] = []
    private(set) var closeCount = 0

    func focus() {}
    func close() { closeCount += 1 }
    func clear() {}
    func sendText(_ text: String) { sentText.append(text) }
    func sendPaste(_ text: String) { pastes.append(text) }
    func selectionText() -> String? { nil }
    func readVisibleText(maxLines: Int, maxColumns: Int) -> String? { visibleText }
    func exportScrollback(maxLines: Int) -> String? {
        onExport?()
        return scrollback
    }
    /// The line counts `exportRecentLines` was asked for, in order.
    private(set) var recentLineAsks: [Int] = []
    /// `scrollback`'s last pieces between newline bytes, as the bridge cuts
    /// the real export.
    func exportRecentLines(_ lines: Int) -> String? {
        onExport?()
        recentLineAsks.append(lines)
        guard let scrollback else { return nil }
        let pieces = Array(scrollback.utf8).split(separator: 0x0A, omittingEmptySubsequences: false)
        return String(decoding: Array(pieces.suffix(lines).joined(separator: [0x0A])), as: UTF8.self)
    }
    func beginFind(_ needle: String) {}
    func endFind() {}
    func stepFind(forward: Bool) {}
    func findSelection() {}

    func report(_ event: PaneSurfaceEvent) { eventHandler?(event) }
}

/// Makes a fake surface per terminal and keeps the environment each
/// session's shell would have been started with, as the sessions factory
/// asks the service for it.
final class FakeSurfaceFactory: PaneSurfaceFactory {
    private(set) var surfaces: [UUID: FakeTerminalSurface] = [:]
    private(set) var environments: [UUID: [String: String]] = [:]
    var cliEnvironment: (TerminalSession) -> [String: String] = { _ in [:] }

    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        environments[session.id] = cliEnvironment(session)
        let surface = FakeTerminalSurface()
        surfaces[session.id] = surface
        return surface
    }

    func surface(for session: TerminalSession?) -> FakeTerminalSurface? {
        session.flatMap { surfaces[$0.id] }
    }
}

/// A fresh directory for one test, under the system's temporary directory,
/// and `AppPaths` rooted in it, so nothing reads or writes the user's real
/// `~/.config`, state or runtime directory. Short, because a socket path
/// must fit in 108 bytes. Left behind, not deleted: what the service makes
/// in it, it removes itself at `stop()`, and a test never deletes a tree.
struct TemporaryPaths {
    let root: URL
    let paths: AppPaths

    init() {
        root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tas-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = AppPaths(environment: isolatedEnvironment(root: root), home: root.appendingPathComponent("home").path)
    }

    var environment: [String: String] { isolatedEnvironment(root: root) }
}

/// The XDG variables of a test rooted at `root`.
func isolatedEnvironment(root: URL) -> [String: String] {
    [
        "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        "XDG_STATE_HOME": root.appendingPathComponent("state").path,
        "XDG_CACHE_HOME": root.appendingPathComponent("cache").path,
        "XDG_DATA_HOME": root.appendingPathComponent("data").path,
        "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path,
    ]
}

/// A workspace with fake terminals and a service on a socket of its own.
@MainActor
final class ServiceFixture {
    let temporary = TemporaryPaths()
    let workspace = Workspace()
    let factory = FakeSurfaceFactory()
    let service: AutomationService

    init(armed: Bool = false, limits: AutomationSocketServer.Limits = AutomationSocketServer.Limits(),
         commandExecutable: URL? = nil) throws {
        workspace.surfaceFactory = factory
        service = try AutomationService(
            workspace: workspace, paths: temporary.paths,
            configuration: AutomationService.Configuration(
                armed: armed, commandExecutable: commandExecutable, inheritedPath: "/usr/bin:/bin", limits: limits
            )
        )
        factory.cliEnvironment = service.cliEnvironment
    }

    func tearDown() {
        service.stop()
        workspace.terminateAll()
    }

    /// The environment session `session`'s shell got.
    func environment(of session: TerminalSession) -> [String: String] {
        factory.environments[session.id] ?? [:]
    }

    /// A request as `session`'s own `terminal` command would send it.
    func request(
        _ method: String, from session: TerminalSession, _ params: [String: KeroJSONValue] = [:]
    ) -> KeroAutomationRequest {
        let environment = environment(of: session)
        return KeroAutomationRequest(
            version: 1, id: UUID().uuidString, method: method,
            token: environment[AutomationEnvironment.agentAutomationToken] ?? "",
            terminalID: environment[AutomationEnvironment.sessionID] ?? "", params: params
        )
    }

    /// Sends `request` over the real socket, off the main actor, as the
    /// command does, and waits for the answer without blocking the main
    /// actor that has to answer it.
    func exchange(_ request: KeroAutomationRequest, timeout: TimeInterval = 5) async throws -> KeroAutomationResponse {
        let path = service.socketPath
        return try await offMain {
            try KeroAutomationSocketServer.exchange(path: path, request: request, timeout: timeout)
        }
    }
}

/// Runs `body` on a global queue and awaits it, leaving the main actor
/// free meanwhile.
func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try body() })
        }
    }
}

/// Connects to `path` and returns the descriptor, or -1.
nonisolated func connectSocket(_ path: String) -> Int32 {
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    guard descriptor >= 0, var address = try? AutomationSocketServer.address(for: path) else { return -1 }
    let connected = withUnsafePointer(to: &address.value) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, address.length) }
    }
    guard connected == 0 else {
        close(descriptor)
        return -1
    }
    return descriptor
}

/// Writes `bytes`, then reads until the peer closes or `timeout` passes.
nonisolated func rawExchange(_ path: String, send bytes: Data, timeout: TimeInterval = 5) -> Data? {
    let descriptor = connectSocket(path)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var value = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    _ = bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    // Done writing, as the command is after its one line.
    shutdown(descriptor, Int32(SHUT_WR))
    return readAll(descriptor)
}

nonisolated func readAll(_ descriptor: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = read(descriptor, &buffer, buffer.count)
        if count > 0 { data.append(buffer, count: count) } else { break }
    }
    return data
}

/// The response in `data`, which holds one NDJSON line.
nonisolated func decodeResponse(_ data: Data?) -> KeroAutomationResponse? {
    guard let data, let line = data.split(separator: 0x0A).first else { return nil }
    return try? JSONDecoder().decode(KeroAutomationResponse.self, from: Data(line))
}

/// The permission bits of `path`, without following a link.
nonisolated func mode(of path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

extension KeroJSONValue {
    subscript(key: String) -> KeroJSONValue? { objectValue?[key] }
}

/// A PID that no process can have: above any `pid_max`.
let deadPID: Int32 = Int32.max
