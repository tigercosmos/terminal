//
//  DiffLayoutTests.swift
//  TerminalLinux
//

@testable import ShellDiff
import TerminalCore
import Testing

/// The alignment, pure: lines in, rows, gaps and tints out. The invariants
/// are checked on every pair of small files over a two-letter alphabet,
/// with and without a trailing newline, so every shape of change block —
/// at the start, the end, back to back, one side empty — is covered.
@MainActor
struct DiffLayoutTests {
    /// Every sequence of up to `length` lines over `alphabet`.
    private static func sequences(_ alphabet: [String], upTo length: Int) -> [[String]] {
        var all: [[String]] = [[]]
        var frontier: [[String]] = [[]]
        for _ in 0..<length {
            frontier = frontier.flatMap { prefix in alphabet.map { prefix + [$0] } }
            all += frontier
        }
        return all
    }

    /// A file's lines as a text view has them: never zero lines, and a
    /// trailing newline is a final empty line.
    private static func files() -> [[String]] {
        sequences(["a", "b"], upTo: 4).flatMap { lines -> [[String]] in
            let text = lines.joined(separator: "\n")
            return [CompareDiff.lines(text), CompareDiff.lines(text + "\n")]
        }
    }

    @Test func everyPairOfSmallFilesLevelsCorrectly() {
        let files = Self.files()
        var checked = 0
        for old in files {
            for new in files {
                let layout = DiffLayout.make(old: old, new: new)
                check(layout, old: old, new: new)
                checked += 1
            }
        }
        #expect(checked == files.count * files.count)
        #expect(checked > 900)
    }

    private func check(_ layout: DiffLayout, old: [String], new: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        let alignment = CompareDiff.align(old: old, new: new)
        let context = "old \(old) new \(new)"
        #expect(!layout.isUnaligned)
        #expect(layout.old.rowCount == layout.new.rowCount, "columns differ in height: \(context)")
        #expect(layout.old.lineCount == old.count && layout.new.lineCount == new.count)
        #expect(layout.old.changedLines == alignment.removedLines, "\(context)")
        #expect(layout.new.changedLines == alignment.addedLines, "\(context)")

        for (column, lines) in [(layout.old, old), (layout.new, new)] {
            #expect(column.rowOffsets.count == lines.count)
            // Rows ascend strictly, and each is the one before it plus one
            // plus the gap before the line.
            var expected = 0
            for line in lines.indices {
                expected += column.gapsBefore[line] ?? 0
                #expect(column.rowOffsets[line] == expected, "row of line \(line): \(context)")
                expected += 1
            }
            #expect(column.trailingRows >= 0)
            #expect(column.rowCount == expected + column.trailingRows)
            let changed = Set(column.changedLines)
            for (line, rows) in column.gapsBefore {
                #expect(rows > 0)
                #expect(line >= 0 && line < lines.count, "gap past the end: \(context)")
                #expect(!changed.contains(line), "gap on a changed line: \(context)")
                #expect(!(line == lines.count - 1 && lines[line].isEmpty), "gap on a final empty line: \(context)")
            }
            for (line, range) in column.highlights {
                #expect(changed.contains(line), "highlight on an unchanged line: \(context)")
                #expect(range.lowerBound >= 0 && range.upperBound <= lines[line].unicodeScalars.count)
            }
        }

        // Matching lines pair up in order and share a row.
        let removed = Set(alignment.removedLines)
        let added = Set(alignment.addedLines)
        let oldKept = old.indices.filter { !removed.contains($0) }
        let newKept = new.indices.filter { !added.contains($0) }
        #expect(oldKept.count == newKept.count, "\(context)")
        for (oldLine, newLine) in zip(oldKept, newKept) {
            #expect(old[oldLine] == new[newLine])
            // A final empty line whose gap had nowhere to go sits higher on
            // its side; every other pair is level.
            let movedEnd = (oldLine == old.count - 1 && old[oldLine].isEmpty)
                || (newLine == new.count - 1 && new[newLine].isEmpty)
            if !movedEnd {
                #expect(
                    layout.old.rowOffsets[oldLine] == layout.new.rowOffsets[newLine],
                    "pair \(oldLine)/\(newLine) not level: \(context)"
                )
            }
        }

