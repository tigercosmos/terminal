//
//  GitPanel.swift
//  TerminalLinux
//
//  Ported from terminal/RightSidebarView.swift (`GitPanel`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore
import WorkspaceModel

/// The right sidebar's Git panel: the repository the focused terminal is
/// in, what changed in it, and the source-control actions on it.
///
/// It draws TerminalCore's `GitStatusModel` and asks it to act; every Git
/// invocation is the model's, through `GitCommand` — argv only, never a
/// shell, `--` before paths, `GIT_TERMINAL_PROMPT=0`, the repository's
/// fsmonitor off, and its hooks only for the actions the user asked for.
/// Fetch, pull, push and the rest run on a worker, so the window never waits
/// on them; the control that started one spins until it finishes. A remote
/// that wants credentials fails at once with Git's own message in the
/// failure banner (`terminal prompts disabled`), rather than waiting on a
/// prompt no one can see. macOS offers no way to cancel a running
/// operation, and neither does this: the model has none. Quitting never
/// waits for one — the worker is not joined, and a Git still running when
/// the app exits finishes on its own.
///
/// What it shows, top to bottom, as macOS lays it out:
/// - the header (`GitHeader`): branch menu, Filter, Refresh, the actions menu;
/// - a failed operation (`GitFailureBanner`), with Git's output;
/// - then either the repository — tracking bar, merge/rebase banner, the
///   commit box (or, for another machine's repository, a read-only notice),
///   the filter field and the change list — or why there is none.
///
/// Ownership: `widget` owns the panel (`Ownership.attach`, as `ShellView`
/// asks; the host attaches it again on registering, which replaces that
/// attachment). The panel holds the model, the services and its subviews
/// strongly and its widgets as plain pointers; every closure captures it
/// weakly. The model outlives nothing: its workers hold it weakly.
///
/// Threading: main actor.
public final class GitPanel: Panel {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let kind: RightPanel = .git
    public var title: String { PanelKind.title(of: .git) }
    public var iconName: String { PanelKind.iconName(of: .git) }

    /// False: nothing outside the panel reads the model yet. Set it when
    /// something does — the bottom toolbar's branch and counts, which macOS
    /// keeps current with the sidebar closed — and the host will keep the
    /// model following while the panel is hidden.
    public var followsWhileHidden = false

    /// Only a repository on another machine is polled: a local one has the
    /// command-finished and window-activated events to refresh on, and a
    /// terminal inside ssh finishes no local commands (macOS's
    /// `pollsSelectedPanel`). The model itself re-reads at most every 5 s.
    public var wantsPeriodicRefresh: Bool { location?.remote != nil }

    /// The repository state this panel draws, for whatever else wants it
    /// (the file tree's badges, a bottom toolbar). Owned by the panel.
    public let model: GitStatusModel
    public let services: PanelServices

    /// Puts text on the clipboard: the copy actions. The default uses the
    /// panel's display's clipboard; tests replace it so no check touches
    /// one.
    public var copyToClipboard: @MainActor (String) -> Void
    /// Asks for a new branch's name, nil to cancel. The default is
    /// `GitBranchPrompt` over the panel's window; tests replace it, since a
    /// check never puts a dialog on a display.
    public var requestBranchName: @MainActor () async -> String?
    /// Called when an operation the panel started has finished, successful
    /// or not, so other views can re-read what it may have changed — the app
    /// sets it to `panelHost.refresh()`, which refreshes the file tree's
    /// badges. The panel ignores the `.requested` refresh that call sends
    /// back to it.
    public var onRepositoryChanged: (@MainActor () -> Void)?

    // MARK: Views

