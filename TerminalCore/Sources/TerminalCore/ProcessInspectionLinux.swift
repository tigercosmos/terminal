//
//  ProcessInspectionLinux.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc

// Linux counterparts of the libproc and sysctl readers in
// ProcessWorkingDirectory.swift, ProcessOpenFiles.swift, and RemoteShell.swift,
// read from /proc. Each keeps its Darwin twin's contract — nil or empty for a
// process that is gone or not ours — so callers need no platform branches.
// /proc answers for same-user processes, which is every process Terminal
// spawns, just as libproc does.

/// A process's current working directory, read from kernel metadata.
///
/// A backend that reports OSC 7 tells Terminal where the shell thinks it is, which
/// is authoritative and free. This is the fallback while a backend is waiting
/// for its first report, and the backstop for shells with no OSC 7 integration.
public func processWorkingDirectory(pid: pid_t) -> String? {
    guard pid > 0, let path = procLink("/proc/\(pid)/cwd") else { return nil }
    // A directory removed from under the shell is reported with this suffix;
    // there is nowhere to open a panel or a new pane, so treat it as unknown.
    return path.hasSuffix(deletedSuffix) ? nil : path
}

/// The executable a process is running, from kernel metadata.
///
/// Agent recognition reads this rather than tab titles or shell command text,
/// both of which are user-controlled terminal output. The kernel's link is
/// used rather than `argv[0]`, which the process controls.
public nonisolated func processExecutablePath(pid: pid_t) -> String? {
    guard pid > 0, let path = procLink("/proc/\(pid)/exe") else { return nil }
    // An executable replaced on disk while it runs — a package upgrade under
    // a long-lived ssh or agent — is still the program the process is
    // running, and recognition only looks at its name.
    return path.hasSuffix(deletedSuffix) ? String(path.dropLast(deletedSuffix.count)) : path
}

/// A process's argument vector, from kernel metadata.
///
/// `/proc/<pid>/cmdline` is the arguments, each NUL-terminated. It is empty
/// for a zombie, which has no arguments left to report.
///
/// The companion to ``processExecutablePath(pid:)`` for script-backed CLIs:
/// the kernel reports `node` or `python` as their image, while argv still
/// names the script the shell launched.
///
/// Nil when any argument is not UTF-8: a repaired one is another file — an
/// `ssh -F` or `-i` path read as a different name — and leaving it out
/// would move every later argument into its place.
public nonisolated func processArguments(pid: pid_t) -> [String]? {
    guard pid > 0,
          let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline"),
          !data.isEmpty
    else { return nil }
    var pieces = data.split(separator: 0, omittingEmptySubsequences: false)
    // The final NUL terminates the last argument rather than starting another.
    if data.last == 0 { pieces.removeLast() }
    let arguments = pieces.compactMap(exactText)
    return arguments.isEmpty || arguments.count != pieces.count ? nil : arguments
}

/// Paths of the regular files a process has open, from kernel metadata.
///
/// Each entry of `/proc/<pid>/fd` is a link to what the descriptor holds;
/// `stat` through the link reports the type of the open file itself.
/// Directories, ttys, pipes, and sockets are skipped: callers look for files
/// an agent holds open for the life of a session, and a terminal's own tty
/// would only be noise. Empty when the table cannot be read, including when
/// the process has exited.
public nonisolated func processOpenFilePaths(pid: pid_t) -> [String] {
    guard pid > 0 else { return [] }
    let directory = "/proc/\(pid)/fd"
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
        return []
    }

    // A runaway process can hold tens of thousands of descriptors. The files
    // a caller is after are opened early, so a cap loses nothing real and
    // bounds the per-descriptor syscalls below.
    let descriptors = names.compactMap { Int32($0) }.sorted().prefix(4096)
    var paths: [String] = []
    for descriptor in descriptors {
        let link = "\(directory)/\(descriptor)"
        var status = stat()
        guard stat(link, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              let path = procLink(link),
              // Sockets, pipes, and anonymous inodes read `socket:[…]` and the
              // like; an unlinked file's old name may already be another file.
              path.hasPrefix("/"), !path.hasSuffix(deletedSuffix)
        else { continue }
        paths.append(path)
    }
    return paths
}

