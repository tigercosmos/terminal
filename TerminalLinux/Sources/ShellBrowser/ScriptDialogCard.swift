//
//  ScriptDialogCard.swift
//  TerminalLinux
//
//  `runJavaScriptAlertPanelWithMessage`, `…ConfirmPanel…` and
//  `…TextInputPanel…` of terminal/BrowserView.swift at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// A JavaScript dialog as the card answers it: WebKit's
/// (`WebKitScriptDialogRequest`), or a test's stand-in that counts answers.
protocol ScriptDialogRequest: AnyObject {
    var kind: ScriptDialogKind { get }
    /// The page's message, already bounded in bytes.
    var message: String { get }
    /// A prompt's starting text, already bounded in bytes.
    var defaultText: String { get }
    /// Answers the dialog — OK with a prompt's `text`, or Cancel and its
    /// equivalents — and lets it go. The card calls it exactly once.
    func complete(accepted: Bool, text: String?)
}

enum ScriptDialogKind {
    case alert, confirm, prompt
}

/// A page's `alert`, `confirm` and `prompt`, as a card over its own pane.
///
/// macOS shows them as sheets on the window; here they cover the page area
/// of the pane that asked and nothing else, so the rest of the app — other
/// panes, other tabs, the menus — stays usable while a page waits for an
/// answer, and a page in a background tab cannot take the keyboard. The web
/// view under the card is insensitive meanwhile; the pane's toolbar is not,
/// so the user can always go elsewhere or close the pane.
///
/// Every card offers to stop the page's dialogs: a page looping `alert()` is
/// left with one click (`ScriptDialogGate`). The page's message is shown as
/// plain text, line by line with any control character made visible, and
/// cut short; its title is the model's, already cleaned.
///
/// The keyboard: a card takes it only when its own pane already had it
/// (`focus()`, which the surface calls only then). A page beside the pane
/// the user is typing in cannot pull their keystrokes into its prompt: its
/// card waits, dimmed, until the user clicks it or moves to its pane.
///
/// Stopping and closing answer every dialog — the one on screen and each
/// waiting — exactly once, and show none of those waiting.
///
/// Ownership: the surface owns the card and its widget. The card holds each
/// request until it answers it; a request answers itself as dismissed if
/// it is ever let go unanswered.
///
/// Threading: main actor.
public final class ScriptDialogCard {
    /// The overlay child: a shield over the page area with the card in the
    /// middle. Hidden while no dialog is up.
    let widget: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let messageLabel: UnsafeMutablePointer<GtkWidget>
    public let entry: UnsafeMutablePointer<GtkWidget>
    public let okButton: UnsafeMutablePointer<GtkWidget>
    public let cancelButton: UnsafeMutablePointer<GtkWidget>
    public let stopButton: UnsafeMutablePointer<GtkWidget>

    /// Stop Dialogs from This Page was pressed.
    var onSuppress: (@MainActor () -> Void)?
    /// The last dialog was answered; `hadKeyboard` when the card had it,
    /// so the page — and only then — takes it back.
    var onFinished: (@MainActor (_ hadKeyboard: Bool) -> Void)?

    /// The dialog on screen, and those waiting behind it — a page in
    /// another process, a frame, can raise one while another is up.
    private var current: ScriptDialogRequest?
    private var queue: [(request: ScriptDialogRequest, title: String)] = []
    /// What the prompt's field was given: the page's default as shown,
    /// with its invisible characters visible. OK on a field still reading
    /// this answers with the page's own default, not the copy made to show.
    private var shownDefault: String?

    /// The most of a message shown, in characters. A page chooses it.
    static let maximumMessageLength = 2000
    /// The most of a message or a prompt's text read from the page, in
    /// UTF-8 bytes, before anything copies it.
    static let maximumTextBytes = 8 * 1_024
    /// The card's class while it waits for the keyboard.
    static let waitingClass = "terminal-browser-dialog-waiting"

