//
//  FileDisplayTests.swift
//  TerminalLinux
//

import Foundation
import Testing
import TerminalCore

@testable import PanelFiles

/// The parts with no toolkit in them: how a name is drawn, the badge table,
/// and the refresh budget. Run with no display.
struct FileDisplayTests {
    @Test func namesShowEveryCharacterAsItself() {
        for name in ["plain.txt", "with space.md", "quote'd \"x\"", "<b>bold</b> &amp;", "日本語.txt", "ünïcödé", "emoji 🙂"] {
            #expect(FileNameDisplay.visible(name) == name)
        }
    }

    @Test func controlCharactersBecomeVisiblePictures() {
        #expect(FileNameDisplay.visible("a\nb") == "a\u{240A}b")
        #expect(FileNameDisplay.visible("tab\there") == "tab\u{2409}here")
        #expect(FileNameDisplay.visible("esc\u{1B}[31m") == "esc\u{241B}[31m")
        #expect(FileNameDisplay.visible("del\u{7F}") == "del\u{2421}")
        #expect(FileNameDisplay.visible("c1\u{9B}x") == "c1\u{FFFD}x")
    }

    /// `invoice\u{202E}fdp.exe` would draw as `invoiceexe.pdf`.
    @Test func bidiControlsDoNotReorderTheName() {
        let spoofed = "invoice\u{202E}fdp.exe"
        let shown = FileNameDisplay.visible(spoofed)
        #expect(shown == "invoice\u{FFFD}fdp.exe")
        for control in ["\u{200E}", "\u{200F}", "\u{061C}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}",
                        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"] {
            #expect(!FileNameDisplay.visible("a" + control + "b").unicodeScalars.contains(control.unicodeScalars.first!))
        }
        // Right-to-left text itself is left alone: only the controls go.
        #expect(FileNameDisplay.visible("שלום.txt") == "שלום.txt")
    }

    @Test func dotfilesAreHidden() {
        #expect(FileNameDisplay.isHidden(".env"))
        #expect(!FileNameDisplay.isHidden("env"))
    }

    @Test func badgesAreTheMacOSLetters() {
        let table: [(GitStatusModel.FileDecoration, String)] = [
            (.modified, "M"), (.added, "A"), (.untracked, "U"), (.deleted, "D"),
            (.renamed, "R"), (.copied, "C"), (.conflict, "!"), (.ignored, "I"),
        ]
        for (decoration, letter) in table {
            #expect(FileBadge.letter(decoration) == letter)
            #expect(FileBadge.allStyleClasses.contains(FileBadge.styleClass(decoration)))
        }
        // Added and untracked share macOS's green; renamed and copied its blue.
        #expect(FileBadge.styleClass(.added) == FileBadge.styleClass(.untracked))
        #expect(FileBadge.styleClass(.renamed) == FileBadge.styleClass(.copied))
    }

    @Test func refreshBudgetHoldsBackOnlySlowTrees() {
        var budget = RefreshBudget()
        #expect(budget.delay() == 0, "nothing measured yet")

        let end = Date()
        budget.record(duration: 0.005, end: end)
        #expect(budget.delay(at: end) == 0, "a small tree is never held back")

        // A second-long sync: the next waits nineteen seconds, keeping
        // unasked-for reads to 5% of the main thread.
        budget.record(duration: 1, end: end)
        #expect(abs(budget.delay(at: end) - 19) < 0.001)
        #expect(abs(budget.delay(at: end.addingTimeInterval(10)) - 9) < 0.001)
        #expect(budget.delay(at: end.addingTimeInterval(19)) == 0)

        budget.reset()
        #expect(budget.delay(at: end) == 0)
    }
}
