//
//  InfoLogicTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelInfo

/// What the panel reads out of `/proc` and what it lets a signal reach,
/// against fixture trees and, for the signal, one real process. Needs no
/// display.
@Suite struct InfoLogicTests {
    // MARK: - The process tree

    /// A shell with a `sleep`, a `node` with a `python` worker, a zombie,
    /// and a set-user-ID `sudo`.
    private func tree() throws -> FakeProc {
        let proc = try FakeProc()
        try proc.process(100, parent: 1, command: "bash", executable: "/usr/bin/bash", children: [101, 102, 104, 105])
        try proc.process(101, parent: 100, command: "sleep", executable: "/usr/bin/sleep", arguments: ["sleep", "300"])
        try proc.process(102, parent: 100, command: "node", executable: "/usr/bin/node", arguments: ["node", "server.js"], children: [103])
        try proc.process(103, parent: 102, command: "python3", executable: "/usr/bin/python3.10")
        try proc.process(104, parent: 100, command: "defunct", state: "Z")
        try proc.process(105, parent: 100, command: "sudo", uid: 0)
        return proc
    }

    @Test func descendantsComeBreadthFirstWithoutZombies() throws {
        let (snapshot, _) = try tree().reader().read(shellPID: 100, previous: InfoReadState())
        #expect(snapshot.shellPID == 100)
        #expect(snapshot.shellName == "bash")
        #expect(snapshot.processes.map(\.pid) == [101, 102, 105, 103])
        #expect(snapshot.processes.map(\.name) == ["sleep", "node", "sudo", "python3.10"])
        #expect(snapshot.processes.first?.arguments == ["sleep", "300"])
        #expect(snapshot.processes.first?.executable == "/usr/bin/sleep")
        #expect(snapshot.processes.map(\.isOwned) == [true, true, false, true])
        #expect(snapshot.processes.first?.residentBytes == 256 * LinuxProcessTable.pageSize)
    }

    /// Another user's executable link is hidden: the kernel's short name
    /// stands in.
    @Test func aProcessWithNoReadableExecutableIsNamedByTheKernel() throws {
        let (snapshot, _) = try tree().reader().read(shellPID: 100, previous: InfoReadState())
        let sudo = try #require(snapshot.processes.first { $0.pid == 105 })
        #expect(sudo.name == "sudo")
        #expect(sudo.executable == "")
    }

    /// A PID the shell listed as a child a moment ago that now has another
    /// parent is someone else's process.
    @Test func aChildThatMovedToAnotherParentIsLeftOut() throws {
        let proc = try FakeProc()
        try proc.process(100, parent: 1, command: "bash", children: [101, 102])
        try proc.process(101, parent: 100, command: "sleep")
        try proc.process(102, parent: 555, command: "reused")
        let (snapshot, _) = proc.reader().read(shellPID: 100, previous: InfoReadState())
        #expect(snapshot.processes.map(\.pid) == [101])
    }

    /// A loop in the children lists — a fixture's, or PID reuse mid-read —
    /// ends, and a runaway tree stops at the limit.
    @Test func theWalkEndsOnALoopAndAtTheLimit() throws {
        let proc = try FakeProc()
        try proc.process(100, parent: 1, command: "bash", children: [101])
        try proc.process(101, parent: 100, command: "a", children: [100, 102])
        try proc.process(102, parent: 101, command: "b", children: [101])
        var reader = proc.reader()
        #expect(reader.read(shellPID: 100, previous: InfoReadState()).0.processes.map(\.pid) == [101, 102])
        reader.processLimit = 1
        #expect(reader.read(shellPID: 100, previous: InfoReadState()).0.processes.map(\.pid) == [101])
    }

    @Test func noShellReadsNothing() throws {
        let proc = try FakeProc()
        #expect(proc.reader().read(shellPID: 100, previous: InfoReadState()).0 == .empty)
        #expect(proc.reader().read(shellPID: 1, previous: InfoReadState()).0 == .empty)
        #expect(proc.reader().read(shellPID: 0, previous: InfoReadState()).0 == .empty)
    }

    // MARK: - CPU

