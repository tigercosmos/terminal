//
//  ComparePanel.swift
//  TerminalLinux
//
//  Ported from terminal/ComparePanelView.swift (`ComparePanel`) and the
//  Compare half of terminal/RightSidebarView.swift (`syncModels`,
//  `pollsSelectedPanel`, the `openCompare` closure) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import ShellPanels
import TerminalCore
import WorkspaceModel

/// The Compare panel: pick a branch or commit, see every file in the working
/// tree that differs from it, and open any of them side by side with the file
/// still editable.
///
/// The Git panel answers "what have I changed since my last commit?". This
/// one answers "how does my tree differ from that branch, or from that
/// commit last Tuesday?" — a question the index cannot express. TerminalCore's
/// `GitCompareModel` does the Git work (listing, resolving, reverting, the
/// target remembered per repository); this is its view, and decides only
/// what to show and what to ask:
/// - **Header:** the target, which opens the picker; progress; Filter,
///   Refresh and Clear.
/// - **Picker:** a search over branches (local, then remote-tracking) and the
///   20 most recent commits, plus whatever was typed as a revision.
/// - **List:** the changed files with status letter and line counts,
///   narrowed by the content search and the include/exclude globs.
/// - **Revert:** confirmed through `PanelServices.confirm`, then
///   fingerprint-checked by the model against the file as it was when the
///   question was asked.
///
/// Bounds, so 5,000 changed files do not freeze anything: the lists are
/// `GtkListView`s, which make rows only for what is on screen; a refresh
/// changes the list by one minimal splice (`ListStore.update`), so unchanged
/// rows keep their place, selection and scroll; Git runs off the main
/// thread (the model); the globs and the content search run off it too and
/// under a time limit (`CompareFiltering.swift`), and so do the line counts
/// (`CompareLineCounts.swift`).
///
/// Ownership: `widget` owns the panel (the host attaches it, and so does the
/// panel itself, so it lives with its widget wherever it is placed). The
/// panel holds the model, the services and its row stores; rows and closures
/// hold it weakly. Main actor.
public final class ComparePanel: Panel {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let kind = RightPanel.compare
    public var title: String { PanelKind.title(of: .compare) }
    public var iconName: String { PanelKind.iconName(of: .compare) }
    /// A local repository refreshes on commands finishing and the window
    /// coming forward; one on another machine finishes no commands, so it is
    /// polled, at the model's own interval (macOS's `pollsSelectedPanel`).
    public var wantsPeriodicRefresh: Bool { model.remote != nil }

    /// The comparison. Kept for the life of the panel, so the target chosen
    /// for each repository is remembered for the session, as macOS keeps it
    /// for the life of its sidebar.
    public let model: GitCompareModel
    let services: PanelServices

    // MARK: State

    private(set) var isActive = false
    private(set) var isClosed = false
    /// Whether the target picker replaces the list.
    private(set) var isPicking = false
    private(set) var pickerQuery = ""
    private(set) var filter = CompareFilter()
    private(set) var showFilter = false
    private(set) var listCollapsed = false

    /// The include/exclude result for `globKey`'s inputs: the paths that pass,
    /// or nil for no glob filter (empty fields, or a run that ran out of time).
    private(set) var globPassing: Set<String>?
    private(set) var globError: String?
    /// The content search's result: matching paths, nil before the first
    /// answer for a query (everything shows meanwhile, as on macOS).
    private(set) var searchMatches: Set<String>?
    private(set) var searchError: String?
    private(set) var isSearching = false
    /// Line counts by path, for the comparison `countsKey` names.
    private(set) var counts: [String: CompareCountsValue] = [:]
    /// The path whose row is selected, kept across refreshes by path.
    private(set) var selectedPath: String?
    /// The path a context menu is open on; the row actions apply to it, else
    /// to the selection.
    private var menuTargetPath: String?
    /// Set while a revert confirmation is up, so a second cannot stack on it.
    private(set) var isConfirmingRevert = false

    private var lastRootPath = ""
    private var lastSeenTarget: GitCompareModel.Target?
    private(set) var isRereadingRestoredTarget = false
    /// The panel's own read of the recent commits, and its run.
    private(set) var loadedCommits: [CompareCommit] = []
    private var commitsSerial = 0
    private var lastEntries: [GitCompareModel.Entry] = []
    private var lastTargetOID: String?
    private var countsCancellation: CompareCancellation?
    private var countsSerial = 0
    private var globCancellation: CompareCancellation?
    private var globSerial = 0
    private var searchCancellation: CompareCancellation?
    private var searchSerial = 0
    private var globDebounce: GLibTimeout?
    /// The last list the rows were built from, so a render that changed
    /// nothing the list shows does not walk 5,000 entries again.
    private var lastListKey: ListKey?
    /// Set while the panel pushes state into its widgets, so the signals
    /// that causes are not taken for the user's.
    private var isApplying = false
    /// Set by `follow` before the host activates the panel, so activation
    /// does not refresh a comparison that the move has just started.
    private var followedSinceActivation = false
    private(set) var actions: ActionTable!
    /// The time limits of the filter runs, in seconds; the tests shorten them.
    var globSeconds = CompareFilterLimits.globSeconds
    var searchSeconds = CompareFilterLimits.searchSeconds
    private let ref: ComparePanelRef

    // MARK: Widgets

    let titleButton: UnsafeMutablePointer<GtkWidget>
    let headerIcon: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let subtitleLabel: UnsafeMutablePointer<GtkWidget>
    let spinner: UnsafeMutablePointer<GtkWidget>
    let filterButton: UnsafeMutablePointer<GtkWidget>
    let refreshButton: UnsafeMutablePointer<GtkWidget>
    let clearButton: UnsafeMutablePointer<GtkWidget>
    let cancelPickerButton: UnsafeMutablePointer<GtkWidget>
    let remoteNote: UnsafeMutablePointer<GtkWidget>
    let banner: UnsafeMutablePointer<GtkWidget>
    let bannerLabel: UnsafeMutablePointer<GtkWidget>
    let body: UnsafeMutablePointer<GtkWidget>
    let statusPage: UnsafeMutablePointer<GtkWidget>
    let promptButton: UnsafeMutablePointer<GtkWidget>
    let pickerEntry: UnsafeMutablePointer<GtkWidget>
    let pickerEmpty: UnsafeMutablePointer<GtkWidget>
    let pickerList: UnsafeMutablePointer<GtkWidget>
    let filterBar: UnsafeMutablePointer<GtkWidget>
    let searchEntry: UnsafeMutablePointer<GtkWidget>
    let matchCaseButton: UnsafeMutablePointer<GtkWidget>
    let wholeWordButton: UnsafeMutablePointer<GtkWidget>
    let regexButton: UnsafeMutablePointer<GtkWidget>
    let fieldErrorLabel: UnsafeMutablePointer<GtkWidget>
    let includeEntry: UnsafeMutablePointer<GtkWidget>
    let excludeEntry: UnsafeMutablePointer<GtkWidget>
    let inlinePlaceholder: UnsafeMutablePointer<GtkWidget>
    let inlineIcon: UnsafeMutablePointer<GtkWidget>
    let inlineLabel: UnsafeMutablePointer<GtkWidget>
    let sectionButton: UnsafeMutablePointer<GtkWidget>
    let sectionArrow: UnsafeMutablePointer<GtkWidget>
    let sectionCount: UnsafeMutablePointer<GtkWidget>
    let fileScroller: UnsafeMutablePointer<GtkWidget>
    let fileList: UnsafeMutablePointer<GtkWidget>

