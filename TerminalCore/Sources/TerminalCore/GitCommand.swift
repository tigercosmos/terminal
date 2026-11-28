//
//  GitCommand.swift
//  TerminalCore
//

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Foundation

/// A directory Git runs in, together with the machine it is on.
///
/// The panels ask Git the same questions whether the repository is on this Mac
/// or on the host a terminal has ssh'd into — only where the command runs
/// differs. Carrying the two together is what keeps a remote path from ever
/// reaching a local `git`, which would answer about whatever happens to sit at
/// that path here.
public nonisolated struct GitDirectory: Equatable, Hashable, Sendable {
    /// Absolute path on whichever machine ``remote`` names. Empty while a
    /// panel has not resolved one yet, and `.` for a host that could not say
    /// where its terminal is — an ssh command lands in the login directory,
    /// which is the same place the file tree roots at.
    public let path: String

    /// The ssh connection the directory sits behind, or nil for this Mac.
    public let remote: RemoteShellDestination?

    public init(_ path: String, on remote: RemoteShellDestination? = nil) {
        self.path = path
        self.remote = remote
    }

    public var isLocal: Bool { remote == nil }

    /// The host the directory is on, when it is not this machine.
    public var host: String? { remote?.host }

    /// Another directory on the same machine.
    public func directory(_ path: String) -> GitDirectory {
        GitDirectory(path, on: remote)
    }

    /// A repository-relative path resolved against this directory. Still a
    /// path on ``remote``'s machine, so it is only ever handed back to Git or
    /// to ssh — never to `FileManager`.
    public func appending(_ relativePath: String) -> String {
        (path as NSString).appendingPathComponent(relativePath)
    }

    /// The `host:/path` shape scp uses, so a remote path shown in the
    /// interface can never be read as a local one.
    public var displayPath: String {
        guard let host else { return path }
        return path == "." || path.isEmpty ? host : "\(host):\(path)"
    }
}

