//
//  DiffScreenshotTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import GtkTestSupport
@testable import ShellDiff
import TerminalCore
import TestScratch
import Testing
import WorkspaceModel

/// Renders a real comparison, light and dark, to PNGs for a person to look
/// at. Runs only when `DIFF_SHOTS_DIR` names a directory, and presents a
/// window — so only ever run it on an isolated Xvfb:
/// `DIFF_SHOTS_DIR=/tmp/shots DISPLAY=:84 GDK_BACKEND=x11 swift test --filter DiffScreenshotTests`.
@MainActor
// Serialized: the two cases flip the one process-wide dark setting.
@Suite(
    .serialized,
    .enabled(
        if: TestDisplay.check() && GtkTestDisplay.shotsDirectory(from: "DIFF_SHOTS_DIR") != nil,
        "DIFF_SHOTS_DIR names a directory, on an isolated display"
    ),
    .failsOnGLibProblems
)
struct DiffScreenshotTests {
    private static let darkColors = ThemeColors(
        terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3b82f6",
        added: "#3fb950", removed: "#f85149", sidebarBackground: "#252526"
    )
    private static let lightColors = ThemeColors(
        terminalBackground: "#ffffff", terminalForeground: "#1f2328", accent: "#0969da",
        added: "#1a7f37", removed: "#cf222e", sidebarBackground: "#f6f8fa"
    )

    @Test(arguments: [true, false])
    func renderARealDiff(dark: Bool) async throws {
        let directory = try #require(GtkTestDisplay.shotsDirectory(from: "DIFF_SHOTS_DIR"))
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../../TerminalCore/Sources/TerminalCore/CompareDiff.swift")
        let old = try String(contentsOf: source.standardizedFileURL, encoding: .utf8)
        // An edit of the kind a review shows: a doc comment reworded, a
        // constant changed, a block removed, a function added.
        var new = old.replacingOccurrences(of: "public static let maxAlignedLines = 20_000", with: "public static let maxAlignedLines = 25_000")
        new = new.replacingOccurrences(
            of: "    /// Splits text into the lines a text view lays out, so a line index here is\n",
            with: "    /// Splits text into lines exactly as the text view lays them out, so a line index here is\n"
        )
        new = new.replacingOccurrences(
            of: "        var removed = Set<Int>()\n        var inserted = Set<Int>()\n",
            with: "        var removed: Set<Int> = []\n        var inserted: Set<Int> = []\n        removed.reserveCapacity(difference.removals.count)\n"
        )
        if let range = new.range(of: "    /// Byte offset where each line starts") {
            new.insert(contentsOf: "    /// Whether two texts split into the same lines.\n    public static func sameLines(_ a: String, _ b: String) -> Bool {\n        lines(a) == lines(b)\n    }\n\n", at: range.lowerBound)
        }
        if let start = new.range(of: "        let difference = new.difference(from: old)\n        guard !difference.isEmpty else { return alignment }\n") {
            new.replaceSubrange(start, with: "        let difference = new.difference(from: old)\n")
        }

        let repo = try ScratchRepository.make()
        try repo.write("CompareDiff.swift", old)
        let oid = try repo.commit("Align the columns of a comparison")
        try repo.write("CompareDiff.swift", new)

        let settings = gtk_settings_get_default()
        Widgets.setProperty(UnsafeMutableRawPointer(settings!), "gtk-application-prefer-dark-theme", dark)
        let compare = CompareTab(
            repository: repo.directory, path: "CompareDiff.swift", sides: .revision(oid: oid, name: "main")
        )
        let surface = DiffSurface(compare: compare, appearance: DiffAppearance(
            fontFamily: "", fontSize: 13, colors: dark ? Self.darkColors : Self.lightColors, isDark: dark
        ))
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 1400, 820)
        gtk_window_set_child(terminal_gtk_window(window), surface.widget)
        gtk_window_present(terminal_gtk_window(window))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(await waitUntil { surface.layout != nil })

        // Put the caret on a committed line inside the first change's
        // neighbourhood, and scroll so the changes are in view.
        surface.focus()
        surface.goToNextChange()
        surface.goToNextChange()
        let caret = surface.newColumn.caretLine
        surface.newColumn.placeCaret(atLine: max(0, caret - 2))
        _ = await waitUntil { surface.annotationText != nil }
        // A typed edit, to show the dirty mark and a live re-align.
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(surface.newColumn.buffer, &iter, Int32(caret + 1))
        gtk_text_buffer_insert(surface.newColumn.buffer, &iter, "        // typed just now\n", -1)
        _ = await waitUntil(seconds: 2) { surface.layout?.new.lineCount == CompareDiff.lines(surface.newColumn.text).count }
        await spin(600)
        let path = (directory as NSString).appendingPathComponent(dark ? "diff-dark.png" : "diff-light.png")
        #expect(WidgetSnapshot.savePNG(of: window, to: path))
    }
}
