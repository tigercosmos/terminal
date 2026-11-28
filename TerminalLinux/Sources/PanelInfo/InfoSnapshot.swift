//
//  InfoSnapshot.swift
//  TerminalLinux
//
//  Ported from terminal/SessionInfoModel.swift (`ProcessItem`, `PortItem`,
//  `snapshot`, `listeningPorts`) at c8401e4.
//

import Foundation
import Glibc
import TerminalCore

/// Names one process for as long as it lives: a PID is reused once its
/// process is gone, a PID and the start time the kernel recorded are not.
/// What a row acts on, so a signal never reaches whatever took the PID over.
nonisolated struct ProcessIdentity: Hashable, Sendable {
    var pid: pid_t
    var startTicks: UInt64
}

/// One process under the pane's shell, as the panel lists it.
nonisolated struct InfoProcess: Equatable, Sendable {
    var identity: ProcessIdentity
    var pid: pid_t { identity.pid }
    /// What the row calls it: the executable's file name, or the kernel's
    /// short name when the executable cannot be read. Untrusted — the
    /// process picks both.
    var name: String
    /// The executable's full path; empty when the kernel does not show it.
    var executable: String
    /// The argument vector, for the tooltip. Untrusted.
    var arguments: [String]
    /// Percent of one CPU since the last poll, or over the process's life
    /// on the poll that first sees it — what `ps` reports on Linux.
    var cpu: Double
    var residentBytes: UInt64
    /// Whether every user ID of the process is the user's. Only such a
    /// process is offered a signal, and only its descriptors are read.
    var isOwned: Bool

    /// "11.8 MB", as macOS's `memoryLabel` writes it.
    var memoryLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: residentBytes), countStyle: .memory)
    }
}

/// A TCP port one of those processes — or the shell — is listening on.
nonisolated struct InfoPort: Equatable, Sendable {
    var port: Int
    var owner: ProcessIdentity
    var pid: pid_t { owner.pid }
    var processName: String
    /// Held by the shell itself, which the panel never signals.
    var isShell: Bool

    /// What Open hands the browser, as macOS's `PortItem.url`.
    var url: URL? { URL(string: "http://localhost:\(port)/") }
    /// What Copy URL copies, as macOS's `urlString`.
    var urlString: String { "http://localhost:\(port)" }
}

/// Everything the panel shows about the shell at one poll.
nonisolated struct InfoSnapshot: Equatable, Sendable {
    var shellPID: pid_t
    /// The shell's start time, so a signal can be refused for it even after
    /// its PID was reused; nil when it could not be read.
    var shellStart: UInt64?
    /// The shell's executable name (`bash`), or empty.
    var shellName: String
    var processes: [InfoProcess]
    var ports: [InfoPort]
    /// False when the poll stopped short of the whole tree (`InfoReader`'s
    /// limits, a process's threads past `threadLimit` among them): more
    /// processes may run under the shell than are listed.
    var listsEveryProcess = true
    /// False when some descriptors went unread, so a port may be missing.
    var listsEveryPort = true
    /// False when the machine's TCP tables were cut at their limit or could
    /// not be read, so a port may be missing.
    var readEveryConnection = true

    static let empty = InfoSnapshot(shellPID: 0, shellStart: nil, shellName: "", processes: [], ports: [])
}

/// What one poll leaves for the next.
nonisolated struct InfoReadState: Equatable, Sendable {
    /// CPU time seen at the last poll, per process.
    var cpuTicks: [ProcessIdentity: UInt64] = [:]
    /// `/proc/uptime` at that poll, in clock ticks: the clock start times are
    /// on, so a process's age and the interval need no other clock.
    var uptimeTicks: Double?
    /// The listening ports found in the TCP tables at the last read of
    /// them, for the sockets then held.
    var listening: ListeningPorts?
    /// What the poll cost, for tests and measurement.
    var work = InfoReadWork()
}

/// The TCP tables' answer for a set of sockets, kept between polls: the
/// tables are the whole machine's, megabytes on a busy one, and a socket's
/// port does not change.
nonisolated struct ListeningPorts: Equatable, Sendable {
    /// Every socket the shell and its processes held when the tables were
    /// read.
    var sockets: Set<UInt64>
    /// The listening ones among them, by inode.
    var ports: [UInt64: Int]
    /// Whether the tables were read whole (`listeningTCPPortTable`).
    var isComplete = true
    /// Polls since the tables were read.
    var age = 0
}