/// When a process started, from kernel metadata.
///
/// Pairs with a timestamp another program recorded: a Codex thread created
/// before its TUI was launched cannot be that TUI's conversation. The kernel
/// keeps the start in clock ticks since boot, so it is placed on the wall
/// clock through the boot clock rather than through `btime`, which has only
/// whole seconds. Same-user processes only; nil once the process has exited.
public nonisolated func processStartDate(pid: pid_t) -> Date? {
    guard pid > 0, let fields = procStatFields(pid: pid),
          fields.count > 19, let ticks = Double(fields[19])
    else { return nil }
    let ticksPerSecond = Double(sysconf(Int32(_SC_CLK_TCK)))
    var boot = timespec()
    guard ticksPerSecond > 0, clock_gettime(CLOCK_BOOTTIME, &boot) == 0 else { return nil }
    let sinceBoot = Double(boot.tv_sec) + Double(boot.tv_nsec) / 1_000_000_000
    return Date(timeIntervalSinceNow: -(sinceBoot - ticks / ticksPerSecond))
}

/// When a process started, as the kernel keeps it: clock ticks since boot,
/// field 22 of `/proc/<pid>/stat`. Together with the PID this names one
/// process — a PID is reused, a PID and its start time are not — so a caller
/// that recorded both can tell the process it meant from whatever took the
/// PID after it. One small read, where `LinuxProcessTable.status(of:)` makes
/// three. Nil once the process has exited.
public nonisolated func processStartTicks(pid: pid_t) -> UInt64? {
    guard pid > 0, let fields = procStatFields(pid: pid), fields.count > 19 else { return nil }
    return UInt64(fields[19])
}

/// The parent of a process, from kernel metadata. Same-user processes only;
/// nil once the process has exited, and for init itself.
public nonisolated func processParentPID(pid: pid_t) -> pid_t? {
    guard pid > 1, let fields = procStatFields(pid: pid), fields.count > 1,
          let parent = pid_t(fields[1])
    else { return nil }
    return parent > 0 ? parent : nil
}

/// Direct children of a process, at most 64, from kernel metadata — the
/// Linux side of the libproc `proc_listchildpids` reader the macOS app keeps
/// beside its agent monitor. Codex's npm launcher is a node process running
/// the native binary as its child, and Terminal recognizes the launcher; the
/// files naming a thread may be held by either.
///
/// The kernel lists children per thread, in `/proc/<pid>/task/<tid>/children`
/// (a child belongs to the thread that forked it), so every thread's list is
/// read. Same-user processes only; empty once the process has exited.
public nonisolated func processChildPIDs(pid: pid_t) -> [pid_t] {
    guard pid > 0,
          let tasks = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task")
    else { return [] }
    var children: [pid_t] = []
    // Thread ids in numeric order, so the main thread's children — the
    // usual case — come first and the order is stable between reads.
    for task in tasks.compactMap({ pid_t($0) }).sorted() {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/task/\(task)/children", encoding: .utf8)
        else { continue }
        for field in text.split(separator: " ") {
            guard let child = pid_t(field.trimmingCharacters(in: .whitespacesAndNewlines)), child > 0,
                  !children.contains(child) else { continue }
            children.append(child)
            if children.count == 64 { return children }
        }
    }
    return children
}

/// The local and foreign ports of every established TCP connection a process
/// holds, the Linux side of `RemoteShell.swift`'s reader.
///
/// The descriptor table names each socket by inode; the process's own view of
/// the TCP tables in `/proc/<pid>/net` carries the state and both ends of the
/// connection for that inode. Ports there are already in host order.
///
/// Bounded, since a pane in ssh asks every few seconds: the first 4096
/// descriptors, as `processOpenFilePaths` reads, and the first
/// `tcpTableLimit` bytes of each table — tens of thousands of connections. A
/// connection past that is not found, and the panels fall back to the login
/// directory, as on a host that cannot say.
nonisolated func establishedTCPPorts(pid: pid_t) -> [SSHConnectionPorts] {
    let directory = "/proc/\(pid)/fd"
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
        return []
    }
    var inodes: Set<Substring> = []
    for name in names.compactMap({ Int32($0) }).sorted().prefix(4096) {
        guard let link = procLink("\(directory)/\(name)"),
              link.hasPrefix("socket:["), link.hasSuffix("]")
        else { continue }
        inodes.insert(Substring(link.dropFirst("socket:[".count).dropLast()))
    }
    guard !inodes.isEmpty else { return [] }

    var ports: [SSHConnectionPorts] = []
    for table in ["tcp", "tcp6"] {
        guard var text = procFileText("/proc/\(pid)/net/\(table)", limit: tcpTableLimit) else { continue }
        // A table cut at the limit ends part-way through a line.
        if text.utf8.count >= tcpTableLimit, let lastLine = text.lastIndex(of: "\n") {
            text = String(text[..<lastLine])
        }
        // sl local_address rem_address st tx_queue:rx_queue tr:tm->when
        // retrnsmt uid timeout inode …, with addresses written `ADDRESS:PORT`
        // in hex and state 01 meaning established.
        for line in text.split(separator: "\n").dropFirst() {
            let columns = line.split(separator: " ", omittingEmptySubsequences: true)
            guard columns.count > 9, columns[3] == "01", inodes.contains(columns[9]),
                  let client = hexPort(columns[1]), let server = hexPort(columns[2]),
                  client > 0, server > 0
            else { continue }
            let connection = SSHConnectionPorts(client: client, server: server)
            // ssh holds the same socket on more than one descriptor; asking the
            // host about a connection twice would answer the same thing twice.
            if !ports.contains(connection) { ports.append(connection) }
        }
    }
    return ports
}

