//
//  CompareTestSupport.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import TerminalCore
import TestScratch
import ShellPanels
import WorkspaceModel

@testable import PanelCompare

/// Whether GTK could open a display for this test process, with
/// libadwaita (`GtkTestDisplay`). No test presents a window, except the
/// screenshots, which run only when asked for. The main-loop drain and
/// `waitUntil` are the shared ones in `Tests/GtkTestSupport`.
enum TestDisplay {
    static let isAvailable: Bool = {
        // Never the desktop's: a check must not open anything on it.
        guard GtkTestDisplay.namesPrivateDisplay else { return false }
        // The sandbox's home and XDG directories before GTK reads any.
        _ = Sandbox.base
        return GtkTestDisplay.open(adwaita: true)
    }()

    static func check() -> Bool { isAvailable }
}

/// An unshown window holding `child`, laid out at a fixed size. Destroy it
/// at the end of the test.
func unshownWindow(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 300, height: Int32 = 700) -> UnsafeMutablePointer<GtkWidget> {
    let window = gtk_window_new()!
    gtk_window_set_child(terminal_gtk_window(window), child)
    allocate(child, width: width, height: height)
    return window
}

func allocate(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 300, height: Int32 = 700) {
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
    var allocation = GtkAllocation(x: 0, y: 0, width: max(width, minimum), height: max(height, minimum))
    gtk_widget_size_allocate(child, &allocation, -1)
}

func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
    gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
}

func isVisible(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool {
    gtk_widget_get_visible(widget) != 0
}

// MARK: - Throwaway repositories

/// Where every test's files go: a fresh scratch directory, never removed
/// (the tests delete nothing). For this process, which runs only these
/// tests (`TestIsolation`): the model's own Git runs inherit it. Never the
/// user's ~/.gitconfig, never their Trash — a directory of its own here —
/// nor `~/.config/git`'s attributes and ignore file, which Git reads without
/// a global config; nor the configuration and caches GTK and fontconfig
/// read and write.
enum Sandbox {
    static var base: String { TestIsolation.prepare(prefix: "panel-compare-tests") }

    /// A fresh directory for one test.
    static func directory(_ name: String) throws -> String {
        let path = base + "/" + name + "-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    static var trash: String { TestIsolation.trashFiles(in: base) }
}

/// A Git repository under the sandbox with its own identity, on `main`.
struct TestRepo {
    let path: String

    init(_ name: String = "repo") throws {
        path = try Sandbox.directory(name)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Compare Tests")
        try git("config", "user.email", "compare-tests@example.invalid")
        try git("config", "commit.gpgsign", "false")
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        try git(arguments)
    }

    /// Git's standard output as it is (`TestGit`).
    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        try TestGit.run(arguments, in: path)
    }

    func write(_ relativePath: String, _ contents: String) throws {
        let url = URL(fileURLWithPath: path).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: false, encoding: .utf8)
    }

    func read(_ relativePath: String) -> String? {
        try? String(contentsOfFile: path + "/" + relativePath, encoding: .utf8)
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: path + "/" + relativePath)
    }

    func commitAll(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    func head() throws -> String {
        try git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A repository where `main` holds the base and the working tree, on
    /// `feature`, differs from it every way a comparison can: a modified
    /// file, an added one, a deleted one, a rename, and an untracked file.
    static func withChanges() throws -> TestRepo {
        let repo = try TestRepo()
        try repo.write("README.md", "hello\nworld\n")
        try repo.write("Sources/App.swift", "let answer = 41\nprint(answer)\n")
        try repo.write("Sources/Old.swift", "struct Old {\n    let value = 1\n    let other = 2\n}\n")
        try repo.write("docs/remove.txt", "remove me\n")
        try repo.write("Tests/App.swift", "// tests\n")
        try repo.commitAll("base")
        try repo.git("checkout", "-q", "-b", "feature")
        try repo.write("Sources/App.swift", "let answer = 42\nprint(answer)\nprint(\"Needle in here\")\n")
        try repo.git("mv", "Sources/Old.swift", "Sources/New.swift")
        try repo.git("rm", "-q", "docs/remove.txt")
        try repo.write("Sources/Added.swift", "// added\nlet needle = true\n")
        try repo.git("add", "Sources/Added.swift")
        try repo.commitAll("feature work")
        try repo.write("notes.txt", "untracked note\nsecond\n")
        return repo
    }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A location on this machine for the panel to follow.
func localLocation(_ path: String) -> PanelLocation {
    PanelLocation(root: .local(path), source: .shell, shellDirectory: path, projectID: UUID(), sessionID: UUID())
}
