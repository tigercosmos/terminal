//
//  CommandPalette.swift
//  TerminalLinux
//
//  The overlay and keyboard handling of terminal/CommandPaletteView.swift,
//  and `toggleCommandPalette`/`restoreFocusAfterCommandPalette` of
//  terminal/TerminalManager.swift, at c8401e4.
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
import TerminalCore
import WorkspaceModel

/// The command palette: Ctrl+Shift+P opens a search field over a list of
/// commands, project files and sessions; typing filters and ranks them,
/// Up/Down (wrapping), Page Up/Down, Home/End move the selection, Return
/// runs it, a click runs the clicked row, and Escape clears the query and
/// then closes.
///
/// How it is shown: a modal, undecorated window transient for the main
/// window. macOS floats a view over the window's content; GTK 4 has no way
/// to put a toplevel's child above another in the same surface without the
/// app's own overlay, and a separate window also settles the keyboard: the
/// palette's keys go to the palette's window, so the terminal under it can
/// never receive what is typed into the search field. The window is not
/// added to the application, so the app's accelerators — installed on the
/// application's windows — do not run inside it either; Ctrl+Shift+P is
/// bound here instead, and closes it, as ⌘P toggles on macOS. The window
/// manager places a modal transient over its parent (GNOME attaches it below
/// the title bar, close to the macOS position); the dimmed backdrop macOS
/// draws over the terminal has no equivalent.
///
/// Focus: the focused widget of the main window is remembered on opening,
/// and given the keyboard back when the palette closes — unless a command
/// it ran moved focus somewhere else meanwhile (revealing a session focuses
/// that terminal), which macOS also lets win. Losing activation (a click on
/// the main window, another application) closes the palette as macOS's
/// backdrop click does, without pulling activation back.
///
/// Ownership: the app owns the palette. The palette owns its window (kept
/// hidden between uses, destroyed by `close()` or `deinit`), its list store
/// and its file index. Every signal closure captures it weakly; the model's
/// hook does too. `close()` at quit destroys the window; the main window being
/// destroyed takes the palette's with it (`destroy-with-parent`).
///
/// Threading: main actor; the file index runs on a detached task.
public final class CommandPalette {
    private let workspace: Workspace
    private let parent: @MainActor () -> UnsafeMutablePointer<GtkWindow>?

    /// Opens a file chosen in the palette, in the pane the app decides,
    /// held to what it was checked to be when it was chosen — the document
    /// takes that confinement, so the check and the open are one step.
    /// While nil the Files section is hidden and no file is indexed.
    public var onOpenFile: (@MainActor (URL, FileConfinement) -> Void)? {
        didSet { if isPresented { queryChanged() } }
    }

    /// Shows a short message to the user — a toast over the panes. Set by
    /// the app; the palette says through it why it did not open a file.
    public var showMessage: (@MainActor (String) -> Void)?

    public private(set) var isPresented = false

    /// False in tests, which drive the palette in a window never mapped.
    var presentsWindow = true

    // The widgets, built on first use.
    private(set) var window: UnsafeMutablePointer<GtkWidget>?
    private(set) var entry: UnsafeMutablePointer<GtkWidget>?
    private(set) var list: UnsafeMutablePointer<GtkWidget>?
    private var scrolled: UnsafeMutablePointer<GtkWidget>?
    private var stack: UnsafeMutablePointer<GtkWidget>?
    /// The list's `GtkSingleSelection`.
    private var selectionModel: OpaquePointer?

    let store = ListStore<PaletteRow>()
    let indexer = PaletteFileIndexer()
    private(set) var query = ""
    /// The selected row's position in `store`, always an enabled entry.
    private(set) var selectedPosition: Int?
    /// Set by real pointer motion over the list, cleared when the query
    /// changes: filtering moves rows under a still pointer, and that must not
    /// count as the user pointing at one (macOS's `PalettePointerSelectionController`).
    private var pointerMoved = false
    private var isSettingSelection = false
    private var wasActive = false
    /// The workspace, watched while open: a title, a project or a command's
    /// enabled state changing re-lists, once per main-loop turn.
    private var modelObservation: AnyCancellable?
    private var isModelRefreshPending = false
    /// The file rows last ranked, and the query and index they came from.
    private var rankedFiles: (query: String, filesRevision: Int, entries: [PaletteEntry])?

