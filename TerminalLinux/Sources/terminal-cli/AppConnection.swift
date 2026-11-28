//
//  AppConnection.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalCommandLine.swift (`AppConnection`,
//  `CLIError`) at c8401e4.
//

import AutomationService
import Foundation
import TerminalCore
import TerminalResources

/// Shared with ``KeroAutomationCommandLine``, which prints its failures the
/// same way.
enum CLIError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): return message
        }
    }
}

/// The way to the running app: its socket and the secrets that authorize a
/// request.
///
/// Inside one of the app's panes the shell's environment has everything, as
/// on macOS. Outside any pane there is no secret to find — the command
/// fails as it does on macOS — unless a debug build was started armed and
/// left its driver bridge in the runtime directory (`AutomationBridge`),
/// which is how an end-to-end check drives the app.
///
/// macOS posts project launches and theme previews as signed distributed
/// notifications and pane automation over a socket. Linux has only the
/// socket; a project launch is a request on it authorized by the launch
/// secret (`TERMINAL_CLI_TOKEN`), and pane automation still needs the
/// terminal's own capability.
///
/// Every request — pane, agent, launch and theme alike — is sent through
/// `AutomationSocketClient`, which refuses a socket outside a private
/// directory or served by another user before any secret is written.
final class AppConnection {
    let socketPath: String
    /// `TERMINAL_CLI_TOKEN`, or the driver secret.
    private let launchToken: String
    /// The terminal's capability and session, or the driver secret with no
    /// session; nil in a shell older than automation.
    private let automation: (token: String, terminalID: String)?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        if let statePath = environment[AutomationEnvironment.cliState],
           let token = environment[AutomationEnvironment.cliToken],
           !statePath.isEmpty, !token.isEmpty {
            // The inherited secrets belong to the app that opened this shell;
            // a `terminal` from a different build would be asking an app
            // that does not know them. Say so rather than send a request
            // nothing will authorize.
            guard environment[AutomationEnvironment.cliBundle] == TerminalCLIProtocol.bundleIdentifier else {
                throw CLIError.message(
                    AppLocalization.string("This `terminal` belongs to a different Terminal build than the one running this shell.")
                )
            }
            let socket = environment[AutomationEnvironment.agentAutomationSocket]
            socketPath = socket?.isEmpty == false ? socket! : statePath
            launchToken = token
            if let capability = environment[AutomationEnvironment.agentAutomationToken], !capability.isEmpty,
               let terminalID = environment[AutomationEnvironment.sessionID], !terminalID.isEmpty {
                automation = (capability, terminalID)
            } else {
                automation = nil
            }
            return
        }