/// Runs Git for the panels, on this Mac or on the host a terminal is ssh'd
/// into.
///
/// Every Git read and every Git action in the app goes through here, so the
/// untrusted-repository discipline below is applied once rather than at each
/// call site, and so a remote repository is inspected under exactly the rules
/// a local one is.
public nonisolated enum GitCommand {
    /// Config that neutralizes the two settings a repository can use to make
    /// Git execute a command on Terminal's behalf. `core.fsmonitor` runs on any
    /// index refresh — including the `status` Terminal issues the moment a
    /// project directory is opened — so a downloaded repository, or one an
    /// agent has written `.git/config` in, would otherwise get code execution
    /// with no user action at all. `core.hooksPath` is disabled for the same
    /// reason: `status` can write the index and fire `post-index-change`.
    ///
    /// Hooks are a legitimate part of an *explicit* Git action, so
    /// `allowingRepositoryHooks` re-enables them for the commands the operation
    /// runners execute. `core.fsmonitor` stays off everywhere: it is only a
    /// performance hint, and Terminal never needs it.
    private static let untrustedConfig = ["-c", "core.fsmonitor="]
    private static let noHooksConfig = ["-c", "core.hooksPath=/dev/null"]

    /// What a caller gets instead of Git's answer when the directory is one
    /// the user has put out of Terminal's reach. Git's own fatal status, so a
    /// panel reads it as a command that failed and shows the reason, rather
    /// than as a directory that turned out not to be a repository.
    public static let accessDeniedStatus: Int32 = 128

    /// The environment every Git invocation runs under. `GIT_TERMINAL_PROMPT`
    /// makes a credential prompt fail rather than hang behind the app, and the
    /// pinned locale is what makes Git's diagnostics safe to match on.
    private static let environment = [
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_TERMINAL_PROMPT": "0",
        "LC_ALL": "C",
    ]

    /// Sets that environment inside the `sh` the remote command already runs
    /// in, then becomes the Git process. The assignments cannot be sent as a
    /// bare command prefix: the remote login shell may be csh or fish, where
    /// `NAME=value command` is not an assignment.
    private static let remoteEnvironmentScript = environment
        .sorted { $0.key < $1.key }
        .map { "\($0.key)=\($0.value)" }
        .joined(separator: " ") + " exec \"$@\""

    /// Runs Git and hands back its decoded output.
    public static func run(
        _ args: [String], in directory: GitDirectory,
        allowingRepositoryHooks: Bool = false,
        timeout: TimeInterval? = nil
    ) -> (status: Int32, stdout: String, stderr: String) {
        let result = runData(
            args, in: directory, allowingRepositoryHooks: allowingRepositoryHooks,
            timeout: timeout
        )
        // Undecodable output is treated as no output rather than repaired: a
        // replacement character would silently become part of a path. Output
        // made of records — a status, a file list — is read through
        // `records(_:separatedBy:)` instead, so one undecodable file name costs
        // only its own record rather than the whole answer.
        return (
            result.status,
            String(data: result.stdout, encoding: .utf8) ?? "",
            result.stderr
        )
    }

    /// One record of Git's output — a NUL-delimited field, or a line —
    /// decoded on its own.
    public nonisolated struct Record: Equatable, Sendable {
        /// The record as text. When it is not ``isExact`` every byte that was
        /// not UTF-8 has become U+FFFD, which leaves the ASCII markers Git
        /// writes (a status letter, `# branch.oid`) readable and is good for
        /// nothing else: a path is only ever read from ``exact``.
        public let text: String
        /// Whether the bytes were valid UTF-8, so ``text`` is exactly them.
        public let isExact: Bool

        /// The text, or nil when the record did not decode. A file name holding
        /// a byte that is not UTF-8 — legal on Linux, where a name is any bytes
        /// but NUL and `/` — cannot be named back to Git or the file system
        /// through a repaired string, so it is left out rather than shown as a
        /// different file.
        public var exact: String? { isExact ? text : nil }

        public init(_ bytes: some Collection<UInt8>) {
            if let decoded = String(validating: bytes, as: UTF8.self) {
                text = decoded
                isExact = true
            } else {
                text = String(decoding: bytes, as: UTF8.self)
                isExact = false
            }
        }
    }

    /// `output` split at every `separator` byte, each piece decoded on its own,
    /// empty pieces included — the framing of `-z` output depends on them.
    public static func records(_ output: Data, separatedBy separator: UInt8 = 0) -> [Record] {
        output.split(separator: separator, omittingEmptySubsequences: false).map(Record.init)
    }

    /// The pieces of newline- or NUL-delimited `output` that decoded, empty
    /// ones dropped: a list of names, where an undecodable one is left out.
    public static func names(_ output: Data, separatedBy separator: UInt8 = 0x0A) -> [String] {
        records(output, separatedBy: separator).compactMap(\.exact).filter { !$0.isEmpty }
    }

    /// Runs Git and hands back its original bytes.
    ///
    /// Diff blobs need these rather than decoded text, so invalid UTF-8 and
    /// embedded NULs cannot be mistaken for an empty text file. `maxBytes`
    /// caps what is retained, keeping one byte past the ceiling so a payload
    /// sitting exactly on it can be told from one that runs over.
    ///
    /// `timeout` bounds the command wherever it runs. A command on another
    /// machine always has one: ``remoteTimeout`` when the caller gave none.
    public static func runData(
        _ args: [String], in directory: GitDirectory,
        allowingRepositoryHooks: Bool = false,
        maxBytes: Int? = nil, input: Data? = nil,
        timeout: TimeInterval? = nil
    ) -> (status: Int32, stdout: Data, stderr: String) {
        let arguments = untrustedConfig
            + (allowingRepositoryHooks ? [] : noHooksConfig)
            + args
        guard let remote = directory.remote else {
            return runLocal(
                arguments, in: directory.path,
                maxBytes: maxBytes, input: input, timeout: timeout
            )
        }
        // `-C` rather than a remote `cd`: it is Git's own way of naming the
        // directory to work in, and it fails loudly on a path that is gone
        // instead of running the command somewhere else.
        let result = RemoteFileService.execute(
            script: remoteEnvironmentScript,
            arguments: ["git", "-C", directory.path] + arguments,
            maxBytes: maxBytes,
            input: input,
            timeout: timeout ?? remoteTimeout,
            on: remote
        )
        // Everything the far side wrote is remote-influenced text on its way
        // into the interface — a repository's own hook can write to stderr
        // during a push, and so can a login banner.
        return (result.status, result.stdout, RemoteFileService.sanitized(result.stderr))
    }

    /// The deadline a command on another machine runs under when its caller
    /// set none. `ConnectTimeout` bounds only the dial: once the connection
    /// — or the control master it rides — is up, a host whose Git or
    /// filesystem has stopped answering holds the worker, and the ssh
    /// process, for as long as the connection lasts, and every later refresh
    /// adds another. Everything Terminal runs on another machine is a read —
    /// a remote repository is shown, never changed — so no command there has
    /// a reason to take longer than this.
    public static let remoteTimeout: TimeInterval = 60

    /// Which of `names` exist directly inside `directory`.
    ///
    /// Used to read the markers Git leaves in a repository's own directory for
    /// an interrupted rebase or merge, which no plumbing command reports.
    /// `timeout` bounds the round trip to a remote directory, and defaults to
    /// ``remoteTimeout``; a local one is a few `stat`s.
    public static func existingNames(
        _ names: [String], in directory: GitDirectory, timeout: TimeInterval? = nil
    ) -> Set<String> {
        guard let remote = directory.remote else {
            guard !ProtectedDirectories.denies(directory.path) else { return [] }
            let fm = FileManager.default
            return Set(names.filter { fm.fileExists(atPath: directory.appending($0)) })
        }
        let result = RemoteFileService.execute(
            script: existsScript, arguments: [directory.path] + names,
            timeout: timeout ?? remoteTimeout, on: remote
        )
        guard result.status == 0 else { return [] }
        // NUL-terminated because the caller compares against names it supplied
        // and nothing else may be read out of the answer.
        let reported = Set(
            result.stdout
                .split(separator: 0, omittingEmptySubsequences: true)
                .map { String(decoding: $0, as: UTF8.self) }
        )
        return Set(names.filter(reported.contains))
    }

    /// Reports which of `$2`, `$3`, … exist inside `$1`, NUL-terminated.
    /// `exit 0` because a final test that fails would otherwise be the
    /// script's own status and read as a failed connection.
    private static let existsScript = """
        dir=$1; shift; \
        for name in "$@"; do \
        [ -e "$dir/$name" ] && printf "%s\\0" "$name"; \
        done; exit 0
        """

    // MARK: - Local execution

    /// Runs Git on this machine, draining stdout and stderr concurrently.
    /// Reading either pipe only after the process exits can deadlock when the
    /// other fills, and a status listing can fill one.
    ///
    /// `timeout` bounds the wait. Without one, a Git that never returns — a
    /// disconnected volume, a credential helper waiting on a prompt, a corrupt
    /// repository — leaves the panel that asked spinning for the rest of the
    /// session.
    private static func runLocal(
        _ arguments: [String], in path: String, maxBytes: Int?, input: Data?,
        timeout: TimeInterval?
    ) -> (status: Int32, stdout: Data, stderr: String) {
        // Git reads whatever directory it runs in, and macOS bills that read
        // to Terminal — the app spawned it. Refusing before the spawn is what
        // keeps the panels' polling from raising a privacy prompt every tick
        // for a terminal that has cd'd into a guarded folder.
        guard !ProtectedDirectories.denies(path) else {
            return (accessDeniedStatus, Data(), ProtectedDirectories.refusalMessage)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: path, isDirectory: true)
        var processEnvironment = ProcessInfo.processInfo.environment
        for (key, value) in environment { processEnvironment[key] = value }
        process.environment = processEnvironment

        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        let processExited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in processExited.signal() }

        do {
            try process.runWithDefaultSignals()
        } catch {
            return (-1, Data(), error.localizedDescription)
        }
        // On Linux, Foundation hears of the exit only once every helper Git
        // left behind has exited too; see ChildProcessExitLinux.swift.
        #if os(Linux)
        let child = ChildProcessExit(process, signalling: processExited)
        #else
        let child = process
        #endif
        if let input {
            // Written on another queue: a buffer larger than the pipe blocks
            // until Git drains it, and Git will not drain it while nothing is
            // reading its output.
            DispatchQueue.global(qos: .userInitiated).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }

        let outData = PipeData()
        let errData = PipeData()
        let readers = DispatchGroup()
        let stopReading = ReadStop()
        // Dedicated threads, not the global pool. Several panes can be in here
        // at once from Swift's cooperative executor — restored diff tabs all
        // loading at launch — and each one blocks below until its pipes reach
        // EOF. Handing the drains back to a pool those blocked callers are
        // themselves occupying is how every one of them ends up waiting on a
        // reader that never gets a thread. Matching the caller's quality of
        // service keeps a background refresh from running at a user-initiated
        // priority, and vice versa.
        let readerQualityOfService = Thread.current.qualityOfService
        readers.enter()
        let stdoutReader = Thread {
            outData.value = drain(stdout.fileHandleForReading, retaining: maxBytes, until: stopReading)
            readers.leave()
        }
        stdoutReader.qualityOfService = readerQualityOfService
        stdoutReader.start()
        readers.enter()
        let stderrReader = Thread {
            errData.value = drain(stderr.fileHandleForReading, retaining: nil, until: stopReading)
            readers.leave()
        }
        stderrReader.qualityOfService = readerQualityOfService
        stderrReader.start()

        var timedOut = false
        if let timeout {
            timedOut = processExited.wait(timeout: .now() + timeout) == .timedOut
            if timedOut {
                if child.isRunning { signal(process, SIGTERM) }
                if processExited.wait(timeout: .now() + 1) == .timedOut {
                    // Git can launch a helper that ignores SIGTERM — a
                    // credential prompt is the usual one. It is our child, so
                    // force it down rather than wait forever for pipe EOF.
                    if child.isRunning { signal(process, SIGKILL) }
                    child.waitUntilExit()
                }
            }
        } else {
            child.waitUntilExit()
        }
        stopReading.gitExited()
        // Git has exited, so everything it wrote is already in the pipes. EOF
        // is another matter: a helper Git started — a transport, a credential
        // helper, a partial clone's object fetch — inherits both pipes and
        // can hold them open long after Git is gone, killed or not. Waiting
        // for that EOF is what let a timeout run past its deadline for as
        // long as the helper lived. So the readers get a moment to take what
        // is there and are then stopped, and our ends of the pipes closed:
        // a helper still writing gets EPIPE instead of a full pipe nobody
        // will ever drain. A raised stop is the end of a reader's wait
        // whatever the pipe is doing (see `drain`), so this wait is short.
        if readers.wait(timeout: .now() + readerGrace) == .timedOut {
            stopReading.raise()
            readers.wait()
        }
        try? stdout.fileHandleForReading.close()
        try? stderr.fileHandleForReading.close()

        var errorOutput = String(data: errData.value, encoding: .utf8) ?? ""
        if timedOut {
            if !errorOutput.isEmpty, !errorOutput.hasSuffix("\n") { errorOutput += "\n" }
            errorOutput += String(localized: "Git did not respond in time.", bundle: .module)
            return (timedOutStatus, outData.value, errorOutput)
        }
        return (child.terminationStatus, outData.value, errorOutput)
    }

    /// Exit status standing for "we stopped waiting". Not one Git can return:
    /// its own codes are positive, and -1 already means the process could not
    /// be started at all.
    public static let timedOutStatus: Int32 = -2

    /// How long the pipe readers may go on after Git itself has exited.
    private static let readerGrace: TimeInterval = 1

    /// How much more each pipe may give once Git has exited. Everything Git
    /// wrote is in the pipe by then — a full pipe blocks the writer — and a
    /// pipe holds 64 KiB unless resized, a megabyte at most; whatever comes
    /// past that is a helper Git left behind, which `yes`-like can write
    /// hundreds of megabytes in the grace period alone.
    static let afterExitBudget = 1 << 20

    /// Ends Git with `signal` — and, where it leads a process group of its
    /// own, everything else in that group: an alias's shell, a credential
    /// helper, a transport, which would otherwise outlive the command they
    /// served and go on holding or filling its pipes. Foundation on Linux
    /// starts every child as the leader of a new group in the same session;
    /// on Darwin the child shares the app's group, and only the child is
    /// signalled, as before. Never group 0, 1 or the app's own: the group
    /// is Git's PID, and only one that Git itself leads.
    ///
    /// Only while Git has not been reaped, so its PID — and the group named
    /// after it — cannot have been handed to anything else. One rule with
    /// `RemoteFileService`, which ends ssh the same way:
    /// ``ChildProcessSignals/end(_:with:)``.
    private static func signal(_ process: Process, _ signal: Int32) {
        ChildProcessSignals.end(process, with: signal)
    }

    /// Drains `handle` to EOF, keeping at most `limit` bytes plus one.
    /// Everything past that is read and dropped: the index can change between
    /// a `cat-file -s` size check and this read while an agent is working,
    /// and a Git process nobody reads from blocks.
    ///
    /// Waits in `poll` rather than in `read`, a tenth of a second at a time,
    /// so that `stop` is noticed: a `read` blocked on a pipe that a helper
    /// holds open would otherwise never return. Once Git has exited, at most
    /// ``afterExitBudget`` more is taken. Once `stop` is raised, one more read
    /// takes what the pipe holds and the drain returns — whether or not more
    /// is waiting: a helper that goes on writing can keep the pipe ready,
    /// and a drain that waited for a quiet moment waited on the helper.
    private static func drain(_ handle: FileHandle, retaining limit: Int?, until stop: ReadStop) -> Data {
        let descriptor = handle.fileDescriptor
        var kept = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var afterExit = 0
        while true {
            let stopping = stop.isRaised
            let exited = stopping || stop.hasGitExited
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&request, 1, stopping ? 0 : 100)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                if stopping { break }
                continue
            }
            // Ready means data or EOF, so this read does not wait.
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                let room = limit.map { max(0, $0 + 1 - kept.count) } ?? count
                kept.append(contentsOf: buffer.prefix(min(count, room)))
                if exited {
                    afterExit += count
                    if afterExit > afterExitBudget { break }
                }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                break
            }
            if stopping { break }
        }
        return kept
    }

    private final class PipeData: @unchecked Sendable {
        var value = Data()
    }

    /// Tells the pipe readers that Git has exited, and then to stop waiting
    /// for EOF. Set from the thread running Git, read from the readers'.
    private final class ReadStop: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        private var exited = false

        var isRaised: Bool {
            lock.lock()
            defer { lock.unlock() }
            return raised
        }

        var hasGitExited: Bool {
            lock.lock()
            defer { lock.unlock() }
            return exited
        }

        func gitExited() {
            lock.lock()
            exited = true
            lock.unlock()
        }

        func raise() {
            lock.lock()
            raised = true
            lock.unlock()
        }
    }
}

