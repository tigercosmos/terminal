//
//  AppText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Every string the Linux app shows a user, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs
/// wherever `AppResources` finds them — in the checkout, or where
/// `make install` put them.
package enum AppText {
    /// The window's title before the shell names itself, when no shell name
    /// is known either.
    package static var appName: String {
        AppLocalization.string("Terminal", comment: "The app's name, as a window title.")
    }

    // The window and its primary menu. The commands' own titles come from the
    // command table (`AppCommands.title(of:)`).

    package static var tabsMenu: String {
        AppLocalization.string("Tabs", comment: "Menu holding the split, pane focus and tab commands.")
    }

    static var projectsMenu: String {
        AppLocalization.string("Projects", comment: "Menu holding the project navigation commands.")
    }

    static var resizePane: String {
        AppLocalization.string("Resize Pane", comment: "Submenu of the directions a split pane can be resized in.")
    }

    static var findMenu: String {
        AppLocalization.string("Find", comment: "Submenu holding Find, Find and Replace, Find Next and Find Previous.")
    }

    /// macOS's Browser menu, as a submenu of the primary menu.
    static var browserMenu: String { AppLocalization.string("Browser") }

    /// A tab with no title of its own in the Tabs menu, as macOS names it.
    package static func tabNumber(_ number: Int) -> String {
        AppLocalization.string("Tab \(number)", comment: "Tabs menu item for a tab with no title.")
    }

    /// The FPS badge's text, as macOS's `FPSBadge` reads.
    static func framesPerSecond(_ fps: Int) -> String {
        AppLocalization.string("\(fps) fps", comment: "The FPS counter's reading.")
    }

    static func direction(_ direction: PaneFocusDirection) -> String {
        switch direction {
        case .up: AppLocalization.string("Up", comment: "Resize Pane submenu item.")
        case .down: AppLocalization.string("Down", comment: "Resize Pane submenu item.")
        case .left: AppLocalization.string("Left", comment: "Resize Pane submenu item.")
        case .right: AppLocalization.string("Right", comment: "Resize Pane submenu item.")
        }
    }

    /// New on Linux: macOS has a menu bar, not a menu button.
    static var mainMenu: String {
        AppLocalization.string("Main Menu", comment: "Accessible label and tooltip of the header bar's menu button.")
    }

    static var toggleLeftSidebar: String {
        AppLocalization.string("Toggle Left Sidebar", comment: "Tooltip of the button that shows or hides the projects sidebar.")
    }

    /// New on Linux: macOS discards an unreadable snapshot without a word.
    package static func unreadableSession(preservedAt path: String?) -> String {
        guard let path else {
            return AppLocalization.string(
                "The last session could not be restored, and will not be saved over this time.",
                comment: "Toast when the saved session is unreadable and could not be moved aside."
            )
        }
        return AppLocalization.string(
            "The last session could not be restored. It was kept at \(path).",
            comment: "Toast when the saved session is unreadable; the argument is where the file was moved."
        )
    }

    /// New on Linux: macOS replaces a snapshot it cannot show without a
    /// word.
    static func unrestorableSession(preservedAt path: String) -> String {
        AppLocalization.string(
            "The last session had nothing this version can show. It was kept at \(path).",
            comment: "Toast when the saved session holds nothing restorable; the argument is where the file was moved."
        )
    }

    /// New on Linux: macOS replaces a settings file it cannot read.
    package static func unreadableSettings(preservedAt path: String) -> String {
        AppLocalization.string(
            "Your settings file could not be read, so a new one was written. The old one was kept at \(path).",
            comment: "Toast when an unreadable settings file was moved aside on the first change; the argument is where it was moved."
        )
    }

    /// New on Linux, as `AppShell.noteSettingsSaveFailure` explains.
    package static func settingsNotSaved(reason: String) -> String {
        AppLocalization.string(
            "Your settings could not be saved. The change applies until Terminal quits. \(reason)",
            comment: "Toast when a changed setting could not be written to the settings file; the argument is the system's reason."
        )
    }

    // The question when the final save fails at quit. New on Linux: macOS
    // quits without a word whatever the save did.

    package static var sessionNotSavedTitle: String {
        AppLocalization.string(
            "The session could not be saved",
            comment: "Title of the prompt shown when quitting could not save the projects, tabs and panes."
        )
    }

    /// The prompt's detail: what is lost by quitting, then the system's
    /// reason, verbatim.
    static func sessionNotSaved(layoutSaved: Bool, reason: String) -> String {
        if layoutSaved {
            return AppLocalization.string(
                "Your projects, tabs and panes were saved, but the scrollback of some terminals was not, and they will come back empty. \(reason)",
                comment: "Detail of the prompt when quitting saved the layout but not the terminals' scrollback; the argument is the system's reason."
            )
        }
        return AppLocalization.string(
            "If you quit now, your projects, tabs and panes will not be restored next time, and every terminal ends. \(reason)",
            comment: "Detail of the prompt when quitting could not save the layout; the argument is the system's reason."
        )
    }

    /// New on Linux: a window closed while others stay, and the snapshot
    /// without it could not be written. The argument is the system's
    /// reason. macOS's defaults have no such failure.
    package static func windowClosedSessionNotSaved(reason: String) -> String {
        AppLocalization.string(
            "The window closed, but the session could not be saved, so the window may come back if Terminal stops before the next save. \(reason)",
            comment: "Toast when closing one of several windows could not save the session without it; the argument is the system's reason."
        )
    }

    /// New on Linux, as `UnsavedRecovery` explains: the toast at launch
    /// after a signal stopped the app with unsaved documents. The argument
    /// is the folder holding the copies.
    package static func recoveredUnsavedCopies(at path: String) -> String {
        AppLocalization.string(
            "Terminal was stopped with unsaved changes. Copies were kept in \(path).",
            comment: "Toast at launch when a quit by signal saved copies of unsaved documents; the argument is their folder."
        )
    }

    static var keepWorking: String {
        AppLocalization.string("Keep Working", comment: "Button that cancels quitting after the session could not be saved.")
    }

    static var quitAnyway: String {
        AppLocalization.string("Quit Anyway", comment: "Button that quits although the session could not be saved.")
    }

    /// New on Linux: a flag the app does not know — a check's among them,
    /// since the checks are `terminal-linux-check`'s — refused rather than
    /// taken for a directory. The argument is the flag.
    package static func unknownOption(_ flag: String) -> String {
        AppLocalization.string(
            "Unknown option “\(flag)”.",
            comment: "Error when the app is started with a flag it does not know; the argument is the flag."
        )
    }

    /// New on Linux: `--quit-after` with no number of seconds after it, or
    /// one out of range. The arguments are the flag and the most it takes.
    package static func needsSeconds(_ flag: String, maximum: Int) -> String {
        AppLocalization.string(
            "The option “\(flag)” needs a number of seconds from 0 to \(maximum).",
            comment: "Error when a command-line flag that takes seconds has a missing or invalid value; the arguments are the flag and the largest number allowed."
        )
    }

    /// New on Linux: `--exec` or `--icon` with nothing after it, or an
    /// empty value. The argument is the flag.
    package static func needsValue(_ flag: String) -> String {
        AppLocalization.string(
            "The option “\(flag)” needs a value.",
            comment: "Error when a command-line flag that takes a value, such as a path or a name, has none after it; the argument is the flag."
        )
    }

    // `--print-resources`' two samples, one under a key from each catalog —
    // the Git panel's commit button (the macOS catalog's) and a Compare
    // row's line counts (the Linux one's) — so its report shows the
    // catalogs translating, not only found.

    static var resourceSampleShared: String {
        AppLocalization.string("Commit \(2) Staged Files", comment: "Commit button title. The placeholder is the number of staged files.")
    }

    static var resourceSampleLinux: String {
        AppLocalization.string(
            "\(2) lines added, \(1) lines removed",
            comment: "Accessibility description of a Compare panel row's line counts."
        )
    }

    /// A string looked up under a key spelled out at run time, such as a
    /// command's `titleKey`.
    static func lookup(_ english: String) -> String {
        AppLocalization.string(forKey: english)
    }
}