    /// The first poll that sees a process reports its lifetime average, as
    /// `ps` does; later polls the share since the last one.
    @Test func cpuIsMeasuredBetweenPolls() throws {
        let proc = try FakeProc()
        let ticks = LinuxProcessTable.ticksPerSecond
        try proc.uptime(seconds: 100)
        try proc.process(100, parent: 1, command: "bash", children: [101])
        // Started at 90 s, 5 s of CPU since: 50 %.
        try proc.process(101, parent: 100, command: "spin", cpuTicks: UInt64(5 * ticks), start: UInt64(90 * ticks))
        let reader = proc.reader()
        let (first, samples) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(abs((first.processes.first?.cpu ?? 0) - 50) < 0.5)

        // Two seconds later, two more seconds of CPU: 100 %.
        try proc.uptime(seconds: 102)
        try proc.process(101, parent: 100, command: "spin", cpuTicks: UInt64(7 * ticks), start: UInt64(90 * ticks))
        let (second, _) = reader.read(shellPID: 100, previous: samples)
        #expect(abs((second.processes.first?.cpu ?? 0) - 100) < 0.5)

        // The PID reused by a process started later is measured afresh.
        try proc.process(101, parent: 100, command: "spin", cpuTicks: UInt64(1 * ticks), start: UInt64(101 * ticks))
        let (reused, _) = reader.read(shellPID: 100, previous: samples)
        #expect(abs((reused.processes.first?.cpu ?? 0) - 100) < 0.5)
        #expect(reused.processes.first?.identity.startTicks == UInt64(101 * ticks))
    }

    // MARK: - Ports

    /// Listening sockets among the descriptors of the shell and its
    /// processes, once per port and process, sorted by port; a connected
    /// socket, another user's process and a socket nobody here holds are
    /// not listed.
    @Test func portsComeFromTheListeningSocketsOfTheTree() throws {
        let proc = try tree()
        try proc.socket(102, fd: 3, inode: 777)
        try proc.socket(102, fd: 4, inode: 778)
        try proc.socket(102, fd: 5, inode: 781)
        try proc.socket(100, fd: 7, inode: 779)
        try proc.socket(105, fd: 3, inode: 780)
        try proc.tcp([(777, 8080, "0A"), (781, 4000, "01"), (780, 22, "0A"), (999, 5432, "0A")], v6: [(778, 8080, "0A"), (779, 3000, "0A")])
        let (snapshot, _) = proc.reader().read(shellPID: 100, previous: InfoReadState())
        #expect(snapshot.ports.map(\.port) == [3000, 8080])
        #expect(snapshot.ports.map(\.pid) == [100, 102])
        #expect(snapshot.ports.map(\.isShell) == [true, false])
        #expect(snapshot.ports.map(\.processName) == ["bash", "node"])
        #expect(snapshot.ports.last?.urlString == "http://localhost:8080")
        #expect(snapshot.ports.last?.url == URL(string: "http://localhost:8080/"))
    }

    // MARK: - What a poll costs

    /// A thousand zombies under the shell, and a process with a runaway
    /// children list: the poll reads at most `examineLimit` processes, never
    /// looks for a zombie's children, and says the list is cut short.
    @Test func aPollReadsABoundedNumberOfProcesses() throws {
        let proc = try FakeProc()
        let zombies = (1000..<2000).map { pid_t($0) }
        try proc.process(100, parent: 1, command: "bash", children: [101] + zombies)
        try proc.process(101, parent: 100, command: "sleep")
        for pid in zombies.prefix(60) {
            // A zombie's list is empty in the kernel; this one is not, and
            // must not be read.
            try proc.process(pid, parent: 100, command: "defunct", state: "Z", children: [9000 + pid])
            try proc.process(9000 + pid, parent: pid, command: "orphan")
        }
        var reader = proc.reader()
        reader.examineLimit = 50
        let (snapshot, state) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(snapshot.processes.map(\.pid) == [101])
        #expect(state.work.processesExamined == 50)
        #expect(!snapshot.listsEveryProcess)

        // A small tree is read whole, and says so.
        let (small, _) = try tree().reader().read(shellPID: 100, previous: InfoReadState())
        #expect(small.listsEveryProcess && small.listsEveryPort)
        // So is one stopped by the listing limit, which says it is not.
        var listing = try tree().reader()
        listing.processLimit = 2
        #expect(!listing.read(shellPID: 100, previous: InfoReadState()).0.listsEveryProcess)
    }

