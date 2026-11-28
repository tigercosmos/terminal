//
//  KeroAutomationCommandLine.swift
//  TerminalLinux
//
//  Copied from terminal/KeroAutomationCommandLine.swift at c8401e4, changed
//  only where marked "Linux:". Keep it a copy: the grammar, output and help
//  text are what scripts and agent skills written for macOS rely on.
//

import AgentModel
import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Script-facing wrappers for Terminal's local automation protocol. Pane and agent
/// operations return JSON so scripts can compose stable IDs and state. Skill
/// management is human-readable by default and offers explicit `--json` output.
enum KeroAutomationCommandLine {
    static func run(namespace: String, arguments: [String]) throws {
        if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
            namespace == "+pane" ? printPaneHelp() : printAgentHelp()
            return
        }
        if namespace == "+agent", arguments == ["explain"] {
            printAgentContract()
            return
        }
        if namespace == "+agent", arguments.first == "_integration" {
            runAgentIntegration(Array(arguments.dropFirst()))
            return
        }
        if namespace == "+agent", arguments.first == "skill" {
            try runAgentSkill(Array(arguments.dropFirst()))
            return
        }
        if namespace == "+agent", arguments.first == "remote-install" {
            try installRemoteAgentHooks(Array(arguments.dropFirst()))
            return
        }