/// How much of each of `/proc/<pid>/net/tcp` and `tcp6` is read: at about
/// 150 bytes a line, some 28,000 connections.
nonisolated let tcpTableLimit = 4 << 20

/// When a process started, for comparing its age against a process on another
/// machine — an age is the same number on both sides of a clock difference,
/// which a timestamp is not.
nonisolated func processStartTime(pid: pid_t) -> Date? {
    processStartDate(pid: pid)
}

/// Where an ssh process was started and with which agent — its working
/// directory and its `SSH_AUTH_SOCK` — for running Terminal's own ssh the
/// same way (`RemoteShellDestination.workingDirectory`).
///
/// Only for a process of this user, and only that one variable of its
/// environment: `/proc/<pid>/environ` is the environment it was started
/// with, which the kernel shows its owner, and the rest of it is none of
/// Terminal's business. The directory is nil when it could not be read.
///
/// The agent is never nil, so the app's own agent is never what Terminal's
/// connection falls back to: it is the pane's ssh's socket, or the empty
/// string — no agent at all — when that ssh had none, or when its
/// environment could not be read or did not name a usable path. An agent
/// is a grant of every key in it; only the one the pane itself was using is
/// passed on.
nonisolated func processSSHLaunchContext(pid: pid_t) -> (workingDirectory: String?, agentSocket: String) {
    guard pid > 0, LinuxProcessTable().status(of: pid)?.isOwned(by: geteuid()) == true else { return (nil, "") }
    var directory = procLink("/proc/\(pid)/cwd")
    // Gone, or not a name this process can spell back exactly (`procLink`
    // has already refused one that is not UTF-8).
    if directory?.hasSuffix(deletedSuffix) == true || directory?.hasPrefix("/") != true
        || directory?.contains("\u{FFFD}") == true {
        directory = nil
    }
    guard let environment = procFileBytes("/proc/\(pid)/environ", limit: environmentLimit),
          environment.count < environmentLimit
    else { return (directory, "") }
    let prefix = Array("SSH_AUTH_SOCK=".utf8)
    // Each variable decoded on its own and only exactly: a socket path
    // that is not UTF-8 is not one Terminal can name back.
    let socket = environment.split(separator: 0).first { $0.starts(with: prefix) }
        .flatMap { exactText($0.dropFirst(prefix.count)) }
    // An agent socket is a path; anything else is not passed on.
    guard let socket else { return (directory, "") }
    let isPath = socket.hasPrefix("/") && !socket.contains("\u{FFFD}")
        && !socket.unicodeScalars.contains { $0.properties.generalCategory == .control }
    return (directory, isPath ? socket : "")
}

/// The most of a process's environment read: far past any real one.
private nonisolated let environmentLimit = 256 << 10

// MARK: - A process table