    /// A single-threaded process's threads are not listed: only the main
    /// thread's children are read. With many threads, only the first
    /// `threadLimit`'s.
    @Test func threadsAreReadOnlyAsFarAsTheyCanHaveChildren() throws {
        let proc = try FakeProc()
        try proc.process(100, parent: 1, command: "bash", children: [101, 102], threads: 1)
        try proc.process(101, parent: 100, command: "single", threads: 1)
        try proc.write("101/task/150/children", "151")
        try proc.process(151, parent: 101, command: "ghost")
        try proc.process(102, parent: 100, command: "server", threads: 40)
        for thread in 103..<140 { try proc.write("102/task/\(thread)/children", "\(thread + 1000)") }
        for child in 1103..<1140 { try proc.process(pid_t(child), parent: 102, command: "worker") }
        var reader = proc.reader()
        reader.threadLimit = 4
        let (snapshot, _) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(snapshot.processes.map(\.pid) == [101, 102, 1103, 1104, 1105])
        // The workers forked by threads past the limit are missing, and the
        // list says it is cut short — not that it is the whole tree.
        #expect(!snapshot.listsEveryProcess)
        reader.threadLimit = 64
        let (whole, _) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(whole.processes.count == 2 + 37 && whole.listsEveryProcess)
    }

    /// The machine's TCP tables cut at their limit: a listening socket past
    /// the cut is missing, and the snapshot says a port may be — though
    /// every descriptor was read.
    @Test func aTCPTableCutShortSaysPortsMayBeMissing() throws {
        let proc = try tree()
        try proc.socket(102, fd: 3, inode: 777)
        try proc.socket(102, fd: 4, inode: 778)
        try proc.tcp([(777, 8080, "0A"), (778, 3000, "0A")])
        var reader = proc.reader()
        let (whole, _) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(whole.ports.map(\.port) == [3000, 8080] && whole.readEveryConnection && whole.listsEveryPort)

        // The header and the first socket's line, and a little of the next.
        let table = try String(contentsOfFile: proc.root + "/net/tcp", encoding: .utf8)
        let lines = table.split(separator: "\n", omittingEmptySubsequences: false)
        reader.tableLimit = lines[0].utf8.count + lines[1].utf8.count + 2 + 20
        let (cut, state) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(cut.ports.map(\.port) == [8080])
        #expect(!cut.readEveryConnection && cut.listsEveryPort)
        // Kept with the tables' answer between polls, the cut is still said.
        let (cached, again) = reader.read(shellPID: 100, previous: state)
        #expect(!again.work.readTables && !cached.readEveryConnection)
    }

    /// The descriptors read are capped across the whole poll, and a port
    /// past the cap is said to be possibly missing rather than read.
    @Test func descriptorsAreReadWithinABudget() throws {
        let proc = try tree()
        for fd in 0..<10 {
            try proc.socket(101, fd: fd, inode: UInt64(500 + fd))
            try proc.socket(102, fd: fd, inode: UInt64(600 + fd))
        }
        try proc.tcp([(500, 8000, "0A"), (609, 9000, "0A")])
        var reader = proc.reader()
        reader.descriptorBudget = 15
        let (snapshot, state) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(state.work.descriptorsExamined == 15)
        #expect(snapshot.ports.map(\.port) == [8000])
        #expect(!snapshot.listsEveryPort)
        reader.descriptorBudget = 100
        let (whole, _) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(whole.ports.map(\.port) == [8000, 9000] && whole.listsEveryPort)
    }

