//
//  EditorTestSupport.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkTestSupport
@testable import ShellEditor
import ShellInterfaces
import TestScratch
import WorkspaceModel

/// Whether GTK could open a display for this test process, with libadwaita
/// (`GtkTestDisplay` in `Tests/GtkTestSupport`, which also has the
/// main-loop drain, `waitUntil` and `owned`).
///
/// No test presents a window: editors are made, parented, edited through
/// their buffers and read back, all without mapping anything.
enum TestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.open(adwaita: true)

    static func check() -> Bool { isAvailable }
}

/// Iterates the main loop until `condition` holds or about two seconds
/// pass — for GtkSourceView's background match count and the editor's
/// short timeouts.
@discardableResult
func spin(until condition: () -> Bool) -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        drainMainLoop()
        usleep(5000)
    }
    return condition()
}

/// Waits for a document's first read, which runs off the main actor, and
/// for the buffer to take it.
@MainActor
func loaded(_ document: FileDocument) async {
    await document.loadIfNeeded()?.value
    drainMainLoop()
}

/// Turns the GLib loop and the main actor until `condition` holds or about
/// five seconds pass — for work that lands through Swift concurrency, such
/// as an image decoded off the main actor.
@MainActor
func settle(until condition: () -> Bool) async -> Bool {
    await waitUntil(seconds: 5, condition)
}

/// A fresh directory per test (`ScratchDirectory`), left behind rather than
/// deleted: nothing here removes files recursively.
struct Scratch {
    let directory: URL

    init() {
        directory = ScratchDirectory.make(prefix: "shell-editor")
    }

    func file(_ name: String, _ text: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    func file(_ name: String, bytes: [UInt8]) throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url.path
    }

    func editors(settings: AppSettings? = nil) -> FileEditors {
        FileEditors(
            appearance: EditorAppearance(TerminalAppearance()),
            styleDirectory: directory.appendingPathComponent("styles"), settings: settings
        )
    }

    var paths: AppPaths {
        AppPaths(environment: [
            "XDG_CONFIG_HOME": directory.appendingPathComponent("config").path,
            "XDG_STATE_HOME": directory.appendingPathComponent("state").path,
            "XDG_CACHE_HOME": directory.appendingPathComponent("cache").path,
            "XDG_DATA_HOME": directory.appendingPathComponent("data").path,
        ], home: directory.appendingPathComponent("home").path)
    }
}

/// Types `text` at the cursor as a user would: one undoable step.
func type(_ text: String, into buffer: EditorBuffer) {
    gtk_text_buffer_begin_user_action(buffer.textBuffer)
    gtk_text_buffer_insert_interactive_at_cursor(buffer.textBuffer, text, -1, 1)
    gtk_text_buffer_end_user_action(buffer.textBuffer)
}
