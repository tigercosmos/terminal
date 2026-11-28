//
//  AlacrittySessionQueryTests.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import Testing

@testable import AlacrittyHost

/// The viewport, selection, link, input-method, appearance, find and buffer
/// queries, against a real bash on a real PTY. Text the checks look for is
/// assembled by `printf`, so it appears verbatim only as output, never in the
/// echoed command line.
@Suite(.serialized)
struct AlacrittySessionQueryTests {
    @Test func scrollbackViewportAndOverscanRow() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        try await probe.expect("prompt") { session.visibleLines().contains("$") }
        #expect(!session.hasScrollback)
        #expect(session.displayOffset == 0)

        session.write("seq -f 'ROW-%g' 1 200\n")
        try await probe.expect("rows") {
            let lines = session.visibleLines()
            return lines.contains("ROW-200") && lines.last { !$0.isEmpty } == "$"
        }
        #expect(session.hasScrollback)
        let history = session.scrollbackLineCount
        #expect(history > 150)

        // At the live bottom there is no row below the viewport.
        let bottomOverscan: Bool? = session.withFrameSnapshot { _, overscan in overscan() != nil }
        #expect(bottomOverscan == false)

        session.scroll(toOffset: 10)
        #expect(session.displayOffset == 10)
        let lastVisibleAtTen = try #require(session.visibleLines().last)
        session.scroll(toOffset: 9)
        let lastVisibleAtNine = try #require(session.visibleLines().last)
        session.scroll(toOffset: 10)

        // The overscan row is the one a scroll of one line would reveal, and
        // fetching it leaves the live snapshot's cells readable.
        let reading = session.withFrameSnapshot { snapshot, overscan -> (String, String, String, Int)? in
            guard let cells = snapshot.cells else { return nil }
            let before = Self.text(cells, count: snapshot.columns)
            guard let row = overscan(), let rowCells = row.cells else { return nil }
            let below = Self.text(rowCells, count: row.columns)
            let after = Self.text(cells, count: snapshot.columns)
            return (before, after, below, row.columns)
        }
        let (before, after, below, columns) = try #require(reading.flatMap { $0 })
        #expect(before == after, "fetching the overscan row must not disturb the snapshot")
        #expect(columns == 80)
        #expect(below == lastVisibleAtNine && below != lastVisibleAtTen)

