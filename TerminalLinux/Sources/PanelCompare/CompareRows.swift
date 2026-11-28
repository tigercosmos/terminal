//
//  CompareRows.swift
//  TerminalLinux
//
//  The rows of terminal/ComparePanelView.swift (`CompareEntryRow`,
//  `TargetChoiceRow`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore

// MARK: - Changed files

/// One changed file as the list holds it: the model's entry plus what the
/// panel worked out for it. A new item is made on every change, so a row is
/// rebound exactly when something it shows changed (`isSame`).
final class CompareFileItem {
    let entry: GitCompareModel.Entry
    /// Whether the directory is shown: only when another visible file shares
    /// the name.
    let showsDirectory: Bool
    let counts: CompareCountsValue?

    init(entry: GitCompareModel.Entry, showsDirectory: Bool, counts: CompareCountsValue?) {
        self.entry = entry
        self.showsDirectory = showsDirectory
        self.counts = counts
    }

    var path: String { entry.path }

    func isSame(as other: CompareFileItem) -> Bool {
        entry == other.entry && showsDirectory == other.showsDirectory && counts == other.counts
    }
}

/// The widgets of one file row: the status letter, the name (struck through
/// for a deletion), the directory when it is needed, the line counts, and a
/// revert button. GTK recycles rows, so everything is re-read in `bind`.
///
/// Ownership: the row widget owns this object (`ListView.make`); it reaches
/// the panel weakly, through `ref`, and every closure captures the row weakly.
final class CompareFileRow {
    let root: UnsafeMutablePointer<GtkWidget>
    let statusLabel: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let directoryLabel: UnsafeMutablePointer<GtkWidget>
    let addedLabel: UnsafeMutablePointer<GtkWidget>
    let removedLabel: UnsafeMutablePointer<GtkWidget>
    let revertButton: UnsafeMutablePointer<GtkWidget>
    private let ref: ComparePanelRef
    var panel: ComparePanel? { ref.panel }
    private(set) var item: CompareFileItem?

    init(ref: ComparePanelRef) {
        self.ref = ref
        statusLabel = Widgets.label("", classes: [CompareStyle.status], xalign: 0.5)
        gtk_label_set_ellipsize(terminal_gtk_label(statusLabel), PANGO_ELLIPSIZE_NONE)
        nameLabel = Widgets.label("", classes: [CompareStyle.name])
        // The name keeps its room; the directory gives way first, from its
        // start, since a path is told apart by its end.
        gtk_label_set_width_chars(terminal_gtk_label(nameLabel), 4)
        directoryLabel = Widgets.label("", classes: [CompareStyle.directory, CSSClass.dimLabel])
        gtk_label_set_ellipsize(terminal_gtk_label(directoryLabel), PANGO_ELLIPSIZE_START)
        gtk_widget_set_hexpand(directoryLabel, 1)
        let spacer = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        gtk_widget_set_hexpand(spacer, 1)
        addedLabel = Widgets.label("", classes: [CompareStyle.added, CSSClass.numeric], xalign: 1)
        removedLabel = Widgets.label("", classes: [CompareStyle.removed, CSSClass.numeric], xalign: 1)
        for label in [addedLabel, removedLabel] {
            gtk_label_set_ellipsize(terminal_gtk_label(label), PANGO_ELLIPSIZE_NONE)
        }
        revertButton = Widgets.button(
            icon: "edit-undo-symbolic", tooltip: CompareText.revertTooltip, accessibleLabel: CompareText.revertLabel,
            classes: [CSSClass.flat, CompareStyle.rowButton]
        ) {}
        gtk_widget_set_valign(revertButton, GTK_ALIGN_CENTER)
        root = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 7,
            [statusLabel, nameLabel, directoryLabel, spacer, addedLabel, removedLabel, revertButton],
            classes: [CompareStyle.row]
        )
        connectSignals()
    }

    private func connectSignals() {
        GObjectSignal.connect(revertButton, "clicked") { [weak self] in
            guard let self, let item else { return }
            panel?.requestRevert(item.entry)
        }
        // Right-click: the row's menu, as the macOS context menu.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            guard let self, let item else { return }
            panel?.showMenu(for: item.entry, at: (x, y), in: root)
        }
        gtk_widget_add_controller(root, terminal_gtk_event_controller(UnsafeMutableRawPointer(click)))
    }

    func bind(_ item: CompareFileItem, canRevert: Bool) {
        self.item = item
        let entry = item.entry
        let status = String(entry.status)
        gtk_label_set_text(terminal_gtk_label(statusLabel), status)
        for name in CompareStyle.statusClasses { gtk_widget_remove_css_class(statusLabel, name) }
        gtk_widget_add_css_class(statusLabel, CompareStyle.statusClass(entry.status))

        // Names are the repository's: shown as they really read (`UntrustedText`).
        let name = UntrustedText.singleLine(entry.fileName)
        gtk_label_set_text(terminal_gtk_label(nameLabel), name)
        setStrikethrough(entry.isDeletion)
        gtk_label_set_text(terminal_gtk_label(directoryLabel), UntrustedText.singleLine(entry.directory))
        gtk_widget_set_visible(directoryLabel, item.showsDirectory && !entry.directory.isEmpty ? 1 : 0)

        switch item.counts {
        case .lines(let counts):
            gtk_label_set_text(terminal_gtk_label(addedLabel), "+\(counts.added)")
            gtk_label_set_text(terminal_gtk_label(removedLabel), "\u{2212}\(counts.removed)")
            gtk_widget_set_visible(addedLabel, 1)
            gtk_widget_set_visible(removedLabel, 1)
            Widgets.setAccessibleDescription(root, CompareText.lineCounts(added: counts.added, removed: counts.removed))
        case .binary:
            gtk_widget_set_visible(addedLabel, 0)
            gtk_widget_set_visible(removedLabel, 0)
            Widgets.setAccessibleDescription(root, CompareText.binary)
        case nil:
            gtk_widget_set_visible(addedLabel, 0)
            gtk_widget_set_visible(removedLabel, 0)
            Widgets.setAccessibleDescription(root, "")
        }

        // The full path always stays reachable even though the row rarely
        // shows it; a rename names where it came from.
        let path = UntrustedText.singleLine(entry.path)
        let tooltip = entry.origPath.map { "\(UntrustedText.singleLine($0)) \u{2192} \(path)" } ?? path
        gtk_widget_set_tooltip_text(root, tooltip)
        Widgets.setAccessibleLabel(root, CompareText.rowLabel(name, CompareText.statusName(entry.status)))
        setCanRevert(canRevert)
    }

    /// Shows the revert button only where a revert can run: not while one
    /// is under way, and never for a repository on another machine.
    func setCanRevert(_ canRevert: Bool) {
        gtk_widget_set_visible(revertButton, canRevert ? 1 : 0)
    }

    private func setStrikethrough(_ isOn: Bool) {
        guard isOn else {
            gtk_label_set_attributes(terminal_gtk_label(nameLabel), nil)
            return
        }
        let attributes = pango_attr_list_new()!
        pango_attr_list_insert(attributes, pango_attr_strikethrough_new(1))
        gtk_label_set_attributes(terminal_gtk_label(nameLabel), attributes)
        pango_attr_list_unref(attributes)
    }
}

