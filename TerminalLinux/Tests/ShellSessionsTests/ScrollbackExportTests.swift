//
//  ScrollbackExportTests.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import Foundation
import GtkTestSupport
import TerminalPane
import TestScratch
import Testing
import WorkspaceModel

@testable import ShellSessions

/// What closing a terminal saves: `exportScrollback(maxLines:)`, the
/// history capture's read of the bridge's styled dump.
struct ScrollbackCutTests {
    /// The two reviews disagreed on whether splitting the dump's text on
    /// "\n" cuts it. The dump ends rows with CR LF, and Swift makes CR LF
    /// one `Character`, which is not "\n": the split finds nothing, so the
    /// cut has to be made on bytes.
    @Test func crLFIsOneCharacterSoACharacterSplitFindsNoRows() {
        let dump = "first\r\nsecond\r\nthird\r\n"
        #expect(dump.split(separator: "\n", omittingEmptySubsequences: false).count == 1)
        #expect(Array(dump.utf8).split(separator: 0x0A, omittingEmptySubsequences: false).count == 4)
    }
}

/// Whether GTK and libadwaita could open a display for this test process; a
/// terminal is GTK widgets even before it is in a window. CI has none, so
/// these are reported as skipped there. Locally, run under an isolated Xvfb,
/// never the desktop's display:
/// `DISPLAY=:110 GDK_BACKEND=x11 GTK_A11Y=none swift test --filter ShellSessionsTests`.
enum SessionsTestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.namesPrivateDisplay && GtkTestDisplay.open(adwaita: true)
}

@Suite(.serialized, .enabled(if: SessionsTestDisplay.isAvailable, "needs a display other than :0"))
struct ScrollbackExportTests {
    /// A shell that printed 2,000 rows, then erased the bottom ten rows of
    /// its screen: the cap keeps the last rows of output — not the whole
    /// dump, which is what a cut on `Character` "\n" kept, and not the
    /// blank rows below the output, which the history drops anyway.
    @Test func theCapKeepsTheLastRowsOfOutput() async throws {
        let home = ScratchDirectory.make(prefix: "sessions-export")
        let workspace = Workspace()
        let factory = TerminalSurfaceFactory(effects: TerminalSurfaceEffects(
            openURL: { _, _ in }, confirmURL: { _, _, _ in }, revealFile: { _, _ in }
        ))
        factory.makeLaunch = { _ in
            TerminalPaneLaunch(
                workingDirectory: home.path,
                // On a 24-row screen: 1978…1990 above "last", ten blank rows
                // below it.
                command: ["/bin/sh", "-c", "seq 1 2000; printf '\\033[10A\\033[Jlast'; exec sleep 60"],
                environment: ["HOME": home.path]
            )
        }
        workspace.surfaceFactory = factory
        let session = workspace.newProject().sessions[0]
        let surface = try #require(session.surface as? TerminalSurface)
        defer {
            surface.close()
            TerminalPane.finishClosing()
        }
        surface.pane.startShell(grid: AlacrittyGridSize(columns: 80, rows: 24))
        let terminal = try #require(surface.pane.session)
        let deadline = Date().addingTimeInterval(10)
        while terminal.visibleLines().contains("last") == false, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let whole = try #require(terminal.bufferText(scrollbackOnly: false))
        let wholeRows = whole.split(separator: 0x0A, omittingEmptySubsequences: false)
        try #require(wholeRows.count > 2_000, "the dump holds the output (\(wholeRows.count) rows)")
        #expect(wholeRows.suffix(11).allSatisfy { $0.isEmpty || $0.elementsEqual([0x0D]) },
                "and ends with the blank rows")

        // Each row as it reads, its colours — the palette's, styled by the
        // dump — left out.
        func visibleRows(_ text: String) -> [String] {
            Array(text.utf8).split(separator: 0x0A, omittingEmptySubsequences: false).map {
                String(decoding: $0, as: UTF8.self)
                    .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            }
        }
        let rows = visibleRows(try #require(surface.exportScrollback(maxLines: 5)))
        #expect(rows == ["1987\r", "1988\r", "1989\r", "1990\r", "last\r"],
                "the last five rows of output (\(rows.count) rows, ending \(rows.suffix(6)))")
        #expect(visibleRows(surface.exportScrollback(maxLines: 1) ?? "") == ["last\r"],
                "one row is the last one written")
        let everything = try #require(surface.exportScrollback(maxLines: Int.max))
        #expect(Array(everything.utf8) == Array(whole.dropLast(21)),
                "with no cap, the whole dump less its blank rows and final line feed")
    }

    /// A line of output and then 600 blank lines — far more than the 500
    /// kept and the screenful read past them: the tail first read is all
    /// blank, and the history must still keep the line, as the export of
    /// the whole dump did.
    @Test func aLongBlankTailDoesNotDisplaceTheLastOutput() async throws {
        let home = ScratchDirectory.make(prefix: "sessions-export-blank")
        let workspace = Workspace()
        let factory = TerminalSurfaceFactory(effects: TerminalSurfaceEffects(
            openURL: { _, _ in }, confirmURL: { _, _, _ in }, revealFile: { _, _ in }
        ))
        factory.makeLaunch = { _ in
            TerminalPaneLaunch(
                workingDirectory: home.path,
                command: ["/bin/sh", "-c", "printf 'keep-me\\n'; yes '' | head -n 600; exec sleep 60"],
                environment: ["HOME": home.path]
            )
        }
        workspace.surfaceFactory = factory
        let session = workspace.newProject().sessions[0]
        let surface = try #require(session.surface as? TerminalSurface)
        defer {
            surface.close()
            TerminalPane.finishClosing()
        }
        surface.pane.startShell(grid: AlacrittyGridSize(columns: 80, rows: 24))
        let terminal = try #require(surface.pane.session)
        func rows() -> Int {
            (terminal.bufferText(scrollbackOnly: false) ?? []).split(separator: 0x0A, omittingEmptySubsequences: false).count
        }
        let deadline = Date().addingTimeInterval(10)
        while rows() <= 600, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(rows() > 600, "the blank lines reached the buffer (\(rows()) rows)")
        let kept = try #require(surface.exportScrollback(maxLines: 500), "a history, not none")
        let shown = kept.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        #expect(shown == "keep-me\r", "the last line written, its blank rows dropped (\(shown.debugDescription))")
    }
}
