//
//  Dialogs.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport

/// One button of a `Dialogs.confirm` dialog.
public struct DialogButton {
    public enum Role {
        case normal
        /// What Escape and the window's close button answer.
        case cancel
        /// Styled as the expected answer (`suggested-action`).
        case suggested
        /// Styled as the answer that loses something (`destructive-action`).
        case destructive
    }

    public let label: String
    public let role: Role
    /// Return answers this button.
    public let isDefault: Bool

    public init(_ label: String, role: Role = .normal, isDefault: Bool = false) {
        self.label = label
        self.role = role
        self.isDefault = isDefault
    }
}

/// Modal questions. libadwaita 1.1 has no `AdwMessageDialog` (1.2), so these
/// are `GtkMessageDialog`s.
///
/// Threading: main actor.
public enum Dialogs {
    /// Asks `title` with `body` as detail and waits for the answer: the
    /// index in `buttons` of the one chosen. Escape, the close button, and
    /// the parent window going away answer the `.cancel` button, or nil when
    /// there is none.
    ///
    /// Buttons are shown in the order given, left to right; GNOME puts the
    /// affirmative answer last, so list the cancel button first. Text is
    /// shown verbatim, never as markup, and a button's label marks no
    /// mnemonic (`Menus.label`).
    public static func confirm(
        parent: UnsafeMutablePointer<GtkWindow>?, title: String, body: String, buttons: [DialogButton],
        type: GtkMessageType = GTK_MESSAGE_QUESTION
    ) async -> Int? {
        await confirm(parent: parent, title: title, body: body, buttons: buttons, type: type) { dialog in
            gtk_window_present(terminal_gtk_window(dialog))
        }
    }

    /// `confirm` with the presenting step supplied, so a test can answer a
    /// dialog that is never shown.
    static func confirm(
        parent: UnsafeMutablePointer<GtkWindow>?, title: String, body: String, buttons: [DialogButton],
        type: GtkMessageType, present: (UnsafeMutablePointer<GtkWidget>) -> Void
    ) async -> Int? {
        await withCheckedContinuation { continuation in
            let dialog = makeConfirm(parent: parent, title: title, body: body, buttons: buttons, type: type) {
                continuation.resume(returning: $0)
            }
            present(dialog)
        }
    }

    /// The dialog `confirm` shows, not yet presented. `answer` runs exactly
    /// once — after the dialog is destroyed, so whatever it does next lands
    /// above the parent rather than above a dialog on its way out.
    ///
    /// Ownership: the dialog is a toplevel, owned by GTK's window list until
    /// it destroys itself on answering; `answer` is owned by its signal
    /// connections and released with it.
    static func makeConfirm(
        parent: UnsafeMutablePointer<GtkWindow>?, title: String, body: String, buttons: [DialogButton],
        type: GtkMessageType, answer: @escaping @MainActor (Int?) -> Void
    ) -> UnsafeMutablePointer<GtkWidget> {
        let dialog = terminal_message_dialog_new_typed(parent, type, title, body)!
        let gtkDialog = terminal_gtk_dialog(dialog)
        // Response IDs are the button indexes: GTK reserves only negative IDs.
        for (index, button) in buttons.enumerated() {
            // GTK reads the label for a mnemonic; it is shown as written.
            guard let widget = gtk_dialog_add_button(gtkDialog, Menus.label(button.label), Int32(index)) else { continue }
            switch button.role {
            case .suggested: gtk_widget_add_css_class(widget, "suggested-action")
            case .destructive: gtk_widget_add_css_class(widget, "destructive-action")
            case .normal, .cancel: break
            }
            if button.isDefault { gtk_dialog_set_default_response(gtkDialog, Int32(index)) }
        }
        gtk_window_set_resizable(terminal_gtk_window(dialog), 0)

        let dismissal = buttons.firstIndex { $0.role == .cancel }
        let state = AnswerState()
        GObjectSignal.onResponse(dialog) { response in
            guard !state.isAnswered else { return }
            state.isAnswered = true
            gtk_window_destroy(terminal_gtk_window(dialog))
            answer(response >= 0 && Int(response) < buttons.count ? Int(response) : dismissal)
        }
        // A dialog destroyed without a response — its parent closed, the app
        // quit — still answers, so an awaiting caller is never left hanging.
        GObjectSignal.connect(dialog, "destroy") {
            guard !state.isAnswered else { return }
            state.isAnswered = true
            answer(dismissal)
        }
        return dialog
    }
}

private final class AnswerState {
    var isAnswered = false
}
