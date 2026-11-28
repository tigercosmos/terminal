//
//  CellInstanceBuilderTests.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import SurfaceCells
import Testing
import TerminalSurface

/// What one frame draws from one grid, pinned against the macOS
/// `TerminalMetalRenderer.buildRow` and `AlacrittyRenderer`'s colour rules.
/// Row `r` of the test geometry starts at y = 8 + 16r, column `c` at
/// x = 10 + 8c, and the view is 55×66.
struct CellInstanceBuilderTests {
    // MARK: - Backgrounds

    /// macOS coalesces each run of equal drawn backgrounds into one quad and
    /// starts a new quad whenever the colour changes, even back to one seen
    /// earlier in the row. A run touching the grid's left or right edge runs
    /// out to the view's edge.
    @Test func backgroundRunsCoalesce() {
        var grid = Grid()
        grid[1, 0] = cell(bg: red)
        grid[1, 1] = cell(bg: red)
        grid[1, 2] = cell(bg: green)
        grid[0, 1] = cell(bg: blue)
        grid[0, 2] = cell(bg: paneBackground)
        grid[0, 3] = cell(bg: blue)

        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil)

        #expect(frame.quads == [
            // Row 0 bleeds into the top padding: from -16 to its own bottom.
            .solid(x: 18, y: -16, width: 8, height: 40, color: blue),
            .solid(x: 34, y: -16, width: 21, height: 40, color: blue),
            .solid(x: 0, y: 24, width: 26, height: 16, color: red),
            .solid(x: 26, y: 24, width: 8, height: 16, color: green),
        ])
    }

    /// The clear colour covers default-background cells, so macOS emits
    /// nothing for them — including a cell whose *drawn* background is the
    /// default only because inverse video swapped it in.
    @Test func defaultBackgroundCellsEmitNothing() {
        var grid = Grid()
        grid[1, 1] = cell(fg: paneBackground, bg: red, flags: TERMINAL_CELL_INVERSE)
        let atlas = FakeAtlas()

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        #expect(frame.instances.isEmpty)
        #expect(atlas.lookups.isEmpty)
        #expect(frame.clearColor == paneBackground)
        #expect(frame.viewportSize == CGSize(width: 55, height: 66))
    }

    // MARK: - Colours

    /// Inverse swaps foreground and background for both the quad and the
    /// glyph tint.
    @Test func inverseSwapsColours() {
        var grid = Grid()
        grid[1, 1] = cell("A", fg: blue, bg: green, flags: TERMINAL_CELL_INVERSE)

        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil)

        #expect(frame.quads == [
            .solid(x: 18, y: 24, width: 8, height: 16, color: blue),
            .glyph(row: 1, column: 1, color: green),
        ])
    }

    /// SGR 2 takes two thirds of each foreground channel — after inverse has
    /// picked which colour is the foreground — and leaves the background be.
    @Test func dimScalesOnlyTheForeground() {
        var grid = Grid()
        grid[1, 0] = cell("D", fg: 0x9933FF, bg: red, flags: TERMINAL_CELL_DIM)
        grid[1, 2] = cell("E", fg: 0x9933FF, bg: 0x3399FF, flags: TERMINAL_CELL_DIM | TERMINAL_CELL_INVERSE)

        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil)

        #expect(frame.quads == [
            .solid(x: 0, y: 24, width: 18, height: 16, color: red),
            .solid(x: 26, y: 24, width: 8, height: 16, color: 0x9933FF),
            .glyph(row: 1, column: 0, color: 0x6622AA),
            .glyph(row: 1, column: 2, color: 0x2266AA),
        ])
        #expect(CellColors.dim(0xFFFFFF) == 0xAAAAAA)
        #expect(CellColors.dim(0x010203) == 0x000102)
    }

    /// Selection shows the text colour behind the text and draws the text in
    /// the pane background. On an inverse cell that un-inverts the
    /// background.
    @Test func selectedCellsInvert() {
        var grid = Grid()
        grid[1, 0] = cell("S", fg: blue, bg: green, flags: TERMINAL_CELL_SELECTED)
        grid[1, 2] = cell("T", fg: blue, bg: green, flags: TERMINAL_CELL_SELECTED | TERMINAL_CELL_INVERSE)

        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil)

        #expect(frame.quads == [
            .solid(x: 0, y: 24, width: 18, height: 16, color: blue),
            .solid(x: 26, y: 24, width: 8, height: 16, color: green),
            .glyph(row: 1, column: 0, color: paneBackground),
            .glyph(row: 1, column: 2, color: paneBackground),
        ])
    }

    // MARK: - Glyphs

    /// A hidden cell keeps its background but draws no glyph and no
    /// decorations — macOS skips it before the atlas is ever asked.
    @Test func hiddenCellsDrawOnlyTheirBackground() {
        var grid = Grid()
        grid[1, 1] = cell(
            "H", bg: red,
            flags: TERMINAL_CELL_HIDDEN | TERMINAL_CELL_UNDERLINE | TERMINAL_CELL_STRIKEOUT
        )
        let atlas = FakeAtlas()

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        #expect(frame.quads == [.solid(x: 18, y: 24, width: 8, height: 16, color: red)])
        #expect(atlas.lookups.isEmpty)
    }

    /// Bold and italic choose the face, so they are part of the atlas key.
    @Test func boldAndItalicReachTheAtlasKey() {
        var grid = Grid()
        grid[0, 0] = cell("r")
        grid[0, 1] = cell("b", flags: TERMINAL_CELL_BOLD)
        grid[0, 2] = cell("i", flags: TERMINAL_CELL_ITALIC)
        grid[0, 3] = cell("x", flags: TERMINAL_CELL_BOLD | TERMINAL_CELL_ITALIC)
        let atlas = FakeAtlas()

        _ = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        #expect(atlas.lookups == [
            GlyphKey(content: scalar("r"), bold: false, italic: false),
            GlyphKey(content: scalar("b"), bold: true, italic: false),
            GlyphKey(content: scalar("i"), bold: false, italic: true),
            GlyphKey(content: scalar("x"), bold: true, italic: true),
        ])
    }

    /// A wide character draws once, from its own column; its trailing spacer
    /// draws neither glyph nor decorations, so an underline covers only the
    /// first column — macOS's behaviour, kept as is. Both cells' backgrounds
    /// still coalesce into one quad.
    @Test func wideCellsDrawOnceAndSkipTheirSpacer() {
        var grid = Grid()
        grid[1, 0] = cell("中", bg: red, flags: TERMINAL_CELL_WIDE | TERMINAL_CELL_UNDERLINE)
        grid[1, 1] = cell(" ", bg: red, flags: TERMINAL_CELL_WIDE_SPACER | TERMINAL_CELL_UNDERLINE)
        let atlas = FakeAtlas()

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        let underlineY: Float = 24 + 12 + 16 * 0.12
        #expect(frame.quads == [
            .solid(x: 0, y: 24, width: 26, height: 16, color: red),
            .glyph(row: 1, column: 0, color: paneForeground),
            .solid(x: 10, y: underlineY, width: 8, height: 1, color: paneForeground),
        ])
        #expect(atlas.lookedUpContents == [scalar("中")])
    }

    /// A cell with text in the side buffer asks for the whole cluster; one
    /// without asks for its scalar, and so does one whose range falls outside
    /// the buffer. A plain space and a zero scalar ask for nothing, but a
    /// space carrying combining marks does — and a zero scalar wins over any
    /// text it points at.
    @Test func clustersAndScalars() {
        var grid = Grid()
        let accented = Array("e\u{301}".utf8)
        let circled = Array(" \u{20DD}".utf8)
        grid.text = accented + circled
        grid[0, 0] = cell("e", textOffset: 0, textLength: UInt16(accented.count))
        grid[0, 1] = cell("x", textOffset: 10, textLength: 2)
        grid[0, 2] = cell(" ")
        grid[0, 3] = cell(Unicode.Scalar(0))
        grid[1, 0] = cell(" ", textOffset: UInt32(accented.count), textLength: UInt16(circled.count))
        grid[1, 1] = cell(Unicode.Scalar(0), textOffset: 0, textLength: UInt16(accented.count))
        let atlas = FakeAtlas()

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        #expect(atlas.lookedUpContents == [
            .cluster(Data(accented)), scalar("x"), .cluster(Data(circled)),
        ])
        #expect(frame.instances.count == 3)
    }

    /// The glyph box hangs off the baseline by the atlas's y-up bearing, and
    /// a colour glyph is marked to keep its own RGB. A glyph the atlas has no
    /// ink for draws nothing.
    @Test func glyphPlacementAndKinds() {
        var grid = Grid()
        grid[0, 0] = cell("😀")
        grid[1, 0] = cell("N")
        grid[2, 3] = cell("Q", fg: blue)
        let atlas = FakeAtlas()
        atlas.colorGlyphs = [scalar("😀")]
        atlas.inkless = [scalar("N")]

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        #expect(frame.quads == [
            .glyph(row: 0, column: 0, color: paneForeground, kind: .colorGlyph),
            .glyph(row: 2, column: 3, color: blue),
        ])
        // Worked out by hand: cell left 34 + bearing 1; baseline 40 + 12,
        // less the bearing's -2, less the 10-point box.
        #expect(frame.instances[1].origin == SIMD2(35, 44))
        #expect(atlas.lookedUpContents == [scalar("😀"), scalar("N"), scalar("Q")])
    }

    /// Underline and strikeout are one-point bars in the foreground, 0.12 of
    /// a cell below and 0.22 above the baseline, after the cell's glyph. They
    /// draw on a cell with no glyph too.
    @Test func underlineAndStrikeout() {
        var grid = Grid()
        grid[1, 2] = cell(" ", fg: green, flags: TERMINAL_CELL_UNDERLINE | TERMINAL_CELL_STRIKEOUT)
        grid[1, 3] = cell("U", fg: blue, flags: TERMINAL_CELL_UNDERLINE)
        let atlas = FakeAtlas()

        let frame = render(CellInstanceBuilder(), grid, atlas: atlas, damage: nil)

        let underlineY: Float = 24 + 12 + 16 * 0.12
        let strikeoutY: Float = 24 + 12 - 16 * 0.22
        #expect(frame.quads == [
            .solid(x: 26, y: underlineY, width: 8, height: 1, color: green),
            .solid(x: 26, y: strikeoutY, width: 8, height: 1, color: green),
            .glyph(row: 1, column: 3, color: blue),
            .solid(x: 34, y: underlineY, width: 8, height: 1, color: blue),
        ])
        #expect(atlas.lookedUpContents == [scalar("U")])
    }

    // MARK: - Cursor

    /// Row 0: a glyph and a background; row 1: a background and the glyph the
    /// cursor sits on.
    private func cursorGrid(shape: UInt32) -> Grid {
        var grid = Grid()
        grid[0, 0] = cell("Z")
        grid[0, 3] = cell(bg: red)
        grid[1, 0] = cell(bg: green)
        grid[1, 1] = cell("A")
        grid.placeCursor(line: 1, column: 1, shape: shape)
        return grid
    }

    private let rowZero: [Quad] = [
        .solid(x: 34, y: -16, width: 21, height: 40, color: red),
        .glyph(row: 0, column: 0, color: paneForeground),
    ]
    private let rowOneBackground = Quad.solid(x: 0, y: 24, width: 18, height: 16, color: green)
    private let hollowCursor: [Quad] = [
        .solid(x: 18, y: 24, width: 8, height: 1, color: 0xFFFFFF),
        .solid(x: 18, y: 39, width: 8, height: 1, color: 0xFFFFFF),
        .solid(x: 18, y: 24, width: 1, height: 16, color: 0xFFFFFF),
        .solid(x: 25, y: 24, width: 1, height: 16, color: 0xFFFFFF),
    ]

    /// A block cursor goes after its row's backgrounds and before its glyphs,
    /// and the glyph under it takes the cell's background colour so it reads
    /// on the cursor.
    @Test func blockCursorSitsUnderAnInvertedGlyph() {
        let frame = render(CellInstanceBuilder(), cursorGrid(shape: 0), atlas: FakeAtlas(), damage: nil)

        #expect(frame.quads == rowZero + [
            rowOneBackground,
            .solid(x: 18, y: 24, width: 8, height: 16, color: 0xFFFFFF),
            .glyph(row: 1, column: 1, color: paneBackground),
        ])
    }

    /// Underline, beam and hollow cursors sit above all cell content and
    /// leave the glyph's colour alone.
    @Test(arguments: [UInt32(1), 2, 3])
    func outlineCursorsDrawLast(shape: UInt32) {
        let frame = render(CellInstanceBuilder(), cursorGrid(shape: shape), atlas: FakeAtlas(), damage: nil)

        let cursor: [Quad] = switch shape {
        case 1: [.solid(x: 18, y: 38, width: 8, height: 2, color: 0xFFFFFF)]
        case 2: [.solid(x: 18, y: 24, width: 2, height: 16, color: 0xFFFFFF)]
        default: hollowCursor
        }
        #expect(frame.quads == rowZero + [
            rowOneBackground,
            .glyph(row: 1, column: 1, color: paneForeground),
        ] + cursor)
    }

    /// The macOS view hollows a block cursor in a pane without focus and
    /// leaves the other shapes as they are.
    @Test func unfocusedBlockCursorIsHollow() {
        let frame = render(
            CellInstanceBuilder(), cursorGrid(shape: 0), atlas: FakeAtlas(), damage: nil, hasFocus: false
        )
        #expect(frame.quads == rowZero + [
            rowOneBackground,
            .glyph(row: 1, column: 1, color: paneForeground),
        ] + hollowCursor)

        let beam = render(
            CellInstanceBuilder(), cursorGrid(shape: 2), atlas: FakeAtlas(), damage: nil, hasFocus: false
        )
        #expect(beam.quads.last == .solid(x: 18, y: 24, width: 2, height: 16, color: 0xFFFFFF))
    }

    /// The hidden half of a blink draws no cursor at all, and nothing under
    /// it is inverted.
    @Test(arguments: [UInt32(0), 1, 2, 3])
    func blinkedOffCursorDrawsNothing(shape: UInt32) {
        let frame = render(
            CellInstanceBuilder(), cursorGrid(shape: shape), atlas: FakeAtlas(), damage: nil,
            cursorVisible: false
        )
        #expect(frame.quads == rowZero + [
            rowOneBackground,
            .glyph(row: 1, column: 1, color: paneForeground),
        ])
    }

    /// The block cursor's slot comes from the cached rows' own background
    /// counts, so a row above that gained a background under partial damage
    /// still puts the cursor right after its own row's backgrounds.
    @Test func blockCursorSlotFollowsPartialDamage() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        var grid = cursorGrid(shape: 0)
        _ = render(builder, grid, atlas: atlas, damage: nil)

        grid[0, 1] = cell(bg: blue)
        let frame = render(builder, grid, atlas: atlas, damage: [0])

        #expect(frame.quads == [
            .solid(x: 18, y: -16, width: 8, height: 40, color: blue),
            .solid(x: 34, y: -16, width: 21, height: 40, color: red),
            .glyph(row: 0, column: 0, color: paneForeground),
            rowOneBackground,
            .solid(x: 18, y: 24, width: 8, height: 16, color: 0xFFFFFF),
            .glyph(row: 1, column: 1, color: paneBackground),
        ])
    }

    // MARK: - Edges and overscan

    /// The first row's backgrounds overshoot the top of the view by a row and
    /// the last row's the bottom, so the padding stays covered however far a
    /// smooth scroll shifts the grid. A one-row grid bleeds both ways.
    @Test func edgeRowsBleedIntoThePadding() {
        var grid = Grid()
        grid.cells = grid.cells.map { _ in cell(bg: red) }
        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil)
        #expect(frame.quads == [
            .solid(x: 0, y: -16, width: 55, height: 40, color: red),
            .solid(x: 0, y: 24, width: 55, height: 16, color: red),
            // The view's bottom, 66, plus a row.
            .solid(x: 0, y: 40, width: 55, height: 42, color: red),
        ])

        var single = Grid(columns: 4, rows: 1)
        single.cells = single.cells.map { _ in cell(bg: red) }
        let singleFrame = render(CellInstanceBuilder(), single, atlas: FakeAtlas(), damage: nil)
        #expect(singleFrame.quads == [.solid(x: 0, y: -16, width: 55, height: 98, color: red)])
    }

    /// While a smooth scroll is in flight the row below the viewport is drawn
    /// one row under the grid, after everything else including the cursor,
    /// and it — not the last viewport row — owns the bottom padding. The
    /// scroll itself is only the frame's translation.
    @Test func overscanRowDrawsBelowTheGrid() {
        var grid = Grid()
        for column in 0..<4 { grid[2, column] = cell(bg: red) }
        grid.placeCursor(line: 0, column: 0, shape: 3)
        let overscan = OverscanFixture(cells: [cell(), cell("O", bg: blue), cell(), cell()])

        let frame = render(
            CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil,
            overscan: overscan, scrollOffset: -5
        )

        #expect(frame.quads == [
            .solid(x: 0, y: 40, width: 55, height: 16, color: red),
            .solid(x: 10, y: 8, width: 8, height: 1, color: 0xFFFFFF),
            .solid(x: 10, y: 23, width: 8, height: 1, color: 0xFFFFFF),
            .solid(x: 10, y: 8, width: 1, height: 16, color: 0xFFFFFF),
            .solid(x: 17, y: 8, width: 1, height: 16, color: 0xFFFFFF),
            .solid(x: 18, y: 56, width: 8, height: 26, color: blue),
            .glyph(row: 3, column: 1, color: paneForeground),
        ])
        #expect(frame.translation == CGPoint(x: 0, y: -5))
    }

    /// An overscan row whose width does not match the grid — fetched across
    /// a resize — is not drawn, but its presence still keeps the last row
    /// out of the bottom padding, as on macOS.
    @Test func mismatchedOverscanRowIsNotDrawn() {
        var grid = Grid()
        for column in 0..<4 { grid[2, column] = cell(bg: red) }
        let overscan = OverscanFixture(cells: [cell("O", bg: blue), cell(), cell()])

        let frame = render(CellInstanceBuilder(), grid, atlas: FakeAtlas(), damage: nil, overscan: overscan)

        #expect(frame.quads == [.solid(x: 0, y: 40, width: 55, height: 16, color: red)])
    }

    // MARK: - Degenerate snapshots

    /// A snapshot with no cells draws nothing but still clears to its
    /// background. One with cells but no rows or columns draws nothing either
    /// — macOS would still place its cursor there; see the builder.
    @Test func emptySnapshotsDrawNothing() {
        var missing = Grid()
        missing.cellsMissing = true
        missing.placeCursor(line: 0, column: 0, shape: 0)
        missing.background = blue
        let frame = render(CellInstanceBuilder(), missing, atlas: FakeAtlas(), damage: nil, scrollOffset: -3)
        #expect(frame.instances.isEmpty)
        #expect(frame.clearColor == blue)
        #expect(frame.viewportSize == CGSize(width: 55, height: 66))
        #expect(frame.translation == CGPoint(x: 0, y: -3))

        for (columns, rows) in [(0, 3), (4, 0), (0, 0)] {
            var zero = Grid()
            zero.cells = zero.cells.map { _ in cell("z", bg: red) }
            zero.columns = columns
            zero.rows = rows
            zero.placeCursor(line: 0, column: 0, shape: 0)
            let atlas = FakeAtlas()
            #expect(render(CellInstanceBuilder(), zero, atlas: atlas, damage: nil).instances.isEmpty)
            #expect(atlas.lookups.isEmpty)
        }
    }
}
