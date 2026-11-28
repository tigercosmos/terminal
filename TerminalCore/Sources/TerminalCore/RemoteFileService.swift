//
//  RemoteFileService.swift
//  TerminalCore
//

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Lists directories and reads files on the far side of an ssh connection, so
/// the Files panel can show the machine the terminal is actually working on.
///
/// Every request is its own `ssh` invocation, but they are not separate
/// logins: the first one opens a multiplexed master that the rest ride on, so
/// expanding a folder costs a round trip rather than a handshake and an
/// authentication. `BatchMode=yes` is what makes this safe to do behind a
/// panel — a host that would ask for a password fails immediately instead of
/// leaving Terminal holding an invisible prompt, and the panel says so.
///
/// Nothing here is stateful: a destination's socket path is derived from the
/// destination itself, so a master left running by an earlier launch is picked
/// up again rather than replaced.
public enum RemoteFileService {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let isDirectory: Bool

        public nonisolated init(name: String, isDirectory: Bool) {
            self.name = name
            self.isDirectory = isDirectory
        }
    }

    /// A directory's contents together with the absolute path the host
    /// resolved it to. The path is what lets a caller ask for a directory it
    /// cannot yet name — `.` right after connecting — and learn where it
    /// landed from the same answer that carries the rows.
    public struct Listing: Equatable, Sendable {
        public let directory: String
        public let entries: [Entry]
    }

    public enum Failure: Error, Equatable, Sendable {
        /// ssh could not reach the host, or would have had to ask the user
        /// something to get there. The panel shows this in place of the tree.
        case unreachable(String)
        /// The connection worked but the path did not: gone, unreadable, or
        /// not the kind of thing that was asked for.
        case pathUnavailable(String)
    }

    /// Runs one of these calls off the main actor and hands back something
    /// that can cross back: a bare `Error` cannot, so anything unexpected is
    /// folded into ``Failure`` rather than escaping as an existential.
    public nonisolated static func attempt<Value: Sendable>(
        _ work: () throws -> Value
    ) -> Result<Value, Failure> {
        do {
            return .success(try work())
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.unreachable(error.localizedDescription))
        }
    }

    /// Everything in `directory`, excluding `.` and `..`, along with the path
    /// the host resolved `directory` to.
    ///
    /// A symlink is reported as whatever it points at, so a link to a folder
    /// expands like the folder it is — which is what `ls -p` would not do.
    public nonisolated static func entries(
        in directory: String, on destination: RemoteShellDestination
    ) throws -> Listing {
        let output = try run(
            script: listScript, arguments: [directory], timeout: listingTimeout, on: destination
        )
        return try listing(from: output)
    }

    /// How long a listing may take before the panel says so and offers to
    /// try again: a directory on a hung mount answers never, and "Connecting…"
    /// for good is not an answer.
    nonisolated static let listingTimeout: TimeInterval = 30

    /// The rows of a listing script's output; see ``entries(in:on:)``.
    nonisolated static func listing(from output: Data) throws -> Listing {
        // Records are NUL-terminated because a newline is a legal character in
        // a file name, and a separator that can appear in the data is not a
        // separator. The leading byte is the record type.
        var resolved: String?
        var entries: [Entry] = []
        for record in output.split(separator: 0, omittingEmptySubsequences: true) {
            // Exactly the bytes the host has, or nothing: a name that is not
            // UTF-8, decoded with replacement characters, would be a
            // different name — a path that opens nothing, or opens the file
            // that really is called that.
            guard let value = String(validating: record.dropFirst(), as: UTF8.self) else {
                if record.first == UInt8(ascii: "p") { resolved = nil; break }
                continue
            }
            guard !value.isEmpty else { continue }
            switch record.first {
            case UInt8(ascii: "p"): resolved = value
            case UInt8(ascii: "d") where isName(value):
                entries.append(Entry(name: value, isDirectory: true))
            case UInt8(ascii: "f") where isName(value):
                entries.append(Entry(name: value, isDirectory: false))
            default: continue
            }
        }
        guard let resolved, resolved.hasPrefix("/") else {
            throw Failure.pathUnavailable(
                String(localized: "The remote shell did not report a directory.",
                       bundle: .module)
            )
        }
        return Listing(directory: resolved, entries: entries)
    }

    /// Whether `value` is a single directory entry rather than something that
    /// would change which directory a path points at.
    ///
    /// The listing script cannot produce a name containing `/` — a glob never
    /// matches one — but the script is only what Terminal *asked* for. What
    /// comes back is whatever the far end chose to send, and a host that
    /// answered with `../../..` would have the panel build a path that walks
    /// out of the tree and lands somewhere on this machine, which is then what
    /// a drag or a Copy Path would hand over.
    private nonisolated static func isName(_ value: String) -> Bool {
        !value.contains("/") && value != "." && value != ".."
    }

    /// The first `maxBytes` of `path`, and whether the file went past them.
    /// The ceiling is the caller's, so a file that opens locally opens here.
    public nonisolated static func contents(
        of path: String, on destination: RemoteShellDestination, maxBytes: Int
    ) throws -> (data: Data, isTruncated: Bool) {
        // The redirect rather than an argument keeps a name that begins with
        // `-` from being read as an option, and makes a directory fail here
        // instead of producing nonsense.
        //
        // One byte past the ceiling, so a file sitting exactly on it can be
        // told from one that runs over. Asking for the ceiling itself makes
        // them identical, and a file the local reader opens happily would be
        // refused for being too large the moment it came over a connection.
        let data = try run(
            script: "head -c \(maxBytes + 1) < \"$1\"", arguments: [path], maxBytes: maxBytes,
            timeout: listingTimeout, on: destination
        )
        return (data, data.count > maxBytes)
    }

    /// Closes the multiplexed master, if Terminal opened one. Called when the
    /// panels stop following a destination, so a connection does not outlive
    /// the reason it existed by the whole `ControlPersist` window.
    public nonisolated static func disconnect(from destination: RemoteShellDestination) {
        // A destination that names its own control socket (`-S`) rides on a
        // master someone else opened — the user's, or the Linux app's, which
        // keeps them out of the shared `/tmp` and closes them itself — and
        // there is no master of this type's to close.
        guard !destination.reachOptions.contains("-S"),
              let controlPath = controlPath(for: destination) else { return }
        // Bounded like any other command: a master too wedged to answer
        // must not hold the worker that asked it to go.
        _ = runSSH(
            arguments: ["-o", "ControlPath=\(controlPath)", "-O", "exit", destination.destination],
            timeout: 5
        )
    }

    // MARK: - Remote commands

    /// Lists a directory as NUL-terminated `<type><name>` records, preceded by
    /// a `p` record naming the directory the host resolved.
    ///
    /// `for` over both globs rather than `ls` because `ls` decides for itself
    /// how to quote unusual names, and because `[ -d ]` follows symlinks while
    /// `ls -p` does not. The unmatched-glob case is caught by the existence
    /// test: a shell with no matches passes the pattern through literally.
    private nonisolated static let listScript = """
        cd -- "$1" 2>/dev/null || exit 3; \
        printf "p%s\\0" "$(pwd)"; \
        for entry in .* *; do \
        [ "$entry" = . ] && continue; \
        [ "$entry" = .. ] && continue; \
        { [ -e "$entry" ] || [ -L "$entry" ]; } || continue; \
        if [ -d "$entry" ]; then printf "d%s\\0" "$entry"; \
        else printf "f%s\\0" "$entry"; fi; \
        done; exit 0
        """

    /// Runs `script` on the remote host with `arguments` as `$1`, `$2`, … and
    /// hands back exactly what it said.
    ///
    /// Separate from ``run(script:arguments:on:)`` because a Git command's own
    /// exit status is information the panels display — a revision that is not
    /// in the repository is not a connection problem — so the caller needs the
    /// status and the diagnostics apart rather than folded into a ``Failure``.
    ///
    /// `maxBytes`, when set, caps how much of stdout is retained; the pipe is
    /// drained past it either way, because a remote command nobody reads
    /// eventually blocks. `input` is fed to the command's stdin.
    ///
    /// Nothing the far side does can hold the caller for good or fill this
    /// process's memory: with no `maxBytes`, stdout past ``defaultMaxBytes``
    /// ends the command with ``tooMuchOutputStatus``; with no `timeout`, it
    /// is ended after ``defaultTimeout`` with ``timedOutStatus``
    /// (`ConnectTimeout` bounds only the connecting). A caller that expects
    /// more names more. Only the tail of stderr is kept — it is diagnostics,
    /// and ssh's own reason comes last.
    ///
    /// stdout is the script's own output and nothing else: whatever the
    /// remote login shell printed before running it — a `zshenv` or
    /// `BASH_ENV` that greets — is cut off at a marker made for this command;
    /// see ``newPayloadMarker()``. A shell that never ran the
    /// script answers ``unframedStatus``.
    public nonisolated static func execute(
        script: String, arguments: [String], maxBytes: Int? = nil,
        input: Data? = nil, timeout: TimeInterval? = nil, on destination: RemoteShellDestination
    ) -> (status: Int32, stdout: Data, stderr: String) {
        let limits = bounds(maxBytes: maxBytes, timeout: timeout)
        let marker = newPayloadMarker()
        return runSSH(
            arguments: sshInvocation(script: script, arguments: arguments, on: destination, marker: marker),
            maxBytes: maxBytes, outputLimit: limits.outputLimit,
            input: input, timeout: limits.timeout,
            marker: marker, on: destination
        )
    }

    /// What bounds a command whose caller set `maxBytes` and `timeout`, or
    /// did not: a caller's ceiling is kept to and drained past, and without
    /// one ``defaultMaxBytes`` ends the command.
    nonisolated static func bounds(
        maxBytes: Int?, timeout: TimeInterval?
    ) -> (outputLimit: Int?, timeout: TimeInterval) {
        (maxBytes == nil ? defaultMaxBytes : nil, timeout ?? defaultTimeout)
    }

    /// The stdout a remote command may write when its caller sets no
    /// ceiling: far past any listing or Git answer a panel shows, far short
    /// of what would hurt this process.
    public nonisolated static let defaultMaxBytes = 64 << 20

    /// How long a remote command may run when its caller sets no deadline.
    public nonisolated static let defaultTimeout: TimeInterval = 60

    /// What a script prints before its own output, so a reader can tell the
    /// two apart: made here, afresh for every command, from 16 random bytes.
    /// What the remote login shell prints first is the remote side's — a
    /// `zshenv` anyone with that account can edit — and a marker it could
    /// know is one it could print, followed by a directory listing of its
    /// own making, which the reader took for the script's. A fixed marker
    /// was exactly that; a random one is never seen before it is sent, and
    /// is never used twice. Control characters on either side, because a
    /// greeting is text.
    nonisolated static func newPayloadMarker() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
        return Array("\u{1E}\(markerPrefix)\(token)\u{1F}".utf8)
    }

    private nonisolated static let markerPrefix = "TERMINAL-REMOTE-PAYLOAD-"

    /// The `printf` that writes `marker`, octal escapes standing in for its
    /// control characters so the command line holds none. The rest of it is
    /// ``markerPrefix`` and hexadecimal digits, which neither `printf` nor
    /// any shell reads as anything but themselves.
    private nonisolated static func markerCommand(_ marker: [UInt8]) -> String {
        let text = String(decoding: marker.dropFirst().dropLast(), as: UTF8.self)
        precondition(marker.first == 0x1E && marker.last == 0x1F
                     && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        return "printf \"\\036\(text)\\037\"; "
    }

    /// The full `ssh` argument vector that runs `script` on `destination`.
    ///
    /// The command reaches the remote login shell as one string, so it is
    /// assembled with the paths single-quoted; the scripts themselves contain
    /// no single quote for that reason. Passing the paths as arguments rather
    /// than interpolating them into the script keeps a file name from being
    /// read as shell syntax twice over.
    ///
    /// `/bin/sh` rather than the command on its own because the remote login
    /// shell may be csh or fish, where a leading `NAME=value` is not an
    /// assignment at all — the scripts that need an environment set it inside
    /// the `sh` they are already running in.
    ///
    /// The `sh` prints `marker` — one from ``newPayloadMarker()`` — first:
    /// the login shell runs its startup files before it runs this, and what
    /// they print goes to the same stdout.
    nonisolated static func sshInvocation(
        script: String, arguments: [String], on destination: RemoteShellDestination, marker: [UInt8]
    ) -> [String] {
        let remoteCommand = (["/bin/sh", "-c", markerCommand(marker) + script, "sh"] + arguments)
            .map(shellQuoted)
            .joined(separator: " ")
        var sshArguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"]
        // A user who set up their own control socket already has a master
        // running; ride on it rather than opening a second one beside it.
        if let controlPath = controlPath(for: destination),
           !destination.reachOptions.contains("-S") {
            sshArguments += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPath)",
                "-o", "ControlPersist=90",
            ]
        }
        // `-T` sits after the user's own options so it wins over a `-o
        // RequestTTY` of theirs; the `-o` options above sit before them
        // because ssh keeps the first value it is given for a setting.
        sshArguments += destination.reachOptions
        sshArguments += ["-T", destination.destination, remoteCommand]
        return sshArguments
    }

    /// Runs `script` and folds anything other than success into a ``Failure``,
    /// which is what the file listings want: they have nothing to say about a
    /// non-zero status beyond "that path could not be read".
    private nonisolated static func run(
        script: String, arguments: [String], maxBytes: Int? = nil, timeout: TimeInterval,
        on destination: RemoteShellDestination
    ) throws -> Data {
        let result = execute(
            script: script, arguments: arguments, maxBytes: maxBytes, timeout: timeout, on: destination
        )
        if let failure = failure(status: result.status, stderr: result.stderr) { throw failure }
        return result.stdout
    }

    /// What a command's status means to a listing: nil for success.
    nonisolated static func failure(status: Int32, stderr: String) -> Failure? {
        switch status {
        case 0:
            return nil
        // ssh reports its own failures — connection refused, host key
        // mismatch, an authentication that would have needed the user — as
        // 255, and anything else as the remote command's own status. A
        // command that never answered, answered without end, or never ran
        // is the connection's failure too, not the path's: the panel offers
        // to try again rather than taking the folder for empty.
        case 255, -1, timedOutStatus, tooMuchOutputStatus, unframedStatus:
            return Failure.unreachable(message(from: stderr) ?? unreachableMessage)
        default:
            return Failure.pathUnavailable(
                message(from: stderr)
                    ?? String(localized: "That path couldn’t be read on the remote host.",
                              bundle: .module)
            )
        }
    }

    private nonisolated static func runSSH(
        arguments: [String], maxBytes: Int? = nil, outputLimit: Int? = nil, input: Data? = nil,
        timeout: TimeInterval? = nil, marker: [UInt8]? = nil, on destination: RemoteShellDestination? = nil
    ) -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Neither prompt can be answered from behind a panel. `BatchMode`
        // covers ssh's own prompts; these cover the helpers it may reach for.
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        environment["DISPLAY"] = nil
        if let destination { destination.applyLaunchContext(to: process, environment: &environment) }
        process.environment = environment

        return capture(
            process, maxBytes: maxBytes, outputLimit: outputLimit, input: input, timeout: timeout,
            marker: marker
        )
    }

    public nonisolated static let timedOutStatus: Int32 = -2
    /// The command wrote more than its ceiling and was ended.
    public nonisolated static let tooMuchOutputStatus: Int32 = -3
    /// The remote login shell never ran the script: its output carried no
    /// payload marker.
    public nonisolated static let unframedStatus: Int32 = -4

    /// A failed connection's words when ssh gives none of its own, from this
    /// package's catalog: the Linux app's remote documents say it too.
    public nonisolated static var unreachableMessage: String {
        String(localized: "Terminal couldn’t connect to this host.", bundle: .module)
    }

    /// Nonblocking pipe collection shares the command's deadline. Killing ssh
    /// is insufficient when a ProxyCommand descendant still owns a pipe: no
    /// reader thread or inherited descriptor may extend the caller's wait.
    ///
    /// `maxBytes` keeps that much of stdout, plus one byte, and drains the
    /// rest; `outputLimit` instead ends the command once stdout passes it
    /// (``tooMuchOutputStatus``). With `marker`, stdout up to and including
    /// it is discarded — at most `preambleLimit` bytes of it — and the
    /// ceilings count from there; a command whose stdout never carried it
    /// answers ``unframedStatus``, unless ssh itself failed (255), whose
    /// status says more. Of stderr only the last `retainedStderrBytes` are
    /// kept.
    nonisolated static func capture(
        _ process: Process, maxBytes: Int? = nil, outputLimit: Int? = nil, input: Data? = nil,
        timeout: TimeInterval? = nil, marker: [UInt8]? = nil
    ) -> (status: Int32, stdout: Data, stderr: String) {
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do {
            try process.runWithDefaultSignals()
        } catch {
            return (-1, Data(), error.localizedDescription)
        }
        // On Linux, Foundation hears of ssh's exit only once its
        // `ControlPersist` master has exited too; see
        // ChildProcessExitLinux.swift.
        #if os(Linux)
        let child = ChildProcessExit(process)
        #else
        let child = process
        #endif

        let handles = [stdout.fileHandleForReading, stderr.fileHandleForReading, stdin.fileHandleForWriting]
        for handle in handles {
            let descriptor = handle.fileDescriptor
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        }
        // Linux has no `F_SETNOSIGPIPE`; its `Darwin.write` blocks the signal
        // around a pipe write instead.
        #if canImport(Darwin)
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        defer { for handle in handles { try? handle.close() } }
        var output = FramedOutput(marker: marker ?? [], maxBytes: maxBytes, limit: outputLimit)
        var errData = Data()
        var open = [true, true, input != nil]
        var written = 0
        var timedOut = false
        var ended = false
        var deadline = timeout.map { ContinuousClock.now.advanced(by: .seconds($0)) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let now = ContinuousClock.now
            if let deadline, now >= deadline {
                if !ended {
                    ended = true
                    timedOut = output.overflowed == false
                    if child.isRunning { signal(process, SIGTERM) }
                }
                if now >= deadline.advanced(by: .seconds(1)), child.isRunning {
                    signal(process, SIGKILL)
                }
                if !child.isRunning || now >= deadline.advanced(by: .seconds(2)) { break }
            }
            if !child.isRunning && !open[0] && !open[1] { break }

            var descriptors = handles.enumerated().map { index, handle in
                pollfd(fd: open[index] ? handle.fileDescriptor : -1,
                       events: Int16(index == 2 ? POLLOUT : POLLIN), revents: 0)
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 50)
            if ready < 0 && errno != EINTR {
                if child.isRunning { signal(process, SIGKILL) }
                timedOut = true
                break
            }
            for index in 0..<2 where open[index] && descriptors[index].revents != 0 {
                let count = Darwin.read(handles[index].fileDescriptor, &buffer, buffer.count)
                if count > 0 {
                    if index == 0 {
                        output.append(buffer.prefix(count))
                    } else {
                        errData.append(contentsOf: buffer.prefix(count))
                        // Diagnostics end with the reason; a stream that
                        // never stops keeps only its latest part.
                        if errData.count > 2 * retainedStderrBytes {
                            errData = Data(errData.suffix(retainedStderrBytes))
                        }
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    open[index] = false
                }
            }
            // Past the ceiling: nothing more is wanted, so the command ends
            // now, through the same escalation as a deadline.
            if output.overflowed, !ended {
                deadline = ContinuousClock.now
            }
            if open[2], descriptors[2].revents != 0, let input {
                let count = input.withUnsafeBytes { bytes in
                    Darwin.write(handles[2].fileDescriptor, bytes.baseAddress?.advanced(by: written), input.count - written)
                }
                if count > 0 { written += count }
                if written == input.count || (count < 0 && errno != EAGAIN && errno != EINTR) {
                    open[2] = false
                    try? handles[2].close()
                }
            }
        }
        if output.overflowed {
            return (tooMuchOutputStatus, output.payload,
                    String(localized: "The SSH command sent more output than Terminal accepts.", bundle: .module))
        }
        if timedOut {
            return (timedOutStatus, output.payload,
                    String(localized: "The SSH command did not respond in time.", bundle: .module))
        }
        let status = child.terminationStatus
        let diagnostics = String(decoding: errData, as: UTF8.self)
        if marker != nil, !output.isFramed, status != 255 {
            return (unframedStatus, Data(), diagnostics.isEmpty
                    ? String(localized: "The remote shell didn’t run Terminal’s command.", bundle: .module)
                    : diagnostics)
        }
        return (status, output.payload, diagnostics)
    }

    /// The last this much of a command's stderr is kept.
    nonisolated static let retainedStderrBytes = 64 << 10

    /// How much a login shell may print before the payload's marker.
    nonisolated static let preambleLimit = 1 << 20

    /// Ends `process` with `signal` — and, where it leads a process group of
    /// its own, everything else in that group: a `ProxyCommand` or `Match
    /// exec` helper ssh started would otherwise outlive the command it
    /// served. Foundation on Linux starts every child as the leader of a new
    /// group in the same session, so nothing about how ssh finds its terminal
    /// or its agent changes. The rule, and its guards — never PID 1, never
    /// the app's own group — are `GitCommand`'s too:
    /// ``ChildProcessSignals/end(_:with:)``.
    private nonisolated static func signal(_ process: Process, _ signal: Int32) {
        ChildProcessSignals.end(process, with: signal)
    }

    /// stdout as it arrives: the preamble before the marker dropped, the
    /// payload after it kept to its ceiling.
    nonisolated struct FramedOutput {
        let marker: [UInt8]
        let maxBytes: Int?
        let limit: Int?
        /// The payload so far — everything, when there is no marker.
        private(set) var payload = Data()
        private(set) var isFramed: Bool
        /// The ceiling was passed: the command is to be ended.
        private(set) var overflowed = false
        /// Preamble not yet ruled out as the start of the marker.
        private var pending: [UInt8] = []
        private var preambleCount = 0

        init(marker: [UInt8], maxBytes: Int?, limit: Int?) {
            self.marker = marker
            self.maxBytes = maxBytes
            self.limit = limit
            isFramed = marker.isEmpty
        }

        mutating func append(_ bytes: ArraySlice<UInt8>) {
            guard isFramed else { return seek(bytes) }
            if let limit, payload.count + bytes.count > limit {
                payload.append(contentsOf: bytes.prefix(max(0, limit + 1 - payload.count)))
                overflowed = true
                return
            }
            let remaining = maxBytes.map { max(0, $0 + 1 - payload.count) } ?? bytes.count
            payload.append(contentsOf: bytes.prefix(remaining))
        }

        /// Looks for the marker across reads; once found, what follows it
        /// is payload.
        private mutating func seek(_ bytes: ArraySlice<UInt8>) {
            pending.append(contentsOf: bytes)
            preambleCount += bytes.count
            if let start = Self.range(of: marker, in: pending) {
                let rest = pending[(start + marker.count)...]
                isFramed = true
                pending = []
                append(rest)
                return
            }
            if preambleCount > RemoteFileService.preambleLimit {
                overflowed = true
                return
            }
            // Only a tail shorter than the marker can still begin it.
            if pending.count >= marker.count {
                pending.removeFirst(pending.count - (marker.count - 1))
            }
        }

        private static func range(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
            guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
            for start in 0...(haystack.count - needle.count)
            where haystack[start] == needle[0] && haystack[start..<(start + needle.count)].elementsEqual(needle) {
                return start
            }
            return nil
        }
    }

    /// The socket Terminal multiplexes a destination's connections through.
    ///
    /// Nil when the path would be too long for a Unix socket, in which case
    /// each request pays for its own connection — slower, but every
    /// alternative shortening involves a directory other users can write to,
    /// and an attacker-placed socket is an ssh connection under their control.
    private nonisolated static func controlPath(for destination: RemoteShellDestination) -> String? {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let identity = ([destination.destination] + destination.reachOptions + destination.launchIdentity)
            .joined(separator: "\u{0}")
        for byte in identity.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent(String(format: "terminal-ssh-%016llx", hash))
        // `sun_path` is 104 bytes on Darwin, and ssh appends nothing to a
        // literal `ControlPath`.
        return path.utf8.count < 104 ? path : nil
    }

    /// The most specific line of ssh's diagnostics, made safe to show.
    private nonisolated static func message(from stderr: String) -> String? {
        guard let last = visibleLines(of: stderr).last else { return nil }
        return last.count > 200 ? String(last.prefix(200)) + "…" : last
    }

    /// Remote-influenced text made safe to show, keeping its shape.
    ///
    /// Anything a remote command writes is on its way into the interface, so
    /// control characters come out and both the line count and each line's
    /// length are capped; a banner, a motd, or a hostile diagnostic should not
    /// be able to redraw the panel or run it out of memory.
    public nonisolated static func sanitized(_ text: String, maxLines: Int = 20) -> String {
        let lines = visibleLines(of: text)
        let kept = lines.prefix(maxLines).map { line in
            line.count > 500 ? String(line.prefix(500)) + "…" : line
        }
        let elided = lines.count - kept.count
        return elided > 0
            ? (kept + [String(localized: "…and \(elided) more lines", bundle: .module)])
                .joined(separator: "\n")
            : kept.joined(separator: "\n")
    }

    /// `text` split into non-empty lines with every non-printing scalar taken
    /// out. Line separators are what the split consumed, so nothing here can
    /// reintroduce one.
    private nonisolated static func visibleLines(of text: String) -> [String] {
        text
            .split(whereSeparator: \.isNewline)
            .map { line -> String in
                let visible = line.unicodeScalars.filter { scalar in
                    switch scalar.properties.generalCategory {
                    case .control, .format, .lineSeparator, .paragraphSeparator: false
                    default: true
                    }
                }
                return String(String.UnicodeScalarView(visible))
                    .trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