    let picker = GitBranchPicker()
    let header: GitHeader
    let failureBanner = GitFailureBanner()
    let trackingBar = GitTrackingBar()
    let operationBanner = GitOperationBanner()
    let commitBox = GitCommitBox()
    let readOnlyNotice = GitReadOnlyNotice()
    let filterRevealer: UnsafeMutablePointer<GtkWidget>
    let filterEntry: UnsafeMutablePointer<GtkWidget>
    let store = ListStore<GitRowItem>()
    private(set) var list: UnsafeMutablePointer<GtkWidget>!
    let pages: UnsafeMutablePointer<GtkWidget>
    let findingLabel: UnsafeMutablePointer<GtkWidget>
    let failureTitle: UnsafeMutablePointer<GtkWidget>
    let failureMessage: UnsafeMutablePointer<GtkWidget>
    let retryButton: UnsafeMutablePointer<GtkWidget>
    let emptyTitle: UnsafeMutablePointer<GtkWidget>
    let emptyDetail: UnsafeMutablePointer<GtkWidget>
    let initializeButton: UnsafeMutablePointer<GtkWidget>

    /// The page names of `pages`.
    enum Page: String {
        case finding, failure, empty, repository
    }

    // MARK: State

    private(set) var location: PanelLocation?
    private(set) var isActive = false
    private(set) var isClosed = false

    /// The panel's own state for the repository on screen — macOS's
    /// `@State` drafts, reset when the repository changes.
    var listState = GitListState()
    var isFilterShown = false
    /// Which control started the running operation; nil once it ends.
    var operationTrigger: GitOperationTrigger?

    /// The row a context menu was opened on; the row actions act on it.
    var menuTarget: GitRowItem?
    var actions: ActionTable!
    /// `git-remote.publish-to`, which takes a remote's name.
    var publishAction: OpaquePointer!
    var moreMenuShape: GitMoreMenuShape?
    /// The repository the branch list, and the actions menu with its
    /// remotes, were last opened for (`GitStatusModel.repositoryIdentity`):
    /// every choice from either — a branch, Create New Branch…, Fetch,
    /// Pull, Push, Publish, Sync, Stash, Pop Stash — is refused once the
    /// model has moved to another, and nil while neither has been opened
    /// since it last moved (`closeRepositoryMenus`).
    var branchListRepository: String?
    var moreMenuRepository: String?

    private var lastIdentity = ""
    private var lastRootPath = ""
    /// Moves with every change of directory: a discard confirmed after the
    /// terminal moved is dropped, as macOS dismisses the dialog.
    private(set) var discardGeneration: UInt = 0
    /// Set from the moment a discard is asked for until its question is
    /// answered: one destructive question at a time, as Compare's
    /// `isConfirmingRevert`. macOS's sheet is modal; this question need not
    /// be, and two open at once would act on two different snapshots.
    private(set) var isConfirmingDiscard = false
    /// Set while Discard All takes its fingerprints, off the main thread;
    /// its button spins meanwhile.
    private(set) var isPreparingDiscardAll = false
    /// How long a discard may spend preparing — fingerprinting its files and
    /// reading their index entries — before it gives up and asks nothing: a
    /// `stat` and a read per changed file are quick on a local disk and can
    /// hang on a mount that stopped answering. Giving up discards nothing,
    /// so it is always safe.
    static let discardAllPreparationTimeout: TimeInterval = 30
    private var lastFinishedOperationID: UUID?
    /// Set while `onRepositoryChanged` runs, so the refresh it causes is
    /// not answered with a second one.
    private var isNotifying = false
    private var isRendering = false
    private var boundRows: [ObjectIdentifier: WeakRow] = [:]