/// Where a terminal is on the host it has ssh'd into, once the host has been
/// asked.
///
/// Two ways of knowing, and one way of not: the remote shell reported the
/// directory itself, or the host was asked which of its processes belongs to
/// this connection, or neither worked and the panels are left looking wherever
/// an ssh command happens to land.
public nonisolated enum RemoteRoot: Equatable, Hashable, Sendable {
    /// The directory the terminal is really in.
    case located(String)

    /// Nowhere in particular: wherever an ssh command lands.
    case loginDirectory
}

extension RemoteRoot {
    /// Where a terminal inside ssh actually is, asked of the host itself.
    ///
    /// `report` is what the remote shell said through OSC 7, if it said
    /// anything: most shells never do, since the integration that emits it
    /// ships switched off unless a particular terminal is recognized.
    /// `connection` describes the terminal's own ssh process, which is what
    /// lets the question be asked anyway.
    ///
    /// Returns nil when the host could not be reached at all, which is not the
    /// same as a host that answered and could not say — the caller keeps what
    /// it had rather than moving the panels.
    ///
    /// Runs off the main actor — every branch is a round trip.
    public nonisolated static func locate(
        report: (host: String, path: String)?,
        connection: SSHConnection?,
        on destination: RemoteShellDestination
    ) -> RemoteRoot? {
        // Held to what the `/proc` answer is held to: a relative path or one
        // with control characters is no directory to run Git in, so such a
        // report is passed over as though the shell had said nothing.
        if let report, isUsablePath(report.path) {
            // A report has to be placed before it can be believed. The name a
            // shell gives is its own hostname, which is rarely the way the user
            // spelled the destination — an `ssh_config` alias never matches —
            // so a mismatch asks the host what it calls itself rather than
            // throwing the directory away. A shell one ssh further out answers
            // with a third name and is refused: its directory is on a machine
            // this connection does not reach.
            if destination.matches(reportedHost: report.host) { return .located(report.path) }
            guard let name = GitCommand.hostname(of: destination) else { return nil }
            return destination.namesSameHost(reported: report.host, confirmed: name)
                ? .located(report.path) : .loginDirectory
        }
        guard let connection else { return .loginDirectory }
        return GitCommand.shellDirectory(of: connection, on: destination)
    }