    /// The main window and its focused widget at opening, as GLib weak
    /// pointers so either may go away while the palette is open.
    private let savedWindow = UnsafeMutablePointer<gpointer?>.allocate(capacity: 1)
    private let savedFocus = UnsafeMutablePointer<gpointer?>.allocate(capacity: 1)

    /// - Parameters:
    ///   - workspace: what the palette lists and acts on.
    ///   - parent: the window to open over, asked each time it opens.
    ///
    /// Installs the `command-palette` hook, which toggles the palette.
    public init(workspace: Workspace, parent: @escaping @MainActor () -> UnsafeMutablePointer<GtkWindow>?) {
        self.workspace = workspace
        self.parent = parent
        savedWindow.initialize(to: nil)
        savedFocus.initialize(to: nil)
        indexer.onChange = { [weak self] in self?.filesChanged() }
        workspace.setHook({ [weak self] _ in self?.toggle() }, for: .commandPalette)
    }

    deinit {
        MainActor.assumeIsolated {
            indexer.cancel()
            forget(savedWindow)
            forget(savedFocus)
            savedWindow.deallocate()
            savedFocus.deallocate()
            if let window { gtk_window_destroy(terminal_gtk_window(window)) }
        }
    }

    // MARK: - Opening and closing

    /// Opens with an empty query, or closes when open — the command's
    /// behaviour, as ⌘P toggles on macOS.
    public func toggle() {
        if isPresented { dismiss() } else { present() }
    }

