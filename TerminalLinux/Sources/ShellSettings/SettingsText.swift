//
//  SettingsText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Every string the settings window shows, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs:
/// the macOS one, then the Linux one. Each key is the macOS app's English
/// text exactly as `terminal/SettingsView.swift`, `Theme.swift` and
/// `TerminalCursorSettings.swift` key it in `terminal/Localizable.xcstrings`,
/// so its translations carry over unchanged. `newKeys` lists the ones macOS
/// does not have.
enum SettingsText {
    /// Keys the macOS catalog has no entry for yet. Each needs a Japanese and
    /// a Simplified Chinese translation when it is added.
    static let newKeys: Set<String> = [
        "Settings",
        "Not available on Linux yet; Terminal uses its default theme instead.",
    ]

    /// The window title. macOS gets "Settings" from SwiftUI's own Settings
    /// scene, so the catalog never extracted it.
    static var settings: String {
        AppLocalization.string("Settings", comment: "Title of the settings window.")
    }

    // MARK: Groups, in the macOS form's order

    static var appearance: String { AppLocalization.string("Appearance", comment: "Settings section.") }
    static var colors: String { AppLocalization.string("Colors", comment: "Settings section.") }
    static var font: String { AppLocalization.string("Font", comment: "Settings section.") }
    static var sidebar: String { AppLocalization.string("Sidebar", comment: "Settings section.") }
    static var preview: String { AppLocalization.string("Preview", comment: "Settings section.") }
    static var terminal: String { AppLocalization.string("Terminal", comment: "Settings section.") }
    static var textEditing: String { AppLocalization.string("Text Editing", comment: "Settings section.") }
    static var agents: String { AppLocalization.string("Agents", comment: "Settings section.") }

    // MARK: Appearance and colours

    static var theme: String { AppLocalization.string("Theme", comment: "Settings row choosing light or dark.") }

    static func title(of theme: AppTheme) -> String {
        switch theme {
        case .system: AppLocalization.string("System", comment: "Appearance that follows the macOS setting.")
        case .light: AppLocalization.string("Light", comment: "Light app appearance.")
        case .dark: AppLocalization.string("Dark", comment: "Dark app appearance.")
        }
    }

    static var language: String { AppLocalization.string("Language", comment: "Settings picker of the app's language.") }

    /// Each language by its own name, as macOS's picker lists them; the
    /// system's is translated.
    static func title(of language: AppLanguage) -> String {
        language.autonym
            ?? AppLocalization.string("System Default", comment: "Language choice that follows the system setting.")
    }

    static var relaunchToApplyLanguage: String {
        AppLocalization.string(
            "Relaunch Terminal to apply the language change.", comment: "Settings note under the language picker."
        )
    }

    static var relaunch: String { AppLocalization.string("Relaunch Terminal", comment: "Settings button.") }

    static var relaunchFailed: String {
        AppLocalization.string("Couldn’t Relaunch Terminal", comment: "Title of the alert when a relaunch fails.")
    }

    static var ok: String { AppLocalization.string("OK", comment: "Button that dismisses an alert.") }

    static var toolbar: String {
        AppLocalization.string("Toolbar", comment: "Settings picker for the repository bar under the panes.")
    }

    static func title(of visibility: ToolbarVisibility) -> String {
        switch visibility {
        case .auto: AppLocalization.string("Auto", comment: "Toolbar setting: only in Git repositories.")
        case .always: AppLocalization.string("Always Show", comment: "Toolbar setting: in every project.")
        case .hide: AppLocalization.string("Hide", comment: "Toolbar setting: never shown.")
        }
    }

    /// The line under the picker, as macOS's `toolbarVisibilityDescription`.
    static func description(of visibility: ToolbarVisibility) -> String {
        switch visibility {
        case .auto:
            AppLocalization.string("Shows the toolbar only in Git repositories", comment: "Settings help text.")
        case .always:
            AppLocalization.string("Shows the toolbar in every project", comment: "Settings help text.")
        case .hide:
            AppLocalization.string("Keeps the toolbar hidden", comment: "Settings help text.")
        }
    }

    static var darkTheme: String { AppLocalization.string("Dark theme", comment: "Settings picker.") }
    static var lightTheme: String { AppLocalization.string("Light theme", comment: "Settings picker.") }

    static var colorsDescription: String {
        AppLocalization.string("Colors for the whole window, one theme per appearance.", comment: "Settings help text.")
    }