    /// An absolute path with nothing in it that a terminal could not print:
    /// a remote directory is about to be shown, and to become the directory
    /// Git runs in.
    public nonisolated static func isUsablePath(_ path: String) -> Bool {
        path.hasPrefix("/")
            && !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    }
}

extension GitCommand {
    /// The directory on `destination` to look for a repository in.
    ///
    /// Runs off the main actor: learning the login directory means asking the
    /// host, which rides the connection the panels already hold open. That
    /// answer is a property of the host rather than of the moment, so it is
    /// asked once per destination.
    public nonisolated static func directory(
        for root: RemoteRoot, on destination: RemoteShellDestination
    ) -> GitDirectory {
        switch root {
        case .located(let path):
            return GitDirectory(path, on: destination)
        case .loginDirectory:
            return loginDirectory(on: destination)
        }
    }

    /// The working directory of the shell on `destination` that this ssh
    /// connection is talking to.
    ///
    /// The host is asked to find the process whose `SSH_CONNECTION` names this
    /// connection's ports and read its working directory. That process is the
    /// login shell — the ancestor of everything else the connection started —
    /// and its directory is the one whose name is in the prompt.
    ///
    /// Unlike the login directory this changes with every `cd`, so it is asked
    /// again rather than remembered. It is also the only way to follow a
    /// terminal on a host whose shell has no OSC 7 integration, which is most
    /// of them: the integration that emits it ships disabled unless it
    /// recognizes the terminal it is talking to.
    ///
    /// Returns ``RemoteRoot/loginDirectory`` when the host answered but could
    /// not place the connection — it has no `/proc`, or the shell is inside a
    /// `screen` whose connection is long gone — and nil when it could not be
    /// reached at all.
    public nonisolated static func shellDirectory(
        of connection: SSHConnection, on destination: RemoteShellDestination
    ) -> RemoteRoot? {
        // The bound is the ssh process's own age, which the shell on the far
        // side cannot exceed. A little slack for the clocks and for a shell
        // that reports its start time rounded down to the tick.
        let arguments = [String(Int(connection.age) + 10)]
            + connection.ports.prefix(8).map { "\($0.client):\($0.server)" }
        let result = RemoteFileService.execute(
            script: shellDirectoryScript, arguments: arguments,
            maxBytes: 8192, timeout: remoteTimeout, on: destination
        )
        // ssh reports its own failures as 255; anything else came from the
        // script, which means the host answered — except a command that ran
        // out of time, answered without end or never ran (the negative
        // statuses `RemoteFileService` gives those), which is a host that did
        // not.
        guard result.status != 255, result.status >= 0 else { return nil }
        guard result.status == 0,
              // Exactly the bytes the host has: a directory whose name is not
              // UTF-8, repaired with replacement characters, names another.
              let path = String(validating: result.stdout, as: UTF8.self),
              RemoteRoot.isUsablePath(path)
        else { return .loginDirectory }
        return .located(path)
    }

