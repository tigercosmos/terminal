//
//  FilesTestSupport.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import ShellPanels
import Testing
import TerminalCore
import TestScratch
import WorkspaceFakes
import WorkspaceModel

@testable import PanelFiles

/// Whether GTK could open a display for this test process, with libadwaita
/// and GLib's warnings watched for the domains these views touch
/// (`GtkTestDisplay`, `LogWatch` in `Tests/GtkTestSupport`).
///
/// No test presents a window: the panel goes into an unshown `GtkWindow`, is
/// measured and allocated, and is driven through its widgets' signals, its
/// internal entry points and the models.
enum TestDisplay {
    static let isAvailable: Bool = {
        TestSandbox.install()
        guard GtkTestDisplay.open(adwaita: true) else { return false }
        LogWatch.install(.handlers)
        return true
    }()

    static func check() -> Bool { isAvailable }
}

/// Keeps every test's side effects in a fresh scratch directory
/// (`TestIsolation`): the home and XDG directories, and Git, the model's
/// included, kept off the user's configuration. The Trash is the one the
/// model reaches on its own (`FileManager.trashItem` reads `XDG_DATA_HOME`),
/// so it is a directory of this run's before any test can trash anything —
/// the user's own Trash is never touched. Nothing here is ever deleted: each
/// run uses new names.
enum TestSandbox {
    static var base: String { TestIsolation.prepare(prefix: "panel-files-tests") }

    static var dataHome: String { base + "/data" }

    static func install() { _ = base }

    /// A new, empty directory under the run's base.
    static func directory(_ name: String = "tree") throws -> String {
        install()
        let path = base + "/\(name)-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}

/// Builds a directory tree: a path ending in `/` is a directory, anything
/// else a file with `contents`.
func makeTree(at root: String, _ entries: [String], contents: String = "x\n") throws {
    for entry in entries {
        let path = root + "/" + entry
        if entry.hasSuffix("/") {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
            )
            #expect(FileManager.default.createFile(atPath: path, contents: Data(contents.utf8)))
        }
    }
}

/// Runs git in `directory` (`TestGit`) with a fixed identity and none of the
/// user's signing, hooks or editor in the way. Returns its standard output.
@discardableResult
func git(_ arguments: [String], in directory: String) throws -> String {
    try TestGit.run([
        "-c", "user.name=Panel Files Tests", "-c", "user.email=tests@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
    ] + arguments, in: directory)
}

// MARK: - Main loop

/// Drains the GLib loop and yields to Swift's tasks — `GitStatusModel` loads
/// in a task — until `condition` holds (`waitUntil`), or records that it
/// did not within `timeout`.
func until(
    _ what: String, timeout: TimeInterval = 10, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    if await !waitUntil(seconds: timeout, condition) {
        Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
    }
}

// MARK: - A window that is never shown

/// An unshown window holding `child`, measured and allocated so lists set
/// their rows up. Destroy it at the end of the test.
func unshownWindow(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 300, height: Int32 = 600) -> UnsafeMutablePointer<GtkWidget> {
    let window = gtk_window_new()!
    gtk_window_set_child(terminal_gtk_window(window), child)
    allocate(child, width: width, height: height)
    return window
}

func allocate(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 300, height: Int32 = 600) {
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
    var allocation = GtkAllocation(x: 0, y: 0, width: max(width, minimum), height: height)
    gtk_widget_size_allocate(child, &allocation, -1)
}

func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
    gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
}

func hasClass(_ widget: UnsafeMutablePointer<GtkWidget>, _ name: String) -> Bool {
    gtk_widget_has_css_class(widget, name) != 0
}

// MARK: - The panel under test

/// A Files panel over `workspace`, in an unshown window, following a local
/// `root` and active — as the host would leave it with the panel on screen.
/// Every effect that would reach the desktop is recorded instead.
@MainActor
final class PanelHarness {
    let workspace: Workspace
    let factory: FakeSurfaceFactory
    let services: PanelServices
    let panel: FilesPanel
    let window: UnsafeMutablePointer<GtkWidget>
    let content: UnsafeMutablePointer<GtkWidget>
    var toasts: [String] = []
    var copied: [String] = []
    var revealed: [String] = []
    var openedExternally: [String] = []
    var opened: [(path: String, placement: PanelFilePlacement)] = []
    /// What `opened` holds, with where each file is.
    var openedFiles: [LocatedFile] = []
    var confirmations: [PanelConfirmation] = []

