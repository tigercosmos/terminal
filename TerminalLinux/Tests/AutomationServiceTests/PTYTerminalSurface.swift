//
//  PTYTerminalSurface.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// A real shell on a real pseudo-terminal, standing in for the GTK pane in
/// the end-to-end test: no emulator, only the text the shell writes with
/// its escape sequences dropped. Enough for what automation reads and
/// types — the prompt, echo, a command's output, the foreground job — and
/// it needs no display, so the test runs where the app's own pane cannot.
///
/// The shell is the session's own launch environment and directory, as the
/// sessions factory would start it, with `/bin/sh -i` in place of the
/// user's login shell so no profile runs.
final class PTYTerminalSurface: TerminalPaneSurface {
    var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    var hasFocus = false
    var hasSelection = false
    private(set) var childPID: Int32?
    /// Nil once closed. The reader thread holds it too; see
    /// `MasterDescriptor` for why neither closes it outright.
    private var master: MasterDescriptor?
    private let output = OutputBuffer()
    private let reaping = ChildReaping()
    private var isClosed = false

    init?(launch plan: TerminalLaunchPlan, arguments: [String]?, home: String) {
        // `posix_openpt` and friends are XSI, which Swift's Glibc module
        // hides; the multiplexer and the two calls it needs are reached
        // directly. (`grantpt` does nothing on devpts.)
        let master = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC)
        var name = [CChar](repeating: 0, count: 128)
        guard master >= 0, let unlock = Self.unlockpt, let ptsname = Self.ptsname,
              unlock(master) == 0, ptsname(master, &name, name.count) == 0
        else {
            if master >= 0 { Glibc.close(master) }
            return nil
        }
        let descriptor = MasterDescriptor(master)
        self.master = descriptor
        let slavePath = String(cString: name)

