//
//  RemoteConnections+Processes.swift
//  TerminalLinux
//
//  New on Linux, with RemoteConnections.swift: which ssh processes are
//  Terminal's, and how a close or a quit reaches exactly those.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import HeldProcesses
import TerminalCore

/// Who owns each socket path, readable off the main actor, and the close in
/// flight for it.
///
/// A path is taken when a terminal is handed it and released when no
/// terminal is on it any more; each taking after a release is a new
/// generation. A sweep's close is for one generation, and is started only
/// while that generation still has the path released: the check and the
/// launch of `ssh -O exit` happen under the lock `take` needs, so a terminal
/// back on the host either comes first, and the close never runs, or comes
/// after the close has started, and ends it — the closing ssh is killed
/// through its pidfd before it has connected, unless it already has, in
/// which case the old master is going and the new owner's next request
/// opens another.
nonisolated final class SocketOwnership: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [String: UInt] = [:]
    private var released: Set<String> = []
    private var closers: [String: HeldProcess] = [:]

    /// A terminal is handed `path`. A new owner when nobody held it: a new
    /// generation, and the end of a close in flight for the last one.
    func take(_ path: String) {
        lock.withLock {
            guard generations[path] == nil || released.contains(path) else { return }
            generations[path, default: 0] &+= 1
            released.remove(path)
            closers[path]?.signal(SIGKILL)
        }
    }

    /// No terminal is on `path` any more.
    func release(_ path: String) {
        lock.withLock { _ = released.insert(path) }
    }

    func generation(of path: String) -> UInt {
        lock.withLock { generations[path, default: 0] }
    }

    /// Runs `launch`, which starts the close's ssh, only while `path` is
    /// still released in `generation`, and remembers what it started so a
    /// `take` meanwhile can end it. Nil when it did not run.
    func startClose(_ path: String, generation: UInt, _ launch: () -> HeldProcess?) -> HeldProcess? {
        lock.lock()
        defer { lock.unlock() }
        guard released.contains(path), generations[path, default: 0] == generation, let closer = launch()
        else { return nil }
        closers[path] = closer
        return closer
    }

    /// The close `closer` for `path` is over.
    func finishClose(_ path: String, _ closer: HeldProcess) {
        lock.withLock { if closers[path] === closer { closers[path] = nil } }
    }
}

/// An ssh process of Terminal's, held by a pidfd since it was found, with
/// the start time it had then.
nonisolated struct HeldSSH: Sendable {
    let process: HeldProcess
    let startTicks: UInt64

    /// Holds `pid` if it is an ssh of this user's — not set-user-ID, not a
    /// zombie — for which `isTerminals` says yes, given its status and its
    /// arguments as read once the pidfd holds it.
    init?(_ pid: pid_t, table: LinuxProcessTable = LinuxProcessTable(),
          isTerminals: (LinuxProcessStatus, [String]) -> Bool) {
        var ticks: UInt64?
        let held = HeldProcess(pid) { pid in
            guard let status = table.status(of: pid), status.state != "Z", status.state != "X",
                  status.isOwned(by: getuid()),
                  let executable = table.executablePath(of: pid),
                  (executable as NSString).lastPathComponent == "ssh",
                  isTerminals(status, table.arguments(of: pid))
            else { return false }
            ticks = status.startTicks
            return true
        }
        guard let held, let ticks else { return nil }
        process = held
        startTicks = ticks
    }

    /// Still the process it was when found: there, with the same start time
    /// — read, and then found still there, so the read was of it.
    func isStillTheSame(table: LinuxProcessTable = LinuxProcessTable()) -> Bool {
        table.status(of: process.pid)?.startTicks == startTicks && process.isPresent
    }
}

