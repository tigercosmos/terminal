//
//  AgentText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the agent model hands to a person: roster states, the
/// notifications, the installers' problems.
///
/// Through `AppLocalization`, the app's one lookup over its two catalogs. Each
/// key is the macOS app's English text exactly as `terminal/Localizable.xcstrings`
/// keys it, so its translations carry over. The keys macOS does not have are
/// marked "New on Linux" where they are defined.
///
/// What is *not* here: the `reason` an agent's status carries. It is English
/// on macOS too — `agent.get` hands it to scripts, which match on it — and
/// part of it comes from hooks.
nonisolated enum AgentText {
    /// The keys macOS does not have, for the Linux catalog.
    static let newKeys: Set<String> = [
        "Codex is set up on this computer, but Terminal could not find the `codex` command in your login shell’s PATH, so its Codex hooks were not changed.",
        "%@ leads outside your home folder, so Terminal did not change it.",
        "Terminal’s agent integration files are missing from this installation.",
        "%@ is not managed by Terminal, so it was left as it is.",
        "The skill at %@ has local changes. Re-run with --force to replace it.",
        "The skill at %@ is not safely managed by Terminal. Re-run with --force to remove it.",
        "%@ is not a folder, so Terminal did not replace or remove it.",
    ]

    // MARK: Roster states

    static var rosterStarting: String { AppLocalization.string("starting", comment: "Agent state in the sidebar roster.") }
    static var rosterWorking: String { AppLocalization.string("working", comment: "Agent state in the sidebar roster.") }
    static var rosterBlocked: String { AppLocalization.string("blocked", comment: "Agent state in the sidebar roster.") }
    static var rosterDone: String { AppLocalization.string("done", comment: "Agent state in the sidebar roster.") }
    static var rosterIdle: String { AppLocalization.string("idle", comment: "Agent state in the sidebar roster.") }
    static var rosterUnknown: String { AppLocalization.string("unknown", comment: "Agent state in the sidebar roster.") }

    // MARK: Remote integration states

    static var settingUp: String { AppLocalization.string("setting up", comment: "Remote agent hook state in the sidebar roster.") }
    static var setupFailed: String { AppLocalization.string("setup failed", comment: "Remote agent hook state in the sidebar roster.") }
    static var restartAgent: String { AppLocalization.string("restart agent", comment: "Remote agent hook state in the sidebar roster.") }
    static var waitingForHooks: String {
        AppLocalization.string("waiting for hooks", comment: "Remote agent hook state in the sidebar roster.")
    }
    static var remoteHooksReady: String {
        AppLocalization.string(
            "Remote hooks are installed. Restart the remote agent if needed and approve its hooks when asked.",
            comment: "Help for a remote agent whose hooks are installed."
        )
    }
    static var remoteHooksFailed: String {
        AppLocalization.string(
            "Remote hook setup failed. Terminal will retry automatically.",
            comment: "Help for a remote agent whose hook setup failed."
        )
    }

    // MARK: Notifications

    static func needsAttention(_ alias: String) -> String {
        AppLocalization.string("\(alias) needs attention", comment: "Notification when an agent is blocked. Placeholder: the agent's name.")
    }

    static func finished(_ alias: String) -> String {
        AppLocalization.string("\(alias) finished", comment: "Notification when an agent finished. Placeholder: the agent's name.")
    }

    // MARK: Installers

    /// macOS says "on this Mac"; the Linux text is new on Linux.
    static var codexCommandMissing: String {
        AppLocalization.string(
            "Codex is set up on this computer, but Terminal could not find the `codex` command in your login shell’s PATH, so its Codex hooks were not changed.",
            comment: "New on Linux. Shown in Settings → Agents when Codex's config folder exists but its command cannot be found."
        )
    }

    static func codexPrepareFailed(_ reason: String) -> String {
        AppLocalization.string(
            "Terminal could not prepare its Codex plugin: \(reason)",
            comment: "Shown in Settings → Agents. Placeholder: the system's description of a file error."
        )
    }

    static func codexCommandFailed(_ arguments: String, _ detail: String) -> String {
        AppLocalization.string(
            "`codex \(arguments)` failed: \(detail)",
            comment: "Shown in Settings → Agents. Placeholders: the arguments Terminal passed to the codex command, then that command's own output."
        )
    }

    static func didNotFinish(seconds: Int) -> String {
        AppLocalization.string(
            "It did not finish in \(seconds) seconds.",
            comment: "Why a command Terminal ran for its Codex integration failed. Placeholder: a number of seconds."
        )
    }

    /// New on Linux: macOS follows links wherever they go.
    static func outsideHome(_ path: String) -> String {
        AppLocalization.string(
            "\(path) leads outside your home folder, so Terminal did not change it.",
            comment: "New on Linux. Shown in Settings → Agents when an agent's configuration folder is a link to somewhere outside the home folder. Placeholder: the folder."
        )
    }

    /// New on Linux: the integration files ship beside the app, and a build
    /// can lack them.
    static var integrationsMissing: String {
        AppLocalization.string(
            "Terminal’s agent integration files are missing from this installation.",
            comment: "New on Linux. Shown in Settings → Agents when the app's integration files cannot be found."
        )
    }

    static func notManaged(_ path: String) -> String {
        AppLocalization.string(
            "\(path) is not managed by Terminal, so it was left as it is.",
            comment: "New on Linux. Shown in Settings → Agents when a file Terminal would write already exists and is the user's. Placeholder: the file."
        )
    }

    // MARK: `terminal +agent skill`

    /// TerminalCore's `KeroAutomationSkill` text, word for word — macOS
    /// prints it unlocalized, and scripts may match on it — which the
    /// macOS catalog therefore lacks.
    static func skillHasLocalChanges(_ path: String) -> String {
        AppLocalization.string(
            "The skill at \(path) has local changes. Re-run with --force to replace it.",
            comment: "New on Linux. `terminal +agent skill install` refusing a skill folder the user changed. Placeholder: the folder."
        )
    }

    static func skillNotSafelyManaged(_ path: String) -> String {
        AppLocalization.string(
            "The skill at \(path) is not safely managed by Terminal. Re-run with --force to remove it.",
            comment: "New on Linux. `terminal +agent skill uninstall` refusing a skill folder that is not Terminal's as it stands. Placeholder: the folder."
        )
    }

    /// New on Linux: macOS replaces or removes a link or file of the
    /// skill folder's name under `--force`.
    static func skillNotAFolder(_ path: String) -> String {
        AppLocalization.string(
            "\(path) is not a folder, so Terminal did not replace or remove it.",
            comment: "New on Linux. `terminal +agent skill --force` finding a link or file where the skill folder goes. Placeholder: the path."
        )
    }
}