        switch AutomationBridge.discover(environment: environment) {
        case .success(let bridge):
            socketPath = bridge.socket
            launchToken = bridge.token
            automation = (bridge.token, "")
        case .failure(.ambiguous(let pids)):
            let list = pids.map(String.init).joined(separator: ", ")
            throw CLIError.message(
                AppLocalization.string("Several Terminal instances accept automation (\(list)). Set TERMINAL_AUTOMATION_PID to choose one.")
            )
        case .failure(.none):
            throw CLIError.message(AppLocalization.string("`terminal` must be run inside a Terminal terminal."))
        }
    }

    /// Opens a project in the app: the argv in this directory with this
    /// `PATH`, as on macOS, or each directory as a project of its own.
    func createProject(arguments: [String]) throws {
        var params: [String: KeroJSONValue]
        if let directories = Self.directoriesOnly(arguments) {
            params = ["directories": .array(directories.map(KeroJSONValue.string))]
        } else {
            params = [
                "arguments": .array(arguments.map(KeroJSONValue.string)),
                "directory": .string(FileManager.default.currentDirectoryPath),
            ]
            if let path = ProcessInfo.processInfo.environment["PATH"] { params["path"] = .string(path) }
        }
        _ = try request(method: "app.openProject", params: params, token: launchToken, terminalID: "")
    }

    /// The arguments as absolute directories, when they can only mean
    /// directories: the first names a directory by a path — it has a slash,
    /// or is `.` or `..` — which `exec` could never run, and every one names
    /// an existing directory. New on Linux, so `terminal .` and
    /// `terminal ~/src ~/web` open projects as `terminal-linux DIR` does;
    /// every argv that runs on macOS still runs the same way here.
    static func directoriesOnly(
        _ arguments: [String], currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> [String]? {
        guard let first = arguments.first, first.contains("/") || first == "." || first == ".." else {
            return nil
        }
        let directories = arguments.map { argument -> String? in
            let absolute = argument.hasPrefix("/")
                ? argument : (currentDirectory as NSString).appendingPathComponent(argument)
            let path = (absolute as NSString).standardizingPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
            else { return nil }
            return path
        }
        guard directories.allSatisfy({ $0 != nil }) else { return nil }
        return directories.compactMap { $0 }
    }

    /// The app's theme catalog — macOS reads it from a file the app
    /// rewrites on request; here it is a request of its own.
    func themeCatalog() throws -> KeroJSONValue {
        try request(method: "theme.list", params: [:], token: launchToken, terminalID: "")
    }

    /// `theme.preview`, `theme.save` or `theme.cancel` — macOS posts them as
    /// notifications signed with the same launch secret.
    @discardableResult
    func themeRequest(method: String, params: [String: KeroJSONValue]) throws -> KeroJSONValue {
        try request(method: method, params: params, token: launchToken, terminalID: "")
    }

    func automationRequest(
        method: String,
        params: [String: KeroJSONValue] = [:],
        timeout: TimeInterval = 5
    ) throws -> KeroJSONValue {
        guard let automation else {
            throw CLIError.message(
                AppLocalization.string("This terminal predates Terminal automation. Open a new terminal and try again.")
            )
        }
        return try request(
            method: method, params: params, token: automation.token, terminalID: automation.terminalID,
            timeout: timeout
        )
    }

    /// One request, sent again while the app answers `busy`: every client
    /// slot taken, or — for `pane.read` — other reads ahead of this one
    /// (`AutomationReadPacer`). Neither was acted on, so asking again is
    /// safe, and a script polling alongside others slows down rather than
    /// fails. New on Linux, whose app is the one that answers `busy`.
    private func request(
        method: String, params: [String: KeroJSONValue], token: String, terminalID: String,
        timeout: TimeInterval = 5
    ) throws -> KeroJSONValue {
        let deadline = Date().addingTimeInterval(max(timeout, 1))
        var pause: TimeInterval = 0.05
        while true {
            do {
                return try exchange(
                    method: method, params: params, token: token, terminalID: terminalID, timeout: timeout
                )
            } catch Busy.busy(let message) {
                guard Date().addingTimeInterval(pause) < deadline else { throw CLIError.message("busy: \(message)") }
                Thread.sleep(forTimeInterval: pause)
                pause = min(pause * 2, 0.5)
            }
        }
    }

    private enum Busy: Error {
        case busy(String)
    }

    private func exchange(
        method: String, params: [String: KeroJSONValue], token: String, terminalID: String,
        timeout: TimeInterval
    ) throws -> KeroJSONValue {
        let request = KeroAutomationRequest(
            version: 1,
            id: UUID().uuidString,
            method: method,
            token: token,
            terminalID: terminalID,
            params: params
        )
        let response: KeroAutomationResponse
        do {
            // Every request goes through here, and each carries a secret:
            // the client checks the socket's directory and its peer before
            // writing one (`AutomationSocketClient`). The path came from the
            // environment, which anything in the pane could have changed.
            response = try AutomationSocketClient.exchange(path: socketPath, request: request, timeout: timeout)
        } catch AutomationSocketClient.Failure.untrustedDirectory(let path) {
            throw CLIError.message(AppLocalization.string(
                "Refusing the automation socket \(path): its folder is not private to you, so it may not be Terminal’s. Open a new terminal and try again."
            ))
        } catch AutomationSocketClient.Failure.untrustedPeer(let path, _) {
            throw CLIError.message(AppLocalization.string(
                "Refusing the automation socket \(path): another user’s process is listening on it. Open a new terminal and try again."
            ))
        } catch {
            // Swift errors that only implement CustomStringConvertible can
            // otherwise collapse to the unhelpful "error 0" NSError bridge.
            throw CLIError.message(String(describing: error))
        }
        // Before the ID check: a client turned away at the door is answered
        // before its request is read, under the ID `unknown`.
        if !response.ok, response.error?.code == "busy" {
            throw Busy.busy(response.error?.message ?? "")
        }
        // The same for any error the app sent before it had read the request
        // — `unavailable` at quit among them: it is the answer to this one.
        guard response.version == 1, response.id == request.id || (!response.ok && response.id == "unknown") else {
            throw CLIError.message(AppLocalization.string("Terminal returned a mismatched automation response."))
        }
        guard response.ok, let result = response.result else {
            let code = response.error?.code ?? "automation_error"
            let message = response.error?.message
                ?? AppLocalization.string("Terminal rejected the automation request.")
            throw CLIError.message("\(code): \(message)")
        }
        return result
    }
}
