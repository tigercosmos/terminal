//
//  TabSwitcherPreviewTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import ShellSidebar

/// The switcher cards' text bounds hold for any text, however it is built:
/// a file or a screen is untrusted, and one character can be a base letter
/// under a million combining marks. No display needed.
struct TabSwitcherPreviewTests {
    /// One grapheme cluster longer than everything a card may show.
    private static let enormousCluster = "a" + String(repeating: "\u{0301}", count: 1_000_000)

    @Test func aFilesExcerptIsBoundedThoughOneCharacterIsLongerThanTheBound() {
        for location in [nil, 0, 500_000] as [Int?] {
            let excerpt = TabSwitcherPreview.excerpt("x\n" + Self.enormousCluster + "\nlast", aroundUTF16: location)
            #expect(
                excerpt.utf16.count <= TabSwitcherPreview.excerptUTF16Units,
                "around \(String(describing: location)): \(excerpt.utf16.count) UTF-16 units"
            )
        }
    }

    @Test func aTerminalsTextIsBoundedThoughOneCharacterIsLongerThanTheBound() {
        let limit = (TabSwitcherPreview.terminalColumns + 1) * TabSwitcherPreview.terminalLines * 4
        let text = TabSwitcherPreview.terminalText("$ ls\n" + Self.enormousCluster)
        #expect(text.unicodeScalars.count <= limit, "\(text.unicodeScalars.count) scalars")
    }

    /// The bounds cut on a scalar boundary: no lone surrogate half, at
    /// either end, wherever the cut falls.
    @Test func anExcerptNeverSplitsASurrogatePair() {
        let emoji = String(repeating: "\u{1F600}", count: 5_000)
        for location in [0, 1, 1_201, 1_202, 2_401] {
            let excerpt = TabSwitcherPreview.excerpt(emoji, aroundUTF16: location)
            #expect(!excerpt.isEmpty && excerpt.unicodeScalars.allSatisfy { $0 == "\u{1F600}" }, "around \(location)")
            #expect(excerpt.utf16.count <= TabSwitcherPreview.excerptUTF16Units)
        }
    }

    /// Ordinary text still reads as before: lines and columns.
    @Test func ordinaryTextKeepsItsLinesAndColumns() {
        let line = String(repeating: "é", count: 300)
        let excerpt = TabSwitcherPreview.excerpt("one\n\(line)\nthree", aroundUTF16: nil)
        #expect(excerpt == "one\n\(String(repeating: "é", count: TabSwitcherPreview.excerptColumns))\nthree")
        #expect(TabSwitcherPreview.terminalText("$ echo hi\nhi\n$ \n\n") == "$ echo hi\nhi\n$ ")
    }
}
