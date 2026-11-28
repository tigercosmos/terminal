//
//  PaneClipboardPrompt.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop

/// One question put to the user about the clipboard: the macOS
/// `TerminalClipboardRequest`, shown as `TerminalSession` shows it.
///
/// It is answered exactly once. The approving button approves; the refusing
/// button, Escape, closing the dialog, the dialog being destroyed with its
/// window, and the pane closing all refuse.
public final class PaneClipboardPrompt {
    public enum Kind: Sendable {
        /// Paste protection flagged the pending paste as unsafe.
        case unsafePaste
        /// A terminal program asked to read the clipboard (OSC 52). Never
        /// resolved without asking: any program whose output reaches the
        /// terminal, including a remote SSH host, would otherwise be able to
        /// exfiltrate the clipboard through the PTY.
        case programRead
    }

    /// The response the approving button sends; any other refuses.
    public static let approveResponse = GTK_RESPONSE_ACCEPT.rawValue
    /// The response the refusing button sends.
    public static let refuseResponse = GTK_RESPONSE_CANCEL.rawValue

    public let kind: Kind
    /// The text under decision: what would be pasted for `unsafePaste`, or
    /// what the program would receive for `programRead`. Shown in the
    /// dialog through `PaneClipboardPolicy.preview(of:)`.
    public let contents: String
    /// The `GtkMessageDialog` while it is on screen; nil before it is shown
    /// and once it is gone.
    public fileprivate(set) var dialog: UnsafeMutablePointer<GtkWidget>?
    /// Nil once answered.
    fileprivate var completion: (@MainActor (Bool) -> Void)?

    public var isAnswered: Bool { completion == nil }

    init(kind: Kind, contents: String, completion: @escaping @MainActor (Bool) -> Void) {
        self.kind = kind
        self.contents = contents
        self.completion = completion
    }

    var title: PaneClipboardText {
        kind == .unsafePaste ? .unsafePasteTitle : .programReadTitle
    }

    var message: PaneClipboardText {
        kind == .unsafePaste ? .unsafePasteMessage : .programReadMessage
    }

    var approveLabel: PaneClipboardText {
        kind == .unsafePaste ? .paste : .allow
    }

    var refuseLabel: PaneClipboardText {
        kind == .unsafePaste ? .cancel : .deny
    }
}

/// Shows prompts one at a time, in the order they were asked: a pane has one
/// window to put a modal dialog over, and a second dialog stacked on the
/// first would leave the user answering the wrong question.
///
/// How many program reads wait is `PaneClipboard`'s to bound, from the
/// moment each request arrives rather than once its clipboard read is done.
final class PaneClipboardPromptQueue {
    private(set) var current: PaneClipboardPrompt?
    private var waiting: [PaneClipboardPrompt] = []

    /// The window a dialog is transient for and modal over; nil refuses at
    /// once, as macOS denies a request from a view with no window.
    var parentWindow: @MainActor () -> UnsafeMutablePointer<GtkWindow>? = { nil }
    var onPresented: (@MainActor (PaneClipboardPrompt) -> Void)?

    var isBusy: Bool { current != nil || !waiting.isEmpty }

    func ask(_ prompt: PaneClipboardPrompt) {
        waiting.append(prompt)
        presentNext()
    }

    /// Refuses one prompt, waiting or on screen, closing its dialog.
    func refuse(_ prompt: PaneClipboardPrompt) {
        answer(prompt, approved: false)
    }

    /// Refuses everything waiting and on screen, closing the dialog.
    func refuseAll() {
        let pending = waiting
        waiting.removeAll()
        pending.forEach { answer($0, approved: false) }
        if let current { answer(current, approved: false) }
    }

    private func presentNext() {
        while current == nil, !waiting.isEmpty {
            let prompt = waiting.removeFirst()
            guard let window = parentWindow() else {
                answer(prompt, approved: false)
                continue
            }
            current = prompt
            show(prompt, over: window)
        }
    }

