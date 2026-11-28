//
//  RemoteConnections.swift
//  TerminalLinux
//
//  New on Linux. macOS hands the user's ssh argument vector to
//  TerminalCore's `RemoteFileService` as it is, which multiplexes through
//  `$TMPDIR/terminal-ssh-<hash>` — a per-user directory there, the shared
//  `/tmp` here. This is where the Linux port decides how Terminal's own
//  connections to a host are made.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import HeldProcesses
import TerminalCore

/// How Terminal reaches the host a terminal has ssh'd into, for the panels,
/// the editor and the diff view: one multiplexed connection per destination,
/// opened by the first request and shared by every later one, riding on the
/// user's own keys, agent and `ssh_config`.
///
/// **Where a destination comes from.** Only from the terminal's foreground
/// process: the kernel's `/proc/<pid>/exe` must be an `ssh` binary, and the
/// destination and options are that process's own argument vector
/// (`remoteShellDestination(foregroundPid:)`). Nothing the terminal *prints*
/// takes part. A program on the far side can write any escape sequence it
/// likes, but it cannot change which process leads this machine's terminal,
/// or that process's arguments; its OSC 7 reports name at most a directory,
/// believed only for the host already connected to (`RemoteRoot.locate`).
/// So the panels never reach a host the user did not ssh to in that pane.
///
/// **What is repeated, and what is not.** `prepared(_:)` takes that parsed
/// destination and returns the one Terminal connects with:
/// - A destination that ssh would read as an option (`-oProxyCommand=…`, as
///   `ssh -- -oProxyCommand=…` would leave it) is refused outright, and so is
///   one with whitespace or control characters: TerminalCore puts the
///   destination after the options with no `--` of its own.
/// - Options that run something on this machine or grant the host something
///   (`LocalCommand`, agent and X11 forwarding, port forwards, tunnels), or
///   that would turn a one-shot command into something else (`RemoteCommand`,
///   `SessionType`, `RequestTTY`, a background fork), are dropped from the
///   user's options, and switched off in front of them as well — ssh keeps
///   the first value it is given, so the same settings in the user's
///   `ssh_config` lose too (`hardening`, as far as this ssh knows them).
/// - Everything that decides *how the host is reached* stays: the port, the
///   login name, the identity, `-F`, a jump host, a `ProxyCommand` — and the
///   directory the user's ssh ran in and its `SSH_AUTH_SOCK`, read from its
///   `/proc` entry, so a relative `-F ./config` or an agent started inside
///   the shell work for Terminal's connection as they did for the pane's.
///
/// **The control socket.** `<runtime>/terminal/ssh/<hash>`, in a 0700
/// directory this user owns (`useSocketDirectory(_:)`), named by a hash of
/// the user's destination and options so a second request — or a second
/// launch — finds the same master. `ControlPersist` is `persistSeconds`: the
/// master outlives a panel that stops asking only briefly, and a master
/// orphaned by a crash ends on its own. The app closes masters it no longer
/// needs (`closeSockets(keeping:)`) and all of them at quit (`closeAll()`).
/// With no directory set, multiplexing is off (`-S none`) rather than placed
/// in a directory other users can write to — a socket planted there would be
/// an ssh connection under someone else's control.
///
/// A user who passed `-S` themselves already has a master; Terminal rides on
/// it and never closes it.
///
/// Authentication is the user's own and never Terminal's: TerminalCore runs
/// every request with `BatchMode=yes`, so a host that would need a password
/// or a passphrase fails at once with ssh's own message, which the panels
/// show, instead of leaving an invisible prompt behind a panel.
///
/// Main actor: the app sets the directory once, and every caller is the
/// model. The destinations it returns are plain values that cross freely.
public enum RemoteConnections {
    /// `ControlPersist`, in seconds: macOS's value.
    public static let persistSeconds = 90

    /// The directory control sockets are made in; nil when multiplexing is
    /// off.
    public private(set) static var socketDirectory: String?

    /// The sockets some terminal is on now, by path. A path is recorded when
    /// it is handed out, before anything connects — which is what registers
    /// every request made through it, since a request can only be made with
    /// a destination handed out here.
    private(set) static var sockets: [String: RemoteShellDestination] = [:]
    /// Every socket path this run handed out, closed or not: what the sweep
    /// and quitting look at, since a request in flight when a master closed
    /// can have opened another.
    private static var handedOut: [String: RemoteShellDestination] = [:]
    /// Who owns each socket path, as a generation bumped every time it is
    /// handed out after having been let go. A close is issued for one
    /// generation and carried out only if the path is still let go in that
    /// generation, asked the moment its ssh starts (`SocketOwnership`): a
    /// terminal back on the same host within seconds has a new master at the
    /// same path, which a close meant for the old one must not end.
    nonisolated static let ownership = SocketOwnership()
    /// Paths whose close is under way, so a sweep does not issue another.
    private static var closing: Set<String> = []
    /// Paths whose master is being asked who it is (`learnMaster`).
    private static var learning: Set<String> = []
    /// A sweep's close for one generation: carried out only if the path is
    /// still let go in it. Nil at quit, when everything goes.
    nonisolated struct CloseGate: Sendable {
        var generation: UInt
    }
    /// Runs in a sweep's close between issuing it and carrying it out, for a
    /// test to put a pane back on the host there.
    nonisolated(unsafe) static var pauseBeforeClose: @Sendable (String) -> Void = { _ in }

