//
//  GitTestSupport.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import TestScratch
import WorkspaceModel

@testable import PanelGit

/// Every suite of this target, one at a time: the widget suites share the
/// main actor, the GLib loop and, for the pictures and the input checks, one
/// display, and `.serialized` on a suite orders only its own tests.
@Suite(.serialized)
@MainActor
struct PanelGitSuites {}

// MARK: - Isolation

/// Keeps every Git these tests run — theirs and the model's — away from the
/// user's own configuration, and every file a discard moves to the Trash
/// away from the user's Trash.
///
/// `GitCommand` passes the process environment on to Git, so setting it
/// here, once, before the first Git runs, covers the model too
/// (`TestIsolation.prepare`): no user or system Git configuration (each
/// scratch repository sets its own identity), no askpass, and `HOME` and the
/// XDG directories in a fresh scratch directory — Git still reads
/// `~/.config/git`'s attributes and ignore file with no global config, and
/// GTK and fontconfig read and write the real ones. `XDG_DATA_HOME` among
/// them points the freedesktop Trash, which `FileManager.trashItem` follows,
/// at the same file system as the scratch repositories, so a trashed file is
/// renamed, never copied.
enum TestEnvironment {
    static var base: String { TestIsolation.prepare(prefix: "panel-git-data") }

    /// Where a trashed file named `name` lands.
    static func trashed(_ name: String) -> String { TestIsolation.trashFiles(in: base) + "/" + name }

    static func prepare() { _ = base }
}

/// Whether GTK could open a display for this test process, with libadwaita,
/// once this target's isolation is in place (`GtkTestDisplay` in
/// `Tests/GtkTestSupport`, which also has the main-loop drain and
/// `waitUntil`).
///
/// No widget test presents a window: the panel goes into an unshown
/// `GtkWindow` and is driven through its actions, its internal entry points
/// and the model.
enum TestDisplay {
    static let isAvailable: Bool = {
        TestEnvironment.prepare()
        return GtkTestDisplay.open(adwaita: true)
    }()

    static func check() -> Bool { isAvailable }
}

/// Waits for the model to settle: no refresh and no operation running, and
/// a status resolved.
@MainActor
func settle(_ model: GitStatusModel, seconds: Double = 15) async -> Bool {
    // One turn first, so a refresh just asked for has started.
    try? await Task.sleep(for: .milliseconds(20))
    return await waitUntil(seconds: seconds) { !model.isRefreshing && !model.isBusy && model.hasResolvedStatus }
}

// MARK: - Scratch repositories

/// A fresh `ScratchDirectory` for one test's repositories, never removed by
/// the tests (they delete nothing). Every repository is a
/// `ScratchRepository` (`Tests/TestScratch`), its identity set locally and
/// signing off, and the remote is a local bare repository: nothing reaches
/// the network.
struct Scratch {
    let base: URL

    init() throws {
        TestEnvironment.prepare()
        base = ScratchDirectory.make(prefix: "panel-git")
    }

    /// A new repository on `main`, optionally with a first commit.
    func repository(_ name: String = "repo", initialCommit: Bool = true) throws -> ScratchRepository {
        try ScratchRepository.make(in: base, name: name, initialCommit: initialCommit)
    }

    /// A bare repository to push to and fetch from.
    func bare(_ name: String = "remote.git") throws -> ScratchRepository {
        try ScratchRepository.bare(in: base, name: name)
    }

    /// A clone of `remote`, configured like the others.
    func clone(_ remote: ScratchRepository, as name: String) throws -> ScratchRepository {
        let repository = ScratchRepository(root: base.appendingPathComponent(name, isDirectory: true))
        try ScratchRepository(root: base).git("clone", "-q", remote.root.path, name)
        try repository.configure()
        return repository
    }

    /// A plain directory, not in any repository.
    func directory(_ name: String) throws -> String {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}

// MARK: - A panel to test

/// A Git panel with services of its own: no host, no window, a recorded
/// clipboard, scripted answers to its questions, and comparisons and files
/// recorded instead of opened.
@MainActor
final class PanelHarness {
    let workspace = Workspace()
    let services: PanelServices
    let panel: GitPanel
    let window: UnsafeMutablePointer<GtkWidget>
    var clipboard: [String] = []
    var comparisons: [PanelComparison] = []
    var openedFiles: [(String, PanelFilePlacement)] = []
    var revealed: [String] = []
    var questions: [PanelConfirmation] = []
    /// What the next question is answered; run before answering, so a test
    /// can change a file while the question is "open".
    var answer: @MainActor (PanelConfirmation) -> Bool = { _ in true }
    var branchName: String? = "feature"

    init() {
        services = PanelServices(workspace: workspace)
        panel = GitPanel(services: services)
        window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), panel.widget)
        gtk_window_set_default_size(terminal_gtk_window(window), 320, 800)
        services.confirmHandler = { [weak self] question in
            guard let self else { return false }
            questions.append(question)
            return answer(question)
        }
        services.openComparisonHandler = { [weak self] in self?.comparisons.append($0) }
        services.openFileHandler = { [weak self] file, placement in self?.openedFiles.append((file.path, placement)) }
        services.revealHandler = { [weak self] in self?.revealed.append($0.path) }
        panel.copyToClipboard = { [weak self] in self?.clipboard.append($0) }
        panel.requestBranchName = { [weak self] in self?.branchName }
        allocate()
    }

    var model: GitStatusModel { panel.model }

    /// Points the panel at `path` and shows it, then waits for the status.
    func show(_ path: String) async -> Bool {
        panel.follow(PanelLocation(
            root: .local(path), source: .shell, shellDirectory: path, projectID: UUID(), sessionID: UUID()
        ))
        panel.setActive(true)
        return await settled()
    }

    /// Waits for the model to settle and the panel to draw it.
    func settled() async -> Bool {
        let ok = await settle(model)
        drainMainLoop()
        allocate()
        return ok
    }

    /// Lays the panel out at a sidebar's size, so the list binds its rows.
    func allocate(width: Int32 = 320, height: Int32 = 800) {
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(panel.widget, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_measure(panel.widget, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
        var allocation = GtkAllocation(x: 0, y: 0, width: max(width, minimum), height: height)
        gtk_widget_size_allocate(panel.widget, &allocation, -1)
        drainMainLoop()
    }

    /// Activates `git.<name>` as its menu item would — with the actions
    /// menu opened first, as choosing one of its items means, since those
    /// act only in the repository the menu was opened for; false when the
    /// action is disabled or missing.
    @discardableResult
    func activate(_ name: String) -> Bool {
        panel.refreshActions()
        guard panel.actions.isEnabled(name) else { return false }
        panel.moreMenuOpened()
        return Widgets.activateAction(panel.widget, "git.\(name)")
    }

    func isEnabled(_ name: String) -> Bool {
        panel.refreshActions()
        return panel.actions.isEnabled(name)
    }

    /// The visible page's name.
    var page: String? {
        gtk_stack_get_visible_child_name(terminal_gtk_stack(panel.pages)).map { String(cString: $0) }
    }

    /// The rows of the list as their ids, top to bottom.
    var rowIDs: [String] { panel.store.elements.map(\.id) }

    func item(_ id: String) -> GitRowItem? { panel.store.elements.first { $0.id == id } }

    func label(_ widget: UnsafeMutablePointer<GtkWidget>) -> String {
        String(cString: gtk_label_get_text(terminal_gtk_label(widget)))
    }

    func isVisible(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool { gtk_widget_get_visible(widget) != 0 }

    func close() {
        panel.workspaceWillClose()
        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
    }
}
