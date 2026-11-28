//
//  DiffLayout.swift
//  TerminalLinux
//
//  The row model of terminal/CompareDiffView.swift (`applyAlignment`,
//  `rowOffsets`, the hover row-to-line map) at c8401e4, plus what the GTK
//  columns need that macOS does not: a trailing gap, hunks to navigate, and
//  intra-line ranges.
//

import Foundation
import TerminalCore

/// Where every line of both columns sits once the two are levelled, as rows
/// of one uniform height. Pure: lines in, gaps and tints out.
///
/// Built on TerminalCore's `CompareDiff.align`, whose removed and added lines
/// it walks again to place each line on a row. Neither column is padded with
/// text: a column's gaps are blank rows before a line (`gapsBefore`) or after
/// its last line (`trailingRows`), which the view turns into spacing — see
/// `DiffColumn`. Both columns therefore always have the same `rowCount`, and
/// two matching lines always share a row, which is what lets the two views
/// scroll as one.
public nonisolated struct DiffLayout: Equatable, Sendable {
    public var old: DiffColumnLayout
    public var new: DiffColumnLayout
    /// Each change block, top to bottom.
    public var hunks: [DiffHunk]
    /// The sides were too large to align (`CompareDiff.maxAlignedLines`): no
    /// gaps, no tints, only the shorter column padded at the end so the two
    /// still scroll together. The view says so in a notice.
    public var isUnaligned: Bool

    public init(old: DiffColumnLayout, new: DiffColumnLayout, hunks: [DiffHunk], isUnaligned: Bool) {
        self.old = old
        self.new = new
        self.hunks = hunks
        self.isUnaligned = isUnaligned
    }

    /// Lines longer than this many Unicode scalars get no intra-line
    /// highlight: the row tint already says the line changed, and a
    /// minified file's one-megabyte line is not worth scanning twice.
    public static let maxHighlightedLineLength = 4_000

    /// The layout of `oldText` against `newText`, split into lines the way a
    /// text view lays them out (`CompareDiff.lines`).
    public static func make(oldText: String, newText: String) -> DiffLayout {
        make(old: CompareDiff.lines(oldText), new: CompareDiff.lines(newText))
    }

    public static func make(old: [String], new: [String]) -> DiffLayout {
        let alignment = CompareDiff.align(old: old, new: new)
        guard !alignment.isTruncated else { return unaligned(oldCount: old.count, newCount: new.count) }

        let removed = Set(alignment.removedLines)
        let added = Set(alignment.addedLines)
        var oldColumn = DiffColumnLayout(lineCount: old.count)
        var newColumn = DiffColumnLayout(lineCount: new.count)
        var hunks: [DiffHunk] = []
        var oldIndex = 0
        var newIndex = 0
        var row = 0

        while oldIndex < old.count || newIndex < new.count {
            let isRemoval = oldIndex < old.count && removed.contains(oldIndex)
            let isInsertion = newIndex < new.count && added.contains(newIndex)
            // A matching pair: the same row on both sides. `CompareDiff`
            // leaves as many unmatched lines on each side, so both indices
            // are in range here; the check only keeps a broken alignment
            // from trapping.
            if !isRemoval, !isInsertion, oldIndex < old.count, newIndex < new.count {
                oldColumn.rowOffsets.append(row)
                newColumn.rowOffsets.append(row)
                row += 1
                oldIndex += 1
                newIndex += 1
                continue
            }

            // A change block: the run of removals, then the run of
            // insertions, as `CompareDiff.align` groups them. Anything left
            // on one side after the other ran out counts as part of it.
            let oldStart = oldIndex
            while oldIndex < old.count, removed.contains(oldIndex) || newIndex >= new.count {
                oldIndex += 1
            }
            let newStart = newIndex
            while newIndex < new.count, added.contains(newIndex) || oldIndex >= old.count {
                newIndex += 1
            }
            let removedRun = oldIndex - oldStart
            let addedRun = newIndex - newStart
            for offset in 0..<removedRun {
                oldColumn.rowOffsets.append(row + offset)
                oldColumn.changedLines.append(oldStart + offset)
            }
            for offset in 0..<addedRun {
                newColumn.rowOffsets.append(row + offset)
                newColumn.changedLines.append(newStart + offset)
            }
            // The shorter half of the block gets blank rows before whatever
            // follows it, so the next matching pair lands on the same row.
            if removedRun < addedRun {
                oldColumn.gapsBefore[oldIndex, default: 0] += addedRun - removedRun
            } else if addedRun < removedRun {
                newColumn.gapsBefore[newIndex, default: 0] += removedRun - addedRun
            }
            // Lines paired across the block, first with first, are the ones
            // an intra-line highlight can compare.
            for offset in 0..<min(removedRun, addedRun) {
                guard let ranges = changedRanges(old[oldStart + offset], new[newStart + offset]) else { continue }
                if !ranges.old.isEmpty { oldColumn.highlights[oldStart + offset] = ranges.old }
                if !ranges.new.isEmpty { newColumn.highlights[newStart + offset] = ranges.new }
            }
            let height = max(removedRun, addedRun)
            hunks.append(DiffHunk(
                oldLines: oldStart..<oldIndex, newLines: newStart..<newIndex, row: row, rows: height
            ))
            row += height
        }

        oldColumn.finish(rowCount: row, lastLineIsEmpty: old.last?.isEmpty ?? false)
        newColumn.finish(rowCount: row, lastLineIsEmpty: new.last?.isEmpty ?? false)
        return DiffLayout(old: oldColumn, new: newColumn, hunks: hunks, isUnaligned: false)
    }

    /// Too large to align: one line per row on each side, and the shorter
    /// column padded so both are the same height.
    private static func unaligned(oldCount: Int, newCount: Int) -> DiffLayout {
        let rows = max(oldCount, newCount)
        func column(_ count: Int) -> DiffColumnLayout {
            var column = DiffColumnLayout(lineCount: count)
            column.rowOffsets = Array(0..<count)
            column.trailingRows = rows - count
            return column
        }
        return DiffLayout(old: column(oldCount), new: column(newCount), hunks: [], isUnaligned: true)
    }

    /// The part of each line between their common prefix and common suffix,
    /// in Unicode scalars — GTK's character offsets. Nil when the lines have
    /// nothing in common at either end (the row tint says all there is) or
    /// are too long to be worth it.
    static func changedRanges(_ old: String, _ new: String) -> (old: Range<Int>, new: Range<Int>)? {
        let oldScalars = Array(old.unicodeScalars)
        let newScalars = Array(new.unicodeScalars)
        guard oldScalars.count <= maxHighlightedLineLength, newScalars.count <= maxHighlightedLineLength,
              oldScalars != newScalars else { return nil }
        let shorter = min(oldScalars.count, newScalars.count)
        var prefix = 0
        while prefix < shorter, oldScalars[prefix] == newScalars[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix,
              oldScalars[oldScalars.count - 1 - suffix] == newScalars[newScalars.count - 1 - suffix] {
            suffix += 1
        }
        guard prefix > 0 || suffix > 0 else { return nil }
        return (prefix..<(oldScalars.count - suffix), prefix..<(newScalars.count - suffix))
    }

    // MARK: - Navigation

    /// The first change below `row`, or nil when none is.
    public func hunk(after row: Int) -> DiffHunk? {
        hunks.first { $0.row > row }
    }

    /// The last change above `row`, or nil when none is.
    public func hunk(before row: Int) -> DiffHunk? {
        hunks.last { $0.row < row }
    }
}

/// One column's share of a `DiffLayout`.
public nonisolated struct DiffColumnLayout: Equatable, Sendable {
    public var lineCount: Int
    /// Blank rows before a line, by zero-based line index. Never on a
    /// changed line — a gap always comes before the next *matching* line —
    /// and never on a final empty line, which has no character to carry the
    /// spacing; those rows are in `trailingRows` instead.
    public var gapsBefore: [Int: Int] = [:]
    /// Blank rows after the last line, so both columns end on the same row.
    public var trailingRows = 0
    /// Lines that differ from the other side, ascending.
    public var changedLines: [Int] = []
    /// The changed characters of a changed line paired with one on the
    /// other side, as Unicode scalar offsets into the line.
    public var highlights: [Int: Range<Int>] = [:]
    /// The row each line sits on.
    public var rowOffsets: [Int] = []

    public init(lineCount: Int) {
        self.lineCount = lineCount
        rowOffsets.reserveCapacity(lineCount)
    }

    /// Rows the column occupies, trailing gap included — the same for both
    /// columns of a layout.
    public var rowCount: Int { (rowOffsets.last.map { $0 + 1 } ?? 0) + trailingRows }

    /// The line on `row`, or nil for a blank row.
    public func line(atRow row: Int) -> Int? {
        // `rowOffsets` ascends strictly, so this is a binary search.
        var low = 0
        var high = rowOffsets.count - 1
        while low <= high {
            let middle = (low + high) / 2
            let value = rowOffsets[middle]
            if value == row { return middle }
            if value < row { low = middle + 1 } else { high = middle - 1 }
        }
        return nil
    }

    /// Settles the end of the column once the walk is done: a gap keyed one
    /// past the last line becomes trailing rows, and so does a gap before a
    /// final empty line, which nothing in a text buffer can carry.
    fileprivate mutating func finish(rowCount: Int, lastLineIsEmpty: Bool) {
        // Counted below: the trailing rows are whatever the rows leave over.
        gapsBefore[lineCount] = nil
        let last = lineCount - 1
        if last >= 0, lastLineIsEmpty, let gap = gapsBefore.removeValue(forKey: last) {
            rowOffsets[last] -= gap
        }
        trailingRows = rowCount - ((rowOffsets.last.map { $0 + 1 }) ?? 0)
    }
}

/// One change block: the lines it covers on each side, and the rows it
/// spans once levelled.
public nonisolated struct DiffHunk: Equatable, Sendable {
    /// Removed (or changed) lines in the old column; empty for a pure
    /// insertion.
    public var oldLines: Range<Int>
    /// Added (or changed) lines in the new column; empty for a pure
    /// deletion.
    public var newLines: Range<Int>
    /// The first row of the block, the same in both columns.
    public var row: Int
    /// Rows the block spans: the longer side's line count.
    public var rows: Int

    public init(oldLines: Range<Int>, newLines: Range<Int>, row: Int, rows: Int) {
        self.oldLines = oldLines
        self.newLines = newLines
        self.row = row
        self.rows = rows
    }
}
