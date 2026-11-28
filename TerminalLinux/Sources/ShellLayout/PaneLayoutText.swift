//
//  PaneLayoutText.swift
//  TerminalLinux
//

import Foundation
import GtkInterop
import TerminalResources
import WorkspaceModel

/// Text the layout shows, under the macOS app's English keys so the same
/// catalog entries translate both.
enum PaneLayoutText {
    static var splitRight: String {
        AppLocalization.string("Split Right", comment: "Button in a split pane's header that splits it to the right.")
    }

    static var splitDown: String {
        AppLocalization.string("Split Down", comment: "Button in a split pane's header that splits it downward.")
    }

    /// "Split Right (Shift+Ctrl+D)": the action and the key that does it, as
    /// the macOS tooltip reads, with the Linux key spelled the way GTK spells
    /// it for the user's keyboard.
    static func tooltip(_ title: String, command: CommandID) -> String {
        guard let accel = Command.named(command)?.accelerators.first,
              let label = ActionTable.label(forAccel: accel) else { return title }
        return "\(title) (\(label))"
    }
}
