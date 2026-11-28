//
//  AutomationService.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalCLIService.swift at c8401e4.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import AgentModel
import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// What the `terminal` command and agents reach in a running app: the
/// automation socket, the secrets that authorize it, the router behind it,
/// and the environment every pane's shell carries to find it — the Linux
/// counterpart of the macOS `TerminalCLIService`.
///
/// The app makes one at startup, after the workspace and before the first
/// terminal, hands `cliEnvironment` to the sessions factory, and calls
/// `stop()` at quit. With no runtime directory to put the socket in, or one
/// that is not private, `init` throws and the app runs without automation.
///
/// Ownership: the app owns the service; the service owns the router, the
/// socket server and the files it made. Every request is read off the main
/// thread and answered on the main actor (`AutomationSocketServer`).
public final class AutomationService {
    public struct Configuration {
        public var pid: Int32
        /// Writes the driver bridge (`AutomationBridge`). Honoured only in a
        /// debug build, as on macOS; the default reads `TERMINAL_AUTOMATION=1`
        /// from the app's own environment.
        public var armed: Bool
        /// The `terminal` command each pane's `PATH` should find. By default
        /// `terminal-cli` beside the app's executable; nil, or a file that is
        /// not there, leaves `PATH` alone.
        public var commandExecutable: URL?
        /// The `PATH` panes inherit, with the command's directory put first.
        public var inheritedPath: String
        public var limits: AutomationSocketServer.Limits

        public init(
            pid: Int32 = getpid(),
            armed: Bool = Configuration.armedByEnvironment(),
            commandExecutable: URL? = Configuration.defaultCommandExecutable(),
            inheritedPath: String = ProcessInfo.processInfo.environment["PATH"]
                ?? "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin",
            limits: AutomationSocketServer.Limits = AutomationSocketServer.Limits()
        ) {
            self.pid = pid
            self.armed = armed
            self.commandExecutable = commandExecutable
            self.inheritedPath = inheritedPath
            self.limits = limits
        }

        public static func armedByEnvironment(
            _ environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Bool {
            #if DEBUG
            environment[AutomationEnvironment.armed] == "1"
            #else
            false
            #endif
        }

        /// `terminal-cli` in the app executable's directory, as SwiftPM
        /// builds them side by side — and as macOS bundles `terminal` beside
        /// the app.
        public static func defaultCommandExecutable() -> URL? {
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("terminal-cli")
        }
    }

    public let router: AutomationRouter
    public let directory: AutomationRuntimeDirectory
    public let socketPath: String
    /// Where the driver bridge was written; nil unless armed.
    public private(set) var bridgeURL: URL?
    /// The directory holding the `terminal` link panes find first on `PATH`.
    public private(set) var commandDirectory: URL?

    let capabilities: AutomationCapabilities
    private let configuration: Configuration
    private var server: AutomationSocketServer?
    private var skillPath: String?

    public init(workspace: Workspace, paths: AppPaths, configuration: Configuration = Configuration()) throws {
        self.configuration = configuration
        directory = AutomationRuntimeDirectory.location(paths: paths)
        try directory.prepare()
        directory.removeStaleEntries(currentPID: configuration.pid)
        socketPath = directory.socketURL(pid: configuration.pid).path
        capabilities = AutomationCapabilities(armed: configuration.armed)
        router = AutomationRouter(workspace: workspace, capabilities: capabilities)
        // Through `AppResources`: `Bundle.main` is the binary's directory
        // on Linux, which holds no skill.
        skillPath = try? KeroAutomationSkill.bundledSkillURL(bundle: AppResources.bundle ?? .main).path

        server = try AutomationSocketServer(path: socketPath, limits: configuration.limits) { [weak self] request, peer, reply in
            // On the worker that read the request, before any hop: a token
            // no secret could be is refused here, so a flood of them never
            // reaches the main loop.
            guard AutomationCapabilities.hasSecretLength(request.token) else {
                return reply(.failure(
                    id: request.id, code: "unauthorized",
                    message: "The terminal automation capability is invalid or expired."
                ))
            }
            // Who asked, as the kernel says — a theme preview is that
            // process's — with its start time read now, before the wait for
            // the main actor, so the PID cannot meanwhile have gone to
            // another process. Where `/proc` does not show that start time
            // (`hidepid`, another PID namespace), the PID alone, which is
            // weaker (`AutomationProcessIdentity`); nil only when no process
            // has the PID. Only a theme request needs it.
            let process = request.method.hasPrefix("theme.")
                ? AutomationProcessIdentity.current(pid: peer.pid) : nil
            Task { @MainActor in
                // A request read before `stop()` whose turn on the main
                // actor comes after it is answered, never routed: the
                // workspace is being taken down.
                guard let self, !self.router.isStopped else {
                    return reply(.failure(id: request.id, code: "unavailable", message: "Terminal is quitting."))
                }
                reply(await self.router.route(request, peer: process))
            }
        }
        commandDirectory = makeCommandLink()
        if let driverSecret = capabilities.driverSecret {
            let url = directory.bridgeURL(pid: configuration.pid)
            do {
                try AutomationBridge(pid: configuration.pid, socket: socketPath, token: driverSecret).write(to: url)
                bridgeURL = url
            } catch {
                stop()
                throw error
            }
        }
    }

