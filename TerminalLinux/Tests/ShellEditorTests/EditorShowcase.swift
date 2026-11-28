//
//  EditorShowcase.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkTestSupport
@testable import ShellEditor
import ShellInterfaces
import Testing
import WorkspaceModel

/// Pictures of the editor for a person to look at, rendered by GSK into
/// PNGs. Runs only when `TERMINAL_EDITOR_SHOTS` names a directory — it
/// presents real windows, which no ordinary test run does — and only on an
/// isolated Xvfb, never the desktop's display:
/// `TERMINAL_EDITOR_SHOTS=/tmp/shots DISPLAY=:83 GDK_BACKEND=x11 swift test --filter EditorShowcase`.
let showcaseDirectory = GtkTestDisplay.shotsDirectory(from: "TERMINAL_EDITOR_SHOTS")

@Suite(
    .serialized,
    .enabled(if: TestDisplay.check() && showcaseDirectory != nil, "TERMINAL_EDITOR_SHOTS names a directory, on an isolated display")
)
struct EditorShowcase {
    static var directory: String? { showcaseDirectory }

    let scratch = Scratch()

    static let sample = """
        //
        //  Greeter.swift
        //

        import Foundation

        /// Says hello, with a count.
        struct Greeter {
            let name: String
            var count = 0

            mutating func greet() -> String {
                count += 1
                return "Hello, \\(name)! (#\\(count))"
            }
        }

        let numbers = [1, 2, 3, 0x2A, 3.14]
        var greeter = Greeter(name: "world")
        print(greeter.greet())  // Hello, world!

        """

    /// Presents `surface` in a window of `width`×`height`, lets it lay out
    /// and draw, and renders the window to `<directory>/<name>.png`.
    private func shoot(_ surface: FileSurface, name: String, dark: Bool, width: Int32 = 900, height: Int32 = 520,
                       prepare: () -> Void = {}) throws {
        let directory = try #require(Self.directory)
        let manager = adw_style_manager_get_default()
        adw_style_manager_set_color_scheme(manager, dark ? ADW_COLOR_SCHEME_FORCE_DARK : ADW_COLOR_SCHEME_FORCE_LIGHT)
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), width, height)
        gtk_window_set_child(terminal_gtk_window(window), surface.widget)
        gtk_window_present(terminal_gtk_window(window))
        spin { gtk_widget_get_mapped(surface.widget) != 0 }
        prepare()
        let deadline = Date().addingTimeInterval(1.5)
        spin { Date() > deadline }
        surface.focus()
        spin { false }

        _ = WidgetSnapshot.savePNG(of: window, to: "\(directory)/\(name).png")
        gtk_window_set_child(terminal_gtk_window(window), nil)
        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
    }

    @Test func darkEditorWithFindBar() throws {
        let editors = scratch.editors()
        editors.isDark = true
        let surface = editors.makeSurface(for: FileTab(path: try scratch.file("Greeter.swift", Self.sample)))
        try shoot(surface, name: "editor-dark-find", dark: true) {
            surface.perform(.show)
            surface.findBar.query = "greet"
        }
    }

    @Test func darkEditorPlain() throws {
        let editors = scratch.editors()
        let surface = editors.makeSurface(for: FileTab(path: try scratch.file("Greeter.swift", Self.sample)))
        try shoot(surface, name: "editor-dark-plain", dark: true)
    }

    @Test func lightEditorWithReplaceAndConflict() throws {
        let editors = scratch.editors()
        editors.isDark = false
        let path = try scratch.file("Greeter.swift", Self.sample)
        let surface = editors.makeSurface(for: FileTab(path: path))
        type("// my edit\n", into: surface.buffer)
        try "theirs\n".write(toFile: path, atomically: true, encoding: .utf8)
        surface.save()
        try shoot(surface, name: "editor-light-conflict-replace", dark: false) {
            surface.perform(.replace)
            surface.findBar.query = "count"
            surface.findBar.replacement = "total"
        }
    }

    @Test func markdownAndShellInDark() throws {
        let editors = scratch.editors()
        editors.isDark = true
        let text = "# Notes\n\nSome *emphasis* and **strong** text, `code`, a [link](https://example.com).\n\n- one\n- two\n"
        let surface = editors.makeSurface(for: FileTab(path: try scratch.file("notes.md", text)))
        try shoot(surface, name: "editor-dark-markdown", dark: true, height: 260)
        let shell = "#!/bin/sh\n# deploy\nset -eu\nfor f in *.txt; do\n  echo \"$f\" | wc -l\ndone\n"
        let script = editors.makeSurface(for: FileTab(path: try scratch.file("deploy", shell)))
        try shoot(script, name: "editor-dark-shebang", dark: true, height: 260)
    }

    @Test func placeholderAndImage() throws {
        let editors = scratch.editors()
        let binary = editors.makeSurface(for: FileTab(path: try scratch.file("blob.bin", bytes: [0, 1, 2, 3])))
        try shoot(binary, name: "editor-binary", dark: true, height: 300)
        let remote = editors.makeSurface(for: FileTab(path: "/etc/hosts", remoteHost: "build-box"))
        try shoot(remote, name: "editor-disconnected", dark: false, height: 300)
        // A 64×64 checkerboard written as a tiny PNG through GdkTexture.
        var pixels = [UInt8]()
        for y in 0..<64 {
            for x in 0..<64 {
                let on = (x / 8 + y / 8) % 2 == 0
                pixels += on ? [0x58, 0xa6, 0xff, 0xff] : [0xff, 0xff, 0xff, 0xff]
            }
        }
        let bytes = pixels.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        let texture = gdk_memory_texture_new(64, 64, GDK_MEMORY_R8G8B8A8, bytes, 64 * 4)!
        let pngPath = scratch.directory.appendingPathComponent("checker.png").path
        _ = gdk_texture_save_to_png(texture, pngPath)
        g_object_unref(UnsafeMutableRawPointer(texture))
        g_bytes_unref(bytes)
        let image = editors.makeSurface(for: FileTab(path: pngPath))
        try shoot(image, name: "editor-image", dark: true, height: 300)
    }

    @Test func longLinesBar() throws {
        let editors = scratch.editors()
        let line = String(repeating: "var a=1;", count: 3000)
        let surface = editors.makeSurface(for: FileTab(path: try scratch.file("bundle.min.js", line + "\n")))
        try shoot(surface, name: "editor-long-lines", dark: true, height: 200)
    }
}