// MARK: - Target choices

/// One branch, commit or typed revision in the picker, with whether it is
/// the current target.
final class CompareChoiceItem {
    let choice: CompareTargetChoice
    let isCurrent: Bool

    init(choice: CompareTargetChoice, isCurrent: Bool) {
        self.choice = choice
        self.isCurrent = isCurrent
    }

    var id: String { choice.id }

    func isSame(as other: CompareChoiceItem) -> Bool {
        choice == other.choice && isCurrent == other.isCurrent
    }

    /// Branch names, subjects and authors are the repository's own text,
    /// and a typed revision is shown back as typed: all made safe to show.
    /// A subject and an author are a person's writing, which keeps its
    /// emoji (`UntrustedText.singleLineProse`); names and hashes are shown
    /// as names.
    var title: String {
        switch choice {
        case .branch(let name): UntrustedText.singleLine(name)
        case .commit(let commit): UntrustedText.singleLineProse(commit.subject)
        case .revision(let text): CompareText.compareWith(UntrustedText.singleLine(text))
        }
    }

    var detail: String? {
        switch choice {
        case .branch: nil
        case .commit(let commit):
            "\(UntrustedText.singleLine(commit.shortHash)) · \(UntrustedText.singleLineProse(commit.author)) · \(commit.relativeDate)"
        case .revision: CompareText.revisionDetail
        }
    }

    var iconName: String {
        switch choice {
        // Adwaita 42 has no branch symbol; the Git panel's tab icon stands in.
        case .branch: "emblem-shared-symbolic"
        case .commit: "media-record-symbolic"
        case .revision: "insert-text-symbolic"
        }
    }
}

/// The widgets of one picker row.
final class CompareChoiceRow {
    let root: UnsafeMutablePointer<GtkWidget>
    let icon: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let detailLabel: UnsafeMutablePointer<GtkWidget>

    init() {
        icon = gtk_image_new()!
        gtk_widget_set_valign(icon, GTK_ALIGN_CENTER)
        titleLabel = Widgets.label("", classes: [CompareStyle.name])
        detailLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption])
        let text = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [titleLabel, detailLabel])
        gtk_widget_set_hexpand(text, 1)
        root = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 7, [icon, text], classes: [CompareStyle.choice])
    }

    func bind(_ item: CompareChoiceItem) {
        gtk_image_set_from_icon_name(terminal_gtk_image(icon), item.iconName)
        gtk_label_set_text(terminal_gtk_label(titleLabel), item.title)
        // A branch name is told apart by its end, so it keeps its head and
        // tail; a commit subject reads as a sentence and is cut at the end.
        if case .branch = item.choice {
            gtk_label_set_ellipsize(terminal_gtk_label(titleLabel), PANGO_ELLIPSIZE_MIDDLE)
        } else {
            gtk_label_set_ellipsize(terminal_gtk_label(titleLabel), PANGO_ELLIPSIZE_END)
        }
        Widgets.setClass(titleLabel, CSSClass.dimLabel, !item.isCurrent)
        Widgets.setClass(root, CompareStyle.choiceCurrent, item.isCurrent)
        let detail = item.detail
        gtk_label_set_text(terminal_gtk_label(detailLabel), detail ?? "")
        gtk_widget_set_visible(detailLabel, detail == nil ? 0 : 1)
        gtk_widget_set_tooltip_text(root, item.title)
        Widgets.setAccessibleLabel(root, detail.map { "\(item.title), \($0)" } ?? item.title)
        terminal_accessible_set_selected(terminal_gtk_accessible(root), item.isCurrent ? 1 : 0)
    }
}
