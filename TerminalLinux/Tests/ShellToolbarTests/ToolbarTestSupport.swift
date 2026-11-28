//
//  ToolbarTestSupport.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkTestSupport
import Testing
import TerminalCore
import TestScratch

@testable import ShellToolbar

/// Every suite of this target, one at a time: they share the main actor and
/// the GLib loop, and `.serialized` on a suite orders only its own tests.
@Suite(.serialized)
@MainActor
struct ShellToolbarSuites {}

// MARK: - Isolation

/// Keeps every Git these tests run — theirs and the model's — away from the
/// user's configuration. `GitCommand` passes the process environment on to
/// Git, so setting it once, before the first Git runs, covers the model too.
/// A home and XDG directories of its own as well: Git reads `~/.config/git`'s
/// attributes and ignore file even with no global config, and GTK and
/// fontconfig read and write the real ones (`TestIsolation`).
enum TestEnvironment {
    static func prepare() { TestIsolation.prepare(prefix: "shell-toolbar-home") }
}

/// Whether GTK could open a display for this process, with libadwaita and
/// every GLib warning and critical watched, once this target's isolation is
/// in place (`GtkTestDisplay`, `LogWatch` in `Tests/GtkTestSupport`, which
/// also has the main-loop drain and `waitUntil`).
///
/// No test presents a window: the bar is built, given a model, and read
/// back; its popover is driven through its own widgets' signals.
enum TestDisplay {
    static let isAvailable: Bool = {
        TestEnvironment.prepare()
        LogWatch.install(.writer)
        return GtkTestDisplay.open(adwaita: true)
    }()

    static func check() -> Bool { isAvailable }
}

/// Waits for no refresh or operation to be running and a status resolved.
@MainActor
func settle(_ model: GitStatusModel, seconds: Double = 15) async -> Bool {
    try? await Task.sleep(for: .milliseconds(20))
    return await waitUntil(seconds: seconds) { !model.isRefreshing && !model.isBusy && model.hasResolvedStatus }
}

// MARK: - Scratch repositories

/// A fresh `ScratchDirectory` for one test's repositories, each a
/// `ScratchRepository` (`Tests/TestScratch`). Nothing is ever removed: the
/// tests delete nothing.
struct Scratch {
    let base: URL

    init() throws {
        TestEnvironment.prepare()
        base = ScratchDirectory.make(prefix: "shell-toolbar")
    }

    /// A repository on `main` with one commit and the given other branches.
    func repository(_ name: String = "repo", branches: [String] = []) throws -> ScratchRepository {
        let repository = try ScratchRepository.make(in: base, name: name, initialCommit: true)
        for branch in branches { try repository.git("branch", branch) }
        return repository
    }

    func directory(_ name: String) throws -> String {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}

// MARK: - Reading widgets

func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
    gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
}

func isVisible(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool { gtk_widget_get_visible(widget) != 0 }

func isSensitive(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool { gtk_widget_get_sensitive(widget) != 0 }

/// Every label under `root`, in tree order.
func labels(in root: UnsafeMutablePointer<GtkWidget>) -> [String] {
    var found: [String] = []
    func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
        if terminal_object_is_a(UnsafeMutableRawPointer(widget), gtk_label_get_type()) != 0 { found.append(labelText(widget)) }
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            visit(current)
            child = gtk_widget_get_next_sibling(current)
        }
    }
    visit(root)
    return found
}

func click(_ button: UnsafeMutablePointer<GtkWidget>) {
    terminal_button_emit_clicked(terminal_gtk_button(button))
}
