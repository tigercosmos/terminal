//
//  GitRowView.swift
//  TerminalLinux
//
//  The rows of terminal/RightSidebarView.swift (`GitSectionHeader`,
//  `GitEntryRow`, `GitCommitRow`, the show-more row and the placeholders)
//  at c8401e4.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import TerminalCore

/// One recycled row of the change list. It can show any `GitRowItem` kind —
/// a section header, a changed file, a commit, a file in a commit, "Show
/// More", a placeholder — and shows one layout at a time; GTK recycles rows
/// across kinds as the list scrolls, so each holds all of them.
///
/// macOS's rows are buttons. Here the list activates a row on a single click
/// (`ListView.make(singleClickActivate:)`) and on Return, and the panel does
/// what the button did — open the diff, collapse the section, expand the
/// commit; a secondary click, Menu or Shift+F10 opens the row's menu, which
/// holds every action the row's buttons offer, so the keyboard reaches them
/// all.
///
/// Ownership: the row widget owns this object (`ListView.make` attaches it);
/// `panel` is weak and every closure captures the row weakly.
final class GitRowView {
    let root: UnsafeMutablePointer<GtkWidget>
    weak var panel: GitPanel?
    private(set) var item: GitRowItem?
    private var ambient = GitRowAmbient()

    // A section header
    let sectionBox: UnsafeMutablePointer<GtkWidget>
    private let sectionChevron: UnsafeMutablePointer<GtkWidget>
    let sectionTitle: UnsafeMutablePointer<GtkWidget>
    let sectionCount: UnsafeMutablePointer<GtkWidget>
    let sectionPrimary: UnsafeMutablePointer<GtkWidget>
    let sectionSecondary: UnsafeMutablePointer<GtkWidget>
    /// Turns while a section's bulk action runs or gets ready to ask.
    let sectionSpinner: UnsafeMutablePointer<GtkWidget>

    // A changed file
    let entryBox: UnsafeMutablePointer<GtkWidget>
    let statusLabel: UnsafeMutablePointer<GtkWidget>
    let entryIcon: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let directoryLabel: UnsafeMutablePointer<GtkWidget>
    private let entrySpinner: UnsafeMutablePointer<GtkWidget>
    let discardButton: UnsafeMutablePointer<GtkWidget>
    let stageButton: UnsafeMutablePointer<GtkWidget>
    let unstageButton: UnsafeMutablePointer<GtkWidget>

    // A commit
    let commitBox: UnsafeMutablePointer<GtkWidget>
    private let commitChevron: UnsafeMutablePointer<GtkWidget>
    let subjectLabel: UnsafeMutablePointer<GtkWidget>
    private let referencesBox: UnsafeMutablePointer<GtkWidget>
    let hashLabel: UnsafeMutablePointer<GtkWidget>
    let metaLabel: UnsafeMutablePointer<GtkWidget>

    // A file in a commit, and a commit with none
    let fileBox: UnsafeMutablePointer<GtkWidget>
    let fileStatus: UnsafeMutablePointer<GtkWidget>
    let fileIcon: UnsafeMutablePointer<GtkWidget>
    let fileName: UnsafeMutablePointer<GtkWidget>
    let fileDirectory: UnsafeMutablePointer<GtkWidget>
    let noFilesLabel: UnsafeMutablePointer<GtkWidget>

    // Show More
    let moreBox: UnsafeMutablePointer<GtkWidget>
    private let moreImage: UnsafeMutablePointer<GtkWidget>
    private let moreSpinner: UnsafeMutablePointer<GtkWidget>
    let moreLabel: UnsafeMutablePointer<GtkWidget>

    // A placeholder
    let placeholderBox: UnsafeMutablePointer<GtkWidget>
    private let placeholderImage: UnsafeMutablePointer<GtkWidget>
    let placeholderLabel: UnsafeMutablePointer<GtkWidget>

    private var layouts: [UnsafeMutablePointer<GtkWidget>] {
        [sectionBox, entryBox, commitBox, fileBox, noFilesLabel, moreBox, placeholderBox]
    }