    /// `container` puts the panel into what the window shows — a
    /// `PanelHost`, say — and returns that; by default the panel alone.
    init(
        root: String?, services: PanelServices? = nil, workspace: Workspace? = nil, factory: FakeSurfaceFactory? = nil,
        active: Bool = true, container: ((FilesPanel) -> UnsafeMutablePointer<GtkWidget>)? = nil
    ) {
        let made = workspace == nil ? makeWorkspace() : (workspace!, factory!)
        self.workspace = made.0
        self.factory = made.1
        self.services = services ?? PanelServices(workspace: made.0)
        panel = FilesPanel(services: self.services)
        content = container?(panel) ?? panel.widget
        window = unshownWindow(content)
        self.services.toastHandler = { [unowned self] in self.toasts.append($0) }
        self.services.revealHandler = { [unowned self] in self.revealed.append($0.path) }
        self.services.openExternallyHandler = { [unowned self] in self.openedExternally.append($0.path) }
        self.services.openFileHandler = { [unowned self] file, placement in
            self.opened.append((file.path, placement))
            self.openedFiles.append(file)
        }
        self.services.confirmHandler = { [unowned self] confirmation in
            self.confirmations.append(confirmation)
            return false
        }
        panel.copyText = { [unowned self] in self.copied.append($0) }
        if let root { follow(root) }
        if active { panel.setActive(true) }
        settle()
    }

    func follow(_ root: String, source: Project.PanelRootSource = .shell) {
        panel.follow(PanelLocation(
            root: .local(root), source: source, shellDirectory: root,
            projectID: workspace.selectedProject?.id ?? UUID(),
            sessionID: workspace.selectedSession?.id ?? UUID()
        ))
    }

    /// Lets the coalesced renders run, then lays out again so rows for new
    /// items are set up and bound.
    func settle() {
        drainMainLoop()
        allocate(content)
        drainMainLoop()
        allocate(content)
        drainMainLoop()
    }

    func close() {
        gtk_window_destroy(terminal_gtk_window(window))
    }

    /// The tree as `depth|name` lines, `/` after a folder — what the user
    /// reads, in order.
    var outline: [String] {
        panel.store.elements.map { entry in
            "\(entry.item.depth)|\(entry.item.name)\(entry.item.isDirectory ? "/" : "")"
        }
    }

    func entry(_ path: String) -> TreeEntry? {
        panel.store.elements.first { $0.path == path }
    }

    func row(_ path: String) -> FileTreeRow? {
        panel.row(forPath: path)
    }

    /// Opens or closes the folder at `path` as a click would.
    func toggle(_ path: String) throws {
        // Not named `entry`: Swift 6.2 reads the call inside `#require` as
        // the constant being declared.
        let found = try #require(entry(path))
        panel.toggle(found.item)
        settle()
    }

    func waitForGit() async {
        await until("git status") {
            panel.gitStatus.hasResolvedStatus && !panel.gitStatus.isRefreshing
        }
        settle()
    }

    /// Runs the panel action `name` on `target`, as its menu item does.
    func run(_ name: String, on target: FileTarget) {
        let serial = panel.prepareMenu(for: target)
        #expect(panel.actions.isEnabled(name), "\(name) is enabled")
        panel.actions.activate(name)
        panel.endMenu(serial)
        settle()
    }

    func isEnabled(_ name: String, on target: FileTarget) -> Bool {
        let serial = panel.prepareMenu(for: target)
        defer { panel.endMenu(serial) }
        return panel.actions.isEnabled(name)
    }
}

// The fake terminals, their factory and `makeWorkspace` are the shared ones
// in `Tests/WorkspaceFakes`.

/// The items of a `GMenuModel`, sections flattened: (label, action).
func flatten(_ items: [MenuItem]) -> [(label: String, action: String)] {
    items.flatMap { item -> [(label: String, action: String)] in
        switch item {
        case let .action(label, action, _): [(label, action)]
        case let .section(items, _): flatten(items)
        case let .submenu(_, items): flatten(items)
        }
    }
}
