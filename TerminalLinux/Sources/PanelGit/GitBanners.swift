//
//  GitBanners.swift
//  TerminalLinux
//
//  terminal/RightSidebarView.swift's `trackingBar`,
//  `repositoryOperationBanner`, `operationFailureBanner` and
//  `readOnlyNotice` at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import TerminalCore

// libadwaita 1.1 has no `AdwBanner` (1.3): each banner is a tinted box, and
// the failure banner's output is a revealer under it, as plan section 3 has
// it. Everything a banner shows that came from Git — the upstream's name,
// the failed command's output — is set as plain text, never markup.

/// Upstream, or why there is none, and the ahead/behind badges.
final class GitTrackingBar {
    let widget: UnsafeMutablePointer<GtkWidget>
    private let icon: UnsafeMutablePointer<GtkWidget>
    let label: UnsafeMutablePointer<GtkWidget>
    let behindBadge: UnsafeMutablePointer<GtkWidget>
    let aheadBadge: UnsafeMutablePointer<GtkWidget>

    init() {
        icon = gtk_image_new_from_icon_name("emblem-synchronizing-symbolic")!
        label = Widgets.label("", classes: [CSSClass.dimLabel])
        gtk_label_set_ellipsize(terminal_gtk_label(label), PANGO_ELLIPSIZE_MIDDLE)
        gtk_widget_set_hexpand(label, 1)
        behindBadge = Widgets.label("", classes: [GitStyle.badge, CSSClass.numeric], xalign: 0.5)
        aheadBadge = Widgets.label("", classes: [GitStyle.badge, CSSClass.numeric], xalign: 0.5)
        for badge in [behindBadge, aheadBadge] {
            gtk_label_set_ellipsize(terminal_gtk_label(badge), PANGO_ELLIPSIZE_NONE)
        }
        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [icon, label, behindBadge, aheadBadge],
                             classes: [GitStyle.tracking])
    }

    func render(_ model: GitStatusModel) {
        guard let text = GitTracking.text(model) else {
            gtk_widget_set_visible(widget, 0)
            return
        }
        gtk_widget_set_visible(widget, 1)
        gtk_image_set_from_icon_name(terminal_gtk_image(icon), model.hasUpstream ? "emblem-synchronizing-symbolic" : "network-offline-symbolic")
        gtk_label_set_text(terminal_gtk_label(label), text)
        gtk_label_set_text(terminal_gtk_label(behindBadge), "↓\(model.behind)")
        gtk_label_set_text(terminal_gtk_label(aheadBadge), "↑\(model.ahead)")
        Widgets.setAccessibleLabel(behindBadge, GitText.incoming(model.behind))
        Widgets.setAccessibleLabel(aheadBadge, GitText.outgoing(model.ahead))
        gtk_widget_set_tooltip_text(behindBadge, GitText.incoming(model.behind))
        gtk_widget_set_tooltip_text(aheadBadge, GitText.outgoing(model.ahead))
        gtk_widget_set_visible(behindBadge, model.behind > 0 ? 1 : 0)
        gtk_widget_set_visible(aheadBadge, model.ahead > 0 ? 1 : 0)
    }
}

/// A merge, rebase, cherry-pick, revert or bisect in progress, and what is
/// left to do about it.
final class GitOperationBanner {
    let widget: UnsafeMutablePointer<GtkWidget>
    let title: UnsafeMutablePointer<GtkWidget>
    let detail: UnsafeMutablePointer<GtkWidget>

    init() {
        let icon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        title = Widgets.label("", classes: [GitStyle.bannerTitle])
        detail = Widgets.label("", classes: [CSSClass.caption], wraps: true)
        let text = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [title, detail])
        gtk_widget_set_hexpand(text, 1)
        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [icon, text],
                             classes: [GitStyle.banner, GitStyle.mergeBanner])
    }

    func render(_ model: GitStatusModel) {
        guard let current = model.repositoryOperation else {
            gtk_widget_set_visible(widget, 0)
            return
        }
        gtk_widget_set_visible(widget, 1)
        gtk_label_set_text(terminal_gtk_label(title), current)
        gtk_label_set_text(terminal_gtk_label(detail), model.mergeEntries.isEmpty
            ? GitText.finishOrAbort : GitText.resolveConflicts(model.mergeEntries.count))
        Widgets.setAccessibleLabel(widget, current)
    }
}

/// A failed operation: "Push failed", Git's own message under a disclosure,
/// and a close button. Failures only — a running or finished operation
/// reports itself in the control that started it, as on macOS.
final class GitFailureBanner {
    let widget: UnsafeMutablePointer<GtkWidget>
    let title: UnsafeMutablePointer<GtkWidget>
    let expandButton: UnsafeMutablePointer<GtkWidget>
    let dismissButton: UnsafeMutablePointer<GtkWidget>
    let outputRevealer: UnsafeMutablePointer<GtkWidget>
    let output: UnsafeMutablePointer<GtkWidget>