/// The master listening on each of Terminal's sockets, as it said when
/// asked: what quitting ends when it will not answer `ssh -O exit`.
nonisolated final class MasterRegistry: @unchecked Sendable {
    /// The socket file a master was learned for: a new socket at the same
    /// path is a new master, asked again.
    struct SocketFile: Equatable {
        var device: UInt64
        var inode: UInt64
    }

    private let lock = NSLock()
    private var learned: [String: (socket: SocketFile, master: HeldSSH?)] = [:]

    /// The socket at `path` now, nil when there is none.
    static func socketFile(at path: String) -> SocketFile? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        return SocketFile(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// Whether the socket at `path` is one not asked about yet.
    func needsAsking(_ path: String) -> Bool {
        guard let socket = Self.socketFile(at: path) else { return false }
        return lock.withLock { learned[path]?.socket != socket }
    }

    func record(_ master: HeldSSH?, for socket: SocketFile, at path: String) {
        lock.withLock { learned[path] = (socket, master) }
    }

    /// The masters learned for `paths`.
    func masters(for paths: Set<String>) -> [HeldSSH] {
        lock.withLock { paths.compactMap { learned[$0]?.master } }
    }
}

extension RemoteConnections {
    /// The masters of Terminal's sockets, as learned.
    nonisolated static let masters = MasterRegistry()

    /// Asks the master at `path` which process it is (`ssh -O check`, which
    /// answers `Master running (pid=…)`), and holds that process if it is
    /// an ssh master for that very socket: its title is the one a master
    /// gives itself, `ssh: <path> [mux]`. Once per socket file — a new
    /// socket at the path is asked again — and only while `deadline` allows.
    /// Not a search: the answer comes from whatever listens on a socket in
    /// Terminal's own 0700 directory, and nothing else is looked at.
    @discardableResult
    nonisolated static func learnMaster(
        at path: String, for destination: RemoteShellDestination, until deadline: Date
    ) -> HeldSSH? {
        guard let socket = MasterRegistry.socketFile(at: path), masters.needsAsking(path), Date() < deadline
        else { return nil }
        let process = controlCommand("check", for: destination)
        let output = Pipe()
        process.standardError = output
        guard let client = launch(process) else { return nil }
        let reader = output.fileHandleForReading
        while !client.hasExited, Date() < deadline { usleep(5_000) }
        if !client.hasExited { client.signal(SIGKILL) }
        try? output.fileHandleForWriting.close()
        // A mux client writes a line; anything longer is not one.
        let text = String(decoding: (try? reader.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        try? reader.close()
        let master = masterPID(inCheckOutput: text).flatMap { pid in
            HeldSSH(pid) { _, arguments in arguments.first == "ssh: \(path) [mux]" }
        }
        // Recorded even when nothing answered, so a socket that never will is
        // not asked about on every tick.
        masters.record(master, for: socket, at: path)
        return master
    }

    /// Whether something listens on the socket at `path`: a connection is
    /// taken or queued, not refused. A socket file a crashed master left
    /// behind refuses, and is nothing for quitting to wait on. The probe is
    /// hung up at once; a master drops a client that says nothing.
    nonisolated static func isListening(_ path: String) -> Bool {
        guard MasterRegistry.socketFile(at: path) != nil else { return false }
        let probe = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_NONBLOCK.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard probe >= 0 else { return false }
        defer { close(probe) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return connected == 0 || errno == EAGAIN || errno == EINPROGRESS
    }

    /// The PID in `ssh -O check`'s `Master running (pid=1234)`.
    nonisolated static func masterPID(inCheckOutput text: String) -> pid_t? {
        guard let range = text.range(of: #"Master running \(pid=[0-9]{1,10}\)"#, options: .regularExpression)
        else { return nil }
        return pid_t(text[range].filter(\.isNumber))
    }

    /// The ssh requests Terminal itself started that still use one of
    /// `paths`: this process's own children — never anything else — that
    /// are ssh, in this process's session and so not a pane's (every pane's
    /// shell leads a session of its own), and pass one of the paths as their
    /// `-S`, as TerminalCore runs them with the destinations handed out here.
    ///
    /// With `controlClients: false`, leaves out this file's own `ssh -O`
    /// clients — a check or an exit still waiting on a master — which carry
    /// no request: quitting does not wait on them, and ends them with the
    /// rest at its deadline.
    nonisolated static func requests(
        using paths: Set<String>, controlClients: Bool = true, table: LinuxProcessTable = LinuxProcessTable()
    ) -> [HeldSSH] {
        let me = getpid()
        let session = getsid(0)
        // Every thread's list: a launch may come from any worker thread.
        return table.childPIDs(of: me, threadLimit: 4096).compactMap { pid in
            HeldSSH(pid, table: table) { status, arguments in
                guard status.parentPID == me, getsid(status.pid) == session,
                      controlClients || !arguments.contains("-O")
                else { return false }
                return zip(arguments, arguments.dropFirst()).contains { $0 == "-S" && paths.contains($1) }
            }
        }
    }

    /// `ssh <destination's options> -O <command> -- <host>`, ready to run as
    /// the destination's own requests run.
    nonisolated static func controlCommand(_ command: String, for destination: RemoteShellDestination) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // The destination's own options, socket first: the same `-F` as the
        // requests, so this reads the configuration they read and no other —
        // and from the same directory, since that `-F` may be relative.
        process.arguments = destination.reachOptions + ["-O", command, "--", destination.destination]
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        environment["DISPLAY"] = nil
        destination.applyLaunchContext(to: process, environment: &environment)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Starts `process` and holds it by its pidfd: this process's own
    /// child, which nothing but Foundation reaps. Nil when it did not start,
    /// or was over and reaped before it could be held.
    nonisolated static func launch(_ process: Process) -> HeldProcess? {
        do { try process.runWithDefaultSignals() } catch { return nil }
        let me = getpid()
        return HeldProcess(process.processIdentifier) { pid in
            LinuxProcessTable().status(of: pid)?.parentPID == me
        }
    }

    /// Ends `targets` that are still the processes they were when found:
    /// SIGTERM, a moment, then SIGKILL, each through its pidfd — never by
    /// PID, which an ssh that exited meanwhile may have passed to something
    /// else.
    nonisolated static func end(_ targets: [HeldSSH]) {
        let targets = targets.filter { $0.isStillTheSame() }
        guard !targets.isEmpty else { return }
        for target in targets { target.process.signal(SIGTERM) }
        let deadline = Date().addingTimeInterval(0.3)
        while Date() < deadline, targets.contains(where: { !$0.process.hasExited }) { usleep(10_000) }
        for target in targets where !target.process.hasExited { target.process.signal(SIGKILL) }
    }
}