    let fileStore = ListStore<CompareFileItem>()
    let choiceStore = ListStore<CompareChoiceItem>()
    /// The file rows bound now, so a change of what every row offers (a
    /// revert starting) reaches them without rebinding the list.
    private(set) var boundRows: [ObjectIdentifier: CompareFileRow] = [:]

    static let actionPrefix = "compare"

    /// The panel the app registers: `panelHost.register(ComparePanel(services: panelHost.services))`.
    public init(services: PanelServices, model: GitCompareModel? = nil) {
        self.services = services
        self.model = model ?? GitCompareModel()
        CompareStyle.sheet.installOnce()

        // Header: the target (a button that opens the picker), progress, and
        // the three actions.
        headerIcon = gtk_image_new_from_icon_name(PanelKind.iconName(of: .compare))!
        Widgets.addClasses(headerIcon, [CSSClass.accent])
        titleLabel = Widgets.label(CompareText.compare, classes: [CompareStyle.title])
        // Its ellipsis is set with its text (`renderHeader`).
        subtitleLabel = Widgets.label("", classes: [CompareStyle.subtitle, CSSClass.dimLabel])
        let titles = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [titleLabel, subtitleLabel])
        gtk_widget_set_hexpand(titles, 1)
        let titleContent = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [headerIcon, titles])
        titleButton = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(titleButton), titleContent)
        Widgets.addClasses(titleButton, [CSSClass.flat, CompareStyle.titleButton])
        gtk_widget_set_hexpand(titleButton, 1)
        spinner = gtk_spinner_new()!
        gtk_widget_set_visible(spinner, 0)
        filterButton = gtk_toggle_button_new()!
        Widgets.setProperty(filterButton, "icon-name", "edit-find-symbolic")
        Widgets.addClasses(filterButton, [CSSClass.flat, CompareStyle.headerButton])
        gtk_widget_set_tooltip_text(filterButton, CompareText.filter)
        Widgets.setAccessibleLabel(filterButton, CompareText.filter)
        refreshButton = Widgets.button(
            icon: "view-refresh-symbolic", tooltip: CompareText.refresh, accessibleLabel: CompareText.refresh,
            classes: [CSSClass.flat, CompareStyle.headerButton]
        ) {}
        clearButton = Widgets.button(
            icon: "edit-clear-symbolic", tooltip: CompareText.clearTarget, accessibleLabel: CompareText.clearTarget,
            classes: [CSSClass.flat, CompareStyle.headerButton]
        ) {}
        cancelPickerButton = Widgets.button(
            icon: "window-close-symbolic", tooltip: CompareText.cancel, accessibleLabel: CompareText.cancel,
            classes: [CSSClass.flat, CompareStyle.headerButton]
        ) {}
        for button in [filterButton, refreshButton, clearButton, cancelPickerButton] {
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        }
        let header = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 4,
            [titleButton, spinner, filterButton, refreshButton, clearButton, cancelPickerButton],
            classes: [CompareStyle.header]
        )

        remoteNote = Widgets.label("", classes: [CompareStyle.note, CSSClass.dimLabel], wraps: true)
        gtk_widget_set_visible(remoteNote, 0)

        // The error banner: the model's last error, or why the target no
        // longer resolves. The text wraps, so it is the overlay's own child
        // and the icon and the dismiss button float over its margins — see
        // `iconRow`.
        let bannerIcon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        bannerLabel = Widgets.label("", wraps: true)
        gtk_label_set_selectable(terminal_gtk_label(bannerLabel), 1)
        let dismiss = Widgets.button(
            icon: "window-close-symbolic", tooltip: CompareText.dismiss, accessibleLabel: CompareText.dismiss
        ) {}
        banner = Self.iconRow(icon: bannerIcon, label: bannerLabel, trailing: dismiss, classes: [CompareStyle.banner])
        gtk_widget_set_visible(banner, 0)

        // Placeholder for no repository or a failure.
        statusPage = adw_status_page_new()!
        Widgets.addClasses(statusPage, ["compact", CSSClass.dimLabel])
        gtk_widget_set_vexpand(statusPage, 1)

        // Before a target is chosen.
        let promptLabel = Widgets.label(CompareText.prompt, classes: [CSSClass.dimLabel], wraps: true)
        promptButton = gtk_button_new()!
        let promptContent = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 4,
            [Widgets.label(CompareText.chooseTarget), gtk_image_new_from_icon_name("pan-end-symbolic")!]
        )
        gtk_button_set_child(terminal_gtk_button(promptButton), promptContent)
        Widgets.addClasses(promptButton, [CSSClass.flat, CompareStyle.promptButton])
        gtk_widget_set_halign(promptButton, GTK_ALIGN_START)
        let prompt = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 10, [promptLabel, promptButton], classes: [CompareStyle.prompt])
        gtk_widget_set_valign(prompt, GTK_ALIGN_START)

        // The picker: a search over branches and commits.
        pickerEntry = gtk_search_entry_new()!
        Widgets.setProperty(pickerEntry, "placeholder-text", CompareText.pickerPlaceholder)
        Widgets.setAccessibleLabel(pickerEntry, CompareText.pickerPlaceholder)
        Widgets.addClasses(pickerEntry, [CompareStyle.field])
        pickerEmpty = Widgets.label(CompareText.noChoiceMatches, classes: [CompareStyle.inline, CSSClass.dimLabel], wraps: true)

        // The filter: content search with its three options, and the globs.
        searchEntry = gtk_search_entry_new()!
        Widgets.setProperty(searchEntry, "placeholder-text", CompareText.searchPlaceholder)
        Widgets.setAccessibleLabel(searchEntry, CompareText.searchPlaceholder)
        gtk_widget_set_hexpand(searchEntry, 1)
        matchCaseButton = Self.optionToggle(markup: "Aa", label: CompareText.matchCase)
        wholeWordButton = Self.optionToggle(markup: "<u>ab</u>", label: CompareText.wholeWord)
        regexButton = Self.optionToggle(markup: ".*", label: CompareText.regex)
        let searchRow = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 1, [searchEntry, matchCaseButton, wholeWordButton, regexButton],
            classes: [CompareStyle.field]
        )
        fieldErrorLabel = Widgets.label("", classes: [CompareStyle.fieldError], wraps: true)
        gtk_widget_set_visible(fieldErrorLabel, 0)
        includeEntry = gtk_entry_new()!
        excludeEntry = gtk_entry_new()!
        for (entry, placeholder) in [(includeEntry, CompareText.include), (excludeEntry, CompareText.exclude)] {
            gtk_entry_set_placeholder_text(terminal_gtk_entry(entry), placeholder)
            gtk_widget_set_tooltip_text(entry, CompareText.globHelp)
            Widgets.setAccessibleLabel(entry, placeholder)
            Widgets.setAccessibleDescription(entry, CompareText.globHelp)
            gtk_widget_set_hexpand(entry, 1)
        }
        let globs = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [includeEntry, excludeEntry], classes: [CompareStyle.globs])
        gtk_widget_set_margin_start(globs, 10)
        gtk_widget_set_margin_end(globs, 10)
        gtk_widget_set_margin_bottom(globs, 4)
        // Shown and hidden outright, as on macOS. Not a `GtkRevealer`: one
        // without a slide keeps its child's room while hidden, and a slide
        // over a wrapping label trips GTK 4.6's size checks mid-animation.
        filterBar = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [searchRow, fieldErrorLabel, globs])
        gtk_widget_set_visible(filterBar, 0)

        inlineIcon = gtk_image_new()!
        inlineLabel = Widgets.label("", wraps: true)
        gtk_widget_set_hexpand(inlineLabel, 1)
        inlinePlaceholder = Self.iconRow(icon: inlineIcon, label: inlineLabel, classes: [CompareStyle.inline, CSSClass.dimLabel])

        sectionArrow = gtk_image_new_from_icon_name("pan-down-symbolic")!
        sectionCount = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.numeric])
        let sectionTitle = Widgets.label(CompareText.changedFiles, classes: [CSSClass.dimLabel])
        gtk_widget_set_hexpand(sectionTitle, 1)
        sectionButton = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(sectionButton), Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [sectionArrow, sectionTitle, sectionCount]))
        Widgets.addClasses(sectionButton, [CSSClass.flat, CompareStyle.section])
        Widgets.setAccessibleLabel(sectionButton, CompareText.changedFiles)

        // The rows reach the panel through `ref`, which is filled in once
        // `self` exists: a list's closures are made before that.
        let ref = ComparePanelRef()
        self.ref = ref
        pickerList = Self.makePickerList(choiceStore, ref)
        fileList = Self.makeFileList(fileStore, ref)
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: [CompareStyle.panel])
        body = gtk_stack_new()!
        fileScroller = gtk_scrolled_window_new()!
        ref.panel = self

        assemble(header: header, prompt: prompt)
        connectSignals(dismiss: dismiss)
        installActions()
        Ownership.attach(self, to: widget)
        self.model.observe(owner: widget) { [weak self] in self?.render() }
    }

    /// An icon, a label that wraps, and optionally a button after it, in a
    /// row. Not a horizontal box: GTK 4.6 measures a wrapping label beside
    /// other children inconsistently — a box's height with no width given
    /// comes out a few pixels under its height for any real width, which GTK
    /// reports as a critical ("Expect overlapping widgets") on every layout.
    /// The label alone, as an overlay's main child, measures consistently;
    /// the icon and the button sit over the margins kept free for them.
    private static func iconRow(
        icon: UnsafeMutablePointer<GtkWidget>, label: UnsafeMutablePointer<GtkWidget>,
        trailing: UnsafeMutablePointer<GtkWidget>? = nil, classes: [String]
    ) -> UnsafeMutablePointer<GtkWidget> {
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), label)
        gtk_widget_set_margin_start(label, 18)
        gtk_widget_set_halign(icon, GTK_ALIGN_START)
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        gtk_widget_set_margin_top(icon, 2)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), icon)
        if let trailing {
            gtk_widget_set_margin_end(label, 22)
            gtk_widget_set_halign(trailing, GTK_ALIGN_END)
            gtk_widget_set_valign(trailing, GTK_ALIGN_START)
            gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), trailing)
        }
        Widgets.addClasses(overlay, classes)
        return overlay
    }

    private static func optionToggle(markup: String, label: String) -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_toggle_button_new()!
        let text = gtk_label_new(nil)!
        // Fixed markup of our own, never user text.
        gtk_label_set_markup(terminal_gtk_label(text), markup)
        gtk_button_set_child(terminal_gtk_button(button), text)
        Widgets.addClasses(button, [CSSClass.flat, CompareStyle.fieldToggle])
        gtk_widget_set_tooltip_text(button, label)
        Widgets.setAccessibleLabel(button, label)
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        return button
    }

    private static func makePickerList(
        _ store: ListStore<CompareChoiceItem>, _ ref: ComparePanelRef
    ) -> UnsafeMutablePointer<GtkWidget> {
        let list = ListView.make(
            store, selection: .single, singleClickActivate: true,
            setup: { CompareChoiceRow() },
            root: { $0.root },
            bind: { row, item in row.bind(item) },
            activate: { item in ref.panel?.choose(item.choice) }
        )
        Widgets.addClasses(list, [CompareStyle.list, CSSClass.navigationSidebar])
        Widgets.setAccessibleLabel(list, CompareText.targets)
        return list
    }

    private static func makeFileList(
        _ store: ListStore<CompareFileItem>, _ ref: ComparePanelRef
    ) -> UnsafeMutablePointer<GtkWidget> {
        let list = ListView.make(
            store, selection: .single, singleClickActivate: true,
            setup: { CompareFileRow(ref: ref) },
            root: { $0.root },
            bind: { row, item in ref.panel?.bindRow(row, item) },
            unbind: { row, _ in ref.panel?.unbindRow(row) },
            activate: { item in ref.panel?.activate(item.entry) }
        )
        Widgets.addClasses(list, [CompareStyle.list, CSSClass.navigationSidebar])
        Widgets.setAccessibleLabel(list, CompareText.changedFiles)
        return list
    }

    private func isVisible(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool {
        gtk_widget_get_visible(widget) != 0
    }

    private func bindRow(_ row: CompareFileRow, _ item: CompareFileItem) {
        boundRows[ObjectIdentifier(row)] = row
        row.bind(item, canRevert: canRevert(item.entry))
    }

    private func unbindRow(_ row: CompareFileRow) {
        boundRows[ObjectIdentifier(row)] = nil
    }

    private func assemble(header: UnsafeMutablePointer<GtkWidget>, prompt: UnsafeMutablePointer<GtkWidget>) {
        let pickerScroller = Widgets.scrolled(pickerList)
        gtk_widget_set_vexpand(pickerScroller, 1)
        let pickerPage = Widgets.box(GTK_ORIENTATION_VERTICAL, [pickerEntry, pickerEmpty, pickerScroller])

        // The list must be the scrolled window's own child: that is what
        // makes `GtkListView` create rows only for what is on screen.
        gtk_scrolled_window_set_policy(terminal_gtk_scrolled_window(fileScroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(terminal_gtk_scrolled_window(fileScroller), fileList)
        gtk_widget_set_vexpand(fileScroller, 1)
        let listPage = Widgets.box(GTK_ORIENTATION_VERTICAL, [filterBar, inlinePlaceholder, sectionButton, fileScroller])

        let stack = terminal_gtk_stack(body)
        gtk_stack_set_transition_type(stack, GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_stack_add_named(stack, statusPage, Page.status.rawValue)
        gtk_stack_add_named(stack, prompt, Page.prompt.rawValue)
        gtk_stack_add_named(stack, pickerPage, Page.picker.rawValue)
        gtk_stack_add_named(stack, listPage, Page.list.rawValue)
        gtk_widget_set_vexpand(body, 1)

        for child in [header, remoteNote, banner, body] {
            gtk_box_append(terminal_gtk_box(widget), child)
        }
    }

    // MARK: - Panel

    public func follow(_ location: PanelLocation?) {
        guard !isClosed else { return }
        if !isActive { followedSinceActivation = true }
        // No terminal to follow: the unset root, which clears the comparison
        // and shows the "open a repository" placeholder.
        model.sync(root: location?.root ?? .local(""))
    }

    public func setActive(_ isActive: Bool) {
        guard !isClosed, isActive != self.isActive else { return }
        self.isActive = isActive
        if isActive {
            // macOS re-syncs a panel as it comes on screen; a move delivered
            // just before already did.
            if !followedSinceActivation { model.refresh() }
        } else {
            flushGlobDebounce()
        }
        followedSinceActivation = false
    }

    public func refresh(_ reason: PanelRefreshReason) {
        guard !isClosed else { return }
        switch reason {
        case .periodic:
            // Rate-limited by the model: only a remote comparison is re-read,
            // and only once it is five seconds old.
            model.sync(root: model.panelRoot, polling: true)
        case .commandFinished, .windowActivated, .requested:
            model.refresh()
        }
    }

    public func workspaceWillClose() {
        guard !isClosed else { return }
        isClosed = true
        isActive = false
        globDebounce?.cancel()
        globDebounce = nil
        countsCancellation?.cancel()
        globCancellation?.cancel()
        searchCancellation?.cancel()
    }

    // MARK: - Rendering

    enum Page: String {
        case status = "terminal-compare-status"
        case prompt = "terminal-compare-prompt"
        case picker = "terminal-compare-picker"
        case list = "terminal-compare-list"
    }

    /// Which page the body shows: macOS's `body`.
    var page: Page {
        if model.statusError != nil || !model.isRepo { return .status }
        if isPicking { return .picker }
        return model.target == nil ? .prompt : .list
    }

    /// Pushes the model and the panel's own state into the widgets. Runs
    /// once per main-loop turn after any burst of model changes (`observe`),
    /// and after each change the panel makes itself.
    func render() {
        guard !isClosed else { return }
        isApplying = true
        defer { isApplying = false }

        if model.rootPath != lastRootPath {
            lastRootPath = model.rootPath
            loadedCommits = []
            commitsSerial += 1
            // A picker must not carry a choice across a change of repository.
            if isPicking { closePicker() }
        }
        noteRestoredTarget()
        noteComparisonChanges()
        renderHeader()
        renderBanner()
        renderBody()
        actions.refresh()
    }

    /// Why the target does not resolve, as the panel shows it: nothing
    /// while a remembered target is being read again (`noteRestoredTarget`).
    var targetError: String? { isRereadingRestoredTarget ? nil : model.targetError }

    /// Works around the model on coming back to a repository.
    ///
    /// `GitCompareModel` forgets its target on a move and, when the first
    /// load in a repository lands, puts back the one remembered for it — but
    /// that load ran without a target, so nothing was compared, and the model
    /// reports the remembered target as "no longer in this repository" with
    /// an empty list until something refreshes it (macOS shows the same
    /// until its next command finishes). So when a target appears that the
    /// panel did not choose, together with that error, the panel asks for
    /// one more load, and hides the error until it lands. A target that
    /// really is gone fails that load too and is reported then.
    private func noteRestoredTarget() {
        defer { lastSeenTarget = model.target }
        if isRereadingRestoredTarget {
            if !model.isRefreshing { isRereadingRestoredTarget = false }
            return
        }
        guard lastSeenTarget == nil, model.target != nil, model.targetError != nil, model.entries.isEmpty,
              !model.isRefreshing, !model.isBusy
        else { return }
        isRereadingRestoredTarget = true
        model.refresh()
        if !model.isRefreshing { isRereadingRestoredTarget = false }
    }

    private func renderHeader() {
        let hasTarget = model.isRepo && model.hasTarget
        let label = terminal_gtk_label(titleLabel)
        let subtitle = terminal_gtk_label(subtitleLabel)
        if hasTarget, let target = model.target {
            // A branch name is the repository's own text.
            let name = UntrustedText.singleLine(target.displayName)
            gtk_label_set_text(label, name)
            gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_MIDDLE)
            // A sentence reads from its start: cut at the end.
            gtk_label_set_text(subtitle, target.tracksTip ? CompareText.followsTip : CompareText.pinned)
            gtk_label_set_ellipsize(subtitle, PANGO_ELLIPSIZE_END)
            gtk_widget_set_tooltip_text(titleButton, CompareText.changeTarget)
            Widgets.setAccessibleLabel(titleButton, "\(name), \(target.tracksTip ? CompareText.followsTip : CompareText.pinned)")
            Widgets.setAccessibleDescription(titleButton, CompareText.changeTarget)
        } else {
            let path = UntrustedText.singleLine(model.displayPath)
            gtk_label_set_text(label, CompareText.compare)
            gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_END)
            gtk_label_set_text(subtitle, path)
            // A path is told apart by its end.
            gtk_label_set_ellipsize(subtitle, PANGO_ELLIPSIZE_START)
            gtk_widget_set_tooltip_text(titleButton, path.isEmpty ? nil : path)
            Widgets.setAccessibleLabel(titleButton, CompareText.compare)
            Widgets.setAccessibleDescription(titleButton, path)
        }
        gtk_widget_set_visible(subtitleLabel, gtk_label_get_text(terminal_gtk_label(subtitleLabel)).map { $0.pointee != 0 } == true ? 1 : 0)
        // Only a target opens the picker; before one there is the prompt's
        // own button. Not insensitive, which would grey the title.
        let opensPicker = hasTarget && !model.isBusy && !isPicking
        gtk_widget_set_can_target(titleButton, opensPicker ? 1 : 0)
        gtk_widget_set_focusable(titleButton, opensPicker ? 1 : 0)

        let isWorking = model.isBusy || model.isResolvingInitialList || isSearching || model.isSearching
        gtk_widget_set_visible(spinner, isWorking ? 1 : 0)
        if isWorking {
            gtk_spinner_start(terminal_gtk_spinner(spinner))
        } else {
            gtk_spinner_stop(terminal_gtk_spinner(spinner))
        }
        Widgets.setAccessibleLabel(spinner, model.isBusy ? CompareText.reverting : CompareText.refreshing)

        gtk_widget_set_visible(cancelPickerButton, isPicking ? 1 : 0)
        let showsActions = !isPicking && hasTarget
        for button in [filterButton, refreshButton, clearButton] {
            gtk_widget_set_visible(button, showsActions ? 1 : 0)
        }
        let toggle = terminal_gtk_toggle_button(filterButton)
        if (gtk_toggle_button_get_active(toggle) != 0) != showFilter { gtk_toggle_button_set_active(toggle, showFilter ? 1 : 0) }
        gtk_widget_set_sensitive(refreshButton, model.isBusy || model.isResolvingInitialList ? 0 : 1)
        gtk_widget_set_sensitive(clearButton, model.isBusy ? 0 : 1)

        // macOS leaves the revert out for a repository on another machine
        // without a word; say why once, under the header.
        if let host = model.remoteHost, model.isRepo {
            gtk_label_set_text(terminal_gtk_label(remoteNote), Self.readOnlyNote(host: host))
            gtk_widget_set_visible(remoteNote, 1)
        } else {
            gtk_widget_set_visible(remoteNote, 0)
        }
    }

    /// The note under the header for a repository on another machine. The
    /// host is whatever the ssh command line or a config alias spelled, so it
    /// is shown as it really reads, as the Git panel's note shows it.
    nonisolated static func readOnlyNote(host: String) -> String {
        CompareText.readOnly(host: UntrustedText.singleLine(host))
    }

    /// The text the banner shows, or nil when it is hidden.
    var bannerText: String? { model.lastError ?? targetError }

    private func renderBanner() {
        if let message = bannerText {
            // Errors name paths and revisions, and carry Git's own words.
            gtk_label_set_text(terminal_gtk_label(bannerLabel), UntrustedText.multiLine(message))
            gtk_widget_set_visible(banner, 1)
        } else {
            gtk_widget_set_visible(banner, 0)
        }
    }

    private func renderBody() {
        let page = page
        let stack = terminal_gtk_stack(body)
        if gtk_stack_get_visible_child_name(stack).map({ String(cString: $0) }) != page.rawValue {
            gtk_stack_set_visible_child_name(stack, page.rawValue)
        }
        switch page {
        case .status:
            let status = terminal_gtk_adw_status_page(statusPage)
            if let statusError = model.statusError {
                adw_status_page_set_icon_name(status, "dialog-warning-symbolic")
                adw_status_page_set_description(status, Widgets.markupEscaped(UntrustedText.multiLine(statusError)))
            } else if model.isResolvingInitialList {
                adw_status_page_set_icon_name(status, "view-refresh-symbolic")
                adw_status_page_set_description(status, Widgets.markupEscaped(CompareText.findingRepository))
            } else {
                adw_status_page_set_icon_name(status, PanelKind.iconName(of: .compare))
                adw_status_page_set_description(status, Widgets.markupEscaped(CompareText.openRepository))
            }
        case .picker:
            renderChoices()
        case .list, .prompt:
            break
        }
        renderList()
    }

    // MARK: - The list

    /// What the list shows, for telling whether a render changed it.
    private struct ListKey: Equatable {
        var entries: [GitCompareModel.Entry]
        var globPassing: Set<String>?
        var searchMatches: Set<String>?
        var hasQuery: Bool
        var countsSerial: Int
        var collapsed: Bool
    }

    /// The changed files the filter lets through, in the model's order:
    /// macOS's `visibleEntries`, with the globs' and the search's answers
    /// computed off the main thread.
    var visibleEntries: [GitCompareModel.Entry] {
        let matches = filter.hasQuery ? searchMatches : nil
        let globs = globPassing
        guard matches != nil || globs != nil else { return model.entries }
        return model.entries.filter { entry in
            if let globs, !globs.contains(entry.path) { return false }
            if let matches, !matches.contains(entry.path) { return false }
            return true
        }
    }

    private func renderList() {
        if isVisible(filterBar) != showFilter { gtk_widget_set_visible(filterBar, showFilter ? 1 : 0) }
        let message = searchError ?? globError
        gtk_label_set_text(terminal_gtk_label(fieldErrorLabel), message ?? "")
        gtk_widget_set_visible(fieldErrorLabel, message == nil ? 0 : 1)

        let key = ListKey(
            entries: model.entries, globPassing: globPassing, searchMatches: filter.hasQuery ? searchMatches : nil,
            hasQuery: filter.hasQuery, countsSerial: countsSerial, collapsed: listCollapsed
        )
        let isTargetList = model.isRepo && model.target != nil
        if key != lastListKey || !isTargetList {
            lastListKey = key
            let visible = isTargetList && targetError == nil ? visibleEntries : []
            let ambiguous = CompareChoices.ambiguousNames(visible.map(\.fileName))
            let items = (listCollapsed ? [] : visible).map { entry in
                CompareFileItem(entry: entry, showsDirectory: ambiguous.contains(entry.fileName), counts: counts[entry.path])
            }
            fileStore.update(items, id: \.path, isUnchanged: { $0.isSame(as: $1) })
            restoreSelection()
            gtk_label_set_text(terminal_gtk_label(sectionCount), "\(visible.count)")
            gtk_widget_set_visible(sectionButton, visible.isEmpty ? 0 : 1)
            gtk_image_set_from_icon_name(terminal_gtk_image(sectionArrow), listCollapsed ? "pan-end-symbolic" : "pan-down-symbolic")
            terminal_accessible_set_expanded(terminal_gtk_accessible(sectionButton), listCollapsed ? 0 : 1)
            gtk_widget_set_visible(fileScroller, visible.isEmpty || listCollapsed ? 0 : 1)
        }

        // The line above the list: nothing (the banner explains a target
        // that stopped resolving), "Comparing…", "Your tree matches", or
        // "no file matches the filter".
        var inline: (icon: String, text: String)?
        if let target = model.target, targetError == nil {
            if model.entries.isEmpty {
                inline = model.isResolvingInitialList
                    ? ("emblem-ok-symbolic", CompareText.comparing)
                    : ("emblem-ok-symbolic", CompareText.treeMatches(UntrustedText.singleLine(target.displayName)))
            } else if fileStore.count == 0, !listCollapsed {
                inline = ("edit-find-symbolic", CompareText.noFilterMatches)
            }
        }
        if let inline {
            gtk_image_set_from_icon_name(terminal_gtk_image(inlineIcon), inline.icon)
            gtk_label_set_text(terminal_gtk_label(inlineLabel), inline.text)
        }
        gtk_widget_set_visible(inlinePlaceholder, inline == nil ? 0 : 1)

        let canRevertAny = model.isEditable && !model.isBusy
        for row in boundRows.values {
            guard let item = row.item else { continue }
            row.setCanRevert(canRevertAny && model.isCurrent(item.entry))
        }
    }

    /// Selects the row of `selectedPath` again after a splice took it away;
    /// unchanged rows keep their selection on their own.
    private func restoreSelection() {
        guard let selectedPath else { return }
        let current = ListView.selectedPositions(of: fileList).first.map { fileStore[$0].path }
        guard current != selectedPath else { return }
        if let index = fileStore.elements.firstIndex(where: { $0.path == selectedPath }) {
            ListView.select(fileList, position: UInt32(index))
        }
    }

    func canRevert(_ entry: GitCompareModel.Entry) -> Bool {
        model.isEditable && !model.isBusy && model.target != nil && model.isCurrent(entry)
    }

    // MARK: - Work that follows the comparison

    /// When the set of changed files or the target moved: the counts, the
    /// globs and the search are for the old one, so each is run again.
    private func noteComparisonChanges() {
        let entries = model.entries
        let oid = model.target?.oid
        guard entries != lastEntries || oid != lastTargetOID else { return }
        let entriesChanged = entries != lastEntries
        lastEntries = entries
        lastTargetOID = oid
        startCounts()
        if entriesChanged {
            startGlobs()
            startSearch()
        }
    }

    private func startCounts() {
        countsCancellation?.cancel()
        countsSerial += 1
        let serial = countsSerial
        guard let oid = model.target?.oid, !model.entries.isEmpty, model.isRepo else {
            counts = [:]
            return
        }
        let cancellation = CompareCancellation()
        countsCancellation = cancellation
        let root = model.repoDirectory
        let untracked = model.entries.filter(\.isUntracked).map(\.path)
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                CompareLineCountLoader.load(against: oid, untracked: untracked, in: root, cancellation: cancellation)
            }.value
            guard let self, !self.isClosed, self.countsSerial == serial, self.model.repoDirectory == root else { return }
            self.counts = loaded
            // A new serial makes the list key differ, so the rows rebind.
            self.countsSerial += 1
            self.render()
        }
    }

    /// Runs the include/exclude fields over the changed paths, off the main
    /// thread and under `CompareFilterLimits.globSeconds`.
    private func startGlobs() {
        globCancellation?.cancel()
        globSerial += 1
        let serial = globSerial
        let globs = CompareGlobFilter(include: filter.include, exclude: filter.exclude)
        guard !globs.isEmpty else {
            globPassing = nil
            globError = nil
            return
        }
        let cancellation = CompareCancellation()
        globCancellation = cancellation
        let paths = model.entries.map(\.path)
        let seconds = globSeconds
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                globs.passing(paths, deadline: CompareFilterLimits.deadline(after: seconds), cancellation: cancellation)
            }.value
            guard let self, !self.isClosed, self.globSerial == serial else { return }
            switch result {
            case .success(let passing):
                self.globPassing = passing
                self.globError = nil
            case .failure(.timedOut):
                // Not applied rather than half applied.
                self.globPassing = nil
                self.globError = CompareText.globTooSlow
            case .failure(.cancelled):
                return
            }
            self.render()
        }
    }

    /// Runs the content search, as `GitCompareModel.applySearch` would but
    /// under `CompareFilterLimits.searchSeconds`.
    private func startSearch() {
        searchCancellation?.cancel()
        searchSerial += 1
        let serial = searchSerial
        guard filter.hasQuery else {
            // A filter with no query clears any previous result rather than
            // leaving a stale one narrowing the list.
            searchMatches = nil
            searchError = nil
            isSearching = false
            return
        }
        switch CompareFilterCompiler.search(filter) {
        case .none:
            searchMatches = nil
            searchError = nil
            isSearching = false
        case .invalid(let message):
            // The previous matches stay: a half-typed expression should not
            // empty the list on its way to a valid one.
            searchError = message
            isSearching = false
        case .matcher(let expression):
            searchError = nil
            isSearching = true
            let cancellation = CompareCancellation()
            searchCancellation = cancellation
            let root = model.repoDirectory
            let paths = model.entries.map(\.path)
            let matcher = expression
            let seconds = searchSeconds
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    CompareContentSearch.matching(
                        matcher, paths: paths, in: root,
                        deadline: CompareFilterLimits.deadline(after: seconds),
                        cancellation: cancellation
                    )
                }.value
                guard let self, !self.isClosed, self.searchSerial == serial else { return }
                self.isSearching = false
                switch result {
                case .success(let matches):
                    self.searchMatches = matches
                case .failure(.timedOut):
                    self.searchError = CompareText.searchTooSlow
                case .failure(.cancelled):
                    break
                }
                self.render()
            }
        }
    }

    // MARK: - The filter

    /// Replaces the filter, as the fields do, and runs what it changed: the
    /// search for the query and its options, the globs for the two fields.
    func setFilter(_ new: CompareFilter) {
        let old = filter
        guard new != old else { return }
        filter = new
        syncFilterWidgets()
        if new.query != old.query || new.matchCase != old.matchCase || new.wholeWord != old.wholeWord || new.useRegex != old.useRegex {
            startSearch()
        }
        if new.include != old.include || new.exclude != old.exclude {
            startGlobs()
        }
        render()
    }

    func setShowFilter(_ show: Bool) {
        guard show != showFilter else { return }
        showFilter = show
        // Hiding the fields drops what they held, as on macOS.
        if !show { setFilter(CompareFilter()) }
        render()
        if show { gtk_widget_grab_focus(searchEntry) }
    }

    /// Shows `filter` in the fields, without the fields' own signals taking
    /// it for typing.
    private func syncFilterWidgets() {
        let wasApplying = isApplying
        isApplying = true
        defer { isApplying = wasApplying }
        for (entry, text) in [(searchEntry, filter.query), (includeEntry, filter.include), (excludeEntry, filter.exclude)] {
            let editable = terminal_gtk_editable(entry)
            if (gtk_editable_get_text(editable).map { String(cString: $0) } ?? "") != text {
                gtk_editable_set_text(editable, text)
            }
        }
        for (button, isOn) in [(matchCaseButton, filter.matchCase), (wholeWordButton, filter.wholeWord), (regexButton, filter.useRegex)] {
            let toggle = terminal_gtk_toggle_button(button)
            if (gtk_toggle_button_get_active(toggle) != 0) != isOn { gtk_toggle_button_set_active(toggle, isOn ? 1 : 0) }
        }
    }

    /// The globs follow typing after a pause, as the search entry's own
    /// `search-changed` does, so each keystroke does not start a run.
    private func globFieldsChanged() {
        globDebounce?.cancel()
        globDebounce = GLibTimeout.once(after: 150) { [weak self] in
            self?.globDebounce = nil
            self?.applyGlobFields()
        }
    }

    private func applyGlobFields() {
        var new = filter
        new.include = Self.text(of: includeEntry)
        new.exclude = Self.text(of: excludeEntry)
        setFilter(new)
    }

    /// Applies typing still waiting on its pause, so going off screen does
    /// not leave the fields and the list disagreeing.
    private func flushGlobDebounce() {
        guard globDebounce != nil else { return }
        globDebounce?.cancel()
        globDebounce = nil
        applyGlobFields()
    }

    private static func text(of entry: UnsafeMutablePointer<GtkWidget>) -> String {
        gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? ""
    }

    // MARK: - The picker

    var pickerChoices: [CompareTargetChoice] {
        CompareChoices.choices(
            query: pickerQuery, localBranches: model.localBranches, remoteBranches: model.remoteBranches,
            recentCommits: recentCommits
        )
    }

    /// The commits the picker offers: the model's, once it has any, else the
    /// panel's own read of the same log (see `CompareRecentCommits`).
    var recentCommits: [CompareCommit] {
        model.recentCommits.isEmpty ? loadedCommits : model.recentCommits.map(CompareCommit.init)
    }

    /// Reads the recent commits for the picker, off the main thread. Run as
    /// the picker opens, so the list is as new as the moment it is looked at.
    private func loadRecentCommits() {
        guard model.isRepo, model.recentCommits.isEmpty else { return }
        commitsSerial += 1
        let serial = commitsSerial
        let root = model.repoDirectory
        Task { [weak self] in
            let commits = await Task.detached(priority: .userInitiated) { CompareRecentCommits.load(in: root) }.value
            guard let self, !self.isClosed, self.commitsSerial == serial, self.model.repoDirectory == root else { return }
            self.loadedCommits = commits
            if self.isPicking { self.renderChoices() }
        }
    }

    func openPicker() {
        guard model.isRepo, !model.isBusy else { return }
        pickerQuery = ""
        isPicking = true
        let wasApplying = isApplying
        isApplying = true
        gtk_editable_set_text(terminal_gtk_editable(pickerEntry), "")
        isApplying = wasApplying
        loadRecentCommits()
        render()
        gtk_widget_grab_focus(pickerEntry)
    }

    func closePicker() {
        guard isPicking else { return }
        isPicking = false
        pickerQuery = ""
        let wasApplying = isApplying
        isApplying = true
        gtk_editable_set_text(terminal_gtk_editable(pickerEntry), "")
        isApplying = wasApplying
        if !isApplying { render() }
    }

    func setPickerQuery(_ query: String) {
        guard query != pickerQuery else { return }
        pickerQuery = query
        let wasApplying = isApplying
        isApplying = true
        if Self.text(of: pickerEntry) != query { gtk_editable_set_text(terminal_gtk_editable(pickerEntry), query) }
        isApplying = wasApplying
        renderChoices()
    }

    private func renderChoices() {
        let target = model.target
        let items = pickerChoices.map { CompareChoiceItem(choice: $0, isCurrent: CompareChoices.isCurrent($0, target: target)) }
        choiceStore.update(items, id: \.id, isUnchanged: { $0.isSame(as: $1) })
        gtk_widget_set_visible(pickerEmpty, items.isEmpty ? 1 : 0)
    }

    /// Points the comparison at `choice` and goes back to the list.
    func choose(_ choice: CompareTargetChoice) {
        let request = CompareChoices.request(
            for: choice, localBranches: model.localBranches, remoteBranches: model.remoteBranches
        )
        switch CompareChoices.problem(withTypedRevision: request.revision) {
        case .leadingDash?:
            model.lastError = CompareText.leadingDash
        case .controlCharacter?:
            model.lastError = CompareText.controlCharacter
        case nil:
            model.setTarget(request.revision, kind: request.kind)
        }
        closePicker()
    }

    /// Return in the search field: the first choice, as on macOS.
    private func chooseFirst() {
        guard let first = pickerChoices.first else { return }
        choose(first)
    }

    // MARK: - Header actions

    func clearTarget() {
        guard !model.isBusy else { return }
        model.clearTarget()
        showFilter = false
        setFilter(CompareFilter())
        render()
    }

    func setListCollapsed(_ collapsed: Bool) {
        guard collapsed != listCollapsed else { return }
        listCollapsed = collapsed
        render()
    }

    // MARK: - Row actions

    /// A row was activated (a click, Return): its comparison, or the file
    /// itself where the app cannot show comparisons yet.
    func activate(_ entry: GitCompareModel.Entry) {
        if !openComparison(entry) { openFile(entry, placement: .tab) }
    }

    @discardableResult
    func openComparison(_ entry: GitCompareModel.Entry) -> Bool {
        guard let target = model.target, model.isCurrent(entry) else { return false }
        return services.openComparison(PanelComparison(
            repository: model.repoDirectory, path: entry.path, origPath: entry.origPath,
            sides: .revision(oid: target.oid, name: target.name)
        ))
    }

    @discardableResult
    func openFile(_ entry: GitCompareModel.Entry, placement: PanelFilePlacement) -> Bool {
        guard model.isCurrent(entry), !entry.isDeletion else { return false }
        return services.openFile(model.file(for: entry), placement: placement)
    }

    /// Asks before reverting `entry`, then reverts it — unless the file
    /// changed while the question was up, which the model checks against
    /// the fingerprint taken now, or the comparison moved under it.
    func requestRevert(_ entry: GitCompareModel.Entry) {
        guard !isConfirmingRevert, canRevert(entry), let target = model.target else { return }
        let fingerprint = model.fingerprint(for: entry)
        isConfirmingRevert = true
        // The question names every path the revert writes — a rename's old
        // name too — each as it really reads: a newline or a bidirectional
        // override in a name could otherwise make it name another file. The
        // title's template has nothing to sanitize but the names in it.
        let paths = (entry.status == "R" ? entry.origPath.map { [$0] } ?? [] : []) + [entry.path]
        let confirmation = PanelConfirmation(
            title: UntrustedText.singleLine(CompareText.revertTitle(for: entry, target: target)),
            body: paths.map(UntrustedText.singleLine).joined(separator: " \u{2192} "),
            confirmLabel: CompareText.revertAction(for: entry)
        )
        Task { [weak self, services] in
            let confirmed = await services.confirm(confirmation)
            guard let self, !self.isClosed else { return }
            self.isConfirmingRevert = false
            guard confirmed else { return }
            // The model refuses a row from another repository itself
            // (`isCurrent`), and a file that changed (the fingerprint). What
            // it cannot know is that the user agreed to a different target:
            // macOS's sheet is modal over the panel, the question here need
            // not be.
            guard let current = self.model.target, current.name == target.name, current.tracksTip == target.tracksTip
            else {
                self.model.lastError = CompareText.targetChangedDuringConfirmation
                return
            }
            // The answer is bound to the commit the panel was showing, even
            // for a branch that follows its tip: a fetch that moves the
            // branch while the question is up would otherwise restore from a
            // commit the user never saw — or trash the file, if that commit
            // removed it.
            guard Self.confirmationStillHolds(shown: target, current: current) else {
                self.model.lastError = CompareText.targetMovedDuringConfirmation(target.name)
                return
            }
            self.model.revert(entry, confirmedAs: fingerprint)
        }
    }

    /// Whether a revert confirmed against `shown` may run against `current`:
    /// the same target, at the same commit.
    nonisolated static func confirmationStillHolds(
        shown: GitCompareModel.Target, current: GitCompareModel.Target
    ) -> Bool {
        current.name == shown.name && current.tracksTip == shown.tracksTip && current.oid == shown.oid
    }

    // MARK: - Context menu

    /// The row's menu, macOS's: open three ways; revert; reveal and copy.
    @discardableResult
    func showMenu(
        for entry: GitCompareModel.Entry, at point: (x: Double, y: Double), in anchor: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget>? {
        guard gtk_widget_get_mapped(anchor) != 0 else { return nil }
        menuTargetPath = entry.path
        actions.refresh()
        let model = Menus.make(menuItems(for: entry))
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }
        let popover = Menus.popover(model, at: point, in: anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // After the chosen item has run: GTK closes the menu first and
            // activates the item next, in the same turn.
            GLibTimeout.once(after: 0) { [weak self] in
                self?.menuTargetPath = nil
                self?.actions.refresh()
            }
        }
        return popover
    }

    func menuItems(for entry: GitCompareModel.Entry) -> [MenuItem] {
        let p = Self.actionPrefix
        var sections: [MenuItem] = [
            .section([
                .action(CompareText.openComparison, "\(p).open-comparison"),
                .action(CompareText.openFile, "\(p).open-file"),
                .action(CompareText.openToSide, "\(p).open-side"),
            ]),
        ]
        // A remote comparison is read, not reverted: what a revert reaches
        // for — the Trash, for a file the target does not have — is this
        // machine's.
        if model.isEditable {
            sections.append(.section([.action(CompareText.revertMenu, "\(p).revert")]))
        }
        var copy: [MenuItem] = []
        // Left out for a remote row: the path names a file on the other
        // machine, and the file manager would show whatever sits at the same
        // path here.
        if model.isEditable { copy.append(.action(CompareText.reveal, "\(p).reveal")) }
        copy.append(.action(CompareText.copyPath, "\(p).copy-path"))
        if model.remoteHost != nil { copy.append(.action(CompareText.copyPathWithHost, "\(p).copy-path-host")) }
        copy.append(.action(CompareText.copyRelativePath, "\(p).copy-relative-path"))
        sections.append(.section(copy))
        return sections
    }

    /// The entry the row actions apply to: the menu's row, else the selected
    /// one, while it is still in the comparison.
    var actionEntry: GitCompareModel.Entry? {
        guard let path = menuTargetPath ?? selectedPath else { return nil }
        return model.entries.first { $0.path == path }
    }

    private func installActions() {
        func entryAction(
            _ name: String, enabled: @escaping @MainActor (ComparePanel, GitCompareModel.Entry) -> Bool = { _, _ in true },
            _ run: @escaping @MainActor (ComparePanel, GitCompareModel.Entry) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name,
                isEnabled: { [weak self] in
                    guard let self, let entry = actionEntry else { return false }
                    return enabled(self, entry)
                },
                run: { [weak self] in
                    guard let self, let entry = actionEntry else { return }
                    run(self, entry)
                }
            )
        }
        let commands = [
            entryAction("open-comparison", enabled: { panel, _ in panel.services.canOpenComparisons && panel.model.target != nil }) {
                $0.openComparison($1)
            },
            entryAction("open-file", enabled: { panel, entry in panel.services.canOpenFiles && !entry.isDeletion }) {
                $0.openFile($1, placement: .tab)
            },
            entryAction("open-side", enabled: { panel, entry in panel.services.canOpenFiles && !entry.isDeletion }) {
                $0.openFile($1, placement: .side)
            },
            entryAction("revert", enabled: { panel, entry in panel.canRevert(entry) && !panel.isConfirmingRevert }) {
                $0.requestRevert($1)
            },
            entryAction("reveal", enabled: { panel, entry in
                panel.services.canReveal && panel.model.isEditable && !entry.isDeletion
            }) {
                guard let file = $0.model.file(for: $1).localFile else { return }
                $0.services.reveal(file)
            },
            entryAction("copy-path") { $0.copy($0.model.absolutePath(for: $1)) },
            entryAction("copy-path-host", enabled: { panel, _ in panel.model.remoteHost != nil }) {
                guard let host = $0.model.remoteHost else { return }
                $0.copy("\(host):\($0.model.absolutePath(for: $1))")
            },
            entryAction("copy-relative-path") { $0.copy($1.path) },
        ]
        actions = ActionTable.installLocal(commands, on: widget, prefix: Self.actionPrefix)
    }

    private func copy(_ text: String) {
        let clipboard = gdk_display_get_clipboard(gtk_widget_get_display(widget))
        gdk_clipboard_set_text(clipboard, text)
    }

    // MARK: - Signals

    private func connectSignals(dismiss: UnsafeMutablePointer<GtkWidget>) {
        GObjectSignal.connect(titleButton, "clicked") { [weak self] in self?.openPicker() }
        GObjectSignal.connect(promptButton, "clicked") { [weak self] in self?.openPicker() }
        GObjectSignal.connect(cancelPickerButton, "clicked") { [weak self] in self?.closePicker() }
        GObjectSignal.connect(refreshButton, "clicked") { [weak self] in self?.model.refresh() }
        GObjectSignal.connect(clearButton, "clicked") { [weak self] in self?.clearTarget() }
        GObjectSignal.connect(dismiss, "clicked") { [weak self] in self?.model.lastError = nil }
        GObjectSignal.connect(sectionButton, "clicked") { [weak self] in
            guard let self else { return }
            setListCollapsed(!listCollapsed)
        }
        let filterToggle = terminal_gtk_toggle_button(filterButton)
        GObjectSignal.connect(filterButton, "toggled") { [weak self] in
            guard let self, !isApplying else { return }
            setShowFilter(gtk_toggle_button_get_active(filterToggle) != 0)
        }

        // The picker's field: typing filters, Return takes the first choice,
        // Down moves into the list, Escape backs out.
        GObjectSignal.connect(pickerEntry, "changed") { [weak self] in
            guard let self, !isApplying else { return }
            setPickerQuery(Self.text(of: pickerEntry))
        }
        GObjectSignal.connect(pickerEntry, "activate") { [weak self] in self?.chooseFirst() }
        GObjectSignal.connect(pickerEntry, "stop-search") { [weak self] in self?.closePicker() }
        let pickerKeys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(pickerKeys) { [weak self] keyval, _, _ in
            guard let self, keyval == UInt32(GDK_KEY_Down) || keyval == UInt32(GDK_KEY_KP_Down), choiceStore.count > 0
            else { return false }
            ListView.select(pickerList, position: 0)
            gtk_widget_grab_focus(pickerList)
            return true
        }
        gtk_widget_add_controller(pickerEntry, pickerKeys)
        // Escape in the list backs out too.
        let listKeys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(listKeys) { [weak self] keyval, _, _ in
            guard let self, keyval == UInt32(GDK_KEY_Escape) else { return false }
            closePicker()
            return true
        }
        gtk_widget_add_controller(pickerList, listKeys)

        // The filter's fields. The search entry reports after its own short
        // pause (`search-changed`); the globs wait the same pause.
        GObjectSignal.connect(searchEntry, "search-changed") { [weak self] in
            guard let self, !isApplying else { return }
            var new = filter
            new.query = Self.text(of: searchEntry)
            setFilter(new)
        }
        GObjectSignal.connect(searchEntry, "stop-search") { [weak self] in
            guard let self else { return }
            if filter.query.isEmpty {
                setShowFilter(false)
            } else {
                var new = filter
                new.query = ""
                setFilter(new)
            }
        }
        for entry in [includeEntry, excludeEntry] {
            GObjectSignal.connect(entry, "changed") { [weak self] in
                guard let self, !isApplying else { return }
                globFieldsChanged()
            }
            GObjectSignal.connect(entry, "activate") { [weak self] in self?.flushGlobDebounce() }
        }
        for (button, option) in [(matchCaseButton, \CompareFilter.matchCase), (wholeWordButton, \.wholeWord), (regexButton, \.useRegex)] {
            let toggle = terminal_gtk_toggle_button(button)
            GObjectSignal.connect(button, "toggled") { [weak self] in
                guard let self, !isApplying else { return }
                var new = filter
                new[keyPath: option] = gtk_toggle_button_get_active(toggle) != 0
                setFilter(new)
            }
        }

        // The file list: the selection is remembered by path, so a refresh
        // that re-splices the row selects it again; the menu key opens the
        // selected row's menu, so revert and the copy actions are reachable
        // without a pointer.
        ListView.onSelectionChanged(fileList) { [weak self] in
            guard let self, !isApplying else { return }
            if let position = ListView.selectedPositions(of: fileList).first, Int(position) < fileStore.count {
                selectedPath = fileStore[position].path
            }
        }
        let fileKeys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(fileKeys) { [weak self] keyval, _, state in
            guard let self else { return false }
            let isMenuKey = keyval == UInt32(GDK_KEY_Menu)
                || (keyval == UInt32(GDK_KEY_F10) && state.rawValue & GDK_SHIFT_MASK.rawValue != 0)
            guard isMenuKey, let entry = actionEntry else { return false }
            showMenuForSelection(entry)
            return true
        }
        gtk_widget_add_controller(fileList, fileKeys)
    }

    /// The menu of the selected row, from the keyboard: anchored at that row
    /// when it is on screen, else at the list's top.
    private func showMenuForSelection(_ entry: GitCompareModel.Entry) {
        if let row = boundRows.values.first(where: { $0.item?.path == entry.path }), gtk_widget_get_mapped(row.root) != 0 {
            showMenu(for: entry, at: (12, Double(gtk_widget_get_height(row.root)) / 2), in: row.root)
        } else {
            showMenu(for: entry, at: (12, 12), in: fileList)
        }
    }
}

/// The panel, weakly, for closures made before the panel itself exists —
/// the list factories' — and for the rows, which must not keep it alive.
final class ComparePanelRef {
    weak var panel: ComparePanel?
}