/// What one poll read.
nonisolated struct InfoReadWork: Equatable, Sendable {
    /// Processes whose `stat` was read, zombies and strays included.
    var processesExamined = 0
    /// Descriptor links read, across every process.
    var descriptorsExamined = 0
    /// Whether the TCP tables were read.
    var readTables = false
}

/// Reads an `InfoSnapshot` out of a process table — `/proc`, or a fixture in
/// a test — with no external command, where macOS runs `ps` and `lsof`.
///
/// A poll runs every two seconds while the panel is on screen, so what it
/// may cost is bounded, whatever runs under the shell — a fork bomb, a
/// thousand zombies, a server with thousands of threads or descriptors, a
/// machine with tens of thousands of connections:
/// - at most `examineLimit` processes are read, zombies included, and
///   `processLimit` listed; a zombie's (empty) children are not looked for;
/// - of a process's threads, only the main thread's children are read when
///   it has one, and at most `threadLimit` threads' otherwise — a child
///   another thread forked is then missing;
/// - at most `descriptorBudget` descriptors are read in all, at most 4096
///   of any one process;
/// - the TCP tables are read only when some process here holds a socket,
///   and then again only when the set of sockets changes or every
///   `tablesRereadInterval` polls — a socket that starts listening later is
///   found by then — and only their first `tcpTableLimit` bytes each.
/// What a limit leaves out the snapshot says (`listsEveryProcess`,
/// `listsEveryPort`, `readEveryConnection`) rather than the poll taking
/// longer.
///
/// Only the tables of Terminal's own network namespace are read: a
/// process that entered another one (`unshare --net`, a container) holds
/// sockets whose inodes are not in them, and its ports are not listed.
nonisolated struct InfoReader: Sendable {
    var table: LinuxProcessTable
    /// The user the panel runs as; a process of anyone else is listed but
    /// never read further or signalled.
    var user: uid_t
    /// How many processes one poll lists at most.
    var processLimit = 256
    /// How many processes one poll reads at most, listed or not.
    var examineLimit = 1024
    /// How many threads' children lists are read for one process.
    var threadLimit = 16
    /// How many descriptor links one poll reads at most.
    var descriptorBudget = 16384
    /// Every how many polls the TCP tables are read again for unchanged
    /// sockets.
    var tablesRereadInterval = 5
    /// How much of each TCP table is read, in a test; nil for
    /// `LinuxProcessTable`'s own bound.
    var tableLimit: Int?

    init(table: LinuxProcessTable = LinuxProcessTable(), user: uid_t = getuid()) {
        self.table = table
        self.user = user
    }

    /// The processes under `shellPID`, descendants breadth-first — the
    /// commands the user ran before the workers they spawned — and the ports
    /// those processes and the shell listen on. `previous` is what the last
    /// poll left: the CPU time this poll's percentages are measured against,
    /// and the TCP tables' last answer; the second value is this poll's, for
    /// the next.
    func read(shellPID: pid_t, previous: InfoReadState) -> (InfoSnapshot, InfoReadState) {
        guard shellPID > 1, let shell = table.status(of: shellPID) else { return (.empty, InfoReadState()) }
        let uptime = table.uptimeTicks()
        var state = InfoReadState(uptimeTicks: uptime)
        let shellName = table.executablePath(of: shellPID).map { ($0 as NSString).lastPathComponent } ?? shell.command

        var processes: [InfoProcess] = []
        var seen: Set<pid_t> = [shellPID]
        // Never longer than the processes that will be read: a child queued
        // past that would only be dropped.
        let shellChildren = table.childPIDList(
            of: shellPID, limit: examineLimit, threads: shell.threadCount, threadLimit: threadLimit
        )
        var queue = shellChildren.pids.map { (pid: $0, parent: shellPID) }
        var isQueueCut = !shellChildren.isComplete
        var index = 0
        while index < queue.count, processes.count < processLimit {
            let (pid, parent) = queue[index]
            index += 1
            guard seen.insert(pid).inserted else { continue }
            state.work.processesExamined += 1
            guard let status = table.status(of: pid),
                  // A PID listed as a child a moment ago may already belong
                  // to a process somewhere else.
                  status.parentPID == parent,
                  // A zombie has exited and waits to be reaped: no CPU, no
                  // memory, nothing a signal can reach — and no children,
                  // which went to a reaper when it exited.
                  status.state != "Z", status.state != "X"
            else { continue }
            let room = examineLimit - queue.count
            if room > 0 {
                let children = table.childPIDList(
                    of: pid, limit: room, threads: status.threadCount, threadLimit: threadLimit
                )
                isQueueCut = isQueueCut || !children.isComplete
                queue += children.pids.map { (pid: $0, parent: pid) }
            } else {
                isQueueCut = true
            }
            let identity = ProcessIdentity(pid: pid, startTicks: status.startTicks)
            state.cpuTicks[identity] = status.cpuTicks
            let executable = table.executablePath(of: pid) ?? ""
            processes.append(InfoProcess(
                identity: identity,
                name: executable.isEmpty ? status.command : (executable as NSString).lastPathComponent,
                executable: executable,
                arguments: table.arguments(of: pid),
                cpu: Self.cpuPercent(status, previous: previous, uptime: uptime),
                residentBytes: status.residentBytes ?? 0,
                isOwned: status.isOwned(by: user)
            ))
        }

        let shellIdentity = ProcessIdentity(pid: shellPID, startTicks: shell.startTicks)
        let (ports, listsEveryPort, readEveryConnection) = listeningPorts(
            owners: [(shellIdentity, shellName, shell.isOwned(by: user))] + processes.map { ($0.identity, $0.name, $0.isOwned) },
            shell: shellIdentity, previous: previous.listening, state: &state
        )
        var snapshot = InfoSnapshot(
            shellPID: shellPID, shellStart: shell.startTicks, shellName: shellName, processes: processes, ports: ports
        )
        snapshot.listsEveryProcess = index == queue.count && !isQueueCut
        snapshot.listsEveryPort = listsEveryPort
        snapshot.readEveryConnection = readEveryConnection
        return (snapshot, state)
    }

    /// The listening sockets among `owners`' descriptors, one row per port
    /// and process — the same socket shows in the IPv4 and IPv6 tables —
    /// sorted by port; whether every descriptor was read; and whether the
    /// TCP tables were read whole.
    private func listeningPorts(
        owners: [(identity: ProcessIdentity, name: String, isOwned: Bool)], shell: ProcessIdentity,
        previous: ListeningPorts?, state: inout InfoReadState
    ) -> ([InfoPort], Bool, Bool) {
        var budget = descriptorBudget
        var isComplete = true
        var held: [(owner: (identity: ProcessIdentity, name: String, isOwned: Bool), inodes: Set<UInt64>)] = []
        for owner in owners where owner.isOwned {
            guard budget > 0 else {
                isComplete = false
                break
            }
            let scan = table.socketInodes(of: owner.identity.pid, limit: min(4096, budget))
            budget -= scan.examined
            state.work.descriptorsExamined += scan.examined
            isComplete = isComplete && scan.isComplete
            if !scan.inodes.isEmpty { held.append((owner, scan.inodes)) }
        }
        let sockets = held.reduce(into: Set<UInt64>()) { $0.formUnion($1.inodes) }
        // No socket here, no reason to read the machine's tables.
        guard !sockets.isEmpty else { return ([], isComplete, true) }
        var listening: ListeningPorts
        if let previous, previous.sockets == sockets, previous.age + 1 < tablesRereadInterval {
            listening = previous
            listening.age += 1
        } else {
            let tables = table.listeningTCPPortTable(among: sockets, limit: tableLimit)
            listening = ListeningPorts(sockets: sockets, ports: tables.ports, isComplete: tables.isComplete)
            state.work.readTables = true
        }
        state.listening = listening

        var ports: [InfoPort] = []
        var seen: Set<String> = []
        for (owner, inodes) in held {
            for inode in inodes {
                guard let port = listening.ports[inode], seen.insert("\(owner.identity.pid):\(port)").inserted else { continue }
                ports.append(InfoPort(port: port, owner: owner.identity, processName: owner.name, isShell: owner.identity == shell))
            }
        }
        return (ports.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }, isComplete, listening.isComplete)
    }

    /// Percent of one CPU: since the last poll for a process it saw, else
    /// over the process's whole life.
    static func cpuPercent(_ status: LinuxProcessStatus, previous: InfoReadState, uptime: Double?) -> Double {
        guard let uptime else { return 0 }
        let identity = ProcessIdentity(pid: status.pid, startTicks: status.startTicks)
        if let before = previous.cpuTicks[identity], let then = previous.uptimeTicks, uptime > then,
           status.cpuTicks >= before {
            return Double(status.cpuTicks - before) / (uptime - then) * 100
        }
        let age = uptime - Double(status.startTicks)
        return age > 0 ? Double(status.cpuTicks) / age * 100 : 0
    }
}