    /// Brings the window forward after the command opens a project.
    public var presentWindow: (@MainActor () -> Void)? {
        get { router.presentWindow }
        set { router.presentWindow = newValue }
    }

    /// The panes' agents, for the `agent.*` methods; nil answers them
    /// `not_available`. The app owns the monitor.
    public var agents: AgentMonitor? {
        get { router.agents }
        set { router.agents = newValue }
    }

    /// What `terminal +themes --list` prints; nil until the app sets it.
    public var themeCatalog: (@MainActor () -> AutomationThemeCatalog)? {
        get { router.themeCatalog }
        set { router.themeCatalog = newValue }
    }

    // MARK: - The pane environment

    /// For `TerminalSurfaceFactory.cliEnvironment`. Holds the service
    /// weakly; after `stop()` it hands out nothing.
    public var cliEnvironment: @MainActor (TerminalSession) -> [String: String] {
        { [weak self] session in self?.terminalEnvironment(for: session) ?? [:] }
    }

    /// The variables one session's shell carries — see
    /// `AutomationEnvironment` for what each holds. Each call issues a fresh
    /// capability for `session`, as on macOS.
    public func terminalEnvironment(for session: TerminalSession) -> [String: String] {
        guard server != nil else { return [:] }
        var environment = [
            AutomationEnvironment.cliState: socketPath,
            AutomationEnvironment.cliToken: capabilities.launchSecret,
            AutomationEnvironment.cliBundle: TerminalCLIProtocol.bundleIdentifier,
            // Not `TERMINAL_AUTOMATION`: that name arms the debug-only
            // driver bridge, a different thing.
            AutomationEnvironment.agentAutomation: "1",
            AutomationEnvironment.agentAutomationHelp: AutomationEnvironment.helpCommand,
            AutomationEnvironment.agentAutomationSocket: socketPath,
            AutomationEnvironment.agentAutomationToken: capabilities.issue(for: session),
            AutomationEnvironment.sessionID: session.id.uuidString,
        ]
        if let skillPath { environment[AutomationEnvironment.agentAutomationSkill] = skillPath }
        if let commandDirectory {
            environment["PATH"] = "\(commandDirectory.path):\(configuration.inheritedPath)"
        }
        // A debug app launched from one of these shells would otherwise
        // inherit the arming and write a bridge of its own.
        if configuration.armed { environment[AutomationEnvironment.armed] = "" }
        return environment
    }

    // MARK: - Quitting

    /// Closes the socket and removes what the service made: the socket, the
    /// bridge, the command link. Call at quit; idempotent. A crash leaves
    /// them for the next launch's stale-entry sweep.
    ///
    /// Synchronous about requests: once it returns, none acts on the
    /// workspace. One already read but not yet routed, and one waiting
    /// inside the router, are answered `unavailable` when their turn comes.
    public func stop() {
        router.isStopped = true
        server?.stop()
        server = nil
        if let bridgeURL {
            unlink(bridgeURL.path)
            self.bridgeURL = nil
        }
        if let commandDirectory {
            unlink(commandDirectory.appendingPathComponent(AutomationRuntimeDirectory.commandName).path)
            rmdir(commandDirectory.path)
            self.commandDirectory = nil
        }
    }

    /// `bin-<pid>/terminal` → the command, so a pane's `PATH` finds it under
    /// its macOS name whatever the build calls the binary, and finds nothing
    /// else from the build directory. Nil when there is no command to link.
    private func makeCommandLink() -> URL? {
        guard let executable = configuration.commandExecutable,
              FileManager.default.isExecutableFile(atPath: executable.path)
        else { return nil }
        let bin = directory.binDirectory(pid: configuration.pid)
        let link = bin.appendingPathComponent(AutomationRuntimeDirectory.commandName)
        if mkdir(bin.path, 0o700) != 0, errno != EEXIST { return nil }
        // One that was there already must be this user's and closed to
        // everyone else — a runtime directory left open by hand could hold
        // one planted by someone else. Every pane looks in it first on
        // `PATH`, so whoever could write in it could put any program in
        // place of `terminal`.
        guard AutomationRuntimeDirectory(url: bin).isPrivate() else { return nil }
        // A leftover of this PID's: a dead instance's, or an earlier
        // service in this process.
        if AutomationRuntimeDirectory.fileType(link.path) == S_IFLNK { unlink(link.path) }
        guard symlink(executable.standardizedFileURL.path, link.path) == 0 else { return nil }
        return bin
    }
}