/// One process as `/proc` describes it at the moment it was read: what the
/// Info panel lists for each process under a pane's shell, the Linux side of
/// the `ps -o pid,ppid,stat,pcpu,rss,comm` row the macOS panel parses.
public nonisolated struct LinuxProcessStatus: Equatable, Sendable {
    public var pid: pid_t
    public var parentPID: pid_t
    /// The state letter of proc(5): `R`, `S`, `D`, `T`, `Z` (a zombie,
    /// exited and waiting to be reaped), …
    public var state: Character
    /// The kernel's short name for the process (`comm`, at most 15 bytes),
    /// which the process sets itself: untrusted.
    public var command: String
    /// When the process started, in clock ticks since boot. Together with
    /// the PID this names one process: a PID is reused, a PID and its start
    /// time are not.
    public var startTicks: UInt64
    /// CPU time spent so far, user and system, in clock ticks.
    public var cpuTicks: UInt64
    /// Resident memory, in bytes; nil when `statm` could not be read.
    public var residentBytes: UInt64?
    /// Real, effective, saved and file-system user IDs, from `status`; empty
    /// when they could not be read.
    public var userIDs: [uid_t]
    /// How many threads the process has, from `status`; nil when it could
    /// not be read. One means `childPIDs` need not list the threads.
    public var threadCount: Int?

    public init(
        pid: pid_t, parentPID: pid_t, state: Character, command: String, startTicks: UInt64, cpuTicks: UInt64,
        residentBytes: UInt64?, userIDs: [uid_t], threadCount: Int? = nil
    ) {
        self.pid = pid
        self.parentPID = parentPID
        self.state = state
        self.command = command
        self.startTicks = startTicks
        self.cpuTicks = cpuTicks
        self.residentBytes = residentBytes
        self.userIDs = userIDs
        self.threadCount = threadCount
    }

    /// Whether every user ID of the process is `user`: a process of that
    /// user that is not running set-user-ID as someone else.
    public func isOwned(by user: uid_t) -> Bool {
        !userIDs.isEmpty && userIDs.allSatisfy { $0 == user }
    }
}

