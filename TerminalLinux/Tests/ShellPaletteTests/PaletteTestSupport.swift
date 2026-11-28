//
//  PaletteTestSupport.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPalette

/// Whether GTK could open a display for this test process, with libadwaita,
/// once this target's home and XDG directories are set (`GtkTestDisplay` in
/// `Tests/GtkTestSupport`, which also has the main-loop drain).
///
/// No test presents a window, except the screenshot test, which runs only
/// when `PALETTE_SHOTS_DIR` names where to put its pictures.
enum TestDisplay {
    static let isAvailable: Bool = {
        TestEnvironment.prepare()
        return GtkTestDisplay.open(adwaita: true)
    }()

    static func check() -> Bool { isAvailable }
}

/// A home and XDG directories of these tests' own, set once for the process
/// before the first Git or GTK call (`TestIsolation`): the index's Git
/// passes the process environment on and reads the user's `~/.gitconfig`
/// and `~/.config/git`, and GTK and fontconfig read and write the real ones.
enum TestEnvironment {
    static func prepare() { TestIsolation.prepare(prefix: "terminal-palette-home") }
}

// The fake terminals, their factory and `makeWorkspace` are the shared ones
// in `Tests/WorkspaceFakes`.

// MARK: - Throwaway directories

/// A fresh, empty directory: `label` in a `ScratchDirectory`, beside its
/// marker, so the index finds only what a test wrote. Never removed: the
/// tests leave it for the system to clear.
func makeScratchDirectory(_ label: String) throws -> String {
    TestEnvironment.prepare()
    let path = ScratchDirectory.make(prefix: "terminal-palette-tests-\(label)").path + "/" + label
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    // Resolved, since `/tmp` may itself be a link and the index compares
    // resolved paths.
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

func write(_ relativePath: String, in root: String, contents: String = "x") throws {
    let path = (root as NSString).appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
    )
    try contents.write(toFile: path, atomically: false, encoding: .utf8)
}

/// Runs git in `directory` with an isolated configuration (`TestGit`): no
/// global or system config; `makeRepository` gives a local identity.
@discardableResult
func git(_ arguments: [String], in directory: String) throws -> String {
    try TestGit.run(arguments, in: directory)
}

/// A throwaway repository with a local identity.
func makeRepository(_ label: String) throws -> String {
    let root = try makeScratchDirectory(label)
    try git(["init", "-q"], in: root)
    try git(["config", "user.name", "Palette Tests"], in: root)
    try git(["config", "user.email", "palette-tests@example.invalid"], in: root)
    return root
}

/// An entry for ranking tests.
func entry(_ title: String, section: PaletteSection = .command, searchText: String? = nil, isEnabled: Bool = true) -> PaletteEntry {
    PaletteEntry(id: title, section: section, title: title, iconName: "", searchText: searchText, isEnabled: isEnabled) {}
}

func file(_ relativePath: String, root: String = "/project") -> ProjectFile {
    ProjectFile(relativePath: relativePath, root: root)
}
