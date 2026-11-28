//
//  PaneScrollFractionTests.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import Foundation
import GtkTestSupport
import TestScratch
import Testing

@testable import TerminalPane

/// Whether GTK could open a display for this test process: a pane is made of
/// GTK widgets even before it is in a window. CI has none, so these tests are
/// reported as skipped there. Locally, run under an isolated Xvfb, never the
/// desktop's display:
/// `DISPLAY=:110 GDK_BACKEND=x11 GTK_A11Y=none swift test --filter TerminalPaneTests`.
enum PaneTestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.namesPrivateDisplay && GtkTestDisplay.open(adwaita: false)
}

/// The overlay scrollbar's drag, `scroll(toFraction:)`, on a pane whose
/// shell is running and whose scrollback grows without a frame being drawn.
@Suite(.serialized, .enabled(if: PaneTestDisplay.isAvailable, "needs a display other than :0"))
struct PaneScrollFractionTests {
    /// The pane is in no window, so it never draws: whatever history the
    /// last frame saw — none — is not what the shell has printed since. The
    /// drag must land where the thumb points in the history there is now,
    /// as the macOS view measures it at every motion.
    @Test func aDragMeasuresTheScrollbackAsItIsNow() async throws {
        let home = ScratchDirectory.make(prefix: "pane-scroll")
        let pane = TerminalPane(launch: TerminalPaneLaunch(
            workingDirectory: home.path,
            command: ["/bin/sh", "-c", "seq 1 300; exec sleep 60"],
            environment: ["HOME": home.path]
        ))
        defer {
            pane.close()
            TerminalPane.finishClosing()
        }
        pane.startShell(grid: AlacrittyGridSize(columns: 80, rows: 24))
        let session = try #require(pane.session)
        let deadline = Date().addingTimeInterval(10)
        while session.scrollbackLineCount < 270, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let history = session.scrollbackLineCount
        try #require(history >= 270, "the shell printed into the scrollback (\(history) rows)")
        #expect(pane.statistics.framesDrawn == 0, "no frame was drawn")

        pane.scroll(toFraction: 0)
        #expect(session.displayOffset == history, "the top of the thumb's travel is the oldest row")
        pane.scroll(toFraction: 0.5)
        let halfway = history - Int((Double(history) * 0.5).rounded())
        #expect(session.displayOffset == halfway, "halfway is halfway through the history there is")
        pane.scroll(toFraction: 1)
        #expect(session.displayOffset == 0, "and the bottom is the live screen")
    }
}