    /// The machine's TCP tables are read only when some process here holds
    /// a socket, again only when the sockets change, and otherwise every
    /// `tablesRereadInterval` polls — when a socket that was not listening
    /// yet is found.
    @Test func theTCPTablesAreReadOnlyWhenTheyCanAnswerSomethingNew() throws {
        let proc = try tree()
        try proc.tcp([(777, 8080, "0A"), (778, 3000, "07")])
        var reader = proc.reader()
        reader.tablesRereadInterval = 3
        var (snapshot, state) = reader.read(shellPID: 100, previous: InfoReadState())
        #expect(!state.work.readTables && snapshot.ports.isEmpty, "no socket, no tables")

        try proc.socket(102, fd: 3, inode: 777)
        try proc.socket(102, fd: 4, inode: 778)
        (snapshot, state) = reader.read(shellPID: 100, previous: state)
        #expect(state.work.readTables && snapshot.ports.map(\.port) == [8080])

        // The second socket starts listening; the sockets are the same.
        try proc.tcp([(777, 8080, "0A"), (778, 3000, "0A")])
        (snapshot, state) = reader.read(shellPID: 100, previous: state)
        #expect(!state.work.readTables && snapshot.ports.map(\.port) == [8080])
        (snapshot, state) = reader.read(shellPID: 100, previous: state)
        #expect(!state.work.readTables)
        (snapshot, state) = reader.read(shellPID: 100, previous: state)
        #expect(state.work.readTables && snapshot.ports.map(\.port) == [3000, 8080], "read again on the third poll")

        // A new socket is looked up at once.
        try proc.socket(101, fd: 5, inode: 790)
        try proc.tcp([(777, 8080, "0A"), (778, 3000, "0A"), (790, 5173, "0A")])
        (snapshot, state) = reader.read(shellPID: 100, previous: state)
        #expect(state.work.readTables && snapshot.ports.map(\.port) == [3000, 5173, 8080])
    }

    // MARK: - Signals

    /// A stand-in for the kernel's pidfd calls: a descriptor per open, and
    /// every signal it was asked to send.
    private final class FakeKernel: @unchecked Sendable {
        var opened: [pid_t] = []
        var sent: [Int32] = []
        var alive = true
        var openFails = false
        /// What a failing open, or the liveness probe, sets `errno` to.
        var openError = ESRCH
        var probeError: Int32?

        func signaller(_ proc: FakeProc, user: uid_t = 1000) -> ProcessSignaller {
            var signaller = ProcessSignaller(table: proc.table, user: user)
            signaller.open = { pid in
                if self.openFails {
                    errno = self.openError
                    return -1
                }
                self.opened.append(pid)
                return 40
            }
            signaller.send = { _, signal in
                guard self.alive else {
                    errno = ESRCH
                    return -1
                }
                if signal == 0, let error = self.probeError {
                    errno = error
                    return -1
                }
                self.sent.append(signal)
                return 0
            }
            signaller.close = { _ in }
            return signaller
        }
    }

    @Test func aSignalReachesTheProcessTheRowShowed() throws {
        let proc = try tree()
        let kernel = FakeKernel()
        let result = kernel.signaller(proc).signal(ProcessIdentity(pid: 101, startTicks: 100), SIGTERM, sparing: 100)
        #expect(refusal(result) == nil)
        #expect(kernel.opened == [101])
        // Alive after the check, then the signal.
        #expect(kernel.sent == [0, SIGTERM])
    }

