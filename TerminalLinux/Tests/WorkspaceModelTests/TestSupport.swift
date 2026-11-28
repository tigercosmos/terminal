//
//  TestSupport.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch

@testable import WorkspaceModel

// The fake surfaces, their factory and `makeWorkspace` are the shell's
// test targets' shared ones, in `Tests/WorkspaceFakes`.

extension Workspace {
    /// The selected tab of the selected project; tests that call it have one.
    var tab: PaneTab? { selectedProject?.selectedTab }
}

/// A fresh directory under `/tmp`, and the `AppPaths` rooted in it: no test
/// touches the real `~/.config`, `~/.local/state` or `$XDG_RUNTIME_DIR`.
/// `remove()` when done.
///
/// Git is kept off the user's configuration too, in the process environment
/// the models' Git inherits — Git's own variables only
/// (`TestIsolation.isolateGit`), so the home and XDG directories the app
/// resolves stay as the tests that read them expect.
struct TemporaryPaths {
    let root: URL
    let paths: AppPaths

    init() {
        TestIsolation.isolateGit()
        root = ScratchDirectory.make(prefix: "workspace-model")
        paths = AppPaths(environment: [
            "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
            "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_CACHE_HOME": root.appendingPathComponent("cache").path,
            "XDG_DATA_HOME": root.appendingPathComponent("data").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path,
        ], home: root.appendingPathComponent("home").path)
    }

    /// Through `ScratchDirectory`, which removes only the tree `init` made —
    /// read-only directories in it included — and leaves anything else.
    func remove() {
        ScratchDirectory.remove(root)
    }
}

/// The permission bits of the file at `url`.
func permissions(of url: URL) throws -> Int? {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

/// The layout's shape with each pane named by `label`, so a test can say
/// what it expects in one line: `split(horizontal,0.5,a,b)`.
func describe(_ node: PaneNode, _ label: (Pane) -> String) -> String {
    switch node {
    case .pane(let pane):
        return label(pane)
    case .split(let split):
        let fraction = (split.fraction * 100).rounded() / 100
        return "split(\(split.axis.rawValue),\(fraction),\(describe(split.first, label)),\(describe(split.second, label)))"
    }
}