    init() {
        titleLabel = Widgets.label("", classes: [CSSClass.heading], xalign: 0, wraps: true)
        messageLabel = Widgets.label("", xalign: 0, wraps: true)
        gtk_label_set_selectable(terminal_gtk_label(messageLabel), 1)
        gtk_label_set_max_width_chars(terminal_gtk_label(messageLabel), 50)
        entry = gtk_entry_new()!
        okButton = Widgets.button(label: BrowserText.ok, classes: [CSSClass.suggestedAction]) {}
        cancelButton = Widgets.button(label: BrowserText.cancel) {}
        stopButton = Widgets.button(label: BrowserText.stopDialogs, classes: [CSSClass.flat]) {}
        let spacer = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        gtk_widget_set_hexpand(spacer, 1)
        let buttons = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 8, [stopButton, spacer, cancelButton, okButton])
        let card = Widgets.box(
            GTK_ORIENTATION_VERTICAL, spacing: 12, [titleLabel, messageLabel, entry, buttons], classes: ["terminal-browser-dialog"]
        )
        gtk_widget_set_halign(card, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(card, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(card, 360, -1)
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [card], classes: ["terminal-browser-dialog-shield"])
        gtk_widget_set_hexpand(widget, 1)
        gtk_widget_set_vexpand(widget, 1)
        gtk_widget_set_visible(widget, 0)

        GObjectSignal.connect(okButton, "clicked") { [weak self] in self?.answer(accepted: true) }
        GObjectSignal.connect(cancelButton, "clicked") { [weak self] in self?.answer(accepted: false) }
        GObjectSignal.connect(entry, "activate") { [weak self] in self?.answer(accepted: true) }
        GObjectSignal.connect(stopButton, "clicked") { [weak self] in self?.stop() }
        // Escape answers as Cancel, as a dialog's would.
        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard let self, current != nil, keyval == UInt32(GDK_KEY_Escape) else { return false }
            answer(accepted: false)
            return true
        }
        gtk_widget_add_controller(widget, keys)
        // A click on a waiting card, or the shield around it, is the user
        // turning to it: it takes the keyboard.
        let click = gtk_gesture_click_new()!
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, _, _ in self?.focus() }
        gtk_widget_add_controller(widget, click)
    }

    isolated deinit {
        // Nothing left waiting on a card that is gone: each request still
        // held is answered as dismissed as it goes.
        current?.complete(accepted: false, text: nil)
        queue.forEach { $0.request.complete(accepted: false, text: nil) }
    }

    public var isShowing: Bool { current != nil }
    /// Whether a dialog waits behind the one on screen.
    var isQueued: Bool { !queue.isEmpty }
    /// Whether the card on screen waits for the keyboard, which it was not
    /// given: its pane did not have it.
    public var isWaitingForKeyboard: Bool {
        current != nil && gtk_widget_has_css_class(widget, Self.waitingClass) != 0
    }

    /// The kind and message on screen, for checks.
    public var shownMessage: String? {
        current == nil ? nil : String(cString: gtk_label_get_text(terminal_gtk_label(messageLabel)))
    }

    /// Shows `request`, or queues it behind the one on screen. Shown
    /// waiting for the keyboard; `focus()` gives it.
    func present(_ request: ScriptDialogRequest, title: String) {
        guard current == nil else {
            queue.append((request, title))
            return
        }
        show(request, title: title)
    }

    private func show(_ request: ScriptDialogRequest, title: String) {
        current = request
        gtk_label_set_text(terminal_gtk_label(titleLabel), title)
        gtk_label_set_text(terminal_gtk_label(messageLabel), Self.shown(request.message))
        let isPrompt = request.kind == .prompt
        gtk_widget_set_visible(entry, isPrompt ? 1 : 0)
        // The field shows the default safe, as the message is: a field is
        // what the user confirms, and a bidirectional override or a hidden
        // character there would make it read as other text. Accepting it
        // untouched answers with the page's own default (`answer`).
        shownDefault = isPrompt ? UntrustedText.singleLineProse(request.defaultText) : nil
        if let shownDefault {
            gtk_editable_set_text(terminal_gtk_editable(entry), shownDefault)
        }
        gtk_widget_set_visible(cancelButton, request.kind == .alert ? 0 : 1)
        gtk_widget_add_css_class(widget, Self.waitingClass)
        gtk_widget_set_visible(widget, 1)
    }

    /// Moves the keyboard to the card: a prompt's field, else OK. Only for
    /// the user turning to the card, or a card whose pane has the keyboard.
    func focus() {
        guard current != nil else { return }
        gtk_widget_remove_css_class(widget, Self.waitingClass)
        if gtk_widget_get_visible(entry) != 0 {
            gtk_widget_grab_focus(entry)
            gtk_editable_select_region(terminal_gtk_editable(entry), 0, -1)
        } else {
            gtk_widget_grab_focus(okButton)
        }
    }

    /// Whether the keyboard is in the card.
    var hasKeyboard: Bool { Widgets.containsFocus(widget) }

    /// Answers the dialog on screen — OK, or Cancel and its equivalents —
    /// and shows the next one, with the keyboard if this one had it.
    func answer(accepted: Bool) {
        guard let request = current else { return }
        let hadKeyboard = hasKeyboard
        current = nil
        let text = accepted && request.kind == .prompt
            ? Self.answer(typed: String(cString: gtk_editable_get_text(terminal_gtk_editable(entry))),
                          shown: shownDefault, original: request.defaultText)
            : nil
        shownDefault = nil
        request.complete(accepted: accepted, text: text)
        if let next = queue.first {
            queue.removeFirst()
            show(next.request, title: next.title)
            if hadKeyboard { focus() }
        } else {
            finish(hadKeyboard: hadKeyboard)
        }
    }

    /// Stop Dialogs from This Page: this one and every one waiting, and the
    /// page is stopped asking (`onSuppress`).
    func stop() {
        onSuppress?()
        closeAll()
    }

    /// Answers everything as dismissed and shows nothing more: Stop Dialogs
    /// from This Page, the pane closing, or its page's process gone. The
    /// one on screen and each waiting are completed once each; none of
    /// those waiting is ever shown.
    func closeAll() {
        let hadKeyboard = hasKeyboard
        let pending = (current.map { [$0] } ?? []) + queue.map(\.request)
        current = nil
        queue = []
        pending.forEach { $0.complete(accepted: false, text: nil) }
        if !pending.isEmpty || gtk_widget_get_visible(widget) != 0 { finish(hadKeyboard: hadKeyboard) }
    }

    private func finish(hadKeyboard: Bool) {
        gtk_widget_set_visible(widget, 0)
        gtk_widget_remove_css_class(widget, Self.waitingClass)
        onFinished?(hadKeyboard)
    }

    /// Answers `dialog` as dismissed without showing it — a confirmation
    /// refused, a prompt cancelled, an alert closed — from inside its
    /// `script-dialog` handler, which then returns true. Not closed: WebKit
    /// completes a dialog its handler kept no reference to on its own, and
    /// a second completion would be a use after free.
    static func dismissNow(_ dialog: OpaquePointer) {
        if webkit_script_dialog_get_dialog_type(dialog) == WEBKIT_SCRIPT_DIALOG_CONFIRM {
            webkit_script_dialog_confirm_set_confirmed(dialog, 0)
        }
    }

    /// What OK on a prompt answers: what the user typed, or — when the field
    /// still reads exactly what it was given, `shown` — the page's own
    /// default, `original`, of which `shown` is only the visible copy. The
    /// page gets its own text back, never one with U+FFFD put in for display.
    static func answer(typed: String, shown: String?, original: String) -> String {
        typed == shown ? original : typed
    }

    /// The message as the card shows it: each line with its controls and
    /// bidirectional characters visible, cut to `maximumMessageLength`. A
    /// page's sentence, not a name: its emoji keep their variation
    /// selectors and joiners (`UntrustedText.singleLineProse`).
    static func shown(_ message: String) -> String {
        let bounded = message.count > maximumMessageLength
            ? String(message.prefix(maximumMessageLength)) + "…" : message
        return bounded.split(separator: "\n", omittingEmptySubsequences: false)
            .map { UntrustedText.singleLineProse(String($0)) }
            .joined(separator: "\n")
    }
}

