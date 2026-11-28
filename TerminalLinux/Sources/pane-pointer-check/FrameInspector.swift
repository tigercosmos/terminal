//
//  FrameInspector.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import TerminalPane

/// Judges a captured frame against the grid it was drawn from: no screenshot,
/// only the pane's own framebuffer and the cells the snapshot held. What the
/// pane's own steps (`PaneSteps`) read their frames with.
struct FrameInspector {
    let capture: TerminalPaneCapture
    let grid: TerminalPaneGrid

    init?(_ capture: TerminalPaneCapture) {
        guard let grid = capture.grid else { return nil }
        self.capture = capture
        self.grid = grid
    }

    // MARK: - Colours

    /// The largest per-channel difference: how far apart two colours look.
    static func distance(_ lhs: UInt32, _ rhs: UInt32) -> Int {
        [16, 8, 0].map { abs(Int((lhs >> $0) & 0xff) - Int((rhs >> $0) & 0xff)) }.max() ?? 0
    }

    /// A pixel this far from a cell's background holds ink.
    static let inkThreshold = 48

    /// What colour a cell's background is drawn in — `CellColors`' rule for
    /// inverse video; no selection exists during the check.
    func background(of cell: TerminalPaneGrid.Cell) -> UInt32 {
        cell.has(TERMINAL_CELL_INVERSE) ? cell.foreground : cell.background
    }

    func foreground(of cell: TerminalPaneGrid.Cell) -> UInt32 {
        cell.has(TERMINAL_CELL_INVERSE) ? cell.background : cell.foreground
    }

    func pixels(line: Int, column: Int, columns: Int = 1, inset: Int = 0) -> [UInt32] {
        let rect = capture.pixelRect(line: line, column: column, columns: columns)
        var result: [UInt32] = []
        for y in (rect.y + inset)..<(rect.y + rect.height - inset) {
            for x in (rect.x + inset)..<(rect.x + rect.width - inset) {
                if let pixel = capture.pixel(x: x, y: y) { result.append(pixel) }
            }
        }
        return result
    }

    func inkCount(line: Int, column: Int, columns: Int = 1) -> Int {
        let background = background(of: grid[line, column])
        return pixels(line: line, column: column, columns: columns)
            .filter { Self.distance($0, background) > Self.inkThreshold }.count
    }

    /// Total "darkness against the background" of a cell's ink: how much ink
    /// it holds, weighted by how strong each pixel is.
    func inkWeight(line: Int, column: Int, columns: Int = 1) -> Int {
        let background = background(of: grid[line, column])
        return pixels(line: line, column: column, columns: columns).reduce(0) { $0 + Self.distance($1, background) }
    }

    // MARK: - Cells

    private func isGlyph(_ cell: TerminalPaneGrid.Cell) -> Bool {
        !cell.has(TERMINAL_CELL_HIDDEN) && !cell.has(TERMINAL_CELL_WIDE_SPACER)
            && cell.character != 0 && (cell.cluster != nil || cell.character != 0x20)
    }

    /// Plain background: no glyph, no decoration, the default colour.
    private func isPlain(line: Int, column: Int) -> Bool {
        guard line >= 0, line < grid.rows, column >= 0, column < grid.columns else { return true }
        let cell = grid[line, column]
        return !isGlyph(cell) && !cell.has(TERMINAL_CELL_WIDE_SPACER)
            && !cell.has(TERMINAL_CELL_UNDERLINE) && !cell.has(TERMINAL_CELL_STRIKEOUT)
            && background(of: cell) == grid.background
    }

    private static func isColorGlyphCandidate(_ cell: TerminalPaneGrid.Cell) -> Bool {
        let scalar = cell.character
        return (0x1F000...0x1FAFF).contains(scalar) || (0x2600...0x27BF).contains(scalar)
    }

    private func isCursorCell(line: Int, column: Int) -> Bool {
        line == grid.cursorLine && column == grid.cursorColumn
    }

