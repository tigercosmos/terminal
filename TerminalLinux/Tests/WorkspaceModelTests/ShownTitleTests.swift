//
//  ShownTitleTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// A title as every label shows it, and the model keeping the real one.
struct ShownTitleTests {
    @Test func proseShowsWhatAProgramHidesAndKeepsItsEmoji() {
        #expect(ShownTitle.prose("ab\u{202E}cd") == "ab\u{FFFD}cd")
        #expect(ShownTitle.prose("\u{2067}x\u{2069}") == "\u{FFFD}x\u{FFFD}")
        #expect(ShownTitle.prose("re\u{200B}port") == "re\u{FFFD}port")
        #expect(ShownTitle.prose("one\ntwo\tthree") == "one\u{240A}two\u{2409}three")
        #expect(ShownTitle.prose("bell\u{7}\u{85}") == "bell\u{2407}\u{FFFD}")
        for kept in ["✔️ done", "👨‍👩‍👧", "1️⃣", "🧑🏽‍💻 build", "🏴󠁧󠁢󠁳󠁣󠁴󠁿", "می‌خواهم", "vim notes.md", "<b>x</b> & y"] {
            #expect(ShownTitle.prose(kept) == kept, "\(kept.unicodeScalars.map(\.value))")
        }
    }

    @Test func aNameKeepsNothingInvisible() {
        #expect(ShownTitle.name("👨‍👩‍👧.txt") == "👨\u{FFFD}👩\u{FFFD}👧.txt")
        #expect(ShownTitle.name("invoice\u{202E}fdp.exe") == "invoice\u{FFFD}fdp.exe")
        #expect(ShownTitle.name("notes.md") == "notes.md")
    }

    @Test func aLongTitleIsCutToALineAfterOnlyItsStartIsRead() {
        #expect(ShownTitle.maximumBytes >= ShownTitle.maximumScalars * 4, "the cut always shows")
        let exactly = String(repeating: "x", count: ShownTitle.maximumScalars)
        #expect(ShownTitle.prose(exactly) == exactly, "a title that fits is not cut")

        for long in [
            String(repeating: "x", count: 1_000_000),
            String(repeating: "\u{05D0}", count: 500_000),
            String(repeating: "😀", count: 300_000),
            // One character: a base letter under a million marks.
            "e" + String(repeating: "\u{0301}", count: 1_000_000),
        ] {
            for shown in [ShownTitle.prose(long), ShownTitle.name(long)] {
                #expect(shown.unicodeScalars.count == ShownTitle.maximumScalars)
                #expect(shown.hasSuffix("…"))
            }
        }
    }

    /// The cut comes before the cleaning, so a joiner or a flag's tags left
    /// at the cut, with what they joined beyond it, are shown rather than
    /// kept invisible at the end.
    @Test func whatTheCutSplitsIsShown() {
        // 197 letters, the man and the joiner: the 199 scalars kept.
        let prefix = String(repeating: "x", count: ShownTitle.maximumScalars - 3)
        let joined = ShownTitle.prose(prefix + "👨\u{200D}👩" + String(repeating: "y", count: 10))
        #expect(joined == prefix + "👨\u{FFFD}…")
        let flag = ShownTitle.prose(
            String(repeating: "x", count: ShownTitle.maximumScalars - 4) + "🏴󠁧󠁢󠁳󠁣󠁴󠁿" + String(repeating: "y", count: 10)
        )
        #expect(flag.unicodeScalars.suffix(4).map(\.value) == [0x1F3F4, 0xFFFD, 0xFFFD, 0x2026])
    }

    @Test func boundedKeepsTheRealStringsStart() {
        #expect(ShownTitle.bounded("ab\u{202E}cd") == "ab\u{202E}cd")
        let long = ShownTitle.bounded(String(repeating: "\u{05D0}", count: 10_000))
        #expect(long.utf8.count == ShownTitle.maximumBytes && long.unicodeScalars.allSatisfy { $0 == "\u{05D0}" })
    }

    @Test func theModelKeepsTheRealTitleAndShowsTheCleanOne() throws {
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        let session = try #require(workspace.selectedSession)
        factory.surface(for: session)?.report(.titleChanged("ab\u{202E}cd"))

        #expect(session.title == "ab\u{202E}cd" && tab.displayTitle == "ab\u{202E}cd" && project.name == "ab\u{202E}cd")
        #expect(session.shownTitle == "ab\u{FFFD}cd")
        #expect(tab.shownTitle == "ab\u{FFFD}cd" && tab.focusedContent?.shownTitle == "ab\u{FFFD}cd")
        #expect(project.shownName == "ab\u{FFFD}cd")

        // The user's own names are prose too.
        tab.rename(to: "🧑🏽‍💻 \u{202D}api")
        project.rename(to: "srv\u{2060}")
        #expect(tab.displayTitle == "🧑🏽‍💻 \u{202D}api" && tab.shownTitle == "🧑🏽‍💻 \u{FFFD}api")
        #expect(project.name == "srv\u{2060}" && project.shownName == "srv\u{FFFD}")
    }

    @Test func aFileTitleIsShownAsAName() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let file = project.openFileToSide("/nowhere/👨‍👩‍👧.txt")
        let content = try #require(project.selectedTab?.allContents.first { $0.id == file.id })
        #expect(content.title == "👨‍👩‍👧.txt")
        #expect(content.shownTitle == "👨\u{FFFD}👩\u{FFFD}👧.txt")
    }
}