    init() {
        // Section header: chevron, title, bulk buttons, then the count at
        // the far end.
        sectionChevron = gtk_image_new_from_icon_name("pan-down-symbolic")!
        sectionTitle = Widgets.label("")
        let titleBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [sectionChevron, sectionTitle],
                                   classes: [GitStyle.sectionTitle])
        sectionPrimary = Self.actionButton()
        sectionSecondary = Self.actionButton()
        sectionSpinner = gtk_spinner_new()!
        gtk_widget_set_size_request(sectionSpinner, 12, 12)
        gtk_widget_set_visible(sectionSpinner, 0)
        Widgets.setAccessibleLabel(sectionSpinner, GitText.loading)
        let spacer = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        gtk_widget_set_hexpand(spacer, 1)
        sectionCount = Widgets.label("", classes: [GitStyle.count, CSSClass.numeric], xalign: 0.5)
        gtk_label_set_ellipsize(terminal_gtk_label(sectionCount), PANGO_ELLIPSIZE_NONE)
        gtk_widget_set_valign(sectionCount, GTK_ALIGN_CENTER)
        sectionBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4,
                                 [titleBox, sectionPrimary, sectionSecondary, sectionSpinner, spacer, sectionCount])
        gtk_widget_set_margin_top(sectionBox, 5)

        // Changed file: letter, name, directory, then its buttons.
        statusLabel = Widgets.label("", classes: [GitStyle.status], xalign: 0.5)
        gtk_label_set_ellipsize(terminal_gtk_label(statusLabel), PANGO_ELLIPSIZE_NONE)
        entryIcon = Self.fileTypeIcon()
        nameLabel = Widgets.label("", classes: [GitStyle.fileName])
        directoryLabel = Widgets.label("", classes: [GitStyle.directory])
        // The tail of a directory is the part that tells two files apart,
        // as macOS truncates the head.
        gtk_label_set_ellipsize(terminal_gtk_label(directoryLabel), PANGO_ELLIPSIZE_START)
        gtk_widget_set_hexpand(directoryLabel, 1)
        entrySpinner = gtk_spinner_new()!
        gtk_widget_set_size_request(entrySpinner, 12, 12)
        discardButton = Self.actionButton()
        stageButton = Self.actionButton()
        unstageButton = Self.actionButton()
        Self.configure(discardButton, icon: "edit-undo-symbolic", label: GitText.discardChanges)
        Self.configure(stageButton, icon: "list-add-symbolic", label: GitText.stageChanges)
        Self.configure(unstageButton, icon: "list-remove-symbolic", label: GitText.unstageChanges)
        entryBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6,
                               [statusLabel, entryIcon, nameLabel, directoryLabel, entrySpinner, discardButton, stageButton,
                                unstageButton])

        // Commit: chevron, then subject and references over hash and the rest.
        commitChevron = gtk_image_new_from_icon_name("pan-end-symbolic")!
        gtk_widget_set_valign(commitChevron, GTK_ALIGN_START)
        gtk_widget_set_margin_top(commitChevron, 2)
        Widgets.addClasses(commitChevron, [CSSClass.dimLabel])
        gtk_image_set_pixel_size(terminal_gtk_image(commitChevron), 10)
        subjectLabel = Widgets.label("", classes: [GitStyle.commitSubject])
        referencesBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 3)
        let subjectLine = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [subjectLabel, referencesBox])
        hashLabel = Widgets.label("", classes: [GitStyle.hash])
        gtk_label_set_ellipsize(terminal_gtk_label(hashLabel), PANGO_ELLIPSIZE_NONE)
        metaLabel = Widgets.label("")
        let metaLine = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [hashLabel, metaLabel], classes: [GitStyle.commitMeta])
        let commitText = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 2, [subjectLine, metaLine])
        gtk_widget_set_hexpand(commitText, 1)
        commitBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [commitChevron, commitText])

        // File in a commit: indented under the commit's text.
        fileStatus = Widgets.label("", classes: [GitStyle.status], xalign: 0.5)
        gtk_label_set_ellipsize(terminal_gtk_label(fileStatus), PANGO_ELLIPSIZE_NONE)
        fileIcon = Self.fileTypeIcon()
        fileName = Widgets.label("", classes: [GitStyle.fileName])
        fileDirectory = Widgets.label("", classes: [GitStyle.directory])
        gtk_label_set_ellipsize(terminal_gtk_label(fileDirectory), PANGO_ELLIPSIZE_START)
        gtk_widget_set_hexpand(fileDirectory, 1)
        fileBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [fileStatus, fileIcon, fileName, fileDirectory])
        gtk_widget_set_margin_start(fileBox, 18)
        noFilesLabel = Widgets.label(GitText.noFileChanges, classes: [GitStyle.commitMeta])
        gtk_widget_set_margin_start(noFilesLabel, 18)

        moreImage = gtk_image_new_from_icon_name("view-more-horizontal-symbolic")!
        moreSpinner = gtk_spinner_new()!
        moreLabel = Widgets.label(GitText.showMore)
        moreBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [moreImage, moreSpinner, moreLabel], classes: [CSSClass.dimLabel])

        placeholderImage = gtk_image_new_from_icon_name("object-select-symbolic")!
        placeholderLabel = Widgets.label("", xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(placeholderLabel), GTK_JUSTIFY_CENTER)
        placeholderBox = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 6, [placeholderImage, placeholderLabel],
                                     classes: [GitStyle.placeholder])

        root = Widgets.box(GTK_ORIENTATION_VERTICAL, [
            sectionBox, entryBox, commitBox, fileBox, noFilesLabel, moreBox, placeholderBox,
        ], classes: [GitStyle.row])
        connectSignals()
    }

    /// The file's Material icon, between the letter and the name as on
    /// macOS; it repeats what the name says, so a screen reader skips it.
    private static func fileTypeIcon() -> UnsafeMutablePointer<GtkWidget> {
        let image = gtk_image_new()!
        gtk_widget_set_valign(image, GTK_ALIGN_CENTER)
        terminal_accessible_set_hidden(terminal_gtk_accessible(image), 1)
        return image
    }

    private static func actionButton() -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_button_new()!
        Widgets.addClasses(button, [CSSClass.flat, GitStyle.rowAction])
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        // A click acts on the row without taking focus from the list, so
        // the keyboard stays where it was.
        gtk_widget_set_focus_on_click(button, 0)
        return button
    }

    /// An icon-only button's icon, tooltip and the name a screen reader
    /// reads for it.
    static func configure(_ button: UnsafeMutablePointer<GtkWidget>, icon: String, label: String) {
        gtk_button_set_icon_name(terminal_gtk_button(button), icon)
        gtk_widget_set_tooltip_text(button, label)
        Widgets.setAccessibleLabel(button, label)
    }

    private func connectSignals() {
        GObjectSignal.connect(sectionPrimary, "clicked") { [weak self] in self?.sectionButton(primary: true) }
        GObjectSignal.connect(sectionSecondary, "clicked") { [weak self] in self?.sectionButton(primary: false) }
        GObjectSignal.connect(discardButton, "clicked") { [weak self] in self?.entryButton(.discard) }
        GObjectSignal.connect(stageButton, "clicked") { [weak self] in self?.entryButton(.stage) }
        GObjectSignal.connect(unstageButton, "clicked") { [weak self] in self?.entryButton(.unstage) }

        let secondary = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(secondary)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(secondary), "pressed") { [weak self] _, x, y in
            guard let self, let item else { return }
            panel?.showMenu(for: item, at: (x, y), in: root)
        }
        gtk_widget_add_controller(root, secondary)
    }

    private func sectionButton(primary: Bool) {
        guard case .section(let section, _, _, _, _) = item?.kind else { return }
        switch (section, primary) {
        case (.staged, true): panel?.performBulk(.unstageAll)
        case (.changes, true): panel?.performBulk(.discardAll)
        case (.changes, false): panel?.performBulk(.stageAll)
        default: break
        }
    }

    private func entryButton(_ operation: GitEntryOperation) {
        guard case .entry(let entry, _, _) = item?.kind else { return }
        panel?.perform(operation, on: entry)
    }

    // MARK: Binding

    func bind(_ item: GitRowItem, ambient: GitRowAmbient) {
        self.item = item
        let shown: UnsafeMutablePointer<GtkWidget>
        switch item.kind {
        case let .section(section, title, count, isCollapsed, _):
            shown = sectionBox
            gtk_image_set_from_icon_name(terminal_gtk_image(sectionChevron), isCollapsed ? "pan-end-symbolic" : "pan-down-symbolic")
            gtk_label_set_text(terminal_gtk_label(sectionTitle), title)
            gtk_label_set_text(terminal_gtk_label(sectionCount), "\(count)")
            gtk_widget_set_visible(sectionCount, count > 0 ? 1 : 0)
            Widgets.setAccessibleLabel(root, GitText.sectionLabel(title, count: count))
            Widgets.setAccessibleDescription(root, isCollapsed ? GitText.collapsed : GitText.expanded)
            terminal_accessible_set_expanded(terminal_gtk_accessible(root), isCollapsed ? 0 : 1)
            gtk_widget_set_tooltip_text(root, nil)
            switch section {
            case .staged:
                Self.configure(sectionPrimary, icon: "list-remove-symbolic", label: GitText.unstageAll)
            case .changes:
                Self.configure(sectionPrimary, icon: "edit-undo-symbolic", label: GitText.discardAll)
                Self.configure(sectionSecondary, icon: "list-add-symbolic", label: GitText.stageAll)
            case .merge, .history:
                break
            }
        case let .entry(entry, kind, status):
            shown = entryBox
            bindStatus(statusLabel, status)
            bindIcon(entryIcon, path: entry.path, isDeleted: status == "D")
            gtk_label_set_text(terminal_gtk_label(nameLabel), UntrustedText.singleLine(entry.fileName))
            gtk_label_set_text(terminal_gtk_label(directoryLabel), UntrustedText.singleLine(entry.directory))
            Widgets.setClass(nameLabel, GitStyle.deleted, status == "D")
            // A conflicted file's one button marks it resolved: it stages.
            Self.configure(stageButton, icon: "list-add-symbolic",
                           label: kind == .merge ? GitText.markResolved : GitText.stageChanges)
            Widgets.setAccessibleLabel(root, "\(UntrustedText.singleLine(entry.fileName)), \(GitText.statusName(status))")
            Widgets.setAccessibleDescription(root, kind == .merge ? GitText.opensConflict : GitText.opensChanges)
            gtk_widget_set_tooltip_text(root, UntrustedText.singleLine(entry.path))
        case let .commit(commit, isExpanded):
            shown = commitBox
            gtk_image_set_from_icon_name(terminal_gtk_image(commitChevron), isExpanded ? "pan-down-symbolic" : "pan-end-symbolic")
            // Subject and author are a person's writing; the hash is a name.
            gtk_label_set_text(terminal_gtk_label(subjectLabel), UntrustedText.singleLineProse(commit.subject))
            gtk_label_set_text(terminal_gtk_label(hashLabel), UntrustedText.singleLine(commit.shortHash))
            var meta = ["·", UntrustedText.singleLineProse(commit.author), "·", commit.relativeDate]
            if !commit.files.isEmpty { meta += ["·", GitText.fileCount(commit.files.count)] }
            gtk_label_set_text(terminal_gtk_label(metaLabel), meta.joined(separator: " "))
            bindReferences(commit.references)
            Widgets.setAccessibleLabel(root, GitText.commitLabel(
                subject: UntrustedText.singleLineProse(commit.subject), shortHash: commit.shortHash,
                author: UntrustedText.singleLineProse(commit.author), date: commit.relativeDate
            ))
            Widgets.setAccessibleDescription(root, isExpanded ? GitText.hideChangedFiles : GitText.showChangedFiles)
            terminal_accessible_set_expanded(terminal_gtk_accessible(root), isExpanded ? 1 : 0)
            gtk_widget_set_tooltip_text(root, nil)
        case let .commitFile(file, commit):
            shown = fileBox
            bindStatus(fileStatus, file.status)
            bindIcon(fileIcon, path: file.path, isDeleted: file.status == "D")
            gtk_label_set_text(terminal_gtk_label(fileName), UntrustedText.singleLine(file.fileName))
            gtk_label_set_text(terminal_gtk_label(fileDirectory), UntrustedText.singleLine(file.directory))
            Widgets.setClass(fileName, GitStyle.deleted, file.status == "D")
            let help = file.originalPath.map { GitText.renamedFrom(UntrustedText.singleLine($0)) }
                ?? GitText.openAsChanged(in: commit.shortHash)
            gtk_widget_set_tooltip_text(root, help)
            Widgets.setAccessibleLabel(root, "\(UntrustedText.singleLine(file.fileName)), \(GitText.statusName(file.status))")
            Widgets.setAccessibleDescription(root, help)
        case .commitNoFiles:
            shown = noFilesLabel
            gtk_widget_set_tooltip_text(root, nil)
        case .showMore:
            shown = moreBox
            gtk_widget_set_tooltip_text(root, nil)
        case let .placeholder(icon, text):
            shown = placeholderBox
            gtk_image_set_from_icon_name(terminal_gtk_image(placeholderImage), icon)
            gtk_label_set_text(terminal_gtk_label(placeholderLabel), text)
            gtk_widget_set_tooltip_text(root, nil)
        }
        for layout in layouts {
            gtk_widget_set_visible(layout, layout == shown ? 1 : 0)
        }
        apply(ambient, force: true)
    }

    func unbind() {
        item = nil
        gtk_spinner_stop(terminal_gtk_spinner(entrySpinner))
        gtk_spinner_stop(terminal_gtk_spinner(moreSpinner))
        gtk_spinner_stop(terminal_gtk_spinner(sectionSpinner))
    }

    /// Pushes the panel-wide state into the row: which buttons show, which
    /// work, whose spinner turns.
    func apply(_ ambient: GitRowAmbient, force: Bool = false) {
        guard force || ambient != self.ambient else { return }
        self.ambient = ambient
        guard let item else { return }
        let sensitive: gboolean = ambient.isBusy ? 0 : 1
        switch item.kind {
        case let .section(section, _, _, _, isFiltering):
            // Bulk buttons only while nothing is filtered out and the
            // repository can be changed, as on macOS.
            let showsActions = !isFiltering && ambient.isEditable
            gtk_widget_set_visible(sectionPrimary, showsActions && (section == .staged || section == .changes) ? 1 : 0)
            gtk_widget_set_visible(sectionSecondary, showsActions && section == .changes ? 1 : 0)
            gtk_widget_set_sensitive(sectionPrimary, sensitive)
            gtk_widget_set_sensitive(sectionSecondary, sensitive)
            // The bulk action this section started — Discard All while it
            // takes its fingerprints, or any of them while Git runs.
            let trigger: GitOperationTrigger? = switch section {
            case .changes: ambient.loading == .discardAll ? .discardAll : (ambient.loading == .stageAll ? .stageAll : nil)
            case .staged: ambient.loading == .unstageAll ? .unstageAll : nil
            case .merge, .history: nil
            }
            let loading = ambient.isBusy && trigger != nil && showsActions
            gtk_widget_set_visible(sectionSpinner, loading ? 1 : 0)
            loading ? gtk_spinner_start(terminal_gtk_spinner(sectionSpinner)) : gtk_spinner_stop(terminal_gtk_spinner(sectionSpinner))
        case let .entry(entry, kind, _):
            // macOS hides a row's buttons while an operation runs; here they
            // stay and grey out, so the row does not reflow under the
            // pointer and a focused button keeps its place.
            gtk_widget_set_visible(discardButton, ambient.isEditable && kind == .unstaged ? 1 : 0)
            gtk_widget_set_visible(stageButton, ambient.isEditable && kind != .staged ? 1 : 0)
            gtk_widget_set_visible(unstageButton, ambient.isEditable && kind == .staged ? 1 : 0)
            for button in [discardButton, stageButton, unstageButton] { gtk_widget_set_sensitive(button, sensitive) }
            let loading: Bool
            if case .entry(let path, _)? = ambient.loading, path == entry.path, ambient.isBusy {
                loading = true
            } else {
                loading = false
            }
            gtk_widget_set_visible(entrySpinner, loading ? 1 : 0)
            loading ? gtk_spinner_start(terminal_gtk_spinner(entrySpinner)) : gtk_spinner_stop(terminal_gtk_spinner(entrySpinner))
        case let .showMore(isLoading):
            gtk_widget_set_visible(moreImage, isLoading ? 0 : 1)
            gtk_widget_set_visible(moreSpinner, isLoading ? 1 : 0)
            isLoading ? gtk_spinner_start(terminal_gtk_spinner(moreSpinner)) : gtk_spinner_stop(terminal_gtk_spinner(moreSpinner))
            gtk_label_set_text(terminal_gtk_label(moreLabel), isLoading ? GitText.loading : GitText.showMore)
            gtk_widget_set_sensitive(moreBox, isLoading || ambient.isBusy ? 0 : 1)
        case .commit, .commitFile, .commitNoFiles, .placeholder:
            break
        }
    }

    private func bindStatus(_ label: UnsafeMutablePointer<GtkWidget>, _ status: Character) {
        gtk_label_set_text(terminal_gtk_label(label), UntrustedText.singleLine(String(status)))
        for name in GitStyle.statusClasses { gtk_widget_remove_css_class(label, name) }
        if let name = GitStyle.statusClass(status) { gtk_widget_add_css_class(label, name) }
    }

    /// 13 points, faded for a deletion, as macOS's row; not there at all
    /// where the icons cannot be drawn, as before there were any.
    private func bindIcon(_ image: UnsafeMutablePointer<GtkWidget>, path: String, isDeleted: Bool) {
        let isShown = FileTypeIconImage.show(path: path, size: 13, in: image)
        gtk_widget_set_visible(image, isShown ? 1 : 0)
        gtk_widget_set_opacity(image, isDeleted ? 0.6 : 1)
    }

    /// One badge per branch or tag, rebuilt on each bind: a recycled row
    /// may have shown another commit's.
    private func bindReferences(_ references: [String]) {
        while let child = gtk_widget_get_first_child(referencesBox) {
            gtk_box_remove(terminal_gtk_box(referencesBox), child)
        }
        for reference in references {
            let badge = Widgets.label(GitTracking.referenceName(reference), classes: [GitStyle.reference])
            gtk_label_set_max_width_chars(terminal_gtk_label(badge), 18)
            gtk_widget_set_valign(badge, GTK_ALIGN_CENTER)
            gtk_box_append(terminal_gtk_box(referencesBox), badge)
        }
    }
}
