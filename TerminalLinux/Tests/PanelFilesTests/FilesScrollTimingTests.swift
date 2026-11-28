//
//  FilesScrollTimingTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing

@testable import PanelFiles

/// How long scrolling a folder of 5,000 files takes, page by page: a
/// measurement for a person to read, not an assertion, so it runs only when
/// asked, with `PANEL_FILES_TIMING=<file to append the numbers to>`, on an
/// isolated display (never `:0`):
/// `DISPLAY=:97 GDK_BACKEND=x11 PANEL_FILES_TIMING=/tmp/timing.txt swift test --filter FilesScrollTimingTests`.
///
/// Each step scrolls one page, then does what a frame does for the list —
/// binds the rows that came into view (allocation) and draws them into a
/// render node (snapshot) — and times that. Rasterizing the node is left
/// out: it costs the same whatever the icons are. The folder's names cycle
/// through the extensions and names a project has, so the icons are many
/// and mostly different from one page to the next.
///
/// Nested in `FilesPanelTests` for its `.serialized`, like the screenshots.
extension FilesPanelTests {
// Where the numbers go: `PANEL_FILES_TIMING`, unless the display is the
// desktop's.
@Suite(.enabled("PANEL_FILES_TIMING names a file, on an isolated display") {
    await GtkTestDisplay.shotsDirectory(from: "PANEL_FILES_TIMING") != nil && TestDisplay.check()
})
struct ScrollTiming {
    static let names = [
        "swift", "ts", "tsx", "js", "jsx", "json", "md", "py", "rs", "go", "c", "h", "cpp", "hpp", "java", "kt",
        "rb", "php", "cs", "html", "css", "scss", "yml", "yaml", "toml", "xml", "sh", "zsh", "sql", "png", "jpg",
        "svg", "gif", "pdf", "zip", "gz", "lock", "txt", "log", "csv", "vue", "svelte", "dart", "lua", "ex", "hs",
        "test.ts", "spec.js", "d.ts", "config.js", "qqq", "unknown", "dat", "bin", "o", "wasm", "proto", "graphql",
    ]

    @Test func scrollAFolderOfFiveThousandFiles() async throws {
        let output = try #require(GtkTestDisplay.shotsDirectory(from: "PANEL_FILES_TIMING"))
        let root = try TestSandbox.directory("timing")
        let big = root + "/big"
        try FileManager.default.createDirectory(atPath: big, withIntermediateDirectories: false)
        for index in 0..<5000 {
            let name = index % 25 == 0
                ? ["package.json", "Dockerfile", "Makefile", ".gitignore", "README.md", "Cargo.toml"][index / 25 % 6] + "-\(index)"
                : String(format: "file-%04d.", index) + Self.names[index % Self.names.count]
            FileManager.default.createFile(atPath: big + "/" + name, contents: nil)
        }

        let harness = PanelHarness(root: root)
        defer { harness.close() }
        gtk_window_set_default_size(terminal_gtk_window(harness.window), 300, 700)
        gtk_window_present(terminal_gtk_window(harness.window))
        await spin(300)

        let opened = Date()
        try harness.toggle(big)
        await until("the folder's listing", timeout: 30) { harness.panel.store.elements.count > 5000 }
        harness.settle()
        let firstLook = Date().timeIntervalSince(opened)
        print("listed \(harness.panel.store.elements.count) rows in \(firstLook) s")

        let adjustment = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(harness.panel.scrolled))
        var report = ["== \(Date()) \(ProcessInfo.processInfo.environment["PANEL_FILES_TIMING_LABEL"] ?? "")",
                      String(format: "open folder of 5000 → listed and laid out: %.1f ms", firstLook * 1000)]
        let rows = harness.panel.store.elements.count
        for pass in ["cold", "warm"] {
            ListView.scrollTo(harness.panel.list, position: 0)
            harness.settle()
            var steps: [Double] = []
            // A page at a time: each step brings the row a page below the
            // last one into view, at the bottom edge — 35 rows of 20 pixels.
            for position in stride(from: 35, to: rows, by: 35) {
                let before = gtk_adjustment_get_value(adjustment)
                let start = DispatchTime.now().uptimeNanoseconds
                #expect(ListView.scrollTo(harness.panel.list, position: UInt32(position)))
                drainMainLoop()
                allocate(harness.content, width: 300, height: 700)
                try snapshot(harness.window)
                steps.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                #expect(gtk_adjustment_get_value(adjustment) > before, "step \(position) scrolled")
                // Lets anything sent to the main queue — decoded icons — land
                // between frames, as it would between real ones.
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            let sorted = steps.sorted()
            func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            report.append(String(
                format: "%@ pass: %d pages, per page median %.2f ms, p95 %.2f ms, max %.2f ms, total %.0f ms",
                pass, steps.count, percentile(0.5), percentile(0.95), sorted.last ?? 0, steps.reduce(0, +)
            ))
        }
        let text = report.joined(separator: "\n") + "\n"
        print(text)
        let handle = FileHandle(forWritingAtPath: output) ?? {
            FileManager.default.createFile(atPath: output, contents: nil)
            return FileHandle(forWritingAtPath: output)!
        }()
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        handle.closeFile()
    }

    /// The window drawn into a render node, as a frame draws it.
    private func snapshot(_ window: UnsafeMutablePointer<GtkWidget>) throws {
        let paintable = gtk_widget_paintable_new(window)!
        defer { g_object_unref(UnsafeMutableRawPointer(paintable)) }
        let snapshot = gtk_snapshot_new()!
        gdk_paintable_snapshot(paintable, snapshot, Double(gtk_widget_get_width(window)), Double(gtk_widget_get_height(window)))
        if let node = gtk_snapshot_free_to_node(snapshot) { gsk_render_node_unref(node) }
    }
}
}