        let connection = try AppConnection()
        let result: KeroJSONValue
        switch namespace {
        case "+pane":
            result = try runPane(arguments, connection: connection)
        case "+agent":
            result = try runAgent(arguments, connection: connection)
        default:
            throw CLIError.message(AppLocalization.string("Unknown automation namespace \(namespace)."))
        }
        try printJSON(result)
    }

    // MARK: - Pane commands

    private static func runPane(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        let command = arguments[0]
        let tail = Array(arguments.dropFirst())
        switch command {
        case "current":
            try requireNoArguments(tail, command: "+pane current")
            return try connection.automationRequest(method: "pane.current")
        case "list":
            try requireNoArguments(tail, command: "+pane list")
            return try connection.automationRequest(method: "pane.list")
        case "protocol":
            try requireNoArguments(tail, command: "+pane protocol")
            return try connection.automationRequest(method: "protocol.info")
        case "get":
            let pane = try parsePaneOnly(tail, command: "+pane get")
            return try connection.automationRequest(
                method: "pane.get",
                params: targetParams(paneID: pane)
            )
        case "split":
            return try splitPane(tail, connection: connection)
        case "run":
            return try runInPane(tail, connection: connection)
        case "send":
            return try sendToPane(tail, connection: connection)
        case "read":
            return try readPane(tail, connection: connection)
        case "wait-output":
            return try waitForOutput(tail, connection: connection)
        case "help", "--help", "-h":
            printPaneHelp()
            return .object(["help": .bool(true)])
        default:
            throw CLIError.message(
                AppLocalization.string("Unknown +pane command \(command). Run `terminal +pane --help`.")
            )
        }
    }

    private static func splitPane(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var paneID: String?
        var edge = "right"
        var cwd: String?
        var focus = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": paneID = nil
            case "--left": edge = "left"
            case "--right": edge = "right"
            case "--up", "--top": edge = "top"
            case "--down", "--bottom": edge = "bottom"
            case "--cwd":
                // Linux: resolved here, against the caller's directory; the
                // app takes only an absolute path (`AutomationRouter.splitPane`).
                let raw = try value(after: &index, in: arguments, option: "--cwd")
                cwd = raw.hasPrefix("/")
                    ? raw : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(raw)
            case "--focus": focus = true
            case "--no-focus": focus = false
            default:
                throw unknownOption(arguments[index], command: "+pane split")
            }
            index += 1
        }
        var params = targetParams(paneID: paneID)
        params["edge"] = .string(edge)
        params["focus"] = .bool(focus)
        if let cwd { params["cwd"] = .string(cwd) }
        return try connection.automationRequest(method: "pane.split", params: params)
    }

    private static func runInPane(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var paneID: String?
        var index = 0
        while index < arguments.count, arguments[index] != "--" {
            switch arguments[index] {
            case "--pane": paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": paneID = nil
            default: throw unknownOption(arguments[index], command: "+pane run")
            }
            index += 1
        }
        guard index < arguments.count, arguments[index] == "--" else {
            throw CLIError.message(AppLocalization.string("`terminal +pane run` requires `-- command [arguments...]`."))
        }
        let argv = Array(arguments.dropFirst(index + 1))
        guard !argv.isEmpty else {
            throw CLIError.message(AppLocalization.string("No command was provided after `--`."))
        }
        var params = targetParams(paneID: paneID)
        params["argv"] = .array(argv.map(KeroJSONValue.string))
        return try connection.automationRequest(method: "pane.run", params: params)
    }

    private static func sendToPane(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var paneID: String?
        var text: String?
        var enter = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": paneID = nil
            case "--text": text = try value(after: &index, in: arguments, option: "--text")
            case "--enter": enter = true
            default: throw unknownOption(arguments[index], command: "+pane send")
            }
            index += 1
        }
        guard let text else {
            throw CLIError.message(AppLocalization.string("`terminal +pane send` requires --text."))
        }
        var params = targetParams(paneID: paneID)
        params["text"] = .string(text)
        params["enter"] = .bool(enter)
        return try connection.automationRequest(method: "pane.send", params: params)
    }

    private static func readPane(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        let options = try parseReadOptions(arguments, command: "+pane read")
        return try connection.automationRequest(
            method: "pane.read",
            params: readParams(options)
        )
    }

    private static func waitForOutput(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var read = ReadOptions()
        var needle: String?
        var timeoutMS = 30_000
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": read.paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": read.paneID = nil
            case "--lines": read.lines = try integerValue(after: &index, in: arguments, option: "--lines")
            case "--columns": read.columns = try integerValue(after: &index, in: arguments, option: "--columns")
            case "--contains": needle = try value(after: &index, in: arguments, option: "--contains")
            case "--timeout": timeoutMS = try integerValue(after: &index, in: arguments, option: "--timeout")
            default: throw unknownOption(arguments[index], command: "+pane wait-output")
            }
            index += 1
        }
        guard let needle, !needle.isEmpty else {
            throw CLIError.message(AppLocalization.string("`terminal +pane wait-output` requires --contains."))
        }
        try validateTimeout(timeoutMS)
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1_000)
        repeat {
            // Linux: the app paces reads and answers `busy` when many are
            // waiting; for a wait that is only "not yet", not a failure.
            let result: KeroJSONValue
            do {
                result = try connection.automationRequest(
                    method: "pane.read", params: readParams(read)
                )
            } catch CLIError.message(let message) where message.hasPrefix("busy: ") && Date() < deadline {
                continue
            }
            if result.objectValue?["text"]?.stringValue?.contains(needle) == true {
                return result
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw CLIError.message(AppLocalization.string("Timed out waiting for terminal output containing \(needle.debugDescription)."))
    }

    // MARK: - Agent commands

    /// Explicit opt-in: copies only Terminal's helper and provider plugin to
    /// the host. No local socket or automation credential is forwarded.
    private static func installRemoteAgentHooks(_ arguments: [String]) throws {
        guard arguments.count >= 3, ["claude", "codex"].contains(arguments[0]),
              arguments[1] == "--",
              let destination = parseSSHArguments(["ssh"] + arguments.dropFirst(2)) else {
            throw CLIError.message(AppLocalization.string("Usage: terminal +agent remote-install claude|codex -- [ssh-options] HOST"))
        }
        let result = RemoteFileService.execute(
            script: RemoteAgent.installScript, arguments: [arguments[0]], maxBytes: 32 * 1024,
            input: Data(try RemoteAgent.helperSource().utf8), timeout: 240, on: destination
        )
        guard result.status == 0 else {
            let diagnostic = RemoteFileService.sanitized(result.stderr)
            throw CLIError.message(diagnostic.isEmpty
                ? AppLocalization.string("Remote agent setup failed (exit code \(Int(result.status))).")
                : diagnostic)
        }
        print(RemoteFileService.sanitized(String(decoding: result.stdout, as: UTF8.self)))
    }

    /// Private entry point for lifecycle hooks installed by Terminal. It is
    /// intentionally absent from help and never appears in an agent prompt.
    /// Hook failures stay passive; Terminal does not guess state from terminal text.
    private static func runAgentIntegration(_ arguments: [String]) {
        if arguments.count == 2, let agent = KeroAgentHook.Agent(rawValue: arguments[0]) {
            runHookIntegration(agent: agent, event: arguments[1])
            return
        }
        guard arguments.count == 2 || arguments.count == 3,
              arguments[0] == "grok",
              let phase = KeroAgentPhase(rawValue: arguments[1]),
              phase == .working || phase == .blocked || phase == .idle
        else { return }

        let isGenuineStop = arguments.count == 3
            && arguments[2] == "--genuine-stop"
        if phase == .idle {
            // Process recognition owns startup idle. The only lifecycle event
            // allowed to end a Grok turn is a validated genuine Stop, which
            // also makes older cached SessionStart hooks harmless.
            guard isGenuineStop,
                  let event = try? JSONDecoder().decode(
                    KeroJSONValue.self,
                    from: FileHandle.standardInput.readDataToEndOfFile()
                  ),
                  event.objectValue?["reason"]?.stringValue == "end_turn"
            else { return }
        } else if arguments.count != 2 {
            return
        }

        guard let connection = try? AppConnection() else { return }
        _ = try? connection.automationRequest(
            method: "agent.report",
            params: [
                "state": .string(phase.rawValue),
                "reason": .string("Grok lifecycle hook"),
            ],
            timeout: 1
        )
    }

    /// One Claude Code or Codex hook. Prints nothing: both add a
    /// `UserPromptSubmit` or `SubagentStart` hook's output to the model's
    /// context, and read a `PermissionRequest` hook's output as a decision.
    private static func runHookIntegration(agent: KeroAgentHook.Agent, event: String) {
        let actions = KeroAgentHook.actions(agent: agent, event: event, input: readHookInput())
        guard !actions.isEmpty, let connection = try? AppConnection() else { return }
        // Which agent ran this hook, so the app can tell the pane's agent
        // from one it started (see `KeroAgentHook.reportingAgentPIDs`).
        let reporter = KeroJSONValue.array(
            KeroAgentHook.reportingAgentPIDs(from: getpid()).map { .number(Double($0)) }
        )
        for action in actions {
            let method: String
            let params: [String: KeroJSONValue]
            switch action {
            case .report(let state, let reason):
                method = "agent.report"
                params = ["state": .string(state), "reason": .string(reason)]
            case .subagentStarted(let id, let type):
                method = "agent.subagents"
                params = ["change": .string("start"), "id": .string(id), "type": .string(type)]
            case .subagentStopped(let id):
                method = "agent.subagents"
                params = ["change": .string("stop"), "id": .string(id)]
            case .subagentsRemaining(let ids, let count):
                method = "agent.subagents"
                params = [
                    "change": .string("remaining"),
                    "ids": .array(ids.map(KeroJSONValue.string)),
                    "count": .number(Double(count)),
                ]
            }
            var request = params
            request["reporter_pids"] = reporter
            _ = try? connection.automationRequest(method: method, params: request, timeout: 1)
        }
    }

    /// The hook's JSON, or nil when it cannot be read whole. Stop carries the
    /// last assistant message, so the input is read to its end in chunks —
    /// a pipe hands over what it has, not the whole of it — and abandoned
    /// past a bound rather than held in memory on the way to a few fields.
    /// Truncated JSON would not decode, so a nil here means "unknown", and
    /// `KeroAgentHook` treats it as such rather than as an empty event.
    private static func readHookInput() -> KeroJSONValue? {
        let limit = 4 * 1_024 * 1_024
        var input = Data()
        while true {
            let chunk = FileHandle.standardInput.readData(ofLength: 64 * 1_024)
            if chunk.isEmpty { break }
            input.append(chunk)
            if input.count > limit { return nil }
        }
        return try? JSONDecoder().decode(KeroJSONValue.self, from: input)
    }

    /// Where the skill is: the directory `AppResources` finds, below which
    /// TerminalCore looks for `Skills/…` as below the macOS app's
    /// `Contents/Resources`. `Bundle.main`, its default, is this binary's
    /// own directory on Linux, which holds no skill in either layout.
    private static var skillBundle: Bundle {
        AppResources.bundle ?? .main
    }

    /// Linux: the folder of the bundled `SKILL.md`, for `AgentSkillCommand`.
    /// Found through TerminalCore's lookup, so a build without the skill
    /// fails with macOS's own message.
    private static func skillDirectory() throws -> URL {
        try KeroAutomationSkill.bundledSkillURL(bundle: skillBundle).deletingLastPathComponent()
    }

    private static func runAgentSkill(_ arguments: [String]) throws {
        guard let command = arguments.first else {
            printAgentSkillHelp()
            return
        }
        let tail = Array(arguments.dropFirst())
        switch command {
        case "path":
            try requireNoArguments(tail, command: "+agent skill path")
            print(try KeroAutomationSkill.bundledSkillURL(bundle: skillBundle).path)

        case "print":
            try requireNoArguments(tail, command: "+agent skill print")
            let contents = try KeroAutomationSkill.bundledSkillText(bundle: skillBundle)
            print(contents, terminator: contents.hasSuffix("\n") ? "" : "\n")

        case "status":
            let options = try parseSkillOptions(
                tail,
                command: "+agent skill status",
                allowsForce: false
            )
            let destinations = try KeroAutomationSkill.destinations(for: options.provider)
            // Linux: `AgentSkillCommand` throughout, the installer that never
            // deletes a tree (see `AgentSkillCommand` for how `--force`
            // differs from macOS).
            let snapshots = try AgentSkillCommand.status(
                destinations, skillDirectory: try skillDirectory(), home: AppPaths.homeURL()
            )
            if options.json {
                var values: [KeroJSONValue] = []
                for snapshot in snapshots { values.append(skillSnapshot(snapshot)) }
                try printJSON(skillResult(
                    action: "status",
                    provider: options.provider,
                    destinations: values,
                    changed: false
                ))
            } else {
                printSkillStatus(snapshots)
            }

        case "install":
            let options = try parseSkillOptions(
                tail,
                command: "+agent skill install",
                allowsForce: true
            )
            let destinations = try KeroAutomationSkill.destinations(for: options.provider)
            let results = try AgentSkillCommand.install(
                destinations, force: options.force, skillDirectory: try skillDirectory(), home: AppPaths.homeURL()
            )
            let changed = results.contains { $0.previousState != .current }
            if options.json {
                var values: [KeroJSONValue] = []
                for result in results { values.append(skillMutation(result)) }
                try printJSON(skillResult(
                    action: "install",
                    provider: options.provider,
                    destinations: values,
                    changed: changed,
                    reloadRecommended: changed
                ))
            } else {
                printSkillInstall(results, changed: changed)
            }

        case "uninstall":
            let options = try parseSkillOptions(
                tail,
                command: "+agent skill uninstall",
                allowsForce: true
            )
            let destinations = try KeroAutomationSkill.destinations(for: options.provider)
            let results = try AgentSkillCommand.uninstall(
                destinations, force: options.force, skillDirectory: try skillDirectory(), home: AppPaths.homeURL()
            )
            let changed = results.contains { $0.previousState != .missing }
            if options.json {
                var values: [KeroJSONValue] = []
                for result in results { values.append(skillMutation(result)) }
                try printJSON(skillResult(
                    action: "uninstall",
                    provider: options.provider,
                    destinations: values,
                    changed: changed,
                    reloadRecommended: changed
                ))
            } else {
                printSkillUninstall(results, changed: changed)
            }

        case "help", "--help", "-h":
            printAgentSkillHelp()

        default:
            throw CLIError.message(
                AppLocalization.string("Unknown +agent skill command \(command). Run `terminal +agent skill --help`.")
            )
        }
    }

    private struct SkillOptions {
        var provider = "all"
        var force = false
        var json = false
    }

    private static func parseSkillOptions(
        _ arguments: [String],
        command: String,
        allowsForce: Bool
    ) throws -> SkillOptions {
        var result = SkillOptions()
        var didSetProvider = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--provider", "--for":
                guard !didSetProvider else {
                    throw CLIError.message(AppLocalization.string("Choose only one --provider value."))
                }
                let option = arguments[index]
                result.provider = try value(
                    after: &index,
                    in: arguments,
                    option: option
                )
                didSetProvider = true
            case "--force" where allowsForce:
                result.force = true
            case "--json":
                result.json = true
            default:
                throw unknownOption(arguments[index], command: command)
            }
            index += 1
        }
        return result
    }

    private static func printSkillStatus(
        _ snapshots: [AgentSkillCommand.Result]
    ) {
        print(AppLocalization.string("Terminal automation skill"))
        for snapshot in snapshots {
            print("  \(agentNames(snapshot.destination)): \(skillStateLabel(snapshot.state))")
            print("    \(abbreviatedHomePath(snapshot.url))")
        }
    }

    private static func printSkillInstall(
        _ results: [AgentSkillCommand.Result],
        changed: Bool
    ) {
        if changed {
            print(AppLocalization.string("Installed Terminal automation skill."))
        } else {
            print(AppLocalization.string("Terminal automation skill is already installed and current."))
        }
        for result in results {
            let action = result.previousState == .current
                ? AppLocalization.string("Already linked") : AppLocalization.string("Linked")
            print("  \(agentNames(result.destination)): \(action)")
            print("    \(abbreviatedHomePath(result.url))")
            printLeftInPlace(result)
        }
        if changed {
            print(AppLocalization.string("\nRestart running agents to load the skill."))
        }
    }

    private static func printSkillUninstall(
        _ results: [AgentSkillCommand.Result],
        changed: Bool
    ) {
        if changed {
            print(AppLocalization.string("Uninstalled Terminal automation skill."))
        } else {
            print(AppLocalization.string("Terminal automation skill is not installed."))
        }
        for result in results {
            let action = result.previousState == .missing
                ? AppLocalization.string("Not installed") : AppLocalization.string("Removed")
            print("  \(agentNames(result.destination)): \(action)")
            print("    \(abbreviatedHomePath(result.url))")
            printLeftInPlace(result)
        }
        if changed {
            print(AppLocalization.string("\nRestart running agents to refresh their available skills."))
        }
    }

    /// Linux: what `--force` found in the folder and did not touch, which
    /// macOS would have deleted with it.
    private static func printLeftInPlace(_ result: AgentSkillCommand.Result) {
        guard !result.leftInPlace.isEmpty else { return }
        let names = result.leftInPlace.joined(separator: ", ")
        print("    \(AppLocalization.string("Left in place: \(names)"))")
    }

    private static func agentNames(_ destination: KeroAutomationSkill.Destination) -> String {
        let displayNames = destination.agents.map { agent in
            switch agent {
            case "codex": "Codex"
            case "gemini": "Gemini"
            case "grok": "Grok"
            case "cursor": "Cursor"
            case "opencode": "OpenCode"
            case "claude": "Claude"
            case "amp": "Amp"
            case "pi": "Pi"
            default: agent
            }
        }
        return displayNames.joined(separator: ", ")
    }

    private static func skillStateLabel(
        _ state: KeroAutomationSkill.InstallationState
    ) -> String {
        switch state {
        case .missing: AppLocalization.string("Not installed")
        case .current: AppLocalization.string("Installed and current")
        case .updateAvailable: AppLocalization.string("Needs relinking")
        case .unmanaged: AppLocalization.string("Present but not managed by Terminal")
        case .modified: AppLocalization.string("Locally modified")
        }
    }

    private static func abbreviatedHomePath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = AppPaths.homeURL().standardizedFileURL.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + String(path.dropFirst(home.count))
    }

    private static func skillSnapshot(
        _ item: AgentSkillCommand.Result
    ) -> KeroJSONValue {
        .object([
            "destination": .string(item.destination.rawValue),
            "agents": .array(item.destination.agents.map(KeroJSONValue.string)),
            "path": .string(item.url.path),
            "state": .string(item.state.rawValue),
        ])
    }

    private static func skillMutation(
        _ item: AgentSkillCommand.Result
    ) -> KeroJSONValue {
        var object: [String: KeroJSONValue] = [
            "destination": .string(item.destination.rawValue),
            "agents": .array(item.destination.agents.map(KeroJSONValue.string)),
            "path": .string(item.url.path),
            "previous_state": .string(item.previousState.rawValue),
            "state": .string(item.state.rawValue),
        ]
        // Linux: present only when `--force` left something, so the
        // output is macOS's whenever nothing was.
        if !item.leftInPlace.isEmpty {
            object["left_in_place"] = .array(item.leftInPlace.map(KeroJSONValue.string))
        }
        return .object(object)
    }

    private static func skillResult(
        action: String,
        provider: String,
        destinations: [KeroJSONValue],
        changed: Bool,
        reloadRecommended: Bool = false
    ) throws -> KeroJSONValue {
        .object([
            "skill": .string(KeroAutomationSkill.name),
            "action": .string(action),
            "provider": .string(provider),
            "source_path": .string(try KeroAutomationSkill.bundledSkillURL(bundle: skillBundle).path),
            "destinations": .array(destinations),
            "changed": .bool(changed),
            "reload_or_restart_agents": .bool(reloadRecommended),
        ])
    }

    private static func runAgent(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        let command = arguments[0]
        let tail = Array(arguments.dropFirst())
        switch command {
        case "list":
            try requireNoArguments(tail, command: "+agent list")
            return try connection.automationRequest(method: "agent.list")
        case "get":
            let target = try parseAgentTarget(tail, command: "+agent get")
            return try connection.automationRequest(
                method: "agent.get", params: target.params
            )
        case "start":
            return try startAgent(tail, connection: connection)
        case "prompt":
            return try promptAgent(tail, connection: connection)
        case "read":
            return try readAgent(tail, connection: connection)
        case "wait":
            return try waitForAgent(tail, connection: connection)
        case "help", "--help", "-h":
            printAgentHelp()
            return .object(["help": .bool(true)])
        default:
            throw CLIError.message(
                AppLocalization.string("Unknown +agent command \(command). Run `terminal +agent --help`.")
            )
        }
    }

    private static func startAgent(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        guard let alias = arguments.first, !alias.hasPrefix("--") else {
            throw CLIError.message(AppLocalization.string("`terminal +agent start` requires an alias."))
        }
        var paneID: String?
        var kind: String?
        var focus = false
        var timeoutMS = 30_000
        var extra: [String] = []
        var index = 1
        while index < arguments.count {
            if arguments[index] == "--" {
                extra = Array(arguments.dropFirst(index + 1))
                break
            }
            switch arguments[index] {
            case "--pane": paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": paneID = nil
            case "--kind": kind = try value(after: &index, in: arguments, option: "--kind")
            case "--focus": focus = true
            case "--no-focus": focus = false
            case "--timeout": timeoutMS = try integerValue(
                after: &index, in: arguments, option: "--timeout"
            )
            default: throw unknownOption(arguments[index], command: "+agent start")
            }
            index += 1
        }
        guard let kind else {
            throw CLIError.message(AppLocalization.string("`terminal +agent start` requires --kind."))
        }
        guard (3_000...300_000).contains(timeoutMS) else {
            throw CLIError.message(AppLocalization.string("Agent start timeout must be between 3000 and 300000 milliseconds."))
        }
        var params = targetParams(paneID: paneID)
        params["alias"] = .string(alias)
        params["kind"] = .string(kind)
        params["focus"] = .bool(focus)
        params["argv"] = .array(extra.map(KeroJSONValue.string))
        let launched = try connection.automationRequest(method: "agent.start", params: params)
        return try pollAgentStarted(
            target: stableTarget(
                from: launched,
                fallback: AgentTarget(alias: alias, paneID: paneID)
            ),
            timeoutMS: timeoutMS,
            connection: connection
        )
    }

    private static func promptAgent(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var target = AgentTarget()
        var prompt: String?
        var wait = false
        var timeoutMS = 120_000
        var positional: [String] = []
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": target.paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--text": prompt = try value(after: &index, in: arguments, option: "--text")
            case "--wait": wait = true
            case "--timeout": timeoutMS = try integerValue(after: &index, in: arguments, option: "--timeout")
            default:
                if arguments[index].hasPrefix("--") {
                    throw unknownOption(arguments[index], command: "+agent prompt")
                }
                positional.append(arguments[index])
            }
            index += 1
        }
        if target.paneID == nil, !positional.isEmpty {
            target.alias = positional.removeFirst()
        }
        if prompt == nil, !positional.isEmpty {
            prompt = positional.joined(separator: " ")
            positional.removeAll()
        }
        guard positional.isEmpty else {
            throw CLIError.message(AppLocalization.string("Unexpected positional arguments after --text."))
        }
        guard target.alias != nil || target.paneID != nil else {
            throw CLIError.message(AppLocalization.string("Name an agent alias or pass --pane."))
        }
        guard let prompt, !prompt.isEmpty else {
            throw CLIError.message(AppLocalization.string("Pass prompt text with --text or after the alias."))
        }
        var params = target.params
        params["text"] = .string(prompt)
        let submitted = try connection.automationRequest(method: "agent.prompt", params: params)
        guard wait else { return submitted }
        try validateTimeout(timeoutMS)
        return try pollAgent(
            target: stableTarget(from: submitted, fallback: target),
            states: [.idle, .done, .blocked],
            timeoutMS: timeoutMS,
            connection: connection
        )
    }

    private static func readAgent(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var targetArgs: [String] = []
        var lines = 120
        var columns = 400
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--lines": lines = try integerValue(after: &index, in: arguments, option: "--lines")
            case "--columns": columns = try integerValue(after: &index, in: arguments, option: "--columns")
            default: targetArgs.append(arguments[index])
            }
            index += 1
        }
        let target = try parseAgentTarget(targetArgs, command: "+agent read")
        let agent = try connection.automationRequest(method: "agent.get", params: target.params)
        guard let paneID = agent.objectValue?["pane_id"]?.stringValue else {
            throw CLIError.message(AppLocalization.string("Terminal returned an agent without a pane ID."))
        }
        return try connection.automationRequest(method: "pane.read", params: [
            "pane_id": .string(paneID),
            "lines": .number(Double(lines)),
            "columns": .number(Double(columns)),
            "require_idle_agent": .bool(true),
        ])
    }

    private static func waitForAgent(
        _ arguments: [String],
        connection: AppConnection
    ) throws -> KeroJSONValue {
        var targetArgs: [String] = []
        var stateNames = "idle,done,blocked"
        var timeoutMS = 120_000
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--state": stateNames = try value(after: &index, in: arguments, option: "--state")
            case "--timeout": timeoutMS = try integerValue(after: &index, in: arguments, option: "--timeout")
            default: targetArgs.append(arguments[index])
            }
            index += 1
        }
        let target = try parseAgentTarget(targetArgs, command: "+agent wait")
        let states = try parseAgentStates(stateNames)
        try validateTimeout(timeoutMS)
        return try pollAgent(
            target: target,
            states: states,
            timeoutMS: timeoutMS,
            connection: connection
        )
    }

    private static func pollAgent(
        target: AgentTarget,
        states: Set<KeroAgentPhase>,
        timeoutMS: Int,
        connection: AppConnection
    ) throws -> KeroJSONValue {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1_000)
        repeat {
            let result = try connection.automationRequest(
                method: "agent.get", params: target.params
            )
            if let name = result.objectValue?["agent"]?.objectValue?["state"]?.stringValue,
               let phase = KeroAgentPhase(rawValue: name), states.contains(phase) {
                return result
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        let names = states.map(\.rawValue).sorted().joined(separator: ", ")
        throw CLIError.message(
            AppLocalization.string("Timed out waiting for agent state \(names).")
        )
    }

    private static func pollAgentStarted(
        target: AgentTarget,
        timeoutMS: Int,
        connection: AppConnection
    ) throws -> KeroJSONValue {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1_000)
        repeat {
            do {
                let result = try connection.automationRequest(
                    method: "agent.get", params: target.params
                )
                if let agent = result.objectValue?["agent"]?.objectValue,
                   agent["authority"]?.stringValue != KeroAgentStateAuthority.command.rawValue,
                   case .number? = agent["process_id"] {
                    return result
                }
            } catch let error as CLIError {
                guard case .message(let message) = error,
                      message.hasPrefix("agent_not_found:") else {
                    throw error
                }
                throw CLIError.message(
                    "agent_not_running: "
                        + AppLocalization.string("The launched agent exited before Terminal recognized it.")
                )
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw CLIError.message(AppLocalization.string("Timed out waiting for Terminal to recognize the launched agent."))
    }

    // MARK: - Parsing

    private struct ReadOptions {
        var paneID: String?
        var lines = 80
        var columns = 400
    }

    private struct AgentTarget {
        var alias: String?
        var paneID: String?

        var params: [String: KeroJSONValue] {
            if let paneID { return ["pane_id": .string(paneID)] }
            if let alias { return ["alias": .string(alias)] }
            return [:]
        }
    }

    private static func parsePaneOnly(
        _ arguments: [String], command: String
    ) throws -> String? {
        var paneID: String?
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": paneID = nil
            default: throw unknownOption(arguments[index], command: command)
            }
            index += 1
        }
        return paneID
    }

    private static func parseReadOptions(
        _ arguments: [String], command: String
    ) throws -> ReadOptions {
        var result = ReadOptions()
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane": result.paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current": result.paneID = nil
            case "--lines": result.lines = try integerValue(after: &index, in: arguments, option: "--lines")
            case "--columns": result.columns = try integerValue(after: &index, in: arguments, option: "--columns")
            default: throw unknownOption(arguments[index], command: command)
            }
            index += 1
        }
        return result
    }

    private static func parseAgentTarget(
        _ arguments: [String], command: String
    ) throws -> AgentTarget {
        var result = AgentTarget()
        var current = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--pane":
                guard result.paneID == nil, result.alias == nil, !current else {
                    throw CLIError.message(AppLocalization.string("Choose exactly one agent alias, --pane, or --current."))
                }
                result.paneID = try value(after: &index, in: arguments, option: "--pane")
            case "--current":
                guard result.paneID == nil, result.alias == nil, !current else {
                    throw CLIError.message(AppLocalization.string("Choose exactly one agent alias, --pane, or --current."))
                }
                current = true
            default:
                guard !arguments[index].hasPrefix("--"), result.alias == nil,
                      result.paneID == nil, !current else {
                    throw unknownOption(arguments[index], command: command)
                }
                result.alias = arguments[index]
            }
            index += 1
        }
        guard result.paneID != nil || result.alias != nil || current else {
            throw CLIError.message(AppLocalization.string("\(command) requires an agent alias, --pane, or --current."))
        }
        return result
    }

    private static func stableTarget(
        from snapshot: KeroJSONValue,
        fallback: AgentTarget
    ) -> AgentTarget {
        guard let paneID = snapshot.objectValue?["pane_id"]?.stringValue else {
            return fallback
        }
        return AgentTarget(alias: nil, paneID: paneID)
    }

    private static func readParams(_ options: ReadOptions) -> [String: KeroJSONValue] {
        var params = targetParams(paneID: options.paneID)
        params["lines"] = .number(Double(options.lines))
        params["columns"] = .number(Double(options.columns))
        return params
    }

    private static func targetParams(paneID: String?) -> [String: KeroJSONValue] {
        paneID.map { ["pane_id": .string($0)] } ?? [:]
    }

    private static func parseAgentStates(_ value: String) throws -> Set<KeroAgentPhase> {
        let values = value.split(separator: ",").map(String.init)
        let states = Set(values.compactMap(KeroAgentPhase.init(rawValue:)))
        guard !values.isEmpty, states.count == values.count else {
            throw CLIError.message(
                AppLocalization.string("--state accepts comma-separated created, working, blocked, done, idle, or unknown.")
            )
        }
        return states
    }

    private static func value(
        after index: inout Int,
        in arguments: [String],
        option: String
    ) throws -> String {
        index += 1
        guard index < arguments.count else {
            throw CLIError.message(AppLocalization.string("\(option) requires a value."))
        }
        return arguments[index]
    }

    private static func integerValue(
        after index: inout Int,
        in arguments: [String],
        option: String
    ) throws -> Int {
        let raw = try value(after: &index, in: arguments, option: option)
        guard let result = Int(raw), result > 0 else {
            throw CLIError.message(AppLocalization.string("\(option) requires a positive integer."))
        }
        return result
    }

    private static func validateTimeout(_ milliseconds: Int) throws {
        guard (100...3_600_000).contains(milliseconds) else {
            throw CLIError.message(AppLocalization.string("Timeout must be between 100 and 3600000 milliseconds."))
        }
    }

    private static func requireNoArguments(
        _ arguments: [String], command: String
    ) throws {
        guard arguments.isEmpty else { throw unknownOption(arguments[0], command: command) }
    }

    private static func unknownOption(_ value: String, command: String) -> CLIError {
        let namespace = command.components(separatedBy: " ").first ?? command
        return .message(AppLocalization.string("Unknown option \(value) for `terminal \(command)`. Run `terminal \(namespace) --help`."))
    }

    private static func printJSON(_ value: KeroJSONValue) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let output = String(data: data, encoding: .utf8) else {
            throw CLIError.message(AppLocalization.string("Could not encode Terminal's automation response."))
        }
        print(output)
    }

    // MARK: - Help

    private static func printPaneHelp() {
        print(AppLocalization.string("""
        Usage:
          terminal +pane current
          terminal +pane list
          terminal +pane get [--pane ID | --current]
          terminal +pane split [--pane ID] [--left|--right|--up|--down] [--cwd PATH] [--focus]
          terminal +pane run [--pane ID] -- command [arguments...]
          terminal +pane send [--pane ID] --text TEXT [--enter]
          terminal +pane read [--pane ID] [--lines N] [--columns N]
          terminal +pane wait-output [--pane ID] --contains TEXT [--timeout MS]
          terminal +pane protocol

        Targets default to the invoking terminal. Splits default to the right
        and never steal focus unless --focus is explicit. `run` accepts argv
        and quotes each argument for the target shell. `send` is raw input.
        All successful results are JSON; reads do not mark agent output seen.
        """))
    }

    private static func printAgentHelp() {
        print(AppLocalization.string("""
        Usage:
          terminal +agent list
          terminal +agent get ALIAS | --pane ID | --current
          terminal +agent start ALIAS --kind KIND [--pane ID] [--focus] [--timeout MS] [-- agent-arguments...]
          terminal +agent prompt ALIAS --text TEXT [--wait] [--timeout MS]
          terminal +agent read ALIAS [--lines N] [--columns N]
          terminal +agent wait ALIAS [--state idle,done,blocked] [--timeout MS]
          terminal +agent skill <path|print|status|install|uninstall> [options]
          terminal +agent remote-install claude|codex -- [ssh-options] HOST
          terminal +agent explain

        Supported kinds: codex, claude, gemini, grok, opencode, cursor-agent,
        aider, amp, and pi. Agent start requires an existing available shell and
        never creates layout; it returns after Terminal recognizes the launched process.
        Guarded prompts accept agents in created, working, idle, or done. While
        an agent is working, its CLI decides whether input steers the active
        turn or queues it. Use +pane send only when raw input is intentional.
        Terminal never infers lifecycle from rendered terminal text. After Terminal
        submits a prompt, only a provider-native hook or plugin can advance it
        to blocked, idle, or done. A reported idle background agent appears as
        done until its pane is focused. Without an integration, inspect the
        terminal output instead of relying on a lifecycle wait. `skill install`
        explicitly links Terminal's bundled coordination skill into supported
        agents; it never changes user files unless invoked.
        """))
    }

    private static func printAgentSkillHelp() {
        print(AppLocalization.string("""
        Usage:
          terminal +agent skill path
          terminal +agent skill print
          terminal +agent skill status [--provider PROVIDER] [--json]
          terminal +agent skill install [--provider PROVIDER] [--force] [--json]
          terminal +agent skill uninstall [--provider PROVIDER] [--force] [--json]

        PROVIDER may be all, universal, codex, claude, gemini, grok, cursor,
        opencode, amp, or pi. The default is all. Codex, Gemini, Cursor,
        Grok, OpenCode, Amp, and Pi share ~/.agents/skills; Claude uses
        ~/.claude/skills. Existing local changes are never replaced or removed
        without --force. Installation uses symlinks to Terminal's app bundle, so
        app updates update the skill without reinstalling it. Reload skills or
        restart an already-running agent after first installation or a Terminal
        update.

        path and print expose Terminal's read-only bundled skill without installing
        it. Management commands are human-readable by default; pass --json for
        stable machine-readable output.
        """))
    }

    private static func printAgentContract() {
        print(AppLocalization.string("""
        Terminal agent automation contract

        1. A pane is layout. A terminal is raw I/O. An agent is a recognized
           terminal occupant with semantic state. These IDs are not interchangeable.
        2. Capabilities are scoped to the invoking terminal's project. Guessed
           IDs in other projects and windows are never resolved.
        3. Creation is explicit: split first, then start an agent in that shell.
           Neither start nor prompt silently creates or closes layout.
        4. Background operations default to no focus. Reading output never marks
           a completion seen; focusing its pane does.
        5. Agent prompts require both a live recognized process and an allowed
           lifecycle state. Raw +pane send is a visibly separate escape hatch
           and can interact with any terminal program.
        6. A recognized process Terminal launched is created until its first prompt.
           The model is never asked to report lifecycle, and Terminal never guesses
           from rendered terminal text. Provider-native lifecycle events are the
           only source of blocked and completed transitions. Without one, inspect
           the terminal output directly. Reported unseen idle is presented as done.
        7. The optional terminal-automation Agent Skill teaches this workflow to
           compatible agents. Turn on "Let coding agents coordinate panes" in
           Settings → Agents, or install it explicitly with
           `terminal +agent skill install`. That setting also manages only
           the provider integrations Terminal can use as lifecycle authorities.
           Both the skill and those integrations link to Terminal's app bundle so
           app updates do not leave stale copies installed.
        """))
    }
}