    private func show(_ prompt: PaneClipboardPrompt, over window: UnsafeMutablePointer<GtkWindow>) {
        let dialogWidget = terminal_message_dialog_new(window, prompt.title.localized, prompt.message.localized)!
        let dialog = terminal_gtk_dialog(dialogWidget)!
        // The refusing button first, so the approving one sits at the end of
        // the row where GNOME puts the affirmative action.
        gtk_dialog_add_button(dialog, prompt.refuseLabel.localized, PaneClipboardPrompt.refuseResponse)
        gtk_dialog_add_button(dialog, prompt.approveLabel.localized, PaneClipboardPrompt.approveResponse)
        // Return refuses, on both prompts — unlike macOS, where it presses
        // the alert's first button, Paste or Allow. Either prompt appears
        // only once the clipboard read finishes, which a slow owner can
        // stretch to seconds after the paste gesture, or which a program
        // starts whenever it likes; by then the user may be typing, and an
        // Enter meant for the shell must not approve a paste nobody looked
        // at, nor hand over the clipboard.
        gtk_dialog_set_default_response(dialog, PaneClipboardPrompt.refuseResponse)
        gtk_window_set_resizable(terminal_gtk_window(dialogWidget), 0)

        if let messageArea = gtk_message_dialog_get_message_area(terminal_gtk_message_dialog(dialogWidget)) {
            gtk_box_append(terminal_gtk_box(messageArea), previewWidget(prompt.contents))
            // Approving sends everything, shown or not.
            let omitted = PaneClipboardPolicy.charactersBeyondPreview(in: prompt.contents)
            if omitted > 0 {
                let note = gtk_label_new(String(format: PaneClipboardText.previewOmitted.localized, omitted))!
                let label = terminal_gtk_label(note)
                gtk_label_set_wrap(label, 1)
                gtk_label_set_xalign(label, 0)
                gtk_box_append(terminal_gtk_box(messageArea), note)
            }
        }

        prompt.dialog = dialogWidget
        PaneClipboardSignal.onResponse(dialogWidget) { [weak self, weak prompt] response in
            guard let prompt else { return }
            self?.answer(prompt, approved: response == PaneClipboardPrompt.approveResponse)
        }
        // Destroyed without a response: its window went, taking it along
        // (`GTK_DIALOG_DESTROY_WITH_PARENT`), or someone destroyed it.
        GObjectSignal.connect(dialogWidget, "destroy") { [weak self, weak prompt] in
            guard let prompt else { return }
            prompt.dialog = nil
            self?.answer(prompt, approved: false)
        }
        gtk_window_present(terminal_gtk_window(dialogWidget))
        onPresented?(prompt)
    }

    /// A bounded, read-only preview of the text under decision, as macOS
    /// puts one in the alert's accessory view.
    private func previewWidget(_ contents: String) -> UnsafeMutablePointer<GtkWidget> {
        let textWidget = gtk_text_view_new()!
        let textView = terminal_gtk_text_view(textWidget)!
        gtk_text_view_set_editable(textView, 0)
        gtk_text_view_set_cursor_visible(textView, 0)
        gtk_text_view_set_monospace(textView, 1)
        gtk_text_view_set_wrap_mode(textView, GTK_WRAP_WORD_CHAR)
        // Never contains NUL: the preview turns it into a visible picture,
        // so the C string carries all of it.
        gtk_text_buffer_set_text(gtk_text_view_get_buffer(textView), PaneClipboardPolicy.preview(of: contents), -1)

        let scrolledWidget = gtk_scrolled_window_new()!
        let scrolled = terminal_gtk_scrolled_window(scrolledWidget)
        gtk_scrolled_window_set_policy(scrolled, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_has_frame(scrolled, 1)
        gtk_scrolled_window_set_child(scrolled, textWidget)
        gtk_widget_set_size_request(scrolledWidget, 400, 120)
        return scrolledWidget
    }

    /// Answers `prompt` once, closes its dialog, and moves on.
    private func answer(_ prompt: PaneClipboardPrompt, approved: Bool) {
        guard let completion = prompt.completion else { return }
        prompt.completion = nil
        waiting.removeAll { $0 === prompt }
        if current === prompt { current = nil }
        if let dialog = prompt.dialog {
            prompt.dialog = nil
            gtk_window_destroy(terminal_gtk_window(dialog))
        }
        completion(approved)
        presentNext()
    }
}