    /// Whether the output is open; reset when the failure is dismissed or
    /// the repository changes.
    private(set) var isExpanded = false
    var onDismiss: (() -> Void)?

    init() {
        let icon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        title = Widgets.label("", classes: [GitStyle.bannerTitle])
        gtk_widget_set_hexpand(title, 1)
        expandButton = gtk_button_new_from_icon_name("pan-end-symbolic")!
        dismissButton = gtk_button_new_from_icon_name("window-close-symbolic")!
        for button in [expandButton, dismissButton] {
            Widgets.addClasses(button, [CSSClass.flat])
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        }
        gtk_widget_set_tooltip_text(dismissButton, GitText.dismiss)
        Widgets.setAccessibleLabel(dismissButton, GitText.dismissError)
        let line = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [icon, title, expandButton, dismissButton])

        // Selectable, monospaced, never wrapped and never markup: Git's
        // output as Git wrote it, scrolled within 96 pixels as macOS does.
        output = gtk_label_new("")!
        let outputLabel = terminal_gtk_label(output)
        gtk_label_set_selectable(outputLabel, 1)
        gtk_label_set_xalign(outputLabel, 0)
        gtk_label_set_yalign(outputLabel, 0)
        Widgets.addClasses(output, [GitStyle.output])
        Widgets.setAccessibleLabel(output, GitText.gitOutput)
        let scrolled = Widgets.scrolled(output, horizontal: GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scrolled), 96)
        gtk_scrolled_window_set_propagate_natural_height(terminal_gtk_scrolled_window(scrolled), 1)
        gtk_widget_set_margin_top(scrolled, 6)
        outputRevealer = gtk_revealer_new()!
        gtk_revealer_set_child(terminal_gtk_revealer(outputRevealer), scrolled)
        gtk_revealer_set_transition_type(terminal_gtk_revealer(outputRevealer), GTK_REVEALER_TRANSITION_TYPE_SLIDE_DOWN)

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [line, outputRevealer],
                             classes: [GitStyle.banner, GitStyle.failure])
        gtk_widget_set_visible(widget, 0)

        GObjectSignal.connect(expandButton, "clicked") { [weak self] in
            guard let self else { return }
            setExpanded(!isExpanded)
        }
        GObjectSignal.connect(dismissButton, "clicked") { [weak self] in
            guard let self else { return }
            setExpanded(false)
            onDismiss?()
        }
    }

    func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        gtk_revealer_set_reveal_child(terminal_gtk_revealer(outputRevealer), expanded ? 1 : 0)
        gtk_button_set_icon_name(terminal_gtk_button(expandButton), expanded ? "pan-down-symbolic" : "pan-end-symbolic")
        let label = expanded ? GitText.hideOutput : GitText.showOutput
        gtk_widget_set_tooltip_text(expandButton, label)
        Widgets.setAccessibleLabel(expandButton, label)
        terminal_accessible_set_expanded(terminal_gtk_accessible(expandButton), expanded ? 1 : 0)
    }

    func render(_ model: GitStatusModel) {
        guard let operation = model.operation, case .failed = operation.state else {
            if gtk_widget_get_visible(widget) != 0 { setExpanded(false) }
            gtk_widget_set_visible(widget, 0)
            return
        }
        gtk_widget_set_visible(widget, 1)
        gtk_label_set_text(terminal_gtk_label(title), UntrustedText.singleLine(operation.statusLabel))
        gtk_label_set_text(terminal_gtk_label(output), UntrustedText.multiLine(operation.output))
        gtk_widget_set_visible(expandButton, operation.output.isEmpty ? 0 : 1)
        if operation.output.isEmpty, isExpanded { setExpanded(false) }
        if !isExpanded { setExpanded(false) }
    }
}

/// Why a repository on another machine shows no actions: stated once where
/// the commit box would be, rather than as a greyed control per action.
final class GitReadOnlyNotice {
    let widget: UnsafeMutablePointer<GtkWidget>
    let label: UnsafeMutablePointer<GtkWidget>

    init() {
        let icon = gtk_image_new_from_icon_name("view-reveal-symbolic")!
        Widgets.addClasses(icon, [CSSClass.dimLabel])
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        label = Widgets.label("", classes: [CSSClass.dimLabel], wraps: true)
        gtk_widget_set_hexpand(label, 1)
        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [icon, label],
                             classes: [GitStyle.banner, GitStyle.notice])
    }

    func render(_ model: GitStatusModel) {
        gtk_label_set_text(terminal_gtk_label(label), GitText.readOnly(host: UntrustedText.singleLine(model.remoteHost ?? "")))
    }
}
