//
//  GitCommitBox.swift
//  TerminalLinux
//
//  terminal/RightSidebarView.swift's `commitBox`, `commitMenu` and
//  `actionButton` at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import TerminalCore

/// The commit message, the Commit split button and, when commits wait on
/// either side and nothing is changed, Sync Changes.
///
/// The message is a `GtkTextView` that grows from one line to four, then
/// scrolls — macOS's `lineLimit(1...4)`. Alt+Return commits the staged
/// changes from inside it: a widget-local shortcut in the capture phase, so
/// the text view never turns the key into a newline, and it never reaches a
/// terminal or the app's own table. Tab leaves the field rather than
/// inserting a tab, so the buttons below are reachable from the keyboard.
/// GTK 4.6's text view has no placeholder; a dimmed label over it stands in
/// while the message is empty.
///
/// The split button names its actions (`git.commit-primary` and the menu's
/// four), so the panel's action group decides what is enabled: a disabled
/// primary action greys only the main half, and the options stay open, as
/// macOS keeps its menu usable while Commit is not.
///
/// Ownership: the panel owns this; the closures it is given capture the
/// panel weakly.
final class GitCommitBox {
    let widget: UnsafeMutablePointer<GtkWidget>
    let textView: UnsafeMutablePointer<GtkWidget>
    let buffer: UnsafeMutablePointer<GtkTextBuffer>
    let placeholder: UnsafeMutablePointer<GtkWidget>
    let commitButton: UnsafeMutablePointer<GtkWidget>
    private let commitIconStack: UnsafeMutablePointer<GtkWidget>
    private let commitSpinner: UnsafeMutablePointer<GtkWidget>
    let commitLabel: UnsafeMutablePointer<GtkWidget>
    /// The split button's arrow half, a `GtkMenuButton` inside it.
    private(set) var optionsButton: UnsafeMutablePointer<GtkWidget>?
    let syncButton: UnsafeMutablePointer<GtkWidget>
    private let syncIconStack: UnsafeMutablePointer<GtkWidget>
    private let syncSpinner: UnsafeMutablePointer<GtkWidget>
    let syncLabel: UnsafeMutablePointer<GtkWidget>

    /// The shortcut table on the text view: Alt+Return.
    private(set) var keys: ActionTable?

    var onMessageChanged: (() -> Void)?
    var onCommitKey: (() -> Void)?
    var onSync: (() -> Void)?

    /// About one line of the sidebar's text plus the field's padding, and
    /// four of them: the field's floor and ceiling.
    static let lineHeight: Int32 = 18
    static let maxLines: Int32 = 4

