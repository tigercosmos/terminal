//
//  AgentEnvironment.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// Everything the agent monitor reads from or does to the world outside the
/// model: the panes' processes, the kernel's view of them, the agents' own
/// files, the clock, and the remote probe. A value of closures so a test
/// can script every one, and so the monitor never reaches the user's real
/// home: the home and the environment variables the agents' files are found
/// through are fields here, which the app fills in and a test points at a
/// temporary directory.
///
/// `live(homeURL:variables:)` is the app's; every field of it is what macOS
/// reads directly.
public struct AgentEnvironment {
    // MARK: The pane

    /// The PTY's foreground process group leader.
    public var foregroundPID: @MainActor (TerminalSession) -> Int32?
    /// The shell the pane started.
    public var shellPID: @MainActor (TerminalSession) -> Int32?
    /// Whether the shell sits at its prompt with nothing running — what
    /// typing a command line into it needs.
    public var isShellAvailable: @MainActor (TerminalSession) -> Bool
    /// The ssh destination the pane's foreground job connects to, if any.
    public var remoteDestination: @MainActor (TerminalSession) -> RemoteShellDestination?
    /// Typed input: a newline in it is Return.
    public var sendText: @MainActor (TerminalSession, String) -> Void
    /// A paste, inside bracketed-paste markers when the program asked.
    public var sendPaste: @MainActor (TerminalSession, String) -> Void

    // MARK: Processes

    /// Which agent CLI a process is, from its executable and argv — never
    /// from anything the terminal shows.
    public var recognize: (Int32) -> KeroAgentKind?
    /// Sendable, like `openFilePaths`: a Codex pane's descriptors are
    /// walked off the main actor (`refreshCodexReference`).
    public var childPIDs: @Sendable (Int32) -> [Int32]
    public var openFilePaths: @Sendable (Int32) -> [String]
    public var workingDirectory: (Int32) -> String?
    public var startDate: (Int32) -> Date?
    /// When a process started, in the kernel's clock ticks since boot
    /// (`/proc/<pid>/stat`); nil once it has exited. With the PID it tells an
    /// agent from a later process that reuses the PID. Ticks rather than
    /// `startDate`, which is placed on the wall clock and so moves with it.
    public var processStart: (Int32) -> UInt64?
    /// Sendable: on Linux it walks `/proc`, so the remote probe runs it on
    /// its worker rather than on the main actor.
    public var sshConnection: @Sendable (Int32) -> SSHConnection?
    /// One bounded enquiry over a pane's ssh connection, run off the main
    /// actor.
    public var probeRemote: @Sendable (SSHConnection, TimeInterval, RemoteShellDestination)
        -> Result<RemoteAgent?, RemoteAgent.ProbeFailure>

    // MARK: Files

    /// The home the agents' own files are found under: Claude Code's
    /// registry and transcripts, Codex's threads.
    public var homeURL: URL
    /// The variables those locations honour (`CLAUDE_CONFIG_DIR`,
    /// `CODEX_HOME`).
    public var variables: [String: String]
    /// A bounded read of a regular file — never a FIFO or device, which a
    /// directory writable by anything running as the user could hold.
    public var readFile: (URL, Int) -> Data?

    // MARK: Time

    public var now: () -> Date
    /// Runs `body` on the main actor after `delay`.
    public var after: (Duration, @escaping @MainActor () -> Void) -> Void

    public init(
        foregroundPID: @escaping @MainActor (TerminalSession) -> Int32?,
        shellPID: @escaping @MainActor (TerminalSession) -> Int32?,
        isShellAvailable: @escaping @MainActor (TerminalSession) -> Bool,
        remoteDestination: @escaping @MainActor (TerminalSession) -> RemoteShellDestination?,
        sendText: @escaping @MainActor (TerminalSession, String) -> Void,
        sendPaste: @escaping @MainActor (TerminalSession, String) -> Void,
        recognize: @escaping (Int32) -> KeroAgentKind?,
        childPIDs: @escaping @Sendable (Int32) -> [Int32],
        openFilePaths: @escaping @Sendable (Int32) -> [String],
        workingDirectory: @escaping (Int32) -> String?,
        startDate: @escaping (Int32) -> Date?,
        processStart: @escaping (Int32) -> UInt64?,
        sshConnection: @escaping @Sendable (Int32) -> SSHConnection?,
        probeRemote: @escaping @Sendable (SSHConnection, TimeInterval, RemoteShellDestination)
            -> Result<RemoteAgent?, RemoteAgent.ProbeFailure>,
        homeURL: URL, variables: [String: String],
        readFile: @escaping (URL, Int) -> Data?,
        now: @escaping () -> Date,
        after: @escaping (Duration, @escaping @MainActor () -> Void) -> Void
    ) {
        self.foregroundPID = foregroundPID
        self.shellPID = shellPID
        self.isShellAvailable = isShellAvailable
        self.remoteDestination = remoteDestination
        self.sendText = sendText
        self.sendPaste = sendPaste
        self.recognize = recognize
        self.childPIDs = childPIDs
        self.openFilePaths = openFilePaths
        self.workingDirectory = workingDirectory
        self.startDate = startDate
        self.processStart = processStart
        self.sshConnection = sshConnection
        self.probeRemote = probeRemote
        self.homeURL = homeURL
        self.variables = variables
        self.readFile = readFile
        self.now = now
        self.after = after
    }

    /// The real panes, processes and files, with the agents' files found
    /// under `homeURL` through `variables`.
    public static func live(homeURL: URL, variables: [String: String]) -> AgentEnvironment {
        AgentEnvironment(
            foregroundPID: { $0.surface?.foregroundPID },
            shellPID: { $0.shellPID },
            isShellAvailable: { session in
                guard !session.hasExited, let shell = session.shellPID, shell > 0 else { return false }
                return session.surface?.foregroundPID == shell && session.commandLifecycle.phase != .executing
            },
            remoteDestination: { $0.remoteDestination },
            sendText: { session, text in session.sendCommand(text) },
            sendPaste: { session, text in session.surface?.sendPaste(text) },
            recognize: { KeroAgentKind.recognize(processID: $0) },
            childPIDs: { processChildPIDs(pid: $0) },
            openFilePaths: { processOpenFilePaths(pid: $0) },
            workingDirectory: { processWorkingDirectory(pid: $0) },
            startDate: { processStartDate(pid: $0) },
            // Read on every tick for each pane with a job in front.
            processStart: { TerminalCore.processStartTicks(pid: $0) },
            sshConnection: { TerminalCore.sshConnection(pid: $0) },
            probeRemote: { connection, timeout, destination in
                RemoteAgent.probe(connection: connection, timeout: timeout, on: destination)
            },
            homeURL: homeURL, variables: variables,
            readFile: { readRegularFilePrefix(at: $0, maxBytes: $1) },
            now: { Date() },
            after: { delay, body in
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    body()
                }
            }
        )
    }
}