    /// Every cell, against what the grid says it holds:
    ///
    /// - a glyph cell has ink, and some of it in the cell's foreground (a
    ///   colour emoji only needs ink);
    /// - a plain cell whose neighbours are plain too is background, every
    ///   pixel, so nothing is drawn where nothing is;
    /// - a cell with its own background shows it at its corners;
    /// - the cursor is drawn where the grid puts it, in its shape, and
    ///   nowhere else (when `cursorColorIsUnique` says no text shares its
    ///   colour).
    func verifyCells(cursorColorIsUnique: Bool = true) -> (glyphs: Int, plain: Int, coloured: Int, problems: [String]) {
        var glyphs = 0
        var plain = 0
        var coloured = 0
        var problems: [String] = []
        func problem(_ text: String) {
            if problems.count < 12 { problems.append(text) }
        }

        for line in 0..<grid.rows {
            for column in 0..<grid.columns where !isCursorCell(line: line, column: column) {
                let cell = grid[line, column]
                let background = background(of: cell)
                if isGlyph(cell) {
                    let span = cell.has(TERMINAL_CELL_WIDE) ? 2 : 1
                    if span == 2, isCursorCell(line: line, column: column + 1) { continue }
                    let cellPixels = pixels(line: line, column: column, columns: span)
                    let ink = cellPixels.filter { Self.distance($0, background) > Self.inkThreshold }
                    let foreground = foreground(of: cell)
                    let towardForeground = ink.contains {
                        Self.distance($0, foreground) < Self.distance($0, background)
                    }
                    glyphs += 1
                    if ink.isEmpty {
                        problem("(\(line),\(column)) '\(cell.text)' has no ink")
                    } else if !towardForeground, !Self.isColorGlyphCandidate(cell) {
                        problem("(\(line),\(column)) '\(cell.text)' has no pixel in its foreground colour")
                    }
                } else if isPlain(line: line, column: column) {
                    let neighbours = [(-1, -1), (-1, 0), (-1, 1), (0, -1), (0, 1), (1, -1), (1, 0), (1, 1)]
                    guard neighbours.allSatisfy({ isPlain(line: line + $0.0, column: column + $0.1) }),
                          !neighbours.contains(where: { isCursorCell(line: line + $0.0, column: column + $0.1) })
                    else { continue }
                    plain += 1
                    if let stray = pixels(line: line, column: column)
                        .first(where: { Self.distance($0, grid.background) > 2 }) {
                        problem(String(format: "(%d,%d) should be background but holds #%06x", line, column, stray))
                    }
                }
                if background != grid.background, !cell.has(TERMINAL_CELL_WIDE_SPACER) {
                    coloured += 1
                    let rect = capture.pixelRect(line: line, column: column)
                    let corners = [
                        (rect.x, rect.y), (rect.x + rect.width - 1, rect.y),
                        (rect.x, rect.y + rect.height - 1), (rect.x + rect.width - 1, rect.y + rect.height - 1),
                    ]
                    for (x, y) in corners {
                        guard let pixel = capture.pixel(x: x, y: y) else { continue }
                        if Self.distance(pixel, background) > 2 {
                            problem(String(format: "(%d,%d) corner is #%06x, background #%06x", line, column, pixel, background))
                            break
                        }
                    }
                }
            }
        }

        problems += verifyCursor(unique: cursorColorIsUnique)
        return (glyphs, plain, coloured, problems)
    }

