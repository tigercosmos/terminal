//
//  AutomationEnvironment.swift
//  TerminalLinux
//
//  The variable names of terminal/TerminalCLIService.swift
//  (`terminalEnvironment(for:)`) and TerminalCore's `TerminalCLIAutomation`
//  at c8401e4.
//

import Foundation

/// The environment variables a pane's shell carries so the `terminal`
/// command can reach the app that started it, and the one that arms the
/// debug-only driver bridge. Shared by the app's service and the command,
/// so both spell every name the same way — and the same way macOS does, so
/// an agent hook or a script written there finds what it reads.
///
/// What each variable holds on Linux, and what it protects, is described
/// once here:
///
/// | Variable                            | Holds                                             |
/// |-------------------------------------|---------------------------------------------------|
/// | `TERMINAL_CLI_STATE`                | the automation socket (macOS: the theme catalog)  |
/// | `TERMINAL_CLI_TOKEN`                | the per-launch secret that authorizes opening a project and listing themes |
/// | `TERMINAL_CLI_BUNDLE`               | the app ID the two secrets belong to              |
/// | `TERMINAL_AGENT_AUTOMATION`         | `1`                                               |
/// | `TERMINAL_AGENT_AUTOMATION_SOCKET`  | the automation socket                             |
/// | `TERMINAL_AGENT_AUTOMATION_TOKEN`   | this terminal's own capability, scoped to its project |
/// | `TERMINAL_AGENT_AUTOMATION_HELP`    | `terminal +agent explain`                         |
/// | `TERMINAL_AGENT_AUTOMATION_SKILL`   | the bundled skill, when the app ships one         |
/// | `TERMINAL_SESSION_ID`               | this terminal's session ID                        |
///
/// macOS carries the first three on a second channel — distributed
/// notifications signed with the launch secret — because that channel is a
/// broadcast every process in the login session can post to. Linux has no
/// such broadcast: both kinds of request travel over the one private socket,
/// so `TERMINAL_CLI_STATE` names it too, and the launch secret is checked
/// as a bearer token instead of a signature (see `AutomationCapabilities`).
public nonisolated enum AutomationEnvironment {
    public static let cliState = "TERMINAL_CLI_STATE"
    public static let cliToken = "TERMINAL_CLI_TOKEN"
    public static let cliBundle = "TERMINAL_CLI_BUNDLE"
    public static let agentAutomation = "TERMINAL_AGENT_AUTOMATION"
    public static let agentAutomationHelp = "TERMINAL_AGENT_AUTOMATION_HELP"
    public static let agentAutomationSocket = "TERMINAL_AGENT_AUTOMATION_SOCKET"
    public static let agentAutomationToken = "TERMINAL_AGENT_AUTOMATION_TOKEN"
    public static let agentAutomationSkill = "TERMINAL_AGENT_AUTOMATION_SKILL"
    public static let sessionID = "TERMINAL_SESSION_ID"

    /// Set to `1` in the app's own launch environment to arm the driver
    /// bridge in a debug build — TerminalCore's
    /// `TerminalCLIAutomation.environmentKey`, which exists only in debug
    /// builds, hence spelled again here.
    public static let armed = "TERMINAL_AUTOMATION"

    /// Outside any pane, which running app's driver bridge the command uses
    /// when more than one is armed. New on Linux; see `AutomationBridge`.
    public static let instance = "TERMINAL_AUTOMATION_PID"

    /// What `TERMINAL_AGENT_AUTOMATION_HELP` says, as on macOS.
    public static let helpCommand = "terminal +agent explain"
}