/// The process table under a `/proc` mount, read from the directory `root`
/// rather than from `/proc` itself so a test can hand it a fixture tree.
///
/// Everything here races with processes exiting and PIDs being reused: each
/// method answers for the moment it read, nil or empty for a process that is
/// gone, and a caller that acts on a process re-reads `status(of:)` and
/// compares the start time first. Anything the kernel refuses to show — the
/// descriptors of another user's process — is skipped silently, as for a
/// process that has exited.
public nonisolated struct LinuxProcessTable: Sendable {
    public let root: String

    public init(root: String = "/proc") {
        self.root = root
    }

    /// The kernel's clock tick, which `startTicks`, `cpuTicks` and
    /// `uptimeTicks` count in.
    public static var ticksPerSecond: Double {
        let ticks = Double(sysconf(Int32(_SC_CLK_TCK)))
        return ticks > 0 ? ticks : 100
    }

    /// How much of a command line `arguments(of:)` reads: enough for any
    /// tooltip, and a bound on what a process can make every poll read.
    public static let argumentLimit = 64 << 10

    /// The size of a page, which `statm` counts in.
    public static var pageSize: UInt64 {
        let size = sysconf(Int32(_SC_PAGESIZE))
        return size > 0 ? UInt64(size) : 4096
    }

    /// What `/proc/<pid>/stat`, `statm` and `status` say about `pid`; nil
    /// when the process is gone or its `stat` does not parse.
    public func status(of pid: pid_t) -> LinuxProcessStatus? {
        guard pid > 0, let text = procFileText("\(root)/\(pid)/stat"),
              let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close
        else { return nil }
        let fields = text[text.index(after: close)...].split(separator: " ")
        // The state is field 3 of proc(5), the parent 4, utime and stime 14
        // and 15, the start time 22.
        guard fields.count > 19, let state = fields[0].first, let parent = pid_t(fields[1]),
              let user = UInt64(fields[11]), let system = UInt64(fields[12]),
              let start = UInt64(fields[19])
        else { return nil }
        let resident = procFileText("\(root)/\(pid)/statm")
            .flatMap { $0.split(separator: " ").dropFirst().first }
            .flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .map { $0 * Self.pageSize }
        let details = statusDetails(of: pid)
        return LinuxProcessStatus(
            pid: pid, parentPID: parent, state: state,
            command: String(text[text.index(after: open)..<close]),
            startTicks: start, cpuTicks: user + system, residentBytes: resident, userIDs: details.userIDs,
            threadCount: details.threadCount
        )
    }

    /// The executable `pid` is running, from its `exe` link; nil for another
    /// user's process, whose link the kernel does not show.
    public func executablePath(of pid: pid_t) -> String? {
        guard pid > 0, let path = procLink("\(root)/\(pid)/exe") else { return nil }
        return path.hasSuffix(deletedSuffix) ? String(path.dropLast(deletedSuffix.count)) : path
    }

    /// The argument vector of `pid`, its first `argumentLimit` bytes; empty
    /// for a zombie, or when it is gone — and when any argument is not
    /// UTF-8, which repaired would name another file and left out would
    /// move the later ones into its place (``processArguments(pid:)``).
    public func arguments(of pid: pid_t) -> [String] {
        guard pid > 0, let bytes = procFileBytes("\(root)/\(pid)/cmdline", limit: Self.argumentLimit), !bytes.isEmpty
        else { return [] }
        var pieces = bytes.split(separator: 0, omittingEmptySubsequences: false)
        // The final NUL terminates the last argument rather than starting
        // another; a read cut at the limit ends inside one, which is dropped
        // rather than shown as though it were whole.
        if bytes.last == 0 || bytes.count >= Self.argumentLimit { pieces.removeLast() }
        let arguments = pieces.compactMap(exactText)
        return arguments.count == pieces.count ? arguments : []
    }

    /// The direct children of `pid`, from its threads' `children` lists —
    /// the main thread's first, then the kernel's order — at most `limit`.
    ///
    /// A child is listed under the thread that forked it, so a process that
    /// forks from other threads needs theirs read too; but a process can
    /// have thousands of threads, and each list is a file. `threads` is the
    /// process's thread count when the caller has it (`status(of:)`): one
    /// means only the main thread's list is read, with no listing of the
    /// threads at all. Otherwise at most `threadLimit` threads' lists are
    /// read, the main thread's among them.
    public func childPIDs(of pid: pid_t, limit: Int = 4096, threads: Int? = nil, threadLimit: Int = 64) -> [pid_t] {
        childPIDList(of: pid, limit: limit, threads: threads, threadLimit: threadLimit).pids
    }

    /// `childPIDs`, and whether they are every child: false when threads
    /// past `threadLimit` went unread — a child one of them forked is then
    /// missing — or the list stopped at `limit` with more left to read. A
    /// caller that shows the list says so rather than presenting it as
    /// whole. A process that is gone has no children, and that is complete.
    public func childPIDList(
        of pid: pid_t, limit: Int = 4096, threads: Int? = nil, threadLimit: Int = 64
    ) -> (pids: [pid_t], isComplete: Bool) {
        guard pid > 0 else { return ([], true) }
        var tasks: [pid_t] = [pid]
        var isComplete = true
        if threads != 1 {
            guard let listed = try? FileManager.default.contentsOfDirectory(atPath: "\(root)/\(pid)/task")
            else { return ([], true) }
            // In numeric order, so the threads read are the same ones from
            // poll to poll; sorting costs no syscalls.
            let others = listed.compactMap { pid_t($0) }.filter { $0 != pid }.sorted()
            let read = max(0, threadLimit - 1)
            tasks += others.prefix(read)
            isComplete = others.count <= read
        }
        var children: [pid_t] = []
        var seen: Set<pid_t> = []
        for (position, task) in tasks.enumerated() {
            guard let text = procFileText("\(root)/\(pid)/task/\(task)/children") else { continue }
            let fields = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
            for (index, field) in fields.enumerated() {
                guard let child = pid_t(field), child > 0, seen.insert(child).inserted else { continue }
                children.append(child)
                if children.count == limit {
                    // Anything left — in this list or another thread's —
                    // may be one more child.
                    let isLast = index == fields.count - 1 && position == tasks.count - 1
                    return (children, isComplete && isLast)
                }
            }
        }
        return (children, isComplete)
    }

    /// The inodes of the sockets `pid` holds, from its descriptor table: the
    /// lowest `limit` descriptors, how many were looked at (a link read
    /// each), and whether those were all of them. Empty, and complete, for
    /// another user's process, whose table the kernel refuses.
    public func socketInodes(of pid: pid_t, limit: Int = 4096) -> (inodes: Set<UInt64>, examined: Int, isComplete: Bool) {
        let directory = "\(root)/\(pid)/fd"
        guard pid > 0, let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return ([], 0, true) }
        var inodes: Set<UInt64> = []
        // The same bound as `processOpenFilePaths` by default: a runaway
        // process's descriptors would otherwise cost a syscall each on
        // every poll.
        let descriptors = names.compactMap { Int32($0) }
        let examined = descriptors.sorted().prefix(max(0, limit))
        for name in examined {
            guard let link = procLink("\(directory)/\(name)"), link.hasPrefix("socket:["), link.hasSuffix("]"),
                  let inode = UInt64(link.dropFirst("socket:[".count).dropLast())
            else { continue }
            inodes.insert(inode)
        }
        return (inodes, examined.count, descriptors.count <= limit)
    }

    /// Every TCP socket listening on this machine, IPv4 and IPv6, as its
    /// inode and local port, from `net/tcp` and `net/tcp6` — or only those
    /// among `inodes`, which spares building a map of the whole machine's.
    public func listeningTCPPorts(among inodes: Set<UInt64>? = nil) -> [UInt64: Int] {
        listeningTCPPortTable(among: inodes).ports
    }

    /// `listeningTCPPorts`, and whether the tables were read whole: false
    /// when one was cut at `limit` bytes — `tcpTableLimit` when nil, as
    /// everywhere but a test — or is there and could not be read, so a
    /// listening socket may be missing from the answer. A table that is not
    /// there at all — `tcp6` with IPv6 off — lists nothing, and that is
    /// complete.
    public func listeningTCPPortTable(
        among inodes: Set<UInt64>? = nil, limit: Int? = nil
    ) -> (ports: [UInt64: Int], isComplete: Bool) {
        let limit = limit ?? tcpTableLimit
        var ports: [UInt64: Int] = [:]
        var isComplete = true
        for table in ["tcp", "tcp6"] {
            let path = "\(root)/net/\(table)"
            guard var bytes = procFileBytes(path, limit: limit) else {
                if access(path, F_OK) == 0 { isComplete = false }
                continue
            }
            // A table cut at the limit ends part-way through a line.
            if bytes.count >= limit {
                isComplete = false
                if let lastLine = bytes.lastIndex(of: UInt8(ascii: "\n")) { bytes.removeSubrange(lastLine...) }
            }
            Self.addListeningPorts(in: bytes, among: inodes, to: &ports)
        }
        return (ports, isComplete)
    }

    /// The listening sockets one TCP table lists, read straight from its
    /// bytes: a busy machine's tables run to megabytes, and splitting every
    /// line into strings cost more than reading them.
    ///
    /// Each line after the header is `sl local_address rem_address st …
    /// inode …`, fields apart by spaces, with state 0A meaning listening and
    /// addresses written `ADDRESS:PORT` in hex.
    private static func addListeningPorts(in bytes: [UInt8], among inodes: Set<UInt64>?, to ports: inout [UInt64: Int]) {
        let newline = UInt8(ascii: "\n"), space = UInt8(ascii: " ")
        var lineStart = (bytes.firstIndex(of: newline) ?? bytes.count) + 1
        var fields: [Range<Int>] = []
        fields.reserveCapacity(10)
        while lineStart < bytes.count {
            let lineEnd = bytes[lineStart...].firstIndex(of: newline) ?? bytes.count
            defer { lineStart = lineEnd + 1 }
            // Fields 1 (the local address), 3 (the state) and 9 (the inode).
            fields.removeAll(keepingCapacity: true)
            var position = lineStart
            while position < lineEnd, fields.count < 10 {
                while position < lineEnd, bytes[position] == space { position += 1 }
                let start = position
                while position < lineEnd, bytes[position] != space { position += 1 }
                if start < position { fields.append(start..<position) }
            }
            guard fields.count == 10, bytes[fields[3]].elementsEqual("0A".utf8),
                  let inode = UInt64(String(decoding: bytes[fields[9]], as: UTF8.self)), inode > 0,
                  inodes?.contains(inode) ?? true,
                  let colon = bytes[fields[1]].lastIndex(of: UInt8(ascii: ":")),
                  let port = Int(String(decoding: bytes[(colon + 1)..<fields[1].upperBound], as: UTF8.self), radix: 16),
                  port > 0
            else { continue }
            ports[inode] = port
        }
    }

    /// How long the machine has been up, in clock ticks — the clock
    /// `startTicks` is on — from `uptime`.
    public func uptimeTicks() -> Double? {
        guard let text = procFileText("\(root)/uptime"), let first = text.split(separator: " ").first,
              let seconds = Double(first)
        else { return nil }
        return seconds * Self.ticksPerSecond
    }

    /// The user IDs and the thread count `status` lists, read in one go.
    private func statusDetails(of pid: pid_t) -> (userIDs: [uid_t], threadCount: Int?) {
        guard let text = procFileText("\(root)/\(pid)/status") else { return ([], nil) }
        var userIDs: [uid_t] = []
        var threadCount: Int?
        func values(_ line: Substring) -> [Substring] {
            Array(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst())
        }
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Uid:") {
                let ids = values(line).compactMap { uid_t($0) }
                userIDs = ids.count == 4 ? ids : []
            } else if line.hasPrefix("Threads:") {
                threadCount = values(line).first.flatMap { Int($0) }
            }
        }
        return (userIDs, threadCount)
    }
}