        // Hunks cover the changed lines exactly, top to bottom.
        #expect(layout.hunks.flatMap { Array($0.oldLines) } == alignment.removedLines)
        #expect(layout.hunks.flatMap { Array($0.newLines) } == alignment.addedLines)
        for hunk in layout.hunks {
            #expect(hunk.rows == max(hunk.oldLines.count, hunk.newLines.count))
            if let first = hunk.oldLines.first { #expect(layout.old.rowOffsets[first] == hunk.row) }
            if let first = hunk.newLines.first { #expect(layout.new.rowOffsets[first] == hunk.row) }
        }
        #expect(layout.hunks.map(\.row) == layout.hunks.map(\.row).sorted())
        #expect(layout.hunks.isEmpty == !alignment.hasChanges)
    }

    @Test func gapsMatchCompareDiffExceptAtTheEnd() {
        let old = ["a", "x", "y", "b", "c"]
        let new = ["a", "b", "n1", "n2", "c", "d"]
        let layout = DiffLayout.make(old: old, new: new)
        let alignment = CompareDiff.align(old: old, new: new)
        // macOS's gaps, minus the one keyed past the last line, which this
        // layout keeps as trailing rows rather than dropping.
        var oldGaps = alignment.oldGaps
        oldGaps[old.count] = nil
        #expect(layout.old.gapsBefore == oldGaps)
        #expect(layout.new.gapsBefore == alignment.newGaps.filter { $0.key < new.count })
        #expect(layout.old.trailingRows == 1)
        #expect(layout.new.trailingRows == 0)
        #expect(layout.old.rowCount == layout.new.rowCount)
    }

    @Test func aGapBeforeAFinalEmptyLineBecomesTrailingRows() {
        // "x" removed just before the final empty line: the right side's gap
        // would sit on a line with no character to carry it.
        let layout = DiffLayout.make(oldText: "a\nx\n", newText: "a\n")
        #expect(layout.new.gapsBefore.isEmpty)
        #expect(layout.new.trailingRows == 1)
        #expect(layout.new.rowOffsets == [0, 1])
        #expect(layout.old.rowOffsets == [0, 1, 2])
        #expect(layout.old.rowCount == 3 && layout.new.rowCount == 3)
    }

    @Test func anEmptySideIsAllGap() {
        let layout = DiffLayout.make(oldText: "", newText: "one\ntwo\nthree")
        #expect(layout.new.changedLines == [0, 1, 2])
        // The old side's one empty line is the file's last: all the space is
        // trailing.
        #expect(layout.old.gapsBefore.isEmpty)
        #expect(layout.old.trailingRows == 2)
        #expect(layout.hunks.count == 1)
    }

    @Test func identicalFilesHaveNoChanges() {
        let layout = DiffLayout.make(oldText: "a\nb\nc\n", newText: "a\nb\nc\n")
        #expect(layout.hunks.isEmpty)
        #expect(layout.old == layout.new)
        #expect(layout.old.rowOffsets == [0, 1, 2, 3])
    }

    @Test func tooLargeFilesAreShownUnalignedButEquallyTall() {
        let old = Array(repeating: "x", count: CompareDiff.maxAlignedLines + 1)
        let layout = DiffLayout.make(old: old, new: ["x", "y"])
        #expect(layout.isUnaligned)
        #expect(layout.hunks.isEmpty)
        #expect(layout.old.changedLines.isEmpty && layout.new.changedLines.isEmpty)
        #expect(layout.old.rowCount == layout.new.rowCount)
        #expect(layout.new.trailingRows == old.count - 2)
    }

    // MARK: - Intra-line

    @Test func changedRangesSkipTheCommonEnds() {
        let ranges = DiffLayout.changedRanges("let value = 1", "let value = 42")
        #expect(ranges?.old == 12..<13)
        #expect(ranges?.new == 12..<14)
        // Offsets are Unicode scalars, as GTK counts characters.
        let accented = DiffLayout.changedRanges("café ok", "café no")
        #expect(accented?.old == 5..<7)
        // A pure insertion inside the line: nothing on the old side.
        let inserted = DiffLayout.changedRanges("ab", "aXb")
        #expect(inserted?.old == 1..<1)
        #expect(inserted?.new == 1..<2)
    }

    @Test func changedRangesGiveUpWhenNothingIsShared() {
        #expect(DiffLayout.changedRanges("abc", "xyz") == nil)
        #expect(DiffLayout.changedRanges("same", "same") == nil)
        let long = String(repeating: "a", count: DiffLayout.maxHighlightedLineLength + 1)
        #expect(DiffLayout.changedRanges(long, long + "b") == nil)
    }

    @Test func pairedChangedLinesGetHighlights() {
        let layout = DiffLayout.make(old: ["keep", "value = 1", "keep"], new: ["keep", "value = 2", "keep"])
        #expect(layout.old.highlights == [1: 8..<9])
        #expect(layout.new.highlights == [1: 8..<9])
    }

    // MARK: - Navigation

    @Test func hunksNavigateByRow() {
        let layout = DiffLayout.make(
            old: ["a", "b", "c", "d", "e", "f"], new: ["a", "B", "c", "d", "E", "f", "g"]
        )
        #expect(layout.hunks.map(\.row) == [1, 4, 6])
        #expect(layout.hunk(after: -1)?.row == 1)
        #expect(layout.hunk(after: 1)?.row == 4)
        #expect(layout.hunk(after: 6) == nil)
        #expect(layout.hunk(before: 4)?.row == 1)
        #expect(layout.hunk(before: 1) == nil)
        #expect(layout.new.line(atRow: 6) == 6)
        #expect(layout.old.line(atRow: 6) == nil)
    }
}