    /// Under a theme picker holding a name from a Mac's settings file whose
    /// colours the Linux app cannot draw yet.
    static var themeUnavailable: String {
        AppLocalization.string(
            "Not available on Linux yet; Terminal uses its default theme instead.",
            comment: "Settings note under a colour theme the Linux app cannot draw yet."
        )
    }

    // MARK: Font and sidebar

    static var family: String { AppLocalization.string("Family", comment: "Settings font family picker.") }
    static var size: String { AppLocalization.string("Size", comment: "Settings font size row.") }

    static func bundled(_ family: String) -> String {
        AppLocalization.string("\(family) (Bundled)", comment: "The bundled terminal font in the family picker.")
    }

    static var fontSize: String { AppLocalization.string("Font size", comment: "Settings sidebar font size row.") }
    static var sidebarFontSize: String {
        AppLocalization.string("Sidebar font size", comment: "Accessibility label of the sidebar font size control.")
    }

    // MARK: Terminal

    static var cursorShape: String { AppLocalization.string("Cursor shape", comment: "Settings picker.") }

    static func title(of shape: TerminalCursorShape) -> String {
        switch shape {
        case .block: AppLocalization.string("Block")
        case .bar: AppLocalization.string("Bar", comment: "A thin vertical terminal cursor, as opposed to a block.")
        case .underline: AppLocalization.string("Underline")
        }
    }

    static var blinkCursor: String { AppLocalization.string("Blink cursor", comment: "Settings toggle.") }
    static var blinkCursorHelp: String {
        AppLocalization.string(
            "Applies until a program picks its own cursor, as full-screen editors and shells often do.",
            comment: "Settings help text."
        )
    }

    static var thickenFontStrokes: String { AppLocalization.string("Thicken font strokes", comment: "Settings toggle.") }
    static var thickenFontStrokesHelp: String {
        AppLocalization.string(
            "Renders terminal text with slightly heavier strokes, like classic macOS font smoothing.",
            comment: "Settings help text."
        )
    }

    static var pasteProtection: String {
        AppLocalization.string("Warn before pasting a command", comment: "Settings toggle.")
    }
    static var pasteProtectionHelp: String {
        AppLocalization.string(
            "Asks before pasting text that could run on its own, such as clipboard contents that end in a line break.",
            comment: "Settings help text."
        )
    }

    static var restoreHistory: String {
        AppLocalization.string("Restore session history on relaunch", comment: "Settings toggle.")
    }
    static var restoreHistoryHelp: String {
        AppLocalization.string(
            "Reopened terminals show their previous scrollback above a fresh shell.",
            comment: "Settings help text."
        )
    }

    // MARK: Text editing and agents

    static var wrapLines: String { AppLocalization.string("Wrap lines to editor width", comment: "Settings toggle.") }

    static var remoteAgentDiscovery: String {
        AppLocalization.string("Show agents in SSH panes", comment: "Settings toggle.")
    }
    static var remoteAgentDiscoveryHelp: String {
        AppLocalization.string(
            "Automatically installs Claude Code and Codex hooks on SSH hosts. Existing agents may need a restart, and Codex can ask for hook approval.",
            comment: "Settings help text."
        )
    }

    static var agentIntegrations: String {
        AppLocalization.string("Let coding agents coordinate panes", comment: "Settings toggle.")
    }
    static var agentIntegrationsHelp: String {
        AppLocalization.string(
            "Links Terminal’s automation skill into Claude Code, Codex and other agents, and its lifecycle hooks into Claude Code, Codex, OpenCode, Pi and Grok Build where they are installed. Codex asks you to review Terminal’s hooks once, the next time it starts. Agents can then split panes, start other agents and wait for them with `terminal +pane` and `terminal +agent`.",
            comment: "Settings help text."
        )
    }

    static var resumeAgents: String {
        AppLocalization.string("Resume agent sessions after relaunch", comment: "Settings toggle.")
    }
    static var resumeAgentsHelp: String {
        AppLocalization.string(
            "Claude Code and Codex conversations that were open in a pane come back when Terminal reopens: the pane runs the agent’s own resume command once its shell is ready.",
            comment: "Settings help text."
        )
    }

    static var resetToDefaults: String { AppLocalization.string("Reset to Defaults", comment: "Settings button.") }
}
