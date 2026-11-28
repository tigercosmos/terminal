//
//  PanelText.swift
//  TerminalLinux
//

import Foundation
import GtkInterop
import TerminalCore
import TerminalResources
import WorkspaceModel

/// The macOS switcher's label and a symbolic icon for each panel, so the
/// panels and the host's empty state name them the same way.
public enum PanelKind {
    /// The switcher's order on macOS: Info, Files, Git, Compare.
    public static let order: [RightPanel] = [.info, .files, .git, .compare]

    /// "Info", "Files", "Git", "Compare", localized.
    public static func title(of kind: RightPanel) -> String {
        switch kind {
        case .info: AppLocalization.string("Info", comment: "Right sidebar tab that shows the terminal's directory, processes and ports.")
        case .files: AppLocalization.string("Files", comment: "Right sidebar tab that shows the file tree.")
        case .git: AppLocalization.string("Git", comment: "Right sidebar tab that shows the repository's status.")
        // Not in the macOS catalog: the fork's Compare panel has no
        // translation yet.
        case .compare: AppLocalization.string("Compare", comment: "Right sidebar tab that compares the working tree against a branch or commit.")
        }
    }

    /// Icons from the Adwaita theme every GTK install carries. macOS uses
    /// SF Symbols (`info.circle`, `folder`, `arrow.triangle.branch`,
    /// `arrow.left.and.right`); Adwaita 42 has no branch symbol, so Git takes
    /// the closest shape it has, and a panel may name its own.
    public static func iconName(of kind: RightPanel) -> String {
        switch kind {
        case .info: "dialog-information-symbolic"
        case .files: "folder-symbolic"
        case .git: "emblem-shared-symbolic"
        case .compare: "object-flip-horizontal-symbolic"
        }
    }

    /// The command that toggles `kind`, whose key the switcher's tooltip
    /// shows.
    static func command(of kind: RightPanel) -> CommandID {
        switch kind {
        case .info: .toggleInfoPanel
        case .files: .toggleFilesPanel
        case .git: .toggleGitPanel
        case .compare: .toggleComparePanel
        }
    }
}

/// Every string the panel frame shows. Keys are the macOS app's English text
/// where macOS has the same text (`terminal/Localizable.xcstrings`), so its
/// translations carry over; the ones it lacks are marked.
enum PanelText {
    static var toggleRightSidebar: String {
        AppLocalization.string("Toggle Right Sidebar", comment: "Header button and command that shows or hides the right sidebar.")
    }

    static var cancel: String {
        AppLocalization.string("Cancel", comment: "Button that dismisses a question without doing anything.")
    }

    /// Accessible name of the switcher. Not in the macOS catalog.
    static var panels: String {
        AppLocalization.string("Panels", comment: "Accessibility label of the row of buttons that switches the right sidebar's panel.")
    }

    /// Accessible name of the strip that resizes the right sidebar. Not in
    /// the macOS catalog, which has no keyboard handle.
    static var resizeRightSidebar: String {
        AppLocalization.string("Resize Right Sidebar", comment: "Accessibility label of the strip at the right sidebar's edge that changes its width.")
    }

    /// The empty state's line under the panel's name. Not in the macOS
    /// catalog: macOS has every panel.
    static var panelUnavailable: String {
        AppLocalization.string("This panel is not available yet.", comment: "Shown in the right sidebar in place of a panel this build does not have.")
    }

    /// "Files (Shift+Ctrl+E)": the macOS tooltip "Files (⇧⌘E)" with the
    /// Linux key, spelled the way GTK spells it for the user's keyboard.
    static func tooltip(_ title: String, command: CommandID) -> String {
        guard let accel = Command.named(command)?.accelerators.first,
              let label = ActionTable.label(forAccel: accel) else { return title }
        return "\(title) (\(label))"
    }
}