        var environment = plan.environment
        environment["PATH"] = plan.pathOverride ?? "/usr/bin:/bin"
        environment["HOME"] = home
        environment["PS1"] = "$ "
        environment["TERM"] = "dumb"
        // The model starts a session that names no directory at the app's
        // home — this test process's, the user's own in a plain run. Here
        // that is `home`, the test's scratch one, which the shell is given
        // as `HOME` too.
        let directory = plan.workingDirectory.flatMap { $0 == AppPaths.home() ? nil : $0 } ?? home
        // `cd` first, then the program: posix_spawn's chdir action is a GNU
        // extension Swift's Glibc does not show.
        let program = arguments.map { ["exec", "/usr/bin/env", "--"] + $0.map(Self.quote) }?.joined(separator: " ")
            ?? "exec /bin/sh -i"
        let argv = ["/bin/sh", "-c", "cd -- \"$0\" && \(program)", directory]

        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // POSIX_SPAWN_SETSID: a session of its own, whose first terminal
        // — the slave opened below — becomes its controlling terminal.
        posix_spawnattr_setflags(&attributes, Int16(0x80))
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)

        var pid: pid_t = 0
        let cArguments = argv.map { strdup($0) } + [nil]
        let cEnvironment = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
        }
        guard ChildProcessSignals.posixSpawn(
            &pid, "/bin/sh", fileActions: &actions, attributes: &attributes,
            arguments: cArguments, environment: cEnvironment
        ) == 0 else {
            // `descriptor` closes the master as it goes.
            return nil
        }
        childPID = pid
        startReading(descriptor, pid: pid)
    }

    private func startReading(_ descriptor: MasterDescriptor, pid: pid_t) {
        let output = output
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 4_096)
            var ready = pollfd(fd: descriptor.value, events: Int16(POLLIN), revents: 0)
            // Polled with a timeout, so a stop is seen even when the shell's
            // descendants hold the slave open and no hangup ever comes.
            while !descriptor.isStopped {
                let polled = poll(&ready, 1, 50)
                if polled < 0, errno == EINTR { continue }
                if polled < 0 { break }
                if polled == 0 { continue }
                let count = read(descriptor.value, &buffer, buffer.count)
                if count > 0 {
                    output.append(buffer.prefix(count))
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        let exited: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !isClosed else { return }
            childPID = nil
            eventHandler?(.exited(processAlive: false))
        }
        let reaping = reaping
        Thread.detachNewThread {
            // Waited for without reaping, so the pid — and the group named
            // after it — stays this child's until `close()` cannot signal it
            // any more: it is reaped only after `exited` is set, under the
            // lock `close()` signals under.
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
            reaping.markExited()
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            DispatchQueue.main.async { MainActor.assumeIsolated { exited() } }
        }
    }

    private typealias Unlock = @convention(c) (Int32) -> Int32
    private typealias PTSName = @convention(c) (Int32, UnsafeMutablePointer<CChar>?, Int) -> Int32
    private static let unlockpt: Unlock? = dlsym(nil, "unlockpt").map { unsafeBitCast($0, to: Unlock.self) }
    private static let ptsname: PTSName? = dlsym(nil, "ptsname_r").map { unsafeBitCast($0, to: PTSName.self) }

    var foregroundPID: Int32? {
        guard childPID != nil, let master else { return nil }
        let group = tcgetpgrp(master.value)
        return group > 0 ? group : nil
    }

    var text: String { output.text }

    func focus() {}

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if let childPID {
            // `childPID` is cleared on the main queue after the waiter has
            // reaped; signalled only while the child is unreaped, so a pid
            // the system has handed on is never signalled.
            reaping.whileUnreaped {
                kill(-childPID, SIGHUP)
                kill(-childPID, SIGKILL)
            }
        }
        // Not closed here: the reader closes it, or this does, whichever
        // lets go last.
        master?.stop()
        master = nil
    }

    func clear() {}

    func sendText(_ text: String) {
        guard !isClosed, let master else { return }
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(master.value, $0.baseAddress, $0.count) }
            if written > 0 { offset += written } else if errno != EINTR { break }
        }
    }

    func sendPaste(_ text: String) { sendText(text) }
    func selectionText() -> String? { nil }

    func readVisibleText(maxLines: Int, maxColumns: Int) -> String? {
        output.text.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(maxLines).map { String($0.prefix(maxColumns)) }.joined(separator: "\n")
    }

    func exportScrollback(maxLines: Int) -> String? {
        output.text.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(maxLines).joined(separator: "\n")
    }

    func beginFind(_ needle: String) {}
    func endFind() {}
    func stepFind(forward: Bool) {}
    func findSelection() {}

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The pseudo-terminal's master, closed when the last of the surface and its
/// reader thread lets go of it — never while the other may still use it.
///
/// `close()` once closed the descriptor while the reader was between two
/// reads. Its next read then went to whatever held that number by then: the
/// lowest free one, so the next descriptor made — the `Pipe` a later test
/// read a command's output from — and it emptied that pipe, leaving the test
/// an empty stdout from a command that had succeeded.
private nonisolated final class MasterDescriptor: @unchecked Sendable {
    let value: Int32
    private let lock = NSLock()
    private var stopped = false

    init(_ value: Int32) { self.value = value }

    deinit { Glibc.close(value) }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

/// Whether the shell has exited, set by its waiter before it reaps: a
/// signal sent inside `whileUnreaped` reaches the shell's own group or
/// nothing.
private nonisolated final class ChildReaping: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false

    func markExited() {
        lock.lock()
        exited = true
        lock.unlock()
    }

    func whileUnreaped(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if !exited { body() }
    }
}

/// What the shell wrote, as plain lines: CSI and OSC sequences dropped,
/// CR LF folded to LF, a lone CR dropped.
private nonisolated final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func append(_ chunk: ArraySlice<UInt8>) {
        lock.lock()
        bytes.append(contentsOf: chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        let raw = String(decoding: bytes, as: UTF8.self)
        lock.unlock()
        var result = ""
        var scalars = raw.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            switch scalar {
            case "\u{1B}":
                guard let kind = scalars.next() else { break }
                if kind == "[" {
                    while let next = scalars.next(), !(0x40...0x7E).contains(next.value) {}
                } else if kind == "]" {
                    while let next = scalars.next(), next != "\u{07}", next != "\u{1B}" {}
                }
            case "\r", "\u{07}":
                continue
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// Makes a PTY shell for every session, with the environment the service
/// gives it — the sessions factory's job in the app.
final class PTYSurfaceFactory: PaneSurfaceFactory {
    var cliEnvironment: (TerminalSession) -> [String: String] = { _ in [:] }
    let home: String
    let temporaryDirectory: URL
    private(set) var surfaces: [UUID: PTYTerminalSurface] = [:]

    init(home: String, temporaryDirectory: URL) {
        self.home = home
        self.temporaryDirectory = temporaryDirectory
    }

    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        let plan = session.prepareLaunch(TerminalLaunchOptions(
            cliEnvironment: cliEnvironment(session), temporaryDirectory: temporaryDirectory, loginShell: "/bin/sh"
        ))
        let surface = PTYTerminalSurface(launch: plan, arguments: session.launch.commandArguments, home: home)
        surfaces[session.id] = surface
        return surface
    }

    func closeAll() {
        surfaces.values.forEach { $0.close() }
    }
}