    @Test func aSignalIsRefusedForInitTheShellAndOtherUsers() throws {
        let proc = try tree()
        let kernel = FakeKernel()
        let signaller = kernel.signaller(proc)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 1, startTicks: 100), SIGTERM, sparing: 100)) == .notOffered)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 0, startTicks: 100), SIGTERM, sparing: 100)) == .notOffered)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: -1, startTicks: 100), SIGTERM, sparing: 100)) == .notOffered)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 100, startTicks: 100), SIGTERM, sparing: 100)) == .notOffered)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 105, startTicks: 100), SIGTERM, sparing: 100)) == .notOwned)
        #expect(kernel.sent.isEmpty)
    }

    /// The PID now names a process started at another time, or a zombie,
    /// or the pidfd's process died after the check: nothing is sent.
    @Test func aSignalIsRefusedForAReusedPIDAZombieOrAProcessThatDied() throws {
        let proc = try tree()
        let kernel = FakeKernel()
        let signaller = kernel.signaller(proc)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 101, startTicks: 99), SIGKILL, sparing: 100)) == .gone)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 104, startTicks: 100), SIGKILL, sparing: 100)) == .gone)
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 199, startTicks: 100), SIGKILL, sparing: 100)) == .gone)
        #expect(kernel.sent.isEmpty)
        kernel.alive = false
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 101, startTicks: 100), SIGKILL, sparing: 100)) == .gone)
        kernel.alive = true
        kernel.openFails = true
        #expect(refusal(signaller.signal(ProcessIdentity(pid: 101, startTicks: 100), SIGKILL, sparing: 100)) == .gone)
        #expect(kernel.sent.isEmpty)
    }

    /// A kernel without pidfds, a process out of descriptors, a filter that
    /// refuses the probe: the process may be running, so the refusal keeps
    /// the call and its `errno` rather than saying it exited.
    @Test func aFailedCallIsNotTakenForAnExit() throws {
        let proc = try tree()
        let kernel = FakeKernel()
        let signaller = kernel.signaller(proc)
        let target = ProcessIdentity(pid: 101, startTicks: 100)
        kernel.openFails = true
        for error in [ENOSYS, EMFILE, EPERM] {
            kernel.openError = error
            #expect(refusal(signaller.signal(target, SIGTERM, sparing: 100)) == .failed(.hold, error))
        }
        kernel.openFails = false
        kernel.probeError = EPERM
        #expect(refusal(signaller.signal(target, SIGTERM, sparing: 100)) == .failed(.probe, EPERM))
        #expect(kernel.sent.isEmpty, "no signal without the probe")
        #expect(InfoText.signalFailed("sleep", at: .hold, reason: "Function not implemented")
            == "Terminal could not get hold of sleep to signal it: Function not implemented")
        #expect(InfoText.signalFailed("sleep", at: .probe, reason: "Operation not permitted")
            == "Terminal could not check that sleep is still running: Operation not permitted")
    }

    /// Against the real kernel: a `sleep` this test started ends when
    /// signalled, and is left running while the start time does not match.
    @Test func theRealKernelEndsOnlyTheProcessTheRowShowed() throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.runWithDefaultSignals()
        defer { if sleep.isRunning { kill(sleep.processIdentifier, SIGKILL) } }
        let pid = sleep.processIdentifier
        let table = LinuxProcessTable()
        let status = try #require(table.status(of: pid))
        let signaller = ProcessSignaller(table: table, user: getuid())

        let stale = ProcessIdentity(pid: pid, startTicks: status.startTicks + 1)
        #expect(refusal(signaller.signal(stale, SIGTERM, sparing: getpid())) == .gone)
        #expect(sleep.isRunning)

        // SIGKILL here, not Terminate's SIGTERM: a test runner may block
        // SIGTERM, and a blocked mask is inherited across exec.
        let current = ProcessIdentity(pid: pid, startTicks: status.startTicks)
        #expect(refusal(signaller.signal(current, SIGKILL, sparing: getpid())) == nil)
        sleep.waitUntilExit()
        #expect(sleep.terminationReason == .uncaughtSignal && sleep.terminationStatus == SIGKILL)
    }

    // MARK: - The command

    /// Shift+Alt+I toggles the panel, the Mac's ⇧⌘I, and Ctrl+Shift+I beside it; the
    /// menu and the palette offer it once the panel is registered.
    @Test func theToggleTakesItsKey() throws {
        let command = try #require(Command.named(.toggleInfoPanel))
        #expect(command.accelerators == ["<Shift><Alt>i", "<Control><Shift>i"])
    }

    // MARK: - The editor

    /// `code` is found on an absolute `PATH` entry only, and only as an
    /// executable file.
    @Test func theEditorIsLookedUpOnAbsolutePathEntriesOnly() throws {
        let proc = try FakeProc()
        let bin = proc.root + "/bin"
        try proc.write("bin/code", "#!/bin/sh\n")
        try proc.write("plain/code", "not executable\n")
        try FileManager.default.createDirectory(atPath: proc.root + "/dir/code", withIntermediateDirectories: true)
        chmod(bin + "/code", 0o755)
        #expect(InfoPanel.executable(named: "code", onPath: "\(proc.root)/plain:\(proc.root)/dir:\(bin)") == bin + "/code")
        #expect(InfoPanel.executable(named: "code", onPath: "\(proc.root)/plain:\(proc.root)/dir") == nil)
        #expect(InfoPanel.executable(named: "code", onPath: "bin:.") == nil)
        #expect(InfoPanel.executable(named: "code", onPath: nil) == nil)
    }
}

/// The refusal of a signal, or nil when it was sent.
private func refusal(_ result: Result<Void, SignalRefusal>) -> SignalRefusal? {
    if case .failure(let refusal) = result { return refusal }
    return nil
}