    /// `model` defaults to a new one; pass one to share it with another view.
    public init(services: PanelServices, model: GitStatusModel? = nil) {
        self.services = services
        self.model = model ?? GitStatusModel()
        GitStyle.sheet.installOnce()
        header = GitHeader(picker: picker)

        filterEntry = gtk_search_entry_new()!
        Widgets.setProperty(filterEntry, "placeholder-text", GitText.filterPlaceholder)
        Widgets.setAccessibleLabel(filterEntry, GitText.filterChangedFiles)
        gtk_widget_set_margin_start(filterEntry, 10)
        gtk_widget_set_margin_end(filterEntry, 10)
        gtk_widget_set_margin_bottom(filterEntry, 4)
        filterRevealer = gtk_revealer_new()!
        gtk_revealer_set_child(terminal_gtk_revealer(filterRevealer), filterEntry)

        // Why there is nothing to show: finding, failed, not a repository.
        findingLabel = Widgets.label(GitText.finding, classes: [CSSClass.dimLabel], xalign: 0.5)
        let finding = Self.emptyPage(icon: "view-refresh-symbolic", [findingLabel])

        failureTitle = Widgets.label(GitText.statusUnavailable, classes: [CSSClass.heading], xalign: 0.5)
        failureMessage = gtk_label_new("")!
        let messageLabel = terminal_gtk_label(failureMessage)
        gtk_label_set_wrap(messageLabel, 1)
        gtk_label_set_wrap_mode(messageLabel, PANGO_WRAP_WORD_CHAR)
        gtk_label_set_lines(messageLabel, 5)
        gtk_label_set_ellipsize(messageLabel, PANGO_ELLIPSIZE_END)
        gtk_label_set_justify(messageLabel, GTK_JUSTIFY_CENTER)
        gtk_label_set_selectable(messageLabel, 1)
        Widgets.addClasses(failureMessage, [GitStyle.output, CSSClass.dimLabel])
        retryButton = gtk_button_new_with_label(GitText.retry)!
        gtk_widget_set_halign(retryButton, GTK_ALIGN_CENTER)
        let failure = Self.emptyPage(icon: "dialog-warning-symbolic", [failureTitle, failureMessage, retryButton])

        emptyTitle = Widgets.label(GitText.noRepository, classes: [CSSClass.heading], xalign: 0.5)
        emptyDetail = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption], xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(emptyDetail), GTK_JUSTIFY_CENTER)
        initializeButton = gtk_button_new_with_label(GitText.initializeRepository)!
        Widgets.addClasses(initializeButton, [CSSClass.suggestedAction])
        gtk_widget_set_halign(initializeButton, GTK_ALIGN_CENTER)
        let empty = Self.emptyPage(icon: "emblem-shared-symbolic", [emptyTitle, emptyDetail, initializeButton])

        pages = gtk_stack_new()!
        gtk_widget_set_vexpand(pages, 1)

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [header.widget, failureBanner.widget, pages],
                             classes: [GitStyle.panel])
        Widgets.setAccessibleLabel(widget, PanelKind.title(of: .git))

        copyToClipboard = { _ in }
        requestBranchName = { nil }
        copyToClipboard = { [weak self] text in
            guard let self, let clipboard = gtk_widget_get_clipboard(widget) else { return }
            gdk_clipboard_set_text(clipboard, text)
        }
        requestBranchName = { [weak self] in
            guard let self else { return nil }
            var parent: UnsafeMutablePointer<GtkWindow>?
            if let root = gtk_widget_get_root(widget) { parent = terminal_gtk_window(UnsafeMutableRawPointer(root)) }
            return await GitBranchPrompt.ask(parent: parent)
        }

        let repository = makeRepositoryPage()
        let stack = terminal_gtk_stack(pages)
        gtk_stack_add_named(stack, finding, Page.finding.rawValue)
        gtk_stack_add_named(stack, failure, Page.failure.rawValue)
        gtk_stack_add_named(stack, empty, Page.empty.rawValue)
        gtk_stack_add_named(stack, repository, Page.repository.rawValue)

        Ownership.attach(self, to: widget)
        installActions()
        connectSignals()
        self.model.observe(owner: widget) { [weak self] in self?.render() }
    }

    private static func emptyPage(icon: String, _ children: [UnsafeMutablePointer<GtkWidget>]) -> UnsafeMutablePointer<GtkWidget> {
        let image = gtk_image_new_from_icon_name(icon)!
        let page = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [image] + children, classes: [GitStyle.empty])
        gtk_widget_set_valign(page, GTK_ALIGN_CENTER)
        return page
    }

    private func makeRepositoryPage() -> UnsafeMutablePointer<GtkWidget> {
        list = ListView.make(
            // One click activates a row, as macOS's row buttons act on one;
            // GTK's default wants two. Return activates the focused row.
            store, selection: .single, singleClickActivate: true,
            setup: { [weak self] in
                let row = GitRowView()
                row.panel = self
                return row
            },
            root: { $0.root },
            bind: { [weak self] row, item in
                guard let self else { return }
                row.panel = self
                row.bind(item, ambient: ambient)
                boundRows[ObjectIdentifier(row)] = WeakRow(row)
            },
            unbind: { [weak self] row, _ in
                row.unbind()
                self?.boundRows[ObjectIdentifier(row)] = nil
            },
            activate: { [weak self] item in self?.activate(item) }
        )
        Widgets.addClasses(list, [GitStyle.list])
        Widgets.setAccessibleLabel(list, PanelKind.title(of: .git))
        let scrolled = Widgets.scrolled(list)
        gtk_widget_set_vexpand(scrolled, 1)
        return Widgets.box(GTK_ORIENTATION_VERTICAL, [
            trackingBar.widget, operationBanner.widget, commitBox.widget, readOnlyNotice.widget,
            filterRevealer, scrolled,
        ])
    }

    private func connectSignals() {
        header.onRefresh = { [weak self] in self?.model.refresh() }
        header.onFilterToggled = { [weak self] shown in self?.setFilterShown(shown) }
        picker.onOpen = { [weak self] in
            guard let self else { return }
            branchListRepository = model.repositoryIdentity
            picker.load(branches: model.branches, current: model.branch, isBusy: model.isBusy)
        }
        picker.onSwitch = { [weak self] branch in self?.switchBranch(to: branch) }
        picker.onCreate = { [weak self] in self?.createBranch() }
        failureBanner.onDismiss = { [weak self] in self?.model.dismissOperation() }
        commitBox.onMessageChanged = { [weak self] in self?.messageChanged() }
        commitBox.onCommitKey = { [weak self] in self?.performCommit(includeAll: false, amend: false, trigger: .primaryAction) }
        commitBox.onSync = { [weak self] in self?.perform(.syncButton) { $0.syncChanges() } }
        GObjectSignal.connect(retryButton, "clicked") { [weak self] in self?.model.refresh() }
        GObjectSignal.connect(initializeButton, "clicked") { [weak self] in
            self?.perform(.initializeRepository) { $0.initializeRepository() }
        }
        GObjectSignal.connect(filterEntry, "search-changed") { [weak self] in
            guard let self else { return }
            listState.filter = String(cString: gtk_editable_get_text(terminal_gtk_editable(filterEntry)))
            render()
        }
        // Escape in the field closes it, clearing the filter, as the toggle does.
        GObjectSignal.connect(filterEntry, "stop-search") { [weak self] in self?.setFilterShown(false) }

        // The list's keyboard menu: Menu or Shift+F10 opens the focused
        // row's menu, which holds every action its buttons offer.
        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            guard let self else { return false }
            let shift = state.rawValue & GDK_SHIFT_MASK.rawValue != 0
            guard Int32(keyval) == GDK_KEY_Menu || (Int32(keyval) == GDK_KEY_F10 && shift) else { return false }
            return showMenuForSelection()
        }
        gtk_widget_add_controller(list, keys)
    }

    // MARK: - Panel

    public func follow(_ location: PanelLocation?) {
        guard !isClosed else { return }
        self.location = location
        if isActive || followsWhileHidden { sync() }
    }

    public func setActive(_ isActive: Bool) {
        guard !isClosed, isActive != self.isActive else { return }
        self.isActive = isActive
        // Whatever happened while the panel was off screen is worth a look.
        if isActive { sync() }
    }

    public func refresh(_ reason: PanelRefreshReason) {
        guard !isClosed else { return }
        if reason == .requested, isNotifying { return }
        sync(polling: reason == .periodic)
    }

    public func workspaceWillClose() {
        guard !isClosed else { return }
        isClosed = true
        isActive = false
        menuTarget = nil
    }

    /// Points the model at the followed root, or at nothing. The model
    /// re-reads even when the root has not moved, which is what a refresh
    /// is; on a poll it re-reads only a remote snapshot gone stale.
    func sync(polling: Bool = false) {
        model.sync(root: location?.root ?? .local(""), polling: polling)
    }

    // MARK: - Rendering

    var ambient: GitRowAmbient {
        if isPreparingDiscardAll {
            return GitRowAmbient(isBusy: true, isEditable: model.isEditable, loading: .discardAll)
        }
        return GitRowAmbient(isBusy: model.isBusy, isEditable: model.isEditable, loading: model.isBusy ? operationTrigger : nil)
    }

    /// Pushes the model and the panel's state into every widget. Runs once
    /// per main-loop turn after a burst of model changes (`observe`), and
    /// directly after the panel's own state changes.
    func render() {
        guard !isClosed, !isRendering else { return }
        isRendering = true
        defer { isRendering = false }

        if model.repositoryIdentity != lastIdentity {
            lastIdentity = model.repositoryIdentity
            resetDrafts()
            closeRepositoryMenus()
        }
        if model.rootPath != lastRootPath {
            lastRootPath = model.rootPath
            // A question must never carry a destructive target across a cwd
            // change.
            discardGeneration &+= 1
        }
        if !model.isBusy { operationTrigger = nil }
        noteFinishedOperation()

        header.render(model, loading: operationTrigger, isFilterShown: isFilterShown)
        failureBanner.render(model)
        renderPage()
        refreshActions()
        renderMenus()
        let ambient = ambient
        for row in boundRows.values.compactMap(\.row) { row.apply(ambient) }
    }

    private func renderPage() {
        let page: Page
        if let statusError = model.statusError {
            page = .failure
            gtk_label_set_text(terminal_gtk_label(failureMessage), UntrustedText.multiLine(statusError))
            gtk_widget_set_sensitive(retryButton, model.isBusy || model.isResolvingInitialStatus ? 0 : 1)
        } else if !model.isRepo {
            page = model.isResolvingInitialStatus ? .finding : .empty
            renderEmpty()
        } else {
            page = .repository
            trackingBar.render(model)
            operationBanner.render(model)
            gtk_widget_set_visible(commitBox.widget, model.isEditable ? 1 : 0)
            gtk_widget_set_visible(readOnlyNotice.widget, model.isEditable ? 0 : 1)
            if model.isEditable {
                commitBox.render(model, message: commitBox.message, loading: operationTrigger)
            } else {
                readOnlyNotice.render(model)
            }
            gtk_revealer_set_reveal_child(terminal_gtk_revealer(filterRevealer), isFilterShown ? 1 : 0)
            store.update(GitListBuilder.rows(model, listState), id: \.id, isUnchanged: { $0.kind == $1.kind })
        }
        let stack = terminal_gtk_stack(pages)
        if gtk_stack_get_visible_child_name(stack).map({ String(cString: $0) }) != page.rawValue {
            gtk_stack_set_visible_child_name(stack, page.rawValue)
        }
    }

    private func renderEmpty() {
        if model.isSearchingRemoteLoginDirectory {
            gtk_label_set_text(terminal_gtk_label(emptyTitle), GitText.cantTellWhere)
            gtk_label_set_text(terminal_gtk_label(emptyDetail), GitText.remoteLoginDetail(
                host: UntrustedText.singleLine(model.remoteHost ?? ""), directory: UntrustedText.singleLine(model.rootPath)
            ))
        } else {
            gtk_label_set_text(terminal_gtk_label(emptyTitle), GitText.noRepository)
            gtk_label_set_text(terminal_gtk_label(emptyDetail), model.isEditable
                ? GitText.initializeDetail : GitText.remoteNotRepository(UntrustedText.singleLine(model.displayPath)))
        }
        gtk_widget_set_visible(initializeButton, model.isEditable ? 1 : 0)
        gtk_widget_set_sensitive(initializeButton, model.rootPath.isEmpty || model.isBusy ? 0 : 1)
    }

    /// macOS's `resetRepositoryDrafts`: a message, a filter or a collapsed
    /// section typed for one repository does not follow the terminal into
    /// another.
    private func resetDrafts() {
        listState = GitListState()
        isFilterShown = false
        gtk_editable_set_text(terminal_gtk_editable(filterEntry), "")
        commitBox.message = ""
        failureBanner.setExpanded(false)
        menuTarget = nil
    }

    /// The branch list and the actions menu describe the repository they
    /// were opened for; once the model is in another, an open one closes,
    /// as the toolbar's switcher does, and its pin goes with it, so nothing
    /// chosen from it acts — not even after a quick reopen elsewhere, which
    /// pins afresh.
    private func closeRepositoryMenus() {
        if gtk_widget_get_visible(picker.popover) != 0 { gtk_popover_popdown(terminal_gtk_popover(picker.popover)) }
        gtk_menu_button_popdown(terminal_gtk_menu_button(header.moreButton))
        branchListRepository = nil
        moreMenuRepository = nil
    }

    /// Tells the app an operation ended — once per operation — so the
    /// views that read the same repository re-read it.
    private func noteFinishedOperation() {
        guard let operation = model.operation, !operation.isRunning,
              operation.id != lastFinishedOperationID else { return }
        lastFinishedOperationID = operation.id
        guard let onRepositoryChanged else { return }
        isNotifying = true
        onRepositoryChanged()
        isNotifying = false
    }

    private func messageChanged() {
        guard !isRendering, !isClosed else { return }
        if model.isRepo, model.isEditable {
            commitBox.render(model, message: commitBox.message, loading: operationTrigger)
        }
        refreshActions()
    }

    func setFilterShown(_ shown: Bool) {
        guard shown != isFilterShown else { return }
        isFilterShown = shown
        if !shown {
            gtk_editable_set_text(terminal_gtk_editable(filterEntry), "")
            listState.filter = ""
        }
        render()
        if shown { gtk_widget_grab_focus(filterEntry) }
    }

    // MARK: - Operations

    /// Runs a model operation and remembers which control asked for it, so
    /// that control shows the progress (macOS's `performOperation`).
    func perform(_ trigger: GitOperationTrigger, _ action: (GitStatusModel) -> Void) {
        guard !isClosed else { return }
        operationTrigger = trigger
        action(model)
        render()
    }

    func performCommit(includeAll: Bool, amend: Bool, trigger: GitOperationTrigger) {
        let message = commitBox.message
        let allowed = amend
            ? GitCommitRules.canAmend(model, message: message, includeAll: includeAll)
            : GitCommitRules.canCommit(model, message: message, includeAll: includeAll)
        guard allowed else { return }
        perform(trigger) { model in
            model.commit(message: message, includeAll: includeAll, amend: amend) { [weak self] success in
                // Only the message that was committed is cleared: one typed
                // while Git ran is the user's next.
                guard let self, success, commitBox.message == message else { return }
                commitBox.message = ""
            }
        }
    }

    /// A branch chosen from the list, in the repository the list was opened
    /// for: the terminal may have moved to another meanwhile, and one with a
    /// branch of the same name would otherwise be switched instead.
    func switchBranch(to branch: String) {
        guard model.isEditable, !model.isBusy, branch != model.branch,
              branchListRepository == model.repositoryIdentity else { return }
        perform(.branchMenu) { $0.switchBranch(to: branch) }
    }

    /// "Create New Branch…" from the branch list: in the repository the
    /// list was opened for, as a branch chosen from it is — and the name
    /// asked for afterwards is kept to that one too.
    func createBranch() {
        guard model.isEditable, !model.isBusy, !isClosed,
              let identity = branchListRepository, identity == model.repositoryIdentity else { return }
        Task { [weak self] in
            guard let self, let name = await requestBranchName() else { return }
            // The terminal may have moved to another repository meanwhile;
            // a branch named for one is not created in the other.
            guard !isClosed, model.repositoryIdentity == identity, !model.isBusy else { return }
            perform(.branchMenu) { $0.createBranch(named: name) }
        }
    }

    /// A file row's own button: stage, unstage, or — after asking — discard.
    func perform(_ operation: GitEntryOperation, on entry: GitStatusModel.Entry) {
        guard model.isEditable, !model.isBusy else { return }
        switch operation {
        case .stage: perform(.entry(path: entry.path, operation: .stage)) { $0.stage(entry) }
        case .unstage: perform(.entry(path: entry.path, operation: .unstage)) { $0.unstage(entry) }
        case .discard: requestDiscard(entry)
        }
    }

    /// A section's bulk button.
    func performBulk(_ trigger: GitOperationTrigger) {
        guard model.isEditable, !model.isBusy else { return }
        switch trigger {
        case .stageAll: perform(.stageAll) { $0.stageAll() }
        case .unstageAll: perform(.unstageAll) { $0.unstageAll() }
        case .discardAll: requestDiscardAll()
        default: break
        }
    }

    /// Asks before discarding, and discards what the question named. The
    /// question is built from the model's prepared discard — the row, its
    /// files' fingerprints and index entries, the branch and HEAD it was
    /// listed on — and the model runs from that same value: nothing if any
    /// of it changed while the question was open (it says the files
    /// changed), and otherwise each file and its index entry checked again
    /// right before Git touches it. The question is plain text naming the
    /// file. Prepared off the main thread, as Discard All is: reading the
    /// index entry is a Git process.
    func requestDiscard(_ entry: GitStatusModel.Entry) {
        guard !isConfirmingDiscard, model.isEditable, !model.isBusy,
              let request = model.discardRequest(entry) else { return }
        let generation = discardGeneration
        let question = PanelConfirmation(
            title: GitText.discardTitle(for: entry), body: UntrustedText.singleLine(entry.path),
            confirmLabel: GitText.discardAction(for: entry)
        )
        isConfirmingDiscard = true
        Task { [weak self, services] in
            let prepared = await Self.detached(timeout: Self.discardAllPreparationTimeout) { request.prepare() }
            guard let self else { return }
            guard let prepared, !isClosed, generation == discardGeneration, !model.isBusy else {
                isConfirmingDiscard = false
                return
            }
            let confirmed = await services.confirm(question)
            isConfirmingDiscard = false
            guard confirmed, !isClosed, generation == discardGeneration, !model.isBusy else { return }
            perform(.entry(path: entry.path, operation: .discard)) { $0.discard(prepared) }
        }
    }

    /// The same for every changed file at once: the snapshot confirmed is
    /// the snapshot discarded, so a file an agent writes while the question
    /// is open does not join it, and any file that changed stops it all.
    ///
    /// The fingerprints are taken off the main thread — a `stat` or two and
    /// a read of up to a mebibyte per changed file, and Git's index entries,
    /// which for tens of thousands of generated files, or on a network
    /// mount, held the window for seconds before the question appeared —
    /// while the button spins; the question follows.
    func requestDiscardAll() {
        guard !isConfirmingDiscard, model.isEditable, !model.isBusy,
              let request = model.discardAllRequest(model.changedEntries) else { return }
        let generation = discardGeneration
        isConfirmingDiscard = true
        isPreparingDiscardAll = true
        render()
        Task { [weak self, services] in
            let prepared = await Self.detached(timeout: Self.discardAllPreparationTimeout) { request.prepare() }
            guard let self else { return }
            isPreparingDiscardAll = false
            guard let prepared, !isClosed, generation == discardGeneration, !model.isBusy else {
                isConfirmingDiscard = false
                render()
                return
            }
            render()
            let entries = prepared.entries
            let paths = entries.prefix(12).map { UntrustedText.singleLine($0.path) } + (entries.count > 12 ? ["…"] : [])
            let question = PanelConfirmation(
                title: GitText.discardAllTitle(count: prepared.count), body: paths.joined(separator: "\n"),
                confirmLabel: GitText.discardAll
            )
            let confirmed = await services.confirm(question)
            isConfirmingDiscard = false
            guard confirmed, !isClosed, generation == discardGeneration, !model.isBusy else { return }
            perform(.discardAll) { $0.discard(prepared) }
        }
    }

    /// `work`'s answer from a worker thread, or nil when it takes longer
    /// than `timeout`. A worker stuck in the kernel cannot be stopped, so it
    /// is left to finish on its own and its answer dropped.
    nonisolated static func detached<Value: Sendable>(
        timeout: TimeInterval, _ work: @escaping @Sendable () -> Value
    ) async -> Value? {
        let once = ResumeOnce<Value?>()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            DispatchQueue.global(qos: .userInitiated).async { once.resume(work()) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
        }
    }

    // MARK: - Rows

    /// A row's click or Return: what macOS's row button did.
    func activate(_ item: GitRowItem) {
        switch item.kind {
        case let .section(section, _, _, _, _):
            if listState.collapsed.contains(section) {
                listState.collapsed.remove(section)
            } else {
                listState.collapsed.insert(section)
            }
            render()
        case let .entry(entry, kind, _):
            openDiff(entry, kind: kind)
        case let .commit(commit, _):
            if listState.expandedCommits.contains(commit.hash) {
                listState.expandedCommits.remove(commit.hash)
            } else {
                listState.expandedCommits.insert(commit.hash)
            }
            render()
        case let .commitFile(file, commit):
            services.openComparison(GitOpening.comparison(for: file, in: commit, model: model))
        case .showMore:
            guard !model.isBusy else { return }
            model.loadMoreCommits()
        case .commitNoFiles, .placeholder:
            break
        }
    }

    func openDiff(_ entry: GitStatusModel.Entry, kind: GitEntryKind) {
        guard let comparison = GitOpening.comparison(for: entry, kind: kind, model: model) else { return }
        services.openComparison(comparison)
    }

    /// Opens the file itself — macOS's `openIfPossible`: a local file that
    /// is gone (a deleted row) has nothing to open.
    func openFile(_ entry: GitStatusModel.Entry, placement: PanelFilePlacement) {
        guard model.isCurrent(entry) else { return }
        let file = model.file(for: entry)
        if let local = file.localFile, !FileManager.default.fileExists(atPath: local.path) { return }
        services.openFile(file, placement: placement)
    }

    /// The menu of the row the keyboard is on: the row holding the focus,
    /// which is the one Return activates — in single-click mode the
    /// selection can follow the pointer instead — else the selected one.
    private func showMenuForSelection() -> Bool {
        let rows = boundRows.values.compactMap(\.row)
        var target: GitRowView?
        if let root = gtk_widget_get_root(list), let focus = gtk_root_get_focus(root) {
            target = rows.first { gtk_widget_get_parent($0.root) == focus || gtk_widget_is_ancestor(focus, $0.root) != 0 }
        }
        if target == nil, let position = ListView.selectedPositions(of: list).first, Int(position) < store.count {
            let item = store[position]
            target = rows.first { $0.item === item }
        }
        guard let target, let item = target.item else { return false }
        let width = Double(gtk_widget_get_width(target.root))
        let height = Double(gtk_widget_get_height(target.root))
        showMenu(for: item, at: (width / 2, height / 2), in: target.root)
        return true
    }

    /// The bound row currently showing `item`, if it is on screen.
    func boundRow(for id: String) -> GitRowView? {
        boundRows.values.compactMap(\.row).first { $0.item?.id == id }
    }
}

/// A continuation resumed by whichever of two racers comes first.
private nonisolated final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    var continuation: CheckedContinuation<Value, Never>?

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// A bound row, held weakly: its widget owns it.
struct WeakRow {
    weak var row: GitRowView?

    init(_ row: GitRowView) {
        self.row = row
    }
}
