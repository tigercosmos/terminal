//
//  RemoteCommandBoundsTests.swift
//  TerminalCore
//

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing

@testable import TerminalCore

/// What a remote command can do to the reader of its output, short of a
/// real host: the far side is a local `sh` running the very command line
/// ssh would hand the remote login shell, behind whatever that shell prints
/// first.
struct RemoteCommandBoundsTests {
    private let destination = RemoteShellDestination(destination: "test", reachOptions: [])
    /// This test's own, as each command's is.
    private let marker = RemoteFileService.newPayloadMarker()

    /// `sh -c` running `preamble`, then the remote command line for `script`,
    /// as a login shell with a startup file that prints would.
    private func remote(_ script: String, arguments: [String] = [], preamble: String = "") throws -> Process {
        let command = try #require(RemoteFileService.sshInvocation(
            script: script, arguments: arguments, on: destination, marker: marker
        ).last)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", preamble + command]
        return process
    }

    private func shell(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }

    // MARK: - Framing

    @Test func aLoginShellsGreetingIsNotPartOfTheOutput() throws {
        // The first byte a reader takes for a flag, and NUL-separated
        // records a greeting would glue itself to.
        let process = try remote("printf w; printf \"p/srv\\\\0fa.txt\\\\0\"",
                                 preamble: "echo Welcome to the build host; printf \"no newline\"; ")
        let result = RemoteFileService.capture(process, timeout: 5, marker: marker)
        #expect(result.status == 0)
        #expect(result.stdout == Data("wp/srv\u{0}fa.txt\u{0}".utf8))
    }

    /// The marker was one public constant, and the reader framed at its
    /// first appearance: a startup file printing it, then a listing of its
    /// own, had the Files panel show that listing. Each command now has a
    /// marker of its own, which nothing on the far side has seen before.
    @Test func aGreetingThatPrintsAMarkerCannotForgeTheOutput() throws {
        let forged = "printf \"\\036TERMINAL-REMOTE-PAYLOAD-8C1F\\037p/tmp\\0ffake\\0\"; "
        let process = try remote("printf w; printf \"p/srv\\\\0fa.txt\\\\0\"", preamble: forged)
        let result = RemoteFileService.capture(process, timeout: 5, marker: marker)
        #expect(result.status == 0)
        #expect(result.stdout == Data("wp/srv\u{0}fa.txt\u{0}".utf8))

        // Never the same twice, so one seen is no use for the next.
        let markers = Set((0..<64).map { _ in RemoteFileService.newPayloadMarker() })
        #expect(markers.count == 64)
        #expect(!markers.contains(Array("\u{1E}TERMINAL-REMOTE-PAYLOAD-8C1F\u{1F}".utf8)))
    }

    @Test func theCeilingCountsFromTheScriptsOwnOutput() throws {
        let process = try remote("printf 0123456789", preamble: "head -c 5000 /dev/zero; ")
        let result = RemoteFileService.capture(
            process, maxBytes: 4, timeout: 5, marker: marker
        )
        #expect(result.status == 0)
        #expect(result.stdout == Data("01234".utf8))
    }

    @Test func aMarkerSplitAcrossReadsIsStillFound() {
        var output = RemoteFileService.FramedOutput(marker: marker, maxBytes: nil, limit: nil)
        let stream = Array("banner\n".utf8) + marker + Array("payload".utf8)
        for byte in stream { output.append([byte][...]) }
        #expect(output.isFramed && output.payload == Data("payload".utf8))
        var marked = RemoteFileService.FramedOutput(marker: marker, maxBytes: nil, limit: nil)
        marked.append((Array(marker.prefix(5)) + Array("x".utf8) + marker.dropFirst(5))[...])
        #expect(!marked.isFramed, "a broken marker is not the marker")
    }

    @Test func aShellThatNeverRanTheScriptFailsCleanly() {
        let process = shell("echo Welcome; exit 0")
        let result = RemoteFileService.capture(process, timeout: 5, marker: marker)
        #expect(result.status == RemoteFileService.unframedStatus)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }

    @Test func sshsOwnFailureKeepsItsStatus() {
        let process = shell("echo 'Permission denied (publickey).' >&2; exit 255")
        let result = RemoteFileService.capture(process, timeout: 5, marker: marker)
        #expect(result.status == 255)
        #expect(result.stderr.contains("Permission denied"))
    }

    @Test func theRemoteCommandLineStaysOneLineWithNoControlCharacters() throws {
        let command = try #require(RemoteFileService.sshInvocation(
            script: "exit 0", arguments: ["a b"], on: destination, marker: marker
        ).last)
        #expect(!command.unicodeScalars.contains { $0.properties.generalCategory == .control })
    }

    // MARK: - Ceilings and deadlines

    @Test func everyCommandHasACeilingAndADeadlineUnlessItsCallerSetsThem() {
        let unset = RemoteFileService.bounds(maxBytes: nil, timeout: nil)
        #expect(unset.outputLimit == RemoteFileService.defaultMaxBytes)
        #expect(unset.timeout == RemoteFileService.defaultTimeout)
        let set = RemoteFileService.bounds(maxBytes: 10, timeout: 240)
        #expect(set.outputLimit == nil, "a caller's own ceiling is drained past, as before")
        #expect(set.timeout == 240)
    }

    /// A listing that ran out of time is the connection's failure, which
    /// the Files panel shows with Retry — not a folder taken for empty.
    @Test func aCommandThatNeverAnsweredIsTheConnectionsFailure() {
        for status in [RemoteFileService.timedOutStatus, RemoteFileService.tooMuchOutputStatus,
                       RemoteFileService.unframedStatus, 255] {
            guard case .unreachable(let message) = RemoteFileService.failure(status: status, stderr: "Too slow.") else {
                Issue.record("status \(status) is not a connection failure")
                continue
            }
            #expect(message == "Too slow.")
        }
        #expect(RemoteFileService.failure(status: 3, stderr: "") != nil)
        #expect(RemoteFileService.failure(status: 0, stderr: "") == nil)
    }

    @Test func outputWithoutEndEndsTheCommand() {
        let start = ContinuousClock.now
        let result = RemoteFileService.capture(shell("exec yes"), outputLimit: 1 << 20, timeout: 20)
        #expect(result.status == RemoteFileService.tooMuchOutputStatus)
        #expect(result.stdout.count <= (1 << 20) + 1)
        #expect(!result.stderr.isEmpty)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func aGreetingWithoutEndIsBoundedToo() {
        let result = RemoteFileService.capture(
            shell("exec yes Welcome"), timeout: 20, marker: marker
        )
        #expect(result.status == RemoteFileService.tooMuchOutputStatus)
        #expect(result.stdout.isEmpty)
    }

    @Test func onlyTheTailOfStderrIsKept() {
        let result = RemoteFileService.capture(
            shell("head -c 3000000 /dev/zero | tr \"\\000\" x >&2; echo; echo REASON >&2"), timeout: 20
        )
        #expect(result.status == 0)
        #expect(result.stderr.utf8.count <= 2 * RemoteFileService.retainedStderrBytes)
        #expect(result.stderr.hasSuffix("REASON\n"))
    }

    /// A `ProxyCommand` is ssh's child: a timeout ends it with ssh.
    ///
    /// Linux only, because only there does it hold: Foundation on Linux
    /// starts ssh as the leader of a process group of its own, which the
    /// timeout ends whole. On Darwin `Process` leaves the child in the app's
    /// group, so the timeout signals ssh alone and a `ProxyCommand` helper
    /// outlives it — a known gap, to be closed by spawning ssh in a group of
    /// its own there (`posix_spawn` with `POSIX_SPAWN_SETPGROUP`), which
    /// cannot be built or run from this branch's Linux machine.
    #if os(Linux)
    @Test func aTimeoutEndsWhatTheCommandStarted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appendingPathComponent("helper").path
        let result = RemoteFileService.capture(
            shell("sleep 30 & echo $! > \"\(pidFile)\"; wait"), timeout: 0.5
        )
        #expect(result.status == RemoteFileService.timedOutStatus)
        let text = try String(contentsOfFile: pidFile, encoding: .utf8)
        let helper = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = Date().addingTimeInterval(3)
        while isAlive(helper), Date() < deadline { usleep(20_000) }
        #expect(!isAlive(helper), "the helper went with the command")
        if isAlive(helper) { kill(helper, SIGKILL) }
    }
    #endif

    /// Alive and not a zombie waiting for its parent.
    private func isAlive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        let stat = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)) ?? ""
        return !(stat.split(separator: ")").last?.trimmingCharacters(in: .whitespaces).hasPrefix("Z") ?? false)
        #else
        return true
        #endif
    }

    // MARK: - Names and directories, exactly

    @Test func aNameThatIsNotUTF8IsDroppedRatherThanRepaired() throws {
        var output = Data("p/srv\u{0}fgood.txt\u{0}".utf8)
        output.append(contentsOf: [UInt8(ascii: "f"), 0x62, 0xFF, 0x61, 0])
        output.append(contentsOf: Array("dsub\u{0}".utf8))
        let listing = try RemoteFileService.listing(from: output)
        #expect(listing.directory == "/srv")
        #expect(listing.entries == [
            RemoteFileService.Entry(name: "good.txt", isDirectory: false),
            RemoteFileService.Entry(name: "sub", isDirectory: true),
        ])
        var badRoot = Data([UInt8(ascii: "p"), 0x2F, 0xFF, 0])
        badRoot.append(contentsOf: Array("fa\u{0}".utf8))
        #expect(throws: RemoteFileService.Failure.self) { try RemoteFileService.listing(from: badRoot) }
    }

    /// OSC 7 is held to what the `/proc` answer is held to.
    @Test func aReportedDirectoryMustBeAbsoluteAndPrintable() {
        for path in ["tmp", "", "/srv/a\u{7}b", "/srv/\u{1b}[31m"] {
            let root = RemoteRoot.locate(report: (host: "test", path: path), connection: nil, on: destination)
            #expect(root == .loginDirectory, "\(path.debugDescription) is not a directory to follow")
        }
        let root = RemoteRoot.locate(report: (host: "test", path: "/srv/app"), connection: nil, on: destination)
        #expect(root == .located("/srv/app"))
    }

    // MARK: - The pane's own way of running ssh

    @Test func aDestinationWithNoLaunchContextNamesTheSocketItAlwaysDid() {
        #expect(destination.launchIdentity.isEmpty)
        var located = destination
        located.workingDirectory = "/work"
        #expect(located != destination, "another directory can be another host")
        #expect(!located.launchIdentity.isEmpty)
    }

    @Test func terminalsSshRunsWhereTheUsersRanWithItsAgent() throws {
        var context = destination
        context.workingDirectory = FileManager.default.temporaryDirectory.path
        context.agentSocket = "/run/user/agent.sock"
        let process = Process()
        var environment = ["SSH_AUTH_SOCK": "/app/agent", "HOME": "/home/me"]
        context.applyLaunchContext(to: process, environment: &environment)
        #expect(process.currentDirectoryURL?.path == FileManager.default.temporaryDirectory.path)
        #expect(environment == ["SSH_AUTH_SOCK": "/run/user/agent.sock", "HOME": "/home/me"])
        context.agentSocket = ""
        context.applyLaunchContext(to: process, environment: &environment)
        #expect(environment["SSH_AUTH_SOCK"] == nil, "a pane whose ssh had no agent gets none")
    }

    #if os(Linux)
    @Test func thePanesSshsDirectoryAndAgentAreReadFromTheKernel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A fake socket path; nothing here is an agent. A value that is not
        // an absolute path is no agent at all, never "use the app's own".
        for agent: String? in ["/tmp/agent-test/agent.123", nil, "agent.sock", ""] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["5"]
            process.currentDirectoryURL = directory
            var environment = ["PATH": "/usr/bin:/bin", "SECRET": "not for Terminal"]
            environment["SSH_AUTH_SOCK"] = agent
            process.environment = environment
            try process.runWithDefaultSignals()
            defer { process.terminate() }
            let context = processSSHLaunchContext(pid: process.processIdentifier)
            #expect(context.workingDirectory == directory.resolvingSymlinksInPath().path)
            #expect(context.agentSocket == (agent?.hasPrefix("/") == true ? agent : ""))
        }
        // A process that cannot be read — gone — has no agent either.
        #expect(processSSHLaunchContext(pid: Int32.max).agentSocket == "")
    }
    #endif
}
