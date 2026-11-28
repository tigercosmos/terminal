//
//  CodexIntegration.swift
//  TerminalLinux
//
//  Ported from terminal/CodexIntegrationInstaller.swift at c8401e4.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore

/// Codex's lifecycle plugin, installed and removed by running the user's own
/// `codex` — the only way Codex takes a plugin (`KeroCodexPlugin`): Terminal
/// writes a local marketplace in its own data folder, and `codex plugin add`
/// copies the plugin into Codex's cache. Terminal never writes Codex's
/// configuration itself.
///
/// The work runs off the main actor: finding `codex` starts the user's login
/// shell, and Codex takes seconds. Every way out to the system — the login
/// shell's `PATH`, running a command — is a closure, so a test never runs
/// the real `codex` or a real shell.
public nonisolated struct CodexIntegration: Sendable {
    /// One command's exit status and its output's tail.
    public struct Outcome: Sendable, Equatable {
        public var status: Int32
        public var output: String

        public init(status: Int32, output: String) {
            self.status = status
            self.output = output
        }
    }

    public var homeURL: URL
    public var variables: [String: String]
    /// The hook file Codex installs, verified to be Terminal's; nil when
    /// the build has none.
    public var bundledHooks: Data?
    /// Terminal's own folder holding the marketplace Codex installs from.
    public var marketplace: URL
    /// The `PATH` the user's login shell sets up, which a desktop app does
    /// not inherit.
    public var loginShellPath: @Sendable () -> String?
    /// Runs `executable` with `arguments` and `environment`, bounded by
    /// `timeout` seconds.
    public var run: @Sendable (_ executable: URL, _ arguments: [String], _ environment: [String: String],
                               _ timeout: TimeInterval) -> Outcome

    public init(
        homeURL: URL, variables: [String: String], bundledHooks: Data?, marketplace: URL,
        loginShellPath: @escaping @Sendable () -> String? = { CodexIntegration.userLoginShellPath() },
        run: @escaping @Sendable (URL, [String], [String: String], TimeInterval) -> Outcome = {
            CodexIntegration.runProcess($0, arguments: $1, environment: $2, timeout: $3)
        }
    ) {
        self.homeURL = homeURL
        self.variables = variables
        self.bundledHooks = bundledHooks
        self.marketplace = marketplace
        self.loginShellPath = loginShellPath
        self.run = run
    }

    var codexHome: URL { KeroCodexPlugin.codexHome(homeURL: homeURL, environment: variables) }

    /// Installs the plugin where Codex is set up. Nil on success or when
    /// there is nothing to do; otherwise why not, for Settings.
    public func install() -> String? {
        // Like the other integrations: nothing is made for an agent the
        // user does not have.
        guard AgentFileSystem.isDirectory(codexHome) else { return nil }
        guard let hooks = bundledHooks else { return AgentText.integrationsMissing }
        // Current includes a plugin the user switched off in Codex itself:
        // that is their call, and re-enabling it at every launch would undo it.
        if KeroCodexPlugin.isCurrent(codexHome: codexHome, hooks: hooks) { return nil }
        do {
            try KeroCodexPlugin.writeMarketplace(at: marketplace, hooks: hooks)
        } catch {
            return AgentText.codexPrepareFailed(error.localizedDescription)
        }
        return runCodex(KeroCodexPlugin.installArguments(marketplace: marketplace))
    }

    /// Removes the plugin when Codex lists it, and Terminal's marketplace.
    public func uninstall() -> String? {
        guard KeroCodexPlugin.isInstalled(codexHome: codexHome) else {
            removeMarketplace()
            return nil
        }
        // Both steps run even when the first fails: a plugin Codex no longer
        // lists still leaves its marketplace entry. The folder Codex installs
        // from goes only once Codex has let go of it.
        let problem = runCodex(KeroCodexPlugin.uninstallArguments, stopAtFailure: false)
        if problem == nil { removeMarketplace() }
        return problem
    }

    /// Whether a removal is still owed: the plugin is listed while the
    /// setting is off.
    public var isInstalled: Bool { KeroCodexPlugin.isInstalled(codexHome: codexHome) }

    /// The files `KeroCodexPlugin.writeMarketplace` writes, one by one, then
    /// its folders when empty — never the tree as a whole.
    func removeMarketplace() {
        let plugin = "plugins/\(KeroCodexPlugin.pluginName)"
        for file in [".agents/plugins/marketplace.json", "\(plugin)/.codex-plugin/plugin.json", "\(plugin)/hooks/hooks.json"] {
            let url = marketplace.appendingPathComponent(file)
            if AgentFileSystem.kind(url) == .file { try? AgentFileSystem.unlink(url) }
        }
        for folder in [".agents/plugins", ".agents", "\(plugin)/.codex-plugin", "\(plugin)/hooks", plugin, "plugins", ""] {
            AgentFileSystem.removeIfEmpty(folder.isEmpty ? marketplace : marketplace.appendingPathComponent(folder))
        }
    }

    private func runCodex(_ invocations: [[String]], stopAtFailure: Bool = true) -> String? {
        guard let path = loginShellPath(), let codex = KeroCodexPlugin.executable(named: "codex", onPath: path) else {
            return AgentText.codexCommandMissing
        }
        var environment = ProcessInfo.processInfo.environment
        // `codex` from npm is a Node script; Node is found on the same PATH.
        environment["PATH"] = path
        environment["HOME"] = homeURL.path
        for (name, value) in variables where name == "CODEX_HOME" { environment[name] = value }
        var firstProblem: String?
        for arguments in invocations {
            let result = run(codex, arguments, environment, 60)
            guard result.status == 0 else {
                // The last lines say why; the rest is noise in a Settings note.
                let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: "\n").suffix(3).joined(separator: "\n")
                firstProblem = firstProblem ?? AgentText.codexCommandFailed(arguments.joined(separator: " "), detail)
                if stopAtFailure { break }
                continue
            }
        }
        return firstProblem
    }

    // MARK: - The system's

    /// The PATH the user's shell sets up — interactive as well as login,
    /// since version managers such as nvm load from the interactive rc file.
    /// Only the PATH is taken; asking the shell for `codex` can return an
    /// alias.
    public static func userLoginShellPath() -> String? {
        let shell = UserDirectories.loginShell()
        let marker = "TERMINAL-LOGIN-PATH"
        let script = URL(fileURLWithPath: shell).lastPathComponent == "fish"
            ? "echo \(marker); string join : $PATH"
            : "printf '%s\\n%s\\n' \(marker) \"$PATH\""
        let result = runProcess(
            URL(fileURLWithPath: shell), arguments: ["-l", "-i", "-c", script],
            environment: ProcessInfo.processInfo.environment, timeout: 15
        )
        let lines = result.output.split(separator: "\n", omittingEmptySubsequences: false)
        guard let index = lines.lastIndex(where: { $0 == marker }), lines.indices.contains(index + 1) else {
            return nil
        }
        let path = String(lines[index + 1])
        return path.isEmpty ? nil : path
    }

    /// Runs a command with no terminal and no input, bounded by `timeout`;
    /// output read as it arrives, keeping only its tail.
    public static func runProcess(
        _ executable: URL, arguments: [String], environment: [String: String], timeout: TimeInterval
    ) -> Outcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        // A shell or `codex` that wants to ask something gets end-of-file
        // instead of waiting forever.
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        let output = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in output.append(handle.availableData) }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        do {
            try process.runWithDefaultSignals()
        } catch {
            return Outcome(status: -1, output: error.localizedDescription)
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            // An interactive shell ignores SIGTERM; then SIGKILL.
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
            return Outcome(status: -1, output: AgentText.didNotFinish(seconds: Int(timeout)))
        }
        // Whatever was written just before the exit is still in flight.
        Thread.sleep(forTimeInterval: 0.1)
        return Outcome(status: process.terminationStatus, output: output.text)
    }
}

/// Collects a process's output from the pipe's handler thread. Bounded:
/// only the tail is ever shown, in a Settings note.
private nonisolated final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > 64 * 1024 { data = data.suffix(16 * 1024) }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data.suffix(16 * 1024), as: UTF8.self)
    }
}
