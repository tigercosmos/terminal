//
//  GitBranchPrompt.swift
//  TerminalLinux
//
//  terminal/RightSidebarView.swift's `presentCreateBranchDialog` and
//  `NonemptyTextFieldValidator` at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop

/// Asks for a new branch's name: a dialog rather than an inline field, as
/// macOS does — the panel is narrow, a branch name is not, and an inline row
/// pushed the whole change list down while it was open.
///
/// libadwaita 1.1 has no `AdwMessageDialog` (1.2), so this is a
/// `GtkMessageDialog` with an entry in its message area. Create stays
/// insensitive until the name has something other than spaces in it, as
/// macOS's validator keeps it, so `git switch -c ""` is never asked for.
///
/// The name is the user's own typing and goes to Git as one argument
/// (`switch -c <name>`), never through a shell; Git itself refuses names
/// that are not valid refs, and the panel shows its message.
enum GitBranchPrompt {
    /// Shows the dialog over `parent` and waits: the trimmed name, or nil
    /// when cancelled or closed.
    static func ask(parent: UnsafeMutablePointer<GtkWindow>?) async -> String? {
        await withCheckedContinuation { continuation in
            let dialog = make(parent: parent) { continuation.resume(returning: $0) }
            gtk_window_present(terminal_gtk_window(dialog))
        }
    }

    /// The response IDs of the two buttons.
    static let cancelResponse: Int32 = 0
    static let createResponse: Int32 = 1

    /// The dialog `ask` shows, not yet presented. `answer` runs exactly once,
    /// after the dialog is destroyed — also when it goes without a response
    /// (its parent closed), so a waiting caller is never left hanging.
    static func make(
        parent: UnsafeMutablePointer<GtkWindow>?, answer: @escaping @MainActor (String?) -> Void
    ) -> UnsafeMutablePointer<GtkWidget> {
        let dialog = terminal_message_dialog_new_typed(
            parent, GTK_MESSAGE_QUESTION, GitText.createNewBranch, GitText.enterBranchName
        )!
        let gtkDialog = terminal_gtk_dialog(dialog)
        let entry = gtk_entry_new()!
        Widgets.setProperty(entry, "placeholder-text", GitText.branchName)
        Widgets.setAccessibleLabel(entry, GitText.branchName)
        gtk_entry_set_activates_default(terminal_gtk_entry(entry), 1)
        gtk_widget_set_size_request(entry, 280, -1)
        if let area = gtk_message_dialog_get_message_area(terminal_gtk_message_dialog(dialog)) {
            gtk_box_append(terminal_gtk_box(area), entry)
        }
        gtk_dialog_add_button(gtkDialog, GitText.cancel, cancelResponse)
        if let create = gtk_dialog_add_button(gtkDialog, GitText.create, createResponse) {
            gtk_widget_add_css_class(create, CSSClass.suggestedAction)
        }
        gtk_dialog_set_default_response(gtkDialog, createResponse)
        gtk_dialog_set_response_sensitive(gtkDialog, createResponse, 0)
        gtk_window_set_resizable(terminal_gtk_window(dialog), 0)

        GObjectSignal.connect(entry, "changed") {
            gtk_dialog_set_response_sensitive(gtkDialog, createResponse, name(in: entry) == nil ? 0 : 1)
        }
        let state = PromptState()
        GObjectSignal.onResponse(dialog) { response in
            guard !state.isAnswered else { return }
            // Return in an empty field would answer Create while it is
            // insensitive; that is not an answer.
            let typed = name(in: entry)
            if response == createResponse, typed == nil { return }
            state.isAnswered = true
            gtk_window_destroy(terminal_gtk_window(dialog))
            answer(response == createResponse ? typed : nil)
        }
        GObjectSignal.connect(dialog, "destroy") {
            guard !state.isAnswered else { return }
            state.isAnswered = true
            answer(nil)
        }
        return dialog
    }

    /// The entry's text without surrounding white space, nil when nothing
    /// is left.
    static func name(in entry: UnsafeMutablePointer<GtkWidget>) -> String? {
        let text = String(cString: gtk_editable_get_text(terminal_gtk_editable(entry)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The entry inside a dialog `make` built, for tests that type into it.
    static func entry(of dialog: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        GitCommitBox.firstDescendant(of: dialog) { terminal_object_is_a($0, gtk_entry_get_type()) != 0 }
    }
}

private final class PromptState {
    var isAnswered = false
}