/// A `WebKitScriptDialog` the card answers later: referenced from its
/// `script-dialog` handler, which returns true, until `complete` closes it —
/// which tells WebKit — and releases it. Completed at most once; one let go
/// unanswered is answered as dismissed, so no page ever waits on a dialog
/// nobody holds.
final class WebKitScriptDialogRequest: ScriptDialogRequest {
    private let dialog: OpaquePointer
    private var isCompleted = false
    let kind: ScriptDialogKind
    let message: String
    let defaultText: String

    init(_ dialog: OpaquePointer) {
        self.dialog = dialog
        webkit_script_dialog_ref(dialog)
        switch webkit_script_dialog_get_dialog_type(dialog) {
        case WEBKIT_SCRIPT_DIALOG_CONFIRM: kind = .confirm
        case WEBKIT_SCRIPT_DIALOG_PROMPT: kind = .prompt
        default: kind = .alert
        }
        message = UntrustedText.string(webkit_script_dialog_get_message(dialog), maxBytes: ScriptDialogCard.maximumTextBytes) ?? ""
        defaultText = kind == .prompt
            ? UntrustedText.string(
                webkit_script_dialog_prompt_get_default_text(dialog), maxBytes: ScriptDialogCard.maximumTextBytes
            ) ?? ""
            : ""
    }

    isolated deinit {
        if !isCompleted { complete(accepted: false, text: nil) }
    }

    func complete(accepted: Bool, text: String?) {
        guard !isCompleted else { return }
        isCompleted = true
        switch kind {
        case .confirm:
            webkit_script_dialog_confirm_set_confirmed(dialog, accepted ? 1 : 0)
        case .prompt:
            // A cancelled prompt answers null: no text set.
            if accepted, let text { webkit_script_dialog_prompt_set_text(dialog, text) }
        case .alert:
            break
        }
        webkit_script_dialog_close(dialog)
        webkit_script_dialog_unref(dialog)
    }
}
