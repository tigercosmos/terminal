//
//  SidebarText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the sidebar and the tab strip show, in one place.
///
/// Through `AppLocalization`, which answers from the app's String Catalogs:
/// the macOS one, then the Linux one. Each key is the macOS app's English
/// text exactly as it is keyed in `terminal/Localizable.xcstrings`, so its
/// Japanese and Simplified Chinese translations carry over unchanged. The
/// keys macOS does not have are marked where they are defined.
enum SidebarText {
    // MARK: Projects

    static var projects: String {
        AppLocalization.string("Projects", comment: "Accessibility label of the projects list in the sidebar.")
    }

    static var newProject: String {
        AppLocalization.string("New Project", comment: "Button and menu item that opens a new project.")
    }

    static var newSession: String {
        AppLocalization.string("New Session", comment: "Button and menu item that opens a new terminal tab.")
    }

    static var noOpenProjects: String {
        AppLocalization.string("No open projects", comment: "Shown where projects would be listed when there are none.")
    }

    static var noOpenSessions: String {
        AppLocalization.string("No open sessions", comment: "Shown in place of the tabs of a project with none open.")
    }

    static var renameEllipsis: String {
        AppLocalization.string("Rename…", comment: "Context menu item that starts renaming a project or tab.")
    }

    static var rename: String {
        AppLocalization.string("Rename", comment: "Accessibility label of the field a project or tab is renamed in.")
    }

    static var useAutomaticTitle: String {
        AppLocalization.string("Use Automatic Title", comment: "Context menu item that drops a custom project or tab name.")
    }

    static var setProjectDirectory: String {
        AppLocalization.string("Set Project Directory…", comment: "Context menu item that pins a project to a directory.")
    }

    static var useAutomaticDirectory: String {
        AppLocalization.string("Use Automatic Directory", comment: "Context menu item that unpins a project's directory.")
    }

    static var closeProject: String {
        AppLocalization.string("Close Project", comment: "Context menu item and button that closes a project.")
    }

    static func closeProject(named name: String) -> String {
        AppLocalization.string(
            "Close Project: \(name)",
            comment: "Accessibility label of a project row's close button. The placeholder is the project name."
        )
    }

    static func sessionCount(_ count: Int) -> String {
        AppLocalization.string("\(count) sessions", comment: "Sidebar subtitle of a project with several terminals.")
    }

    static var choose: String {
        AppLocalization.string("Choose", comment: "Button in the project directory picker.")
    }

    static var cancel: String {
        AppLocalization.string("Cancel", comment: "Button that dismisses a prompt without acting.")
    }

    static func chooseDirectory(for project: String) -> String {
        AppLocalization.string(
            "Choose the directory for “\(project)”.",
            comment: "Message in the project directory picker. The placeholder is a project name."
        )
    }

    static var settings: String {
        AppLocalization.string("Settings…", comment: "Sidebar footer button that opens Settings.")
    }

    /// Not in the macOS catalog: macOS marks unsaved edits with a dot alone,
    /// which PRODUCT.md's never-colour-alone rule asks to name here.
    static var unsavedChanges: String {
        AppLocalization.string("Unsaved changes", comment: "Tooltip and accessibility label of a project's unsaved-edits mark.")
    }

    // MARK: Tabs

    static var tabs: String {
        AppLocalization.string("Tabs", comment: "Accessibility label of the tab strip.")
    }

    static var close: String {
        AppLocalization.string("Close", comment: "Tab context menu item that closes the tab.")
    }

    static var closeOthers: String {
        AppLocalization.string("Close Others", comment: "Tab context menu item that closes every other tab.")
    }

    static var closeTabsToTheRight: String {
        AppLocalization.string("Close Tabs to the Right", comment: "Tab context menu item.")
    }

    static var closeFiles: String {
        AppLocalization.string("Close Files", comment: "Tab context menu item that closes every file pane.")
    }

    static var closeDiffs: String {
        AppLocalization.string("Close Diffs", comment: "Tab context menu item that closes every diff pane.")
    }

    static var closeAll: String {
        AppLocalization.string("Close All", comment: "Tab context menu item that closes every tab of the project.")
    }

    static var tabSwitcher: String {
        AppLocalization.string("Tab switcher", comment: "Accessibility label of the Ctrl+Tab switcher.")
    }

    static func tabNumber(_ number: Int) -> String {
        AppLocalization.string("Tab \(number)", comment: "Fallback title of the tab at this position.")
    }

    static func tabAccessibilityLabel(_ number: Int, _ title: String) -> String {
        AppLocalization.string(
            "Tab \(number), \(title)",
            comment: "Accessibility label for a tab. The placeholders are its position and title."
        )
    }

    static var untitled: String {
        AppLocalization.string("Untitled", comment: "Title of a tab with nothing to name it by.")
    }

    /// Not in the macOS catalog: macOS shows a split tab's count as a
    /// glyph and a bare number, which the tooltip names here.
    static func paneCount(_ count: Int) -> String {
        AppLocalization.string("\(count) panes", comment: "Tab tooltip line of a tab split into several panes.")
    }

    /// macOS says "Reveal in Finder"; there is no Finder here. The Linux
    /// catalog's key, which the Files panel uses too.
    static var revealInFileManager: String {
        AppLocalization.string(
            "Reveal in File Manager", comment: "Tab context menu item that shows the file in the desktop's file manager."
        )
    }

    static var copyAbsolutePath: String {
        AppLocalization.string("Copy Absolute Path", comment: "Tab context menu item that copies the file's full path.")
    }

    // MARK: A browser tab's menu, worded as macOS's

    static var openInDefaultBrowser: String { AppLocalization.string("Open in Default Browser") }
    static var copyAddress: String { AppLocalization.string("Copy Address") }

    // MARK: Agents

    static var agents: String {
        AppLocalization.string("Agents", comment: "Heading of the sidebar's section listing running agents.")
    }

    static func agentsHeader(_ count: Int) -> String {
        AppLocalization.string(
            "\(agents), \(count) items",
            comment: "Accessibility label of the Agents heading. Placeholders: the heading, how many agents."
        )
    }

    static var collapsed: String { AppLocalization.string("Collapsed", comment: "State of a collapsible section.") }
    static var expanded: String { AppLocalization.string("Expanded", comment: "State of a collapsible section.") }

    static var renameAgent: String {
        AppLocalization.string("Rename Agent…", comment: "Context menu item of an agent in the sidebar.")
    }

    static var useAgentName: String {
        AppLocalization.string("Use Agent Name", comment: "Context menu item that drops an agent's custom label.")
    }

    static var revealPane: String {
        AppLocalization.string("Reveal Pane", comment: "Context menu item that shows an agent's pane.")
    }
}