    /// Finds the process a connection belongs to and prints its working
    /// directory, on a host with a `/proc` — which is to say on Linux.
    ///
    /// One `grep` over every process's environment rather than a shell loop
    /// reading them one at a time: on a busy host that is the difference
    /// between a round trip and a visible pause. `-z` makes the NUL between
    /// environment entries the record separator, so the pattern can anchor to a
    /// whole `SSH_CONNECTION=…` entry.
    ///
    /// Of the processes that match — the shell and everything it started, all
    /// of which inherited the environment — the wanted one is the shell, found
    /// as the one whose parent is not itself a match. Two independent matches
    /// mean the answer is ambiguous, and nothing is better than a guess.
    ///
    /// A `screen` or `tmux` among them gives up rather than answering. The
    /// connection's own shell is then only the one running the client, and the
    /// shell the user is actually typing at belongs to the multiplexer, which
    /// keeps its windows to itself — so the directory that shell is sitting in
    /// would be the wrong one, confidently.
    private nonisolated static let shellDirectoryScript = """
        maxage=$1; shift; \
        [ -d /proc/1 ] || exit 3; \
        for pair in "$@"; do \
        list=$(grep -laz -e \
        "^SSH_CONNECTION=[^ ]* ${pair%%:*} [^ ]* ${pair##*:}$" \
        /proc/[0-9]*/environ 2>/dev/null); \
        [ -n "$list" ] || continue; \
        clock=$(getconf CLK_TCK 2>/dev/null) || clock=; \
        [ -n "$clock" ] || clock=100; \
        uptime=$(cut -d " " -f 1 /proc/uptime); uptime=${uptime%%.*}; \
        found=; \
        for file in $list; do \
        pid=${file#/proc/}; pid=${pid%/environ}; \
        stat=$(cat "/proc/$pid/stat" 2>/dev/null) || continue; \
        case "$(cat "/proc/$pid/comm" 2>/dev/null)" in screen*|tmux*) exit 6;; esac; \
        set -- ${stat##*") "}; \
        [ $(( uptime - ${20} / clock )) -le "$maxage" ] || continue; \
        found="$found $pid:$2"; \
        done; \
        shell=; \
        for entry in $found; do \
        case " $found " in *" ${entry#*:}:"*) continue;; esac; \
        [ -z "$shell" ] || exit 5; \
        shell=${entry%:*}; \
        done; \
        [ -n "$shell" ] || continue; \
        cwd=$(readlink "/proc/$shell/cwd" 2>/dev/null) || continue; \
        case "$cwd" in *" (deleted)") continue;; esac; \
        printf "%s" "$cwd"; exit 0; \
        done; \
        exit 4
        """