        session.scroll(toOffset: 1_000_000)
        #expect(session.displayOffset == history)
        session.scroll(toOffset: 0)
        #expect(session.displayOffset == 0)
    }

    @Test func selectionAndFind() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        let id = UUID().uuidString.prefix(8)
        let marker = "MARK-\(id)"
        session.write("printf 'MARK-%s\\n' \(id) \(id) \(id)\n")
        try await probe.expect("markers") {
            session.visibleLines().filter { $0 == marker }.count == 3
        }
        let line = try #require(session.visibleLines().firstIndex(of: marker))

        #expect(!session.hasSelection)
        #expect(session.selectionText() == nil)
        session.selectAll()
        #expect(session.hasSelection)
        #expect(session.selectionText()?.contains(marker) == true)
        session.clearSelection()
        #expect(!session.hasSelection)
        #expect(!session.extendSelection(line: line, column: 3, rightHalf: false))

        session.startSelection(line: line, column: 0, kind: .simple, rightHalf: false)
        session.updateSelection(line: line, column: marker.count - 1, rightHalf: true)
        #expect(session.selectionText() == marker)
        session.startSelection(line: line, column: 2, kind: .semantic, rightHalf: false)
        #expect(session.selectionText() == marker)
        session.startSelection(line: line, column: 0, kind: .simple, rightHalf: false)
        #expect(session.extendSelection(line: line, column: 3, rightHalf: true))
        #expect(session.selectionText() == "MARK")
        session.clearSelection()

        #expect(session.find(marker) == 3)
        let index = try #require(session.findStep(forward: true))
        #expect((0..<3).contains(index))
        #expect(session.selectionText() == marker)
        session.endFind()
        #expect(session.find("no such text \(id)") == 0)
        #expect(session.findStep(forward: true) == nil)
        session.endFind()
    }

    @Test func linksUnderACell() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        // `%s` splits each URL so the command line never contains it whole.
        session.write("printf 'see https://%s/path here\\n' example.com\n")
        session.write("printf '\\033]8;;https://%s/\\033\\\\LINK\\033]8;;\\033\\\\\\n' osc8.example\n")
        try await probe.expect("links") {
            let lines = session.visibleLines()
            return lines.contains("see https://example.com/path here") && lines.contains("LINK")
        }
        let lines = session.visibleLines()
        let plainLine = try #require(lines.firstIndex(of: "see https://example.com/path here"))
        let plain = try #require(session.url(atLine: plainLine, column: 10))
        #expect(plain == AlacrittyURLHit(
            value: "https://example.com/path",
            startLine: plainLine, startColumn: 4,
            endLine: plainLine, endColumn: 4 + "https://example.com/path".count - 1
        ))
        #expect(session.url(atLine: plainLine, column: 0) == nil)
        #expect(session.url(atLine: -1, column: 0) == nil)

        let linkLine = try #require(lines.firstIndex(of: "LINK"))
        #expect(session.url(atLine: linkLine, column: 1)?.value == "https://osc8.example/")
    }

    @Test func compositionAnchorThemeCursorStyleClearAndBuffer() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        try await probe.expect("prompt") { session.visibleLines().contains("$") }

        // At an idle prompt the anchor is the cursor.
        let cursor = try #require(session.withSnapshot { ($0.cursor_line, $0.cursor_column) })
        let anchor = try #require(session.compositionAnchor())
        #expect(anchor.line == cursor.0 && anchor.column == cursor.1)
        #expect(anchor.column == 2)

        var palette = AlacrittyPalette.xtermDefault(background: 0x102030)
        session.setTheme(palette)
        #expect(session.withSnapshot { $0.background } == 0x102030)
        palette.background = 0x1e1e1e
        session.setTheme(palette)

        session.setCursorStyle(shape: 2, blinking: true)
        let style = try #require(session.withSnapshot { ($0.cursor_shape, $0.cursor_blinking) })
        #expect(style.0 == 2 && style.1)

        let id = UUID().uuidString.prefix(8)
        session.write("printf 'BUF-%s\\n' \(id)\n")
        try await probe.expect("marker") { session.visibleLines().contains("BUF-\(id)") }
        let buffer = try #require(session.bufferText(scrollbackOnly: false))
        #expect(String(decoding: buffer, as: UTF8.self).contains("BUF-\(id)"))
        #expect(session.withKittySnapshot { $0.placements_len } == 0)

        session.clear()
        #expect(!session.visibleLines().contains("BUF-\(id)"))
        #expect(!session.hasScrollback)
    }

    /// `bufferTailText` against the whole buffer cut at its newline bytes,
    /// through the real bridge: coloured lines, rows soft-wrapped across the
    /// width, scrollback, and every count from one line to more than there are.
    @Test func bufferTailIsTheWholeBufferCutToItsLastLines() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        try await probe.expect("prompt") { session.visibleLines().contains("$") }
        let wide = String(repeating: "w", count: 190)
        session.write(
            "for i in $(seq 1 120); do printf '\\033[3%dmTAIL-%03d \\033[1m%s\\033[0m\\n' $((i%7+1)) $i "
                + "\"$([ $((i%9)) = 0 ] && echo \(wide))\"; done; printf 'TAIL-%s\\n' END\n"
        )
        try await probe.expect("lines") {
            let lines = session.visibleLines()
            return lines.contains("TAIL-END") && lines.last { !$0.isEmpty } == "$"
        }
        #expect(session.hasScrollback)

        let whole = try #require(session.bufferText(scrollbackOnly: false))
        let pieces = whole.split(separator: 0x0A, omittingEmptySubsequences: false)
        #expect(pieces.count > 100)
        for count in [1, 2, 3, 25, 24, 80, pieces.count - 1, pieces.count, pieces.count + 50] {
            let expected = Array(pieces.suffix(count).joined(separator: [0x0A]))
            #expect(session.bufferTailText(maxLines: count) == expected, "\(count) of \(pieces.count) lines")
        }
        #expect(session.bufferTailText(maxLines: 0) == [])
    }

    @Test func closedSessionAnswersEmpty() throws {
        let session = try makeShell()
        session.close()
        #expect(session.displayOffset == 0)
        #expect(!session.hasScrollback)
        #expect(session.selectionText() == nil)
        #expect(session.url(atLine: 0, column: 0) == nil)
        #expect(session.compositionAnchor() == nil)
        #expect(session.find("x") == 0)
        #expect(session.bufferText(scrollbackOnly: false) == nil)
        #expect(session.bufferTailText(maxLines: 10) == nil)
        #expect(session.withFrameSnapshot { _, _ in true } == nil)
    }

    @Test func lengthProtocolGrowsWhenTheTextDoes() {
        // Reports 3 bytes, then 5 once asked to fill: output arrived between.
        var lengths = [3, 5, 5]
        let bytes = AlacrittySession.readLengthProtocol { buffer, capacity in
            let length = lengths.removeFirst()
            if let buffer, capacity >= length {
                for index in 0..<length { buffer[index] = UInt8(ascii: "a") + UInt8(index) }
            }
            return length
        }
        #expect(bytes == Array("abcde".utf8))
        #expect(AlacrittySession.readLengthProtocol { _, _ in 0 }.isEmpty)
    }

    private static func text(_ cells: UnsafePointer<TerminalCell>, count: Int) -> String {
        var line = ""
        for index in 0..<count {
            if let scalar = UnicodeScalar(cells[index].ch) { line.unicodeScalars.append(scalar) }
        }
        while line.last == " " { line.removeLast() }
        return line
    }
}

/// A change of cell size alone — a move to a monitor with another scale keeps
/// the grid — must still reach the bridge, which answers the text-area size
/// queries and sizes Kitty images from it.
@Suite(.serialized)
struct AlacrittySessionCellSizeTests {
    @Test func cellSizeChangeReachesTheBridgeWithoutAGridChange() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        try await probe.expect("prompt") { session.visibleLines().contains("$") }
        // CSI 14 t: the text area in pixels, answered as CSI 4 ; height ; width t.
        // Echo goes off before the query, not with `read -s` after it: the
        // answer can come back before `read` has started, and the line
        // discipline then echoes it onto the line the result is printed on,
        // which no longer equals `AREA<…>`.
        let query = #"stty -echo; printf '\033[14t'; IFS= read -rs -d t reply; stty echo; "#
            + #"printf 'AREA<%s>\n' "${reply#*[}""#

        session.write(query + "\n")
        try await probe.expect("the 8x16 answer") { session.visibleLines().contains("AREA<4;384;640>") }

        let grid = AlacrittyGridSize(columns: 80, rows: 24)
        #expect(!session.resize(to: grid, cell: AlacrittyCellSize(width: 16, height: 32)),
                "the grid did not change")
        session.write(query + "\n")
        try await probe.expect("the 16x32 answer") { session.visibleLines().contains("AREA<4;768;1280>") }
    }
}