// MARK: - /proc

/// What the kernel appends to a link whose target has been unlinked.
private nonisolated let deletedSuffix = " (deleted)"

/// The target of one of the kernel's magic links under /proc, exactly as the
/// kernel has it, or nil.
///
/// `readlink` truncates rather than fails at the buffer's size, so a result
/// that fills the buffer cannot be told from one cut short: the buffer is
/// doubled and the link read again, up to a bound past any path the kernel
/// writes. And a name is any bytes but NUL: one that is not UTF-8 is
/// refused rather than repaired, since `bad\u{FFFD}` is another directory
/// than `bad<0xFF>` — one the Git panel could then act on.
/// `startingAt` is the first buffer's size, for tests.
nonisolated func procLink(_ path: String, startingAt firstSize: Int = Int(PATH_MAX)) -> String? {
    var size = firstSize
    while size <= procLinkLimit {
        var buffer = [CChar](repeating: 0, count: size)
        let length = readlink(path, &buffer, buffer.count)
        guard length > 0 else { return nil }
        if length < buffer.count { return exactText(buffer.prefix(length).map { UInt8(bitPattern: $0) }) }
        size *= 2
    }
    return nil
}

/// The longest link target `procLink` reads.
private nonisolated let procLinkLimit = 1 << 16

/// `bytes` as text when they are UTF-8, exactly; nil otherwise. For what
/// names a file or is handed to a program — a path, an argument — where a
/// replacement character would make it name something else.
private nonisolated func exactText(_ bytes: some Collection<UInt8>) -> String? {
    String(validating: bytes, as: UTF8.self)
}