    init() {
        textView = gtk_text_view_new()!
        let view = terminal_gtk_text_view(textView)
        gtk_text_view_set_wrap_mode(view, GTK_WRAP_WORD_CHAR)
        gtk_text_view_set_accepts_tab(view, 0)
        gtk_text_view_set_top_margin(view, 6)
        gtk_text_view_set_bottom_margin(view, 6)
        gtk_text_view_set_left_margin(view, 8)
        gtk_text_view_set_right_margin(view, 8)
        buffer = gtk_text_view_get_buffer(view)!
        let scrolled = Widgets.scrolled(textView)
        let window = terminal_gtk_scrolled_window(scrolled)
        gtk_scrolled_window_set_propagate_natural_height(window, 1)
        gtk_scrolled_window_set_max_content_height(window, Self.lineHeight * Self.maxLines + 12)
        gtk_scrolled_window_set_min_content_height(window, Self.lineHeight + 12)

        placeholder = Widgets.label("", classes: [GitStyle.messagePlaceholder], wraps: true)
        gtk_widget_set_can_target(placeholder, 0)
        gtk_widget_set_valign(placeholder, GTK_ALIGN_START)
        gtk_widget_set_margin_start(placeholder, 10)
        gtk_widget_set_margin_end(placeholder, 8)
        gtk_widget_set_margin_top(placeholder, 6)
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), scrolled)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), placeholder)
        Widgets.addClasses(overlay, [GitStyle.message])

        commitSpinner = gtk_spinner_new()!
        commitIconStack = Self.iconStack(gtk_image_new_from_icon_name("object-select-symbolic")!, commitSpinner)
        commitLabel = Widgets.label(GitText.commitStaged)
        let commitContent = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [commitIconStack, commitLabel])
        gtk_widget_set_halign(commitContent, GTK_ALIGN_CENTER)
        commitButton = adw_split_button_new()!
        let split = terminal_gtk_adw_split_button(commitButton)
        adw_split_button_set_child(split, commitContent)
        Widgets.addClasses(commitButton, [CSSClass.suggestedAction])
        gtk_widget_set_hexpand(commitButton, 1)
        gtk_actionable_set_action_name(terminal_gtk_actionable(commitButton), "git.commit-primary")
        gtk_widget_set_tooltip_text(commitButton, GitText.commitHelp)

        syncSpinner = gtk_spinner_new()!
        syncIconStack = Self.iconStack(gtk_image_new_from_icon_name("emblem-synchronizing-symbolic")!, syncSpinner)
        syncLabel = Widgets.label(GitText.syncChanges)
        let syncContent = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [syncIconStack, syncLabel])
        gtk_widget_set_halign(syncContent, GTK_ALIGN_CENTER)
        syncButton = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(syncButton), syncContent)
        Widgets.addClasses(syncButton, [CSSClass.suggestedAction])
        gtk_widget_set_tooltip_text(syncButton, GitText.syncHelp)

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 6, [overlay, commitButton, syncButton],
                             classes: [GitStyle.commitBox])

        optionsButton = Self.firstDescendant(of: commitButton) {
            terminal_object_is_a($0, gtk_menu_button_get_type()) != 0
        }
        if let optionsButton {
            gtk_widget_set_tooltip_text(optionsButton, GitText.commitOptions)
            Widgets.setAccessibleLabel(optionsButton, GitText.commitOptions)
        }

        GObjectSignal.connect(buffer, "changed") { [weak self] in self?.onMessageChanged?() }
        GObjectSignal.connect(syncButton, "clicked") { [weak self] in self?.onSync?() }
        // Always enabled, so Alt+Return — ⌘Return, with Alt for ⌘ — is
        // always taken here: macOS handles
        // ⌘Return whether or not a commit can happen, and a key that fell
        // through would type a newline into the message.
        keys = ActionTable.installLocal([
            ActionCommand(name: "commit", accels: ["<Alt>Return", "<Alt>KP_Enter"]) { [weak self] in
                self?.onCommitKey?()
            },
        ], on: textView, prefix: "git-commit-box", phase: GTK_PHASE_CAPTURE)
    }

    var message: String {
        get {
            guard let text = terminal_text_buffer_dup_text(buffer) else { return "" }
            defer { g_free(text) }
            return String(cString: text)
        }
        set {
            gtk_text_buffer_set_text(buffer, newValue, -1)
        }
    }

    func setMenu(_ menu: OpaquePointer) {
        adw_split_button_set_menu_model(terminal_gtk_adw_split_button(commitButton), terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
    }

    func render(_ model: GitStatusModel, message: String, loading: GitOperationTrigger?) {
        gtk_label_set_text(terminal_gtk_label(placeholder), GitCommitRules.placeholder(model))
        gtk_widget_set_visible(placeholder, message.isEmpty ? 1 : 0)
        Widgets.setAccessibleDescription(textView, GitCommitRules.placeholder(model))

        let title = GitCommitRules.commitButtonTitle(model)
        gtk_label_set_text(terminal_gtk_label(commitLabel), title)
        Widgets.setAccessibleLabel(commitButton, title)
        gtk_widget_set_visible(commitButton, GitCommitRules.showCommitButton(model, message: message) ? 1 : 0)
        Self.setLoading(commitIconStack, commitSpinner,
                        model.isBusy && (loading == .primaryAction || loading == .commitMenu))

        let showsSync = GitCommitRules.showSyncButton(model)
        gtk_widget_set_visible(syncButton, showsSync ? 1 : 0)
        let syncTitle = GitCommitRules.syncButtonTitle(model)
        gtk_label_set_text(terminal_gtk_label(syncLabel), syncTitle)
        Widgets.setAccessibleLabel(syncButton, syncTitle)
        gtk_widget_set_sensitive(syncButton, model.isBusy ? 0 : 1)
        Self.setLoading(syncIconStack, syncSpinner, model.isBusy && loading == .syncButton)
    }

    private static func iconStack(
        _ icon: UnsafeMutablePointer<GtkWidget>, _ spinner: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget> {
        let stack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(stack), icon, "icon")
        gtk_stack_add_named(terminal_gtk_stack(stack), spinner, "spinner")
        return stack
    }

    private static func setLoading(_ stack: UnsafeMutablePointer<GtkWidget>, _ spinner: UnsafeMutablePointer<GtkWidget>, _ isLoading: Bool) {
        gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), isLoading ? "spinner" : "icon")
        isLoading ? gtk_spinner_start(terminal_gtk_spinner(spinner)) : gtk_spinner_stop(terminal_gtk_spinner(spinner))
    }

    /// The first widget under `widget`, depth first, that `matches`.
    static func firstDescendant(
        of widget: UnsafeMutablePointer<GtkWidget>, _ matches: (UnsafeMutablePointer<GtkWidget>) -> Bool
    ) -> UnsafeMutablePointer<GtkWidget>? {
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            if matches(current) { return current }
            if let found = firstDescendant(of: current, matches) { return found }
            child = gtk_widget_get_next_sibling(current)
        }
        return nil
    }
}
