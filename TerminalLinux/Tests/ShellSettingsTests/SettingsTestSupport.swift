//
//  SettingsTestSupport.swift
//  TerminalLinux
//

import Foundation
import GtkTestSupport
import TestScratch
import WorkspaceModel

/// Whether GTK could open a display for this test process, with libadwaita,
/// which the style manager needs, and every GLib warning and critical the
/// process logs watched — GTK's and libadwaita's `g_return_if_fail` checks
/// among them (`GtkTestDisplay`, `LogWatch` in `Tests/GtkTestSupport`, which
/// also has the main-loop drain — which works without a display: the
/// settings window's coalesced render and `Appearance`'s update are plain
/// GLib idle sources — and `Log`).
///
/// No test presents a window: rows are driven through their widgets' own
/// setters and read back, all without mapping anything.
enum TestDisplay {
    static let isAvailable: Bool = {
        LogWatch.install(.writer)
        return GtkTestDisplay.open(adwaita: true)
    }()

    static func check() -> Bool { isAvailable }
}

/// A private settings file: `AppPaths` under a fresh directory in `/tmp`, so
/// no test reads or writes the real `~/.config`.
struct TemporaryPaths {
    let root: URL
    let paths: AppPaths

    init() {
        root = ScratchDirectory.make(prefix: "shell-settings")
        paths = AppPaths(environment: [
            "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
            "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_CACHE_HOME": root.appendingPathComponent("cache").path,
            "XDG_DATA_HOME": root.appendingPathComponent("data").path,
        ], home: root.appendingPathComponent("home").path)
    }

    func settings(writing text: String? = nil) throws -> AppSettings {
        if let text {
            try FileManager.default.createDirectory(at: paths.configDirectory, withIntermediateDirectories: true)
            try text.write(to: paths.settingsFile, atomically: true, encoding: .utf8)
        }
        return AppSettings(paths: paths)
    }

    func fileText() throws -> String {
        try String(contentsOf: paths.settingsFile, encoding: .utf8)
    }

    /// Through `ScratchDirectory`, which removes only the tree `init` made
    /// and leaves anything else.
    func remove() {
        ScratchDirectory.remove(root)
    }
}

