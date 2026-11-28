//
//  ProcessTableLinuxTests.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import TerminalCore

/// `LinuxProcessTable` against a fake `/proc` written for each test, and
/// once against the real one. The fixture is what the kernel would show,
/// field for field, including the parts a process chooses itself.
struct ProcessTableLinuxTests {
    /// A directory laid out like `/proc`, under a fresh name in the
    /// temporary directory each time. Left there for the system to clear:
    /// nothing here deletes a tree.
    private struct FakeProc {
        let root: String

        init() throws {
            root = NSTemporaryDirectory() + "proc-table-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        }

        var table: LinuxProcessTable { LinuxProcessTable(root: root) }

        func write(_ path: String, _ text: String) throws {
            let url = URL(fileURLWithPath: "\(root)/\(path)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func link(_ path: String, to target: String) throws {
            let url = URL(fileURLWithPath: "\(root)/\(path)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }

        /// `stat` with the fields the table reads set and the rest zero.
        func process(
            _ pid: pid_t, parent: pid_t, command: String, state: Character = "S", user: UInt64 = 0, system: UInt64 = 0,
            start: UInt64, residentPages: UInt64? = 10, uid: uid_t? = 1000
        ) throws {
            var fields = [String](repeating: "0", count: 50)
            fields[0] = String(state)
            fields[1] = String(parent)
            fields[11] = String(user)
            fields[12] = String(system)
            fields[19] = String(start)
            try write("\(pid)/stat", "\(pid) (\(command)) " + fields.joined(separator: " ") + "\n")
            if let residentPages { try write("\(pid)/statm", "1000 \(residentPages) 5 1 0 100 0\n") }
            if let uid {
                try write("\(pid)/status", "Name:\t\(command)\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nGid:\t1\t1\t1\t1\nThreads:\t3\n")
            }
        }
    }

    @Test func statusReadsStateParentTimesAndMemory() throws {
        let proc = try FakeProc()
        try proc.process(42, parent: 7, command: "node", state: "R", user: 120, system: 30, start: 5000, residentPages: 256)
        let status = try #require(proc.table.status(of: 42))
        #expect(status.pid == 42)
        #expect(status.parentPID == 7)
        #expect(status.state == "R")
        #expect(status.command == "node")
        #expect(status.cpuTicks == 150)
        #expect(status.startTicks == 5000)
        #expect(status.residentBytes == 256 * LinuxProcessTable.pageSize)
        #expect(status.userIDs == [1000, 1000, 1000, 1000])
        #expect(status.threadCount == 3)
        #expect(status.isOwned(by: 1000))
        #expect(!status.isOwned(by: 0))
    }

    /// A process names itself: spaces and parentheses in `comm` must not
    /// shift the fields after it.
    @Test func aCommandNameWithParenthesesDoesNotShiftTheFields() throws {
        let proc = try FakeProc()
        try proc.process(43, parent: 7, command: "a) S 1 (b", user: 1, system: 2, start: 99)
        let status = try #require(proc.table.status(of: 43))
        #expect(status.command == "a) S 1 (b")
        #expect(status.parentPID == 7)
        #expect(status.startTicks == 99)
        #expect(status.cpuTicks == 3)
    }

    /// A set-user-ID program run by the user still has its real ID: it is
    /// not owned by the user in every ID, and an unreadable `status` owns
    /// nothing.
    @Test func ownershipNeedsEveryUserID() throws {
        let proc = try FakeProc()
        try proc.process(50, parent: 1, command: "sudo", start: 1, uid: nil)
        try proc.write("50/status", "Uid:\t1000\t0\t0\t0\n")
        try proc.process(51, parent: 1, command: "gone-status", start: 1, uid: nil)
        #expect(proc.table.status(of: 50)?.isOwned(by: 1000) == false)
        #expect(proc.table.status(of: 51)?.userIDs == [])
        #expect(proc.table.status(of: 51)?.isOwned(by: 1000) == false)
    }

    @Test func aMissingOrTruncatedProcessHasNoStatus() throws {
        let proc = try FakeProc()
        try proc.write("60/stat", "60 (short) S 1 2 3\n")
        #expect(proc.table.status(of: 60) == nil)
        #expect(proc.table.status(of: 61) == nil)
        #expect(proc.table.status(of: 0) == nil)
        #expect(proc.table.status(of: -1) == nil)
    }

    @Test func childrenComeFromEveryThreadOnce() throws {
        let proc = try FakeProc()
        try proc.write("10/task/10/children", "11 12 ")
        try proc.write("10/task/13/children", "12 14\n")
        #expect(proc.table.childPIDs(of: 10) == [11, 12, 14])
        #expect(proc.table.childPIDs(of: 10, limit: 2) == [11, 12])
        #expect(proc.table.childPIDs(of: 99) == [])
    }

    /// A process with thousands of threads costs a bounded number of reads:
    /// a single-threaded one's threads are not even listed, and a
    /// many-threaded one's lists are read for the first `threadLimit`
    /// threads only, the main thread's first.
    @Test func childrenReadOnlyAsManyThreadListsAsNeeded() throws {
        let proc = try FakeProc()
        try proc.write("10/task/10/children", "11 ")
        try proc.write("10/task/13/children", "14\n")
        try proc.write("10/task/15/children", "16\n")
        // Said to have one thread: the others' lists are not looked at.
        #expect(proc.table.childPIDs(of: 10, threads: 1) == [11])
        #expect(proc.table.childPIDs(of: 10, threads: 3) == [11, 14, 16])
        #expect(proc.table.childPIDs(of: 10, threadLimit: 2) == [11, 14])
        #expect(proc.table.childPIDs(of: 10, threadLimit: 1) == [11])
        // The main thread's own list first, whatever the listing's order.
        try proc.write("20/task/5/children", "6\n")
        try proc.write("20/task/20/children", "21\n")
        #expect(proc.table.childPIDs(of: 20, threadLimit: 1) == [21])
        #expect(proc.table.childPIDs(of: 20).first == 21)
    }

    /// The children left out by the thread limit or the count limit are
    /// said to be missing: a child forked by an unread thread is not there,
    /// and a caller must not show the list as whole.
    @Test func childrenSayWhetherEveryOneWasRead() throws {
        let proc = try FakeProc()
        try proc.write("10/task/10/children", "11 ")
        try proc.write("10/task/13/children", "14\n")
        try proc.write("10/task/15/children", "16\n")
        let whole = proc.table.childPIDList(of: 10)
        #expect(whole.pids == [11, 14, 16] && whole.isComplete)
        #expect(proc.table.childPIDList(of: 10, threads: 1).isComplete, "one thread: its list is all there is")
        let twoThreads = proc.table.childPIDList(of: 10, threadLimit: 2)
        #expect(twoThreads.pids == [11, 14] && !twoThreads.isComplete, "thread 15's child went unread")
        #expect(proc.table.childPIDList(of: 10, threadLimit: 3).isComplete)
        let capped = proc.table.childPIDList(of: 10, limit: 2)
        #expect(capped.pids == [11, 14] && !capped.isComplete, "stopped with a list left")
        #expect(proc.table.childPIDList(of: 10, limit: 3).isComplete, "the limit reached on the very last child")
        let gone = proc.table.childPIDList(of: 99)
        #expect(gone.pids.isEmpty && gone.isComplete, "a process that is gone has no children")
    }

    @Test func executableAndArguments() throws {
        let proc = try FakeProc()
        try proc.link("20/exe", to: "/usr/bin/python3.10 (deleted)")
        try proc.write("20/cmdline", "python3\0-m\0http.server\0")
        #expect(proc.table.executablePath(of: 20) == "/usr/bin/python3.10")
        #expect(proc.table.arguments(of: 20) == ["python3", "-m", "http.server"])
        #expect(proc.table.executablePath(of: 21) == nil)
        #expect(proc.table.arguments(of: 21) == [])
    }

    /// codex-Q 5: a name is any bytes but NUL, and the readers decoded what
    /// was not UTF-8 with replacement characters: a shell in `bad<0xFF>` was
    /// reported in `bad\u{FFFD}` — another directory, which a Git panel
    /// could then act on — and an `ssh -F` path the same way. Such a path,
    /// or an argument vector holding such an argument, is now no answer.
    @Test func aNameThatIsNotUTF8IsRefusedNotRepaired() throws {
        let proc = try FakeProc()
        try FileManager.default.createDirectory(atPath: "\(proc.root)/40", withIntermediateDirectories: true)
        let target = Array("/work/bad".utf8) + [0xFF]
        let made = (target + [0]).map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { bytes in
            symlink(bytes.baseAddress!, "\(proc.root)/40/exe")
        }
        #expect(made == 0)
        #expect(proc.table.executablePath(of: 40) == nil)
        #expect(procLink("\(proc.root)/40/exe") == nil)

        let cmdline = Array("ssh\0-F\0cfg".utf8) + [0xFF] + Array("\0host\0".utf8)
        try Data(cmdline).write(to: URL(fileURLWithPath: "\(proc.root)/40/cmdline"))
        #expect(proc.table.arguments(of: 40) == [])
    }

    /// A target that fills the buffer cannot be told from one cut short:
    /// it is read again with a larger one, never taken as whole.
    @Test func aLinkThatFillsTheBufferIsReadAgainWhole() throws {
        let proc = try FakeProc()
        let long = "/" + String(repeating: "d", count: 19)
        try proc.link("41/cwd", to: long)
        #expect(procLink("\(proc.root)/41/cwd", startingAt: 20) == long, "exactly the buffer")
        #expect(procLink("\(proc.root)/41/cwd", startingAt: 8) == long, "twice over")
        #expect(procLink("\(proc.root)/41/cwd", startingAt: 21) == long)
        #expect(procLink("\(proc.root)/41/cwd", startingAt: 1 << 17) == nil, "past the bound, nothing")
    }

    /// An argument cut by the read's bound is dropped, not shown as whole.
    @Test func anArgumentCutByTheBoundIsDropped() throws {
        let proc = try FakeProc()
        let filler = String(repeating: "a", count: LinuxProcessTable.argumentLimit)
        try proc.write("42/cmdline", "ssh\0host\0\(filler)\0")
        #expect(proc.table.arguments(of: 42) == ["ssh", "host"])
    }

    @Test func socketsAreFoundAmongTheDescriptors() throws {
        let proc = try FakeProc()
        try proc.link("30/fd/0", to: "/dev/pts/3")
        try proc.link("30/fd/3", to: "socket:[777]")
        try proc.link("30/fd/4", to: "pipe:[778]")
        try proc.link("30/fd/5", to: "socket:[779]")
        try proc.link("30/fd/6", to: "socket:[not-a-number]")
        #expect(proc.table.socketInodes(of: 30).inodes == [777, 779])
        #expect(proc.table.socketInodes(of: 30).isComplete)
        #expect(proc.table.socketInodes(of: 31).inodes == [])
        // The lowest descriptors only, and it says the rest went unread.
        let first = proc.table.socketInodes(of: 30, limit: 2)
        #expect(first.inodes == [777] && first.examined == 2 && !first.isComplete)
        #expect(proc.table.socketInodes(of: 30).examined == 5)
        #expect(proc.table.socketInodes(of: 30, limit: 5).isComplete)
    }

    /// Only state 0A counts, from both tables; the port is the local one.
    @Test func listeningPortsComeFromBothTables() throws {
        let proc = try FakeProc()
        let header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        try proc.write("net/tcp", header
            + "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 777 1 0000000000000000 100 0 0 10 0\n"
            + "   1: 0100007F:A2C4 0100007F:1F90 01 00000000:00000000 00:00000000 00000000  1000        0 780 1 0000000000000000 20 4 30 10 -1\n")
        try proc.write("net/tcp6", header
            + "   0: 00000000000000000000000000000000:0BB8 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 779 1 0000000000000000 100 0 0 10 0\n")
        #expect(proc.table.listeningTCPPorts() == [777: 8080, 779: 3000])
        #expect(proc.table.listeningTCPPorts(among: [779, 780]) == [779: 3000])
        #expect(proc.table.listeningTCPPorts(among: []) == [:])
        #expect(proc.table.listeningTCPPortTable().isComplete)
    }

    /// A table cut at its byte limit, or one there and unreadable, may hide
    /// a listening socket: the answer says it is not whole. A table that is
    /// not there at all — no IPv6 — hides nothing.
    @Test func listeningPortsSayWhetherTheTablesWereReadWhole() throws {
        let proc = try FakeProc()
        let header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        let first = "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 777 1 0000000000000000 100 0 0 10 0\n"
        let second = "   1: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 779 1 0000000000000000 100 0 0 10 0\n"
        try proc.write("net/tcp", header + first + second)
        let whole = proc.table.listeningTCPPortTable()
        #expect(whole.ports == [777: 8080, 779: 3000] && whole.isComplete, "no tcp6 at all is complete")
        // Cut part-way through the second socket's line: it is not read,
        // and the answer says one may be missing.
        let cut = proc.table.listeningTCPPortTable(limit: header.utf8.count + first.utf8.count + 20)
        #expect(cut.ports == [777: 8080] && !cut.isComplete)
        // A table there that cannot be read.
        try FileManager.default.createDirectory(atPath: proc.root + "/net/tcp6", withIntermediateDirectories: true)
        let unreadable = proc.table.listeningTCPPortTable()
        #expect(unreadable.ports == [777: 8080, 779: 3000] && !unreadable.isComplete)
    }

    @Test func uptimeIsInClockTicks() throws {
        let proc = try FakeProc()
        try proc.write("uptime", "12.50 40.00\n")
        #expect(proc.table.uptimeTicks() == 12.5 * LinuxProcessTable.ticksPerSecond)
        #expect(try FakeProc().table.uptimeTicks() == nil)
    }

    /// The real `/proc` agrees with what this process knows of itself.
    @Test func thisProcessIsInTheRealTable() throws {
        let table = LinuxProcessTable()
        let status = try #require(table.status(of: getpid()))
        #expect(status.parentPID == getppid())
        #expect(status.isOwned(by: getuid()) == (getuid() == geteuid()))
        #expect((status.residentBytes ?? 0) > 0)
        #expect(table.executablePath(of: getpid()) == processExecutablePath(pid: getpid()))
        let uptime = try #require(table.uptimeTicks())
        #expect(Double(status.startTicks) <= uptime)
    }
}
#endif
