//
//  RecentTextTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// `pane.read`'s text from the export's newest lines only, against what it
/// was when every read took the whole export: the same text, byte for byte,
/// for every shape of buffer that decides it differently.
@MainActor
struct RecentTextTests {
    /// The read before `exportRecentLines`: the whole export's last 128 KiB
    /// through TerminalCore's preview.
    static func wholeExportText(_ export: String, lines: Int, columns: Int) -> String? {
        let byteLimit = 128 * 1024
        let utf8 = export.utf8
        let startedMidStream = utf8.count > byteLimit
        let tail = startedMidStream ? String(decoding: utf8.suffix(byteLimit), as: UTF8.self) : export
        return TerminalHistoryText.preview(
            from: tail, maxLines: lines, maxColumns: columns, startedMidStream: startedMidStream
        )
    }

    static func rows(_ count: Int, _ row: (Int) -> String) -> String {
        (1...count).map(row).joined(separator: "\r\n")
    }

    /// The screen's unused rows below a prompt, as the export ends.
    static let screenBelow = String(repeating: "\r\n", count: 30)

    static let buffers: [(name: String, export: String)] = [
        ("a short buffer", rows(30) { "\u{1B}[1mline \($0)\u{1B}[0m" } + screenBelow),
        ("a full coloured scrollback", rows(12_000) {
            "\u{1B}[0;38;2;1;2;\($0 % 255)mline \($0) " + String(repeating: ".", count: 80) + "\u{1B}[0m"
        } + screenBelow),
        ("lines long enough that the newest exceed 128 KiB", rows(3_000) { "\($0) " + String(repeating: "x", count: 200) }),
        ("more blank lines below the text than the first ask holds", rows(2_000) { "text \($0)" }
            + String(repeating: "\r\n   ", count: 3_000)),
        ("a few lines, each longer than the 128 KiB the read keeps", rows(10) { "\($0) " + String(repeating: "y", count: 50_000) }),
        ("an empty screen", screenBelow),
    ]

    @Test(arguments: [(1, 400), (80, 400), (500, 400), (500, 5)])
    func theTextIsTheWholeExportsByteForByte(lines: Int, columns: Int) throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.visibleText = "viewport"
        for buffer in Self.buffers {
            surface.scrollback = buffer.export
            let expected = Self.wholeExportText(buffer.export, lines: lines, columns: columns)
                ?? session.automationVisibleText(maxLines: lines, maxColumns: columns)
            let text = session.automationRecentText(maxLines: lines, maxColumns: columns)
            #expect(text == expected, "\(buffer.name), \(lines) lines of \(columns) columns")
        }
    }

    /// The point of it: a full scrollback is read as its newest lines, in
    /// one ask, not as the whole of it.
    @Test func aFullScrollbackIsReadInOneBoundedAsk() throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.scrollback = Self.buffers[1].export
        _ = session.automationRecentText(maxLines: 80, maxColumns: 400)
        #expect(surface.recentLineAsks == [1_080])

        // Only blank rows in the first ask: asked again for more.
        surface.scrollback = Self.buffers[3].export
        _ = session.automationRecentText(maxLines: 80, maxColumns: 400)
        #expect(surface.recentLineAsks.suffix(2) == [1_080, 4_320])
    }
}