    /// Where an ssh command lands on `destination`, named rather than left as
    /// `.` so a panel can say which directory it looked in.
    private nonisolated static func loginDirectory(on destination: RemoteShellDestination) -> GitDirectory {
        GitDirectory(cached(\.logins, for: destination) { probe(script: "pwd", on: $0) } ?? ".",
                     on: destination)
    }

    /// What the far side calls itself, for placing a reported directory.
    fileprivate nonisolated static func hostname(of destination: RemoteShellDestination) -> String? {
        cached(\.hostnames, for: destination) { probe(script: "uname -n", on: $0) }
    }

    /// One line of output from a fixed script, or nil when the host could not
    /// be reached or said nothing usable.
    private nonisolated static func probe(script: String, on destination: RemoteShellDestination) -> String? {
        let result = RemoteFileService.execute(
            script: script, arguments: [], maxBytes: 4096, timeout: remoteTimeout, on: destination
        )
        // Not UTF-8 is nothing usable: `pwd`'s answer becomes a path.
        guard result.status == 0, let text = String(validating: result.stdout, as: UTF8.self) else { return nil }
        let value = text
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        return (value?.isEmpty ?? true) ? nil : value
    }

    /// Answers held for the life of the process: a host does not rename itself
    /// or move its home directory under a connection, and re-asking would put
    /// a round trip in front of every refresh.
    private nonisolated final class HostFacts: @unchecked Sendable {
        var hostnames: [RemoteShellDestination: String] = [:]
        var logins: [RemoteShellDestination: String] = [:]
    }