    /// Opens the palette over the parent window with an empty query and the
    /// first command selected. Does nothing without a parent window.
    public func present() {
        guard !isPresented, let parentWindow = parent() else { return }
        let window = makeWindowIfNeeded()
        remember(parentWindow)
        gtk_window_set_transient_for(terminal_gtk_window(window), parentWindow)

        isPresented = true
        wasActive = false
        // The files are refreshed each time the palette opens, as macOS
        // re-indexes once something is typed.
        indexer.cancel()
        setQueryText("")
        query = ""
        pointerMoved = false
        refresh(.reset)
        modelObservation = workspace.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleModelRefresh() }
        }
        if presentsWindow { gtk_window_present(terminal_gtk_window(window)) }
        if let entry { gtk_widget_grab_focus(entry) }
    }

    /// Closes the palette and gives the keyboard back to what had it.
    public func dismiss() {
        hide(reactivateParent: true)
        scheduleFocusRestore()
    }

    /// For quit: closes and destroys the window, stops indexing, and takes
    /// the hook off the workspace.
    public func close() {
        hide(reactivateParent: false)
        if workspace.hasHook(for: .commandPalette) { workspace.setHook(nil, for: .commandPalette) }
        if let window {
            self.window = nil
            gtk_window_destroy(terminal_gtk_window(window))
        }
    }

    private func hide(reactivateParent: Bool) {
        guard isPresented else { return }
        isPresented = false
        modelObservation = nil
        indexer.cancel()
        rankedFiles = nil
        if let window { gtk_widget_set_visible(window, 0) }
        if reactivateParent, presentsWindow, let parentWindow = savedWindowPointer {
            // With no window manager this present is the only way back to
            // the window, and X refuses it when GDK's user time has been set
            // ahead of the server's — which a drop does in GTK 4.6.
            FocusRepairs.repairUserTime(ofWindow: parentWindow)
            gtk_window_present(parentWindow)
        }
    }

    /// Runs `entry` the macOS way: the palette goes first, then the action,
    /// then focus comes back unless the action moved it.
    private func run(_ entry: PaletteEntry) {
        guard entry.isEnabled else { return }
        let focusBefore = modelFocus
        entry.action()
        // A command that moved the model's focus — opening a file, revealing
        // a session — has chosen where the keyboard goes, and the layout
        // moves GTK's focus there on its next render. Until then the main
        // window still focuses the widget the palette opened over, and the
        // window coming back to the front would re-enter it — a terminal
        // re-entered reports itself focused, and the model's focus would go
        // straight back to it. So the window is left focusing nothing, and
        // nothing is restored. Where no pane is left to take it — the last
        // project or tab closed — the tabs view gives the keyboard to the
        // empty state's first control instead (`ProjectTabsView.showInStack`).
        // The window is still brought back to the front, focusing nothing
        // by then, so nothing is re-entered.
        if modelFocus != focusBefore, let parentWindow = savedWindowPointer {
            gtk_root_set_focus(terminal_gtk_root(parentWindow), nil)
            hide(reactivateParent: true)
            forget(savedFocus)
            forget(savedWindow)
            return
        }
        hide(reactivateParent: true)
        scheduleFocusRestore()
    }

    /// The selected project, its selected tab and that tab's focused pane.
    private var modelFocus: [UUID?] {
        let project = workspace.selectedProject
        return [project?.id, project?.selectedTabID, project?.selectedTab?.focusedPaneID]
    }

    // MARK: - Focus

    private var savedWindowPointer: UnsafeMutablePointer<GtkWindow>? {
        savedWindow.pointee.map { terminal_gtk_window($0) }
    }

    private func remember(_ parentWindow: UnsafeMutablePointer<GtkWindow>) {
        forget(savedWindow)
        forget(savedFocus)
        watch(savedWindow, UnsafeMutableRawPointer(parentWindow))
        if let focus = gtk_root_get_focus(terminal_gtk_root(parentWindow)) {
            watch(savedFocus, UnsafeMutableRawPointer(focus))
        }
    }

    private func watch(_ location: UnsafeMutablePointer<gpointer?>, _ object: gpointer) {
        location.pointee = object
        g_object_add_weak_pointer(terminal_gtk_object(object), location)
    }

    private func forget(_ location: UnsafeMutablePointer<gpointer?>) {
        if let object = location.pointee {
            g_object_remove_weak_pointer(terminal_gtk_object(object), location)
        }
        location.pointee = nil
    }

    /// On the next turn, after the palette's window has gone and a command's
    /// own focus change has landed — macOS defers for the same reason.
    private func scheduleFocusRestore() {
        GLibTimeout.once(after: 0) { [weak self] in self?.restoreFocus() }
    }

    /// Gives the remembered widget the keyboard back, unless the window now
    /// focuses something else: a command chose that, and wins.
    func restoreFocus() {
        guard !isPresented else { return }
        defer {
            forget(savedFocus)
            forget(savedWindow)
        }
        guard let parentWindow = savedWindowPointer,
              let saved = savedFocus.pointee.map({ terminal_gtk_widget($0)! }) else { return }
        let current = gtk_root_get_focus(terminal_gtk_root(parentWindow))
        guard current == nil || current == saved,
              gtk_widget_get_root(saved) == terminal_gtk_root(parentWindow) else { return }
        gtk_widget_grab_focus(saved)
    }

    // MARK: - Filtering

    /// What happens to the selection when the list is rebuilt.
    enum SelectionRule {
        /// The first enabled row: a new query, as on macOS.
        case reset
        /// The same place among the enabled rows: the file index arriving.
        /// macOS keeps its selection index while rows arrive, so the top row
        /// stays selected and becomes the best file.
        case keepPlace
        /// The same row, wherever it went: the model changed under an open
        /// palette — a title streaming in must not move the selection.
        case keepRow
    }

    /// Re-lists for the current query and the workspace as it is now.
    func refresh(_ rule: SelectionRule) {
        guard isPresented else { return }
        let entries = PaletteRanking.filter(
            query: query,
            commands: PaletteCatalog.commands(for: workspace),
            fileEntries: onOpenFile != nil ? rankedFileEntries() : [],
            sessions: PaletteCatalog.sessions(for: workspace)
        )
        let previous = selectedPosition.flatMap { $0 < store.count ? store.elements[$0].id : nil }
        let previousPlace = selectedPosition.flatMap { selectablePositions.firstIndex(of: $0) }
        // The selection model follows the splice on its own; what it picks
        // is replaced just below, so its notifications are not acted on.
        isSettingSelection = true
        store.update(PaletteRow.rows(for: entries), id: \.id, isUnchanged: PaletteRow.sameContent)
        isSettingSelection = false

        let positions = selectablePositions
        let target: Int? = switch rule {
        case .reset: nil
        case .keepPlace: positions.isEmpty ? nil : previousPlace.map { positions[min($0, positions.count - 1)] }
        case .keepRow: previous.flatMap { id in store.elements.firstIndex { $0.id == id && $0.isSelectable } }
        }
        // A new query starts at the top, header included: scrolling to the
        // first entry instead would leave its header above the fold when the
        // list was scrolled down last time. The first entry sits right under
        // it, and two scroll requests in one turn would not add up — the
        // second is measured from where the first has not yet moved the list.
        if rule == .reset, store.count > 0, let list {
            ListView.scrollTo(list, position: 0)
            select(target ?? positions.first, scroll: false)
        } else {
            select(target ?? positions.first, scroll: true)
        }
        if let stack {
            gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), entries.isEmpty ? "empty" : "results")
        }
    }

    /// The file rows for the query, ranked again only when the query or the
    /// indexed files changed: a title or a command's state changing under an
    /// open palette re-ranks the commands and sessions it can move, not up
    /// to 50,000 files it cannot.
    private func rankedFileEntries() -> [PaletteEntry] {
        if let rankedFiles, rankedFiles.query == query, rankedFiles.filesRevision == indexer.filesRevision {
            return rankedFiles.entries
        }
        let entries = PaletteRanking.fileEntries(query: query, files: indexer.files) { [weak self] file, query in
            self?.fileEntry(file, query) ?? Self.inert(file)
        }
        rankedFiles = (query, indexer.filesRevision, entries)
        return entries
    }

    private func fileEntry(_ file: ProjectFile, _ query: FuzzyQuery) -> PaletteEntry {
        let path = file.absolutePath
        var entry = PaletteEntry(
            id: "file-\(path)", section: .file, title: file.name, subtitle: file.parentPath,
            iconName: "text-x-generic-symbolic", searchText: file.relativePath
        ) { [weak self] in
            // Checked again now: the index read the disk a while ago, and
            // what is at the path may have changed since — a program in the
            // project can replace a listed file, or a directory above it,
            // with a link out of the project. The check's result goes with
            // the open, and the document reads and saves only the file it
            // found, inside the root (`FileConfinement`): a swap made after
            // this check is refused there rather than followed.
            guard let confinement = FileConfinement.file(path, inside: file.root) else {
                self?.showMessage?(PaletteText.notOpened(file.relativePath))
                return
            }
            self?.onOpenFile?(URL(fileURLWithPath: path), confinement)
        }
        entry.highlight = PaletteRanking.filenameHighlight(file, query)
        entry.fileIconPath = path
        return entry
    }

    private static func inert(_ file: ProjectFile) -> PaletteEntry {
        PaletteEntry(id: "file-\(file.absolutePath)", section: .file, title: file.name, iconName: "text-x-generic-symbolic") {}
    }

    /// The query changed: re-rank from the top, and start indexing the
    /// project once there is something to search for — opening the palette
    /// for a command never touches the disk.
    private func queryChanged() {
        pointerMoved = false
        requestFileIndex()
        refresh(.reset)
    }

    /// Indexes the root the files should come from now, once something has
    /// been typed. Also after the model changes: a terminal's `cd` moves an
    /// unpinned project's root, and the files listed — and opened by Return
    /// — must be the new root's, not the one the palette indexed first. A
    /// new root drops the old one's files and any answer still coming for
    /// it (`PaletteFileIndexer.request`); the same root is not re-read.
    private func requestFileIndex() {
        let pattern = query.trimmingCharacters(in: .whitespaces)
        guard onOpenFile != nil, !pattern.isEmpty else { return }
        indexer.request(ProjectFileIndex.root(for: workspace))
    }

    private func filesChanged() {
        refresh(.keepPlace)
    }

    /// After the change: `objectWillChange` fires before it lands.
    private func scheduleModelRefresh() {
        guard !isModelRefreshPending else { return }
        isModelRefreshPending = true
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self else { return }
            isModelRefreshPending = false
            guard isPresented else { return }
            requestFileIndex()
            refresh(.keepRow)
        }
    }

    /// Sets the field's text without the change handler re-entering.
    private var isSettingText = false

    private func setQueryText(_ text: String) {
        guard let entry else { return }
        isSettingText = true
        gtk_editable_set_text(terminal_gtk_editable(entry), text)
        isSettingText = false
    }

    /// The search field's text, as typed or set: what `changed` reports.
    func setQuery(_ text: String) {
        if entry != nil {
            gtk_editable_set_text(terminal_gtk_editable(entry!), text)
        } else {
            query = text
            queryChanged()
        }
    }

    // MARK: - Selection

    private var selectablePositions: [Int] {
        store.elements.indices.filter { store.elements[$0].isSelectable }
    }

    /// The entry selected now, nil when nothing is.
    var selectedEntry: PaletteEntry? {
        selectedPosition.flatMap { $0 < store.count ? store.elements[$0].entry : nil }
    }

    private func select(_ position: Int?, scroll: Bool) {
        selectedPosition = position
        guard let selectionModel else { return }
        isSettingSelection = true
        gtk_single_selection_set_selected(selectionModel, position.map { guint($0) } ?? guint(GTK_INVALID_LIST_POSITION))
        isSettingSelection = false
        if scroll, let position, let list { ListView.scrollTo(list, position: UInt32(position)) }
    }

    /// One step through the enabled rows; Up and Down wrap, as on macOS.
    func move(by delta: Int, wrapping: Bool) {
        let positions = selectablePositions
        guard !positions.isEmpty else { return }
        let next: Int
        if let current = selectedPosition, let index = positions.firstIndex(of: current) {
            next = wrapping
                ? ((index + delta) % positions.count + positions.count) % positions.count
                : min(max(index + delta, 0), positions.count - 1)
        } else {
            next = delta > 0 ? 0 : positions.count - 1
        }
        select(positions[next], scroll: true)
    }

    func selectFirst() { selectablePositions.first.map { select($0, scroll: true) } }
    func selectLast() { selectablePositions.last.map { select($0, scroll: true) } }

    /// Rows a page holds: what fits in the list's height, ten before it is
    /// laid out.
    private var pageSize: Int {
        guard let scrolled else { return 10 }
        let height = Int(gtk_widget_get_height(scrolled))
        return height > 0 ? max(1, height / PaletteRow.height - 1) : 10
    }

    func pageDown() { move(by: pageSize, wrapping: false) }
    func pageUp() { move(by: -pageSize, wrapping: false) }

    func runSelected() {
        guard let entry = selectedEntry else { return }
        run(entry)
    }

    /// Escape: clears a query, closes an empty palette.
    func escape() {
        if query.isEmpty {
            dismiss()
        } else {
            setQuery("")
        }
    }

    // MARK: - Building

    /// The keys the palette handles, as actions on its window
    /// (`palette.<name>`), in the capture phase so the search field never
    /// sees them. Home and End go to the first and last row rather than
    /// moving the text cursor: the query is a few characters, and Left and
    /// Right still move through it.
    private func keyCommands() -> [ActionCommand] {
        [
            ActionCommand(name: "move-down", accels: ["Down", "KP_Down"]) { [weak self] in self?.move(by: 1, wrapping: true) },
            ActionCommand(name: "move-up", accels: ["Up", "KP_Up"]) { [weak self] in self?.move(by: -1, wrapping: true) },
            ActionCommand(name: "page-down", accels: ["Page_Down", "KP_Page_Down"]) { [weak self] in self?.pageDown() },
            ActionCommand(name: "page-up", accels: ["Page_Up", "KP_Page_Up"]) { [weak self] in self?.pageUp() },
            ActionCommand(name: "first", accels: ["Home", "KP_Home"]) { [weak self] in self?.selectFirst() },
            ActionCommand(name: "last", accels: ["End", "KP_End"]) { [weak self] in self?.selectLast() },
            ActionCommand(name: "run", accels: ["Return", "KP_Enter", "ISO_Enter"]) { [weak self] in self?.runSelected() },
            ActionCommand(name: "escape", accels: ["Escape"]) { [weak self] in self?.escape() },
            ActionCommand(
                name: "toggle", accels: Command.named(.commandPalette)?.accelerators ?? []
            ) { [weak self] in self?.dismiss() },
        ]
    }

    private func makeWindowIfNeeded() -> UnsafeMutablePointer<GtkWidget> {
        if let window { return window }
        PaletteStyle.sheet.installOnce()

        let search = gtk_search_entry_new()!
        Widgets.setProperty(search, "placeholder-text", PaletteText.searchPlaceholder)
        Widgets.setAccessibleLabel(search, PaletteText.searchPlaceholder)
        gtk_widget_set_hexpand(search, 1)
        Widgets.addClasses(search, [PaletteStyle.search])
        // `changed`, not `search-changed`: the latter waits 150 ms, and the
        // palette re-ranks on every keystroke as macOS does.
        GObjectSignal.connect(search, "changed") { [weak self] in
            guard let self, !isSettingText, let entry else { return }
            query = gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? ""
            queryChanged()
        }
        entry = search

        let list = makeList()
        self.list = list
        let scrolled = Widgets.scrolled(list)
        gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scrolled), 322)
        gtk_scrolled_window_set_propagate_natural_height(terminal_gtk_scrolled_window(scrolled), 1)
        self.scrolled = scrolled

        let empty = Widgets.label(PaletteText.noMatches, classes: [CSSClass.dimLabel, PaletteStyle.empty], xalign: 0.5)
        let stack = gtk_stack_new()!
        gtk_stack_set_vhomogeneous(terminal_gtk_stack(stack), 0)
        gtk_stack_set_interpolate_size(terminal_gtk_stack(stack), 0)
        gtk_stack_add_named(terminal_gtk_stack(stack), scrolled, "results")
        gtk_stack_add_named(terminal_gtk_stack(stack), empty, "empty")
        self.stack = stack

        let column = Widgets.box(
            GTK_ORIENTATION_VERTICAL, [search, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, stack],
            classes: [PaletteStyle.panel]
        )
        gtk_widget_set_size_request(column, 560, -1)

        let window = gtk_window_new()!
        let gtkWindow = terminal_gtk_window(window)
        gtk_window_set_decorated(gtkWindow, 0)
        gtk_window_set_modal(gtkWindow, 1)
        gtk_window_set_resizable(gtkWindow, 0)
        gtk_window_set_destroy_with_parent(gtkWindow, 1)
        gtk_window_set_hide_on_close(gtkWindow, 1)
        gtk_window_set_title(gtkWindow, PaletteText.commandPalette)
        gtk_window_set_child(gtkWindow, column)
        Widgets.addClasses(window, [PaletteStyle.window])
        Widgets.setAccessibleLabel(window, PaletteText.commandPalette)
        ActionTable.installLocal(keyCommands(), on: window, prefix: "palette", phase: GTK_PHASE_CAPTURE)

        GObjectSignal.connectReturningBool(window, "close-request") { [weak self] in
            self?.dismiss()
            return true
        }
        GObjectSignal.onNotify(window, property: "is-active") { [weak self] in
            guard let self, let window = self.window, isPresented else { return }
            let active = gtk_window_is_active(terminal_gtk_window(window)) != 0
            // Only a loss after the palette had the keyboard: the
            // notification also arrives while the window is still mapping.
            if active {
                wasActive = true
            } else if wasActive {
                hide(reactivateParent: false)
                scheduleFocusRestore()
            }
        }
        GObjectSignal.connect(window, "destroy") { [weak self] in
            guard let self else { return }
            isPresented = false
            self.window = nil
            entry = nil
            self.list = nil
            self.scrolled = nil
            self.stack = nil
            selectionModel = nil
        }
        self.window = window
        return window
    }

    /// The result list: one `GtkListView` over `store`, headers included as
    /// rows that cannot be selected or activated — GTK 4.6's list view has no
    /// section headers (4.12) — so a hundred rows rebuilt per keystroke are
    /// recycled widgets rather than new ones.
    private func makeList() -> UnsafeMutablePointer<GtkWidget> {
        let factory = gtk_signal_list_item_factory_new()!
        GObjectSignal.onObject(UnsafeMutableRawPointer(factory), "setup") { listItem in
            guard let listItem else { return }
            let row = PaletteRowView()
            gtk_list_item_set_child(terminal_gtk_list_item(listItem), row.widget)
            Ownership.attach(row, to: row.widget)
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(factory), "bind") { listItem in
            guard let listItem else { return }
            let item = terminal_gtk_list_item(listItem)
            guard let child = gtk_list_item_get_child(item),
                  let view = Ownership.controller(of: child, as: PaletteRowView.self),
                  let row = ListStore<PaletteRow>.element(of: gtk_list_item_get_item(item)) else { return }
            view.show(row)
            gtk_list_item_set_selectable(item, row.isSelectable ? 1 : 0)
            gtk_list_item_set_activatable(item, row.isSelectable ? 1 : 0)
        }

        let single = gtk_single_selection_new(terminal_g_list_model(g_object_ref(UnsafeMutableRawPointer(store.model))))!
        gtk_single_selection_set_autoselect(single, 0)
        gtk_single_selection_set_can_unselect(single, 1)
        gtk_single_selection_set_selected(single, guint(GTK_INVALID_LIST_POSITION))
        selectionModel = single
        let model = terminal_gtk_selection_model(UnsafeMutableRawPointer(single))!
        let list = gtk_list_view_new(model, factory)!
        gtk_list_view_set_single_click_activate(terminal_gtk_list_view(list), 1)
        // The search field keeps the keyboard; rows are reached with the
        // arrow keys from it, and a click on a row runs it.
        gtk_widget_set_focusable(list, 0)
        Widgets.addClasses(list, [CSSClass.navigationSidebar, PaletteStyle.list])
        Widgets.setAccessibleLabel(list, PaletteText.commandPalette)

        GObjectSignal.onIndex(list, "activate") { [weak self] position in
            guard let self, Int(position) < store.count, let entry = store.elements[Int(position)].entry else { return }
            run(entry)
        }
        GObjectSignal.onRange(UnsafeMutableRawPointer(model), "selection-changed") { [weak self] _, _ in
            self?.selectionChangedByList()
        }
        let motion = gtk_event_controller_motion_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "motion") { [weak self] _, _ in
            self?.pointerMoved = true
        }
        gtk_widget_add_controller(list, motion)
        return list
    }

    /// In single-click mode GTK selects the row under the pointer. That is
    /// the macOS hover selection — but only after the pointer really moved,
    /// and never onto a header or a disabled row.
    private func selectionChangedByList() {
        guard !isSettingSelection, let selectionModel else { return }
        let selected = Int(gtk_single_selection_get_selected(selectionModel))
        if pointerMoved, selected < store.count, store.elements[selected].isSelectable {
            selectedPosition = selected
        } else {
            select(selectedPosition, scroll: false)
        }
    }
}