    /// The cursor's pixels: its shape at the grid's position, and — when no
    /// text could share the colour — no cursor-coloured blob elsewhere.
    func verifyCursor(unique: Bool) -> [String] {
        var problems: [String] = []
        let color = grid.cursorColor
        let near = { (pixel: UInt32) in Self.distance(pixel, color) <= 24 }
        if grid.cursorLine >= 0 {
            let rect = capture.pixelRect(line: grid.cursorLine, column: grid.cursorColumn)
            let all = pixels(line: grid.cursorLine, column: grid.cursorColumn)
            let row = { (y: Int) in (rect.x..<(rect.x + rect.width)).compactMap { capture.pixel(x: $0, y: y) } }
            let columnPixels = { (x: Int) in (rect.y..<(rect.y + rect.height)).compactMap { capture.pixel(x: x, y: $0) } }
            let fraction = { (pixels: [UInt32]) in Double(pixels.filter(near).count) / Double(max(pixels.count, 1)) }
            let at = "cursor (\(grid.cursorLine),\(grid.cursorColumn)) shape \(grid.cursorShape)"
            switch grid.cursorShape {
            case 0:
                if fraction(all) < 0.4 { problems.append("\(at): block covers \(Int(fraction(all) * 100))% of its cell") }
            case 1:
                if fraction(row(rect.y + rect.height - 1)) < 0.8 { problems.append("\(at): no underline") }
            case 2:
                if fraction(columnPixels(rect.x)) < 0.8 { problems.append("\(at): no beam") }
            default:
                if fraction(row(rect.y)) < 0.8 || fraction(row(rect.y + rect.height - 1)) < 0.8
                    || fraction(columnPixels(rect.x)) < 0.8 {
                    problems.append("\(at): no hollow outline")
                }
                let centre = capture.pixel(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
                let cell = grid[grid.cursorLine, grid.cursorColumn]
                if !isGlyph(cell), let centre, near(centre) {
                    problems.append("\(at): hollow cursor is filled")
                }
            }
        }
        guard unique else { return problems }
        // Anywhere else, cursor-coloured pixels mean a cursor drawn in the
        // wrong place.
        let cursorRect = grid.cursorLine >= 0
            ? capture.pixelRect(line: grid.cursorLine, column: grid.cursorColumn) : nil
        var strays = 0
        for y in 0..<capture.pixelHeight {
            for x in 0..<capture.pixelWidth {
                if let cursorRect, x >= cursorRect.x, x < cursorRect.x + cursorRect.width,
                   y >= cursorRect.y, y < cursorRect.y + cursorRect.height { continue }
                if let pixel = capture.pixel(x: x, y: y), Self.distance(pixel, color) <= 8 { strays += 1 }
            }
        }
        if strays > 0 { problems.append("\(strays) cursor-coloured pixels outside the cursor cell") }
        return problems
    }

    // MARK: - Finding text

    /// The first row whose text starts with `prefix`, and the column where
    /// `needle` begins in it — counted in cells, so wide characters count two.
    func locate(_ needle: String, inLineStartingWith prefix: String) -> (line: Int, column: Int)? {
        for line in 0..<grid.rows where grid.text(line: line).hasPrefix(prefix) {
            var text = ""
            var columns: [Int] = []
            for column in 0..<grid.columns {
                let cell = grid[line, column]
                if cell.has(TERMINAL_CELL_WIDE_SPACER) { continue }
                for _ in cell.text { columns.append(column) }
                text += cell.text
            }
            guard let range = text.range(of: needle) else { continue }
            let offset = text.distance(from: text.startIndex, to: range.lowerBound)
            return (line, columns[offset])
        }
        return nil
    }

    /// The x-centroid of a cell's ink in its upper and lower halves, in
    /// device pixels: an italic stroke leans right as it rises.
    func inkLean(line: Int, column: Int) -> Double {
        let rect = capture.pixelRect(line: line, column: column)
        let background = background(of: grid[line, column])
        func centroid(_ rows: Range<Int>) -> Double {
            var sum = 0.0
            var weight = 0.0
            for y in rows {
                for x in (rect.x - rect.width / 2)..<(rect.x + rect.width + rect.width / 2) {
                    guard let pixel = capture.pixel(x: x, y: y) else { continue }
                    let strength = Double(Self.distance(pixel, background))
                    guard strength > Double(Self.inkThreshold) else { continue }
                    sum += Double(x) * strength
                    weight += strength
                }
            }
            return weight > 0 ? sum / weight : 0
        }
        let middle = rect.y + rect.height / 2
        return centroid(rect.y..<middle) - centroid(middle..<(rect.y + rect.height))
    }

    /// Whether some pixel row in the lower part of a cell is, across most of
    /// the cell's width, the cell's foreground: an underline.
    func hasUnderline(line: Int, column: Int) -> Bool {
        let rect = capture.pixelRect(line: line, column: column)
        let foreground = foreground(of: grid[line, column])
        for y in (rect.y + rect.height / 2)..<(rect.y + rect.height) {
            let row = (rect.x..<(rect.x + rect.width)).compactMap { capture.pixel(x: $0, y: y) }
            let matching = row.filter { Self.distance($0, foreground) <= 24 }.count
            if Double(matching) >= Double(rect.width) * 0.9 { return true }
        }
        return false
    }

    /// Whether a cell's ink includes colour of its own: pixels whose channels
    /// differ widely, which neither a grey foreground nor its antialiasing
    /// produces.
    func hasOwnColour(line: Int, column: Int, columns: Int) -> Bool {
        pixels(line: line, column: column, columns: columns).contains { pixel in
            let channels = [Int((pixel >> 16) & 0xff), Int((pixel >> 8) & 0xff), Int(pixel & 0xff)]
            return (channels.max() ?? 0) - (channels.min() ?? 0) > 80
        }
    }
}