    private nonisolated static let facts = HostFacts()
    private nonisolated static let factsLock = NSLock()

    private nonisolated static func cached(
        _ table: ReferenceWritableKeyPath<HostFacts, [RemoteShellDestination: String]>,
        for destination: RemoteShellDestination,
        resolve: (RemoteShellDestination) -> String?
    ) -> String? {
        factsLock.lock()
        let known = facts[keyPath: table][destination]
        factsLock.unlock()
        if let known { return known }
        guard let value = resolve(destination) else { return nil }
        factsLock.lock()
        facts[keyPath: table][destination] = value
        factsLock.unlock()
        return value
    }
}

extension RemoteRoot {
    /// The directory the terminal is in, when the host could say.
    public nonisolated var locatedPath: String? {
        switch self {
        case .located(let path): path
        case .loginDirectory: nil
        }
    }
}

/// Where a panel has been pointed: a directory on this Mac, or what is known
/// about where a terminal is on the host it has ssh'd into.
///
/// One type for both so a panel has a single notion of "where I am", and so
/// moving between machines is an ordinary value change the staleness guards
/// already cover.
public nonisolated enum PanelRoot: Equatable, Hashable, Sendable {
    case local(String)
    case remote(RemoteRoot, RemoteShellDestination)

    public var remote: RemoteShellDestination? {
        if case .remote(_, let destination) = self { return destination }
        return nil
    }

    /// True only for a local panel that has not been pointed anywhere yet.
    public var isUnset: Bool {
        if case .local(let path) = self { return path.isEmpty }
        return false
    }

    /// The best name available without asking the host anything — what a
    /// header can show before ``directory()`` has run.
    public var provisionalPath: String {
        switch self {
        case .local(let path): path
        case .remote(let root, _): root.locatedPath ?? ""
        }
    }

    /// The directory to actually run Git in. Reaches the host for a remote
    /// panel, so it belongs off the main actor.
    public func directory() -> GitDirectory {
        switch self {
        case .local(let path):
            return GitDirectory(path)
        case .remote(let root, let destination):
            return GitCommand.directory(for: root, on: destination)
        }
    }

    /// True when the panel is on a remote host that could not say where the
    /// terminal is, so the repository is looked for wherever an ssh command
    /// lands rather than where the user actually is.
    public var isRemoteLoginFallback: Bool {
        if case .remote(let root, _) = self, root.locatedPath == nil { return true }
        return false
    }
}