    /// Puts control sockets in `directory`, making it 0700 if it is not
    /// there. Refuses — and turns multiplexing off — when it is not a real
    /// directory owned by this user, or cannot be closed to others. Returns
    /// whether sockets will be used.
    @discardableResult
    public static func useSocketDirectory(_ directory: URL?) -> Bool {
        socketDirectory = nil
        guard let path = directory?.standardizedFileURL.path, path.hasPrefix("/") else { return false }
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            return false
        }
        if info.st_mode & 0o077 != 0, chmod(path, 0o700) != 0 { return false }
        socketDirectory = path
        return true
    }

    /// The destination Terminal connects with for a terminal whose ssh
    /// process was parsed as `parsed`, or nil when it must not be followed.
    /// Deterministic: the same ssh command gives the same value, which the
    /// panels compare to tell a move from a refresh.
    public static func prepared(_ parsed: RemoteShellDestination) -> RemoteShellDestination? {
        guard isSafeDestination(parsed.destination) else { return nil }
        let userOptions = filteredOptions(parsed.reachOptions)
        var options: [String] = []
        if !userOptions.contains("-S") {
            if let path = controlPath(for: parsed) {
                options += ["-S", path, "-o", "ControlMaster=auto", "-o", "ControlPersist=\(persistSeconds)"]
            } else {
                options += ["-S", "none"]
            }
        }
        options += hardening
        // Rebuilt through the parser, which is the only way to make one; the
        // options are all value-taking letters or `-o`, so it hands them
        // back unchanged, and `--` keeps the destination an operand.
        guard var prepared = parseSSHArguments(["ssh"] + options + userOptions + ["--", parsed.destination]),
              prepared.destination == parsed.destination
        else { return nil }
        // Run as the user's ran: from its directory, with its agent.
        prepared.workingDirectory = parsed.workingDirectory
        prepared.agentSocket = parsed.agentSocket
        if let path = socketPath(of: prepared) {
            // Taken again after being let go: a new owner, whom no close
            // issued before now may touch.
            if sockets[path] == nil { ownership.take(path) }
            sockets[path] = prepared
            handedOut[path] = prepared
        }
        return prepared
    }

    /// The control socket Terminal made for `destination`, nil for one that
    /// rides on the user's own `-S` or has multiplexing off.
    public static func socketPath(of destination: RemoteShellDestination) -> String? {
        guard let directory = socketDirectory else { return nil }
        let options = destination.reachOptions
        guard options.count >= 2, options[0] == "-S", options[1].hasPrefix(directory + "/") else { return nil }
        return options[1]
    }

    /// Closes the masters of every destination not in `live`. The app calls
    /// it when terminals leave ssh, and on every tick of its two-second
    /// watch: nothing follows that host any more, and a master left to
    /// `ControlPersist` would keep the connection open for no one.
    ///
    /// Each tick also sweeps every path handed out this run that no terminal
    /// is on: a request already on its way when its master closed finds no
    /// socket and, with `ControlMaster=auto`, becomes the master itself, so a
    /// socket that appears at such a path is closed again — within a tick of
    /// appearing, rather than after the whole `ControlPersist`.
    public static func closeSockets(keeping live: Set<RemoteShellDestination>) {
        let livePaths = Set(live.compactMap(socketPath(of:)))
        for path in sockets.keys where !livePaths.contains(path) {
            sockets[path] = nil
            ownership.release(path)
        }
        let unused = handedOut.filter { path, _ in
            sockets[path] == nil && !closing.contains(path) && isSocket(path)
        }
        for (path, destination) in unused {
            let gate = CloseGate(generation: ownership.generation(of: path))
            closing.insert(path)
            let pause = pauseBeforeClose
            Task.detached(priority: .utility) {
                pause(path)
                // Asked again the moment ssh starts (`gate`): a terminal back
                // on this host since owns the socket now.
                closeMaster(at: path, for: destination, until: Date().addingTimeInterval(closeTimeout), gate: gate)
                await MainActor.run { _ = closing.remove(path) }
            }
        }
        learnNewMasters()
    }

    /// Asks each new master which process it is, off the main actor, so
    /// quitting can end one that has stopped answering by then. Once per
    /// socket file (`MasterRegistry`).
    private static func learnNewMasters() {
        for (path, destination) in handedOut where !learning.contains(path) && masters.needsAsking(path) {
            learning.insert(path)
            Task.detached(priority: .utility) {
                learnMaster(at: path, for: destination, until: Date().addingTimeInterval(closeTimeout))
                await MainActor.run { _ = learning.remove(path) }
            }
        }
    }

    /// How long one `ssh -O exit` is given.
    nonisolated static let closeTimeout: TimeInterval = 3

    /// How long quitting may take over Terminal's connections, all told.
    nonisolated static let quitTimeout: TimeInterval = 2.5

    /// Closes every master this run opened, and waits for them: at quit,
    /// nothing of Terminal's may stay connected behind it.
    ///
    /// A request already on its way when its master closes finds no socket
    /// and, with `ControlMaster=auto`, becomes the master itself — which
    /// would then outlive the app by `ControlPersist`. So the sweep repeats
    /// until nothing listens on these sockets and none of Terminal's
    /// requests is left — a socket file a crashed master left behind is not
    /// waited on (`isListening`) — or `quitTimeout` has
    /// passed — the bound for everything together, the closes running side
    /// by side, each given what is left of it. Whatever of Terminal's is
    /// still running then — a request still connecting, a master too wedged
    /// to answer — is ended, and only that: the requests are this process's
    /// own ssh children naming one of these sockets (`requests(using:)`),
    /// and the masters the ones that said which process they are when asked
    /// over their socket (`learnMaster`). Each is held by a pidfd from when
    /// it was found and signalled through it, if it still has the start time
    /// it had then. An ssh the user started — with Terminal's `-S` or not —
    /// is neither, and a PID freed meanwhile is never reached.
    public static func closeAll() {
        let all = Array(handedOut)
        for path in sockets.keys { ownership.release(path) }
        sockets = [:]
        guard !all.isEmpty else { return }
        let paths = Set(all.map(\.key))
        let deadline = Date().addingTimeInterval(quitTimeout)
        repeat {
            // Each pass closes whatever master is listening now, including
            // one a request opened since the last, and a master takes a
            // moment to go after it has answered. A master not asked yet is
            // asked first, so one that stops answering is still known.
            DispatchQueue.concurrentPerform(iterations: all.count) { index in
                // Briefly: a master that cannot say who it is in that time
                // will not exit when asked either.
                learnMaster(at: all[index].key, for: all[index].value, until: min(deadline, Date().addingTimeInterval(0.5)))
                closeMaster(at: all[index].key, for: all[index].value, until: deadline, gate: nil)
            }
            if !paths.contains(where: isListening), requests(using: paths, controlClients: false).isEmpty { return }
            usleep(50_000)
        } while Date() < deadline
        end(masters.masters(for: paths) + requests(using: paths))
    }

    private nonisolated static func isSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    }

    /// Asks the master at `path` to exit (`ssh -O exit`), waiting no later
    /// than `deadline`. A socket that is not there — never opened, or
    /// already gone — is skipped without running ssh at all. With `gate`,
    /// ssh starts only if the path is still let go in that generation, and a
    /// terminal taking it meanwhile ends this ssh (`SocketOwnership`).
    nonisolated static func closeMaster(
        at path: String, for destination: RemoteShellDestination, until deadline: Date, gate: CloseGate?
    ) {
        guard isSocket(path), Date() < deadline else { return }
        let process = controlCommand("exit", for: destination)
        let closer: HeldProcess?
        if let gate {
            closer = ownership.startClose(path, generation: gate.generation) { launch(process) }
        } else {
            closer = launch(process)
        }
        guard let closer else { return }
        defer { if gate != nil { ownership.finishClose(path, closer) } }
        // Its exit read from its pidfd, not from Foundation; the deadline is
        // for a master too wedged to answer. Our own child, held since it
        // started: the SIGKILL reaches that ssh and nothing else.
        while !closer.hasExited, Date() < deadline { usleep(10_000) }
        if !closer.hasExited { closer.signal(SIGKILL) }
    }

    // MARK: - Options

    /// Switched off in front of the user's options and `ssh_config`: ssh
    /// keeps the first value it sees for each, so an alias that says
    /// `SessionType none` or `StdinNull yes` — which would run no command,
    /// or feed a save no bytes — loses to these.
    ///
    /// Only what this ssh knows is named: an option ssh does not know is a
    /// fatal error on its command line, and one it does not know cannot be in
    /// the user's configuration either. `RemoteCommand` came in OpenSSH 7.6;
    /// from then on its value `none` clears it (`CLEAR_ON_NONE` in
    /// readconf.c), so it does not count as a command — a literal one would
    /// make ssh refuse to run Terminal's beside it ("Cannot execute
    /// command-line and remote command"), which `ssh -G` and a refused
    /// connection to port 1 confirm on 8.9. `SessionType`, `StdinNull` and
    /// `ForkAfterAuthentication` came in 8.7. An ssh whose version cannot be
    /// read gets neither group.
    static var hardening: [String] { hardening(forVersion: clientVersion) }

    static func hardening(forVersion version: (major: Int, minor: Int)?) -> [String] {
        var options = [
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no",
        ]
        guard let version else { return options }
        let number = version.major * 100 + version.minor
        if number >= 706 { options += ["-o", "RemoteCommand=none"] }
        if number >= 807 {
            options += ["-o", "SessionType=default", "-o", "StdinNull=no", "-o", "ForkAfterAuthentication=no"]
        }
        return options
    }

    /// Reads `clientVersion` on a background queue now, so the first
    /// destination prepared — in a timer tick or a render — does not wait
    /// on the main thread for `ssh -V` to start and exit. The answer is the
    /// same: a caller that comes first reads it itself, and one that comes
    /// during this read waits for it, as a `static let` is set up once.
    package static func readClientVersionInBackground() {
        DispatchQueue.global(qos: .utility).async { _ = clientVersion }
    }

    /// The local OpenSSH's version, from `ssh -V`, read once, from whichever
    /// thread asks first.
    nonisolated static let clientVersion: (major: Int, minor: Int)? = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-V"]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        guard (try? process.runWithDefaultSignals()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return openSSHVersion(String(decoding: data.prefix(4096), as: UTF8.self))
    }()

    /// `OpenSSH_8.9p1 Ubuntu-3ubuntu0.18, OpenSSL …` as (8, 9).
    nonisolated static func openSSHVersion(_ text: String) -> (major: Int, minor: Int)? {
        guard let range = text.range(of: "OpenSSH_") else { return nil }
        let numbers = text[range.upperBound...].prefix { $0.isNumber || $0 == "." }.split(separator: ".")
        guard numbers.count >= 2, let major = Int(numbers[0]), let minor = Int(numbers[1]) else { return nil }
        return (major, minor)
    }

    /// `-o` settings never repeated from the user's command line: they run
    /// something here, grant the host something, or make a one-shot command
    /// into something else. Lowercased, as ssh compares them.
    static let droppedSettings: Set<String> = [
        "localcommand", "permitlocalcommand", "remotecommand",
        "forwardagent", "forwardx11", "forwardx11trusted",
        "localforward", "remoteforward", "dynamicforward", "clearallforwardings",
        "tunnel", "tunneldevice", "requesttty", "sessiontype", "stdinnull",
        "forkafterauthentication", "exitonforwardfailure",
        "controlmaster", "controlpath", "controlpersist",
    ]

    /// The user's reach options without the dropped `-o` settings.
    static func filteredOptions(_ options: [String]) -> [String] {
        var kept: [String] = []
        var index = 0
        while index < options.count {
            let option = options[index]
            if option == "-o", index + 1 < options.count {
                let setting = options[index + 1]
                let key = setting.prefix { $0 != "=" && $0 != " " && $0 != "\t" }.lowercased()
                if !droppedSettings.contains(key) { kept += [option, setting] }
                index += 2
                continue
            }
            kept.append(option)
            index += 1
        }
        return kept
    }

    /// Whether ssh will take `destination` as the destination operand and
    /// nothing else.
    static func isSafeDestination(_ destination: String) -> Bool {
        !destination.isEmpty && !destination.hasPrefix("-")
            && !destination.unicodeScalars.contains {
                $0.properties.isWhitespace || $0.properties.generalCategory == .control
                    || $0.properties.generalCategory == .format
            }
    }

    /// `<directory>/<hash of the user's destination and options>`. Nil with
    /// no directory, or when the path would not fit a Unix socket address.
    static func controlPath(for parsed: RemoteShellDestination) -> String? {
        guard let directory = socketDirectory else { return nil }
        // FNV-1a, as TerminalCore names its own sockets: stable across runs,
        // which `Hasher` is not.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        // Where it ran and with which agent belong to it too: the same
        // relative `-F` from another directory is another configuration.
        let identity = ([parsed.destination] + parsed.reachOptions + parsed.launchIdentity)
            .joined(separator: "\u{0}")
        for byte in identity.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        let path = (directory as NSString).appendingPathComponent(String(format: "%016llx", hash))
        // `sun_path` is 108 bytes on Linux, NUL included; ssh's mux listener
        // also binds a temporary name 17 characters longer before renaming
        // it into place.
        return path.utf8.count + 18 < 108 ? path : nil
    }
}