/// The fields of `/proc/<pid>/stat` after the command name, so index 0 is the
/// state (field 3 in proc(5)), 1 the parent (field 4), and 19 the start time
/// (field 22).
///
/// The command name sits in parentheses and is whatever the process called
/// itself, spaces and parentheses included, so the split starts after the
/// last `)` rather than at the first space.
private nonisolated func procStatFields(pid: pid_t) -> [Substring]? {
    guard let text = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
          let close = text.lastIndex(of: ")")
    else { return nil }
    return text[text.index(after: close)...].split(separator: " ")
}

/// The whole of a `/proc` file, read until the kernel says there is no more.
///
/// Not `String(contentsOfFile:)`: a `/proc` file reports a size of zero, and
/// Foundation on Linux then reads a single page. The TCP tables run to many
/// pages on a busy machine, and a connection past the first was simply not
/// there — the panels then could not tell which shell on the far side was
/// the terminal's.
///
/// `limit` stops the read once that many bytes are in.
private nonisolated func procFileText(_ path: String, limit: Int = .max) -> String? {
    procFileBytes(path, limit: limit).map { String(decoding: $0, as: UTF8.self) }
}

/// The whole of a `/proc` file as bytes, as `procFileText` reads it.
private nonisolated func procFileBytes(_ path: String, limit: Int = .max) -> [UInt8]? {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var bytes: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while bytes.count < limit {
        let count = read(descriptor, &buffer, min(buffer.count, limit - bytes.count))
        if count > 0 {
            bytes.append(contentsOf: buffer.prefix(count))
        } else if count == 0 {
            break
        } else if errno != EINTR {
            return nil
        }
    }
    return bytes
}

/// The port of a `/proc/net/tcp` address, written `ADDRESS:PORT` in hex.
private nonisolated func hexPort(_ address: Substring) -> Int? {
    guard let colon = address.lastIndex(of: ":") else { return nil }
    return Int(address[address.index(after: colon)...], radix: 16)
}
#endif
