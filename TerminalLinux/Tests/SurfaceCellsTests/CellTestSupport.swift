//
//  CellTestSupport.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import SurfaceCells
import TerminalSurface

// Hand-built grids and a counting atlas, so the instance builder runs with no
// bridge and no display. The numbers are chosen to make every position easy
// to work out by hand: 8×16 cells, the baseline 12 down, the macOS padding of
// 10×8, and a view a few points wider and taller than the grid so the edge
// bleeds are distinguishable from the grid's own edges.

nonisolated let paneBackground: UInt32 = 0x101010
nonisolated let paneForeground: UInt32 = 0xC0C0C0
nonisolated let red: UInt32 = 0xFF0000
nonisolated let green: UInt32 = 0x00FF00
nonisolated let blue: UInt32 = 0x0000FF

nonisolated let testMetrics = CellMetrics(cellWidth: 8, cellHeight: 16, baseline: 12, scale: 1)
/// 4 columns × 3 rows inside the padding, with 3 points spare on the right
/// and 2 below.
nonisolated let testGeometry = PaneGeometry(viewSize: CGSize(width: 55, height: 66), metrics: testMetrics)

func cell(
    _ character: Unicode.Scalar = " ",
    fg: UInt32 = paneForeground,
    bg: UInt32 = paneBackground,
    flags: UInt32 = 0,
    textOffset: UInt32 = 0,
    textLength: UInt16 = 0
) -> TerminalCell {
    TerminalCell(
        ch: character.value, fg: fg, bg: bg,
        text_offset: textOffset, text_len: textLength, flags: UInt16(flags)
    )
}

func scalar(_ character: Unicode.Scalar) -> GlyphContent {
    .scalar(character.value)
}

/// A snapshot's worth of cells, with the cursor hidden unless a test places it.
struct Grid {
    var columns: Int
    var rows: Int
    var cells: [TerminalCell]
    var text: [UInt8] = []
    var background = paneBackground
    var cursorLine = -1
    var cursorColumn = -1
    var cursorShape: UInt32 = 0
    var cursorColor: UInt32 = 0xFFFFFF
    /// Reports a nil cell pointer, as a snapshot of a closed handle would.
    var cellsMissing = false

    init(columns: Int = 4, rows: Int = 3) {
        self.columns = columns
        self.rows = rows
        cells = Array(repeating: cell(), count: columns * rows)
    }

    subscript(row: Int, column: Int) -> TerminalCell {
        get { cells[row * columns + column] }
        set { cells[row * columns + column] = newValue }
    }

    mutating func placeCursor(line: Int, column: Int, shape: UInt32) {
        cursorLine = line
        cursorColumn = column
        cursorShape = shape
    }

    func withSnapshot<T>(_ body: (TerminalSnapshot) -> T) -> T {
        cells.withUnsafeBufferPointer { cellBuffer in
            text.withUnsafeBufferPointer { textBuffer in
                var snapshot = TerminalSnapshot()
                snapshot.cells = cellsMissing ? nil : cellBuffer.baseAddress
                snapshot.columns = columns
                snapshot.rows = rows
                snapshot.cursor_line = cursorLine
                snapshot.cursor_column = cursorColumn
                snapshot.cursor_shape = cursorShape
                snapshot.cursor_color = cursorColor
                snapshot.background = background
                snapshot.text = textBuffer.baseAddress
                snapshot.text_len = text.count
                snapshot.screen_lines = rows
                return body(snapshot)
            }
        }
    }
}

struct OverscanFixture {
    var cells: [TerminalCell]
    var text: [UInt8] = []

    func withRow<T>(_ body: (TerminalOverscanRow) -> T) -> T {
        cells.withUnsafeBufferPointer { cellBuffer in
            text.withUnsafeBufferPointer { textBuffer in
                var row = TerminalOverscanRow()
                row.cells = cellBuffer.baseAddress
                row.columns = cells.count
                row.text = textBuffer.baseAddress
                row.text_len = text.count
                return body(row)
            }
        }
    }
}

/// Hands out a fixed entry for every glyph and records each lookup, which is
/// how a test sees which rows a frame rebuilt. The entry's UV carries the
/// generation it was issued under, so a stale cached row shows up in the
/// instances.
final class FakeAtlas: GlyphAtlas {
    var generation: UInt64 = 0
    private(set) var lookups: [GlyphKey] = []
    /// Glyphs with no ink: the lookup is recorded, the entry is nil.
    var inkless: Set<GlyphContent> = []
    var colorGlyphs: Set<GlyphContent> = []
    /// Bumps the generation during the next lookup, as an atlas does when it
    /// outgrows its texture mid-frame.
    var growsOnNextLookup = false

    static let glyphSize = SIMD2<Float>(6, 10)
    static let glyphBearing = SIMD2<Float>(1, -2)

    func entry(for key: GlyphKey) -> GlyphEntry? {
        lookups.append(key)
        if growsOnNextLookup {
            growsOnNextLookup = false
            generation += 1
        }
        guard !inkless.contains(key.content) else { return nil }
        return GlyphEntry(
            uvOrigin: SIMD2(Float(generation), 0.5),
            uvSize: SIMD2(0.25, 0.125),
            size: Self.glyphSize,
            bearing: Self.glyphBearing,
            isColor: colorGlyphs.contains(key.content)
        )
    }

    @discardableResult
    func takeLookups() -> [GlyphKey] {
        defer { lookups.removeAll() }
        return lookups
    }

    var lookedUpContents: [GlyphContent] { lookups.map(\.content) }
}

func render(
    _ builder: CellInstanceBuilder,
    _ grid: Grid,
    atlas: any GlyphAtlas,
    geometry: PaneGeometry = testGeometry,
    damage: [Int]?,
    overscan: OverscanFixture? = nil,
    cursorVisible: Bool = true,
    hasFocus: Bool = true,
    scrollOffset: CGFloat = 0
) -> SurfaceFrame {
    let build = { (overscanRow: TerminalOverscanRow?) in
        grid.withSnapshot { snapshot in
            builder.frame(
                snapshot: snapshot, overscanRow: overscanRow, geometry: geometry,
                atlas: atlas, damagedRows: damage,
                cursorVisible: cursorVisible, hasFocus: hasFocus, scrollOffset: scrollOffset
            )
        }
    }
    guard let overscan else { return build(nil) }
    return overscan.withRow { build($0) }
}

/// A comparable view of a `CellInstance`.
struct Quad: Equatable, CustomStringConvertible {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var color: SIMD4<Float>
    var uvOrigin: SIMD2<Float> = .zero
    var uvSize: SIMD2<Float> = .zero
    var kind: CellInstance.Kind

    init(_ instance: CellInstance) {
        origin = instance.origin
        size = instance.size
        color = instance.color
        uvOrigin = instance.uvOrigin
        uvSize = instance.uvSize
        kind = CellInstance.Kind(rawValue: instance.kind)!
    }

    init(
        origin: SIMD2<Float>, size: SIMD2<Float>, color: SIMD4<Float>,
        uvOrigin: SIMD2<Float> = .zero, uvSize: SIMD2<Float> = .zero, kind: CellInstance.Kind
    ) {
        self.origin = origin
        self.size = size
        self.color = color
        self.uvOrigin = uvOrigin
        self.uvSize = uvSize
        self.kind = kind
    }

    static func solid(x: Float, y: Float, width: Float, height: Float, color: UInt32) -> Quad {
        Quad(
            origin: SIMD2(x, y), size: SIMD2(width, height),
            color: CellColors.rgba(color), kind: .solid
        )
    }

    /// The fake atlas's glyph in the cell at `row`, `column` of the test
    /// geometry. Its box sits `bearing.x` right of the cell and its bottom
    /// `-bearing.y` below the baseline.
    static func glyph(
        row: Int, column: Int, color: UInt32, generation: UInt64 = 0, kind: CellInstance.Kind = .glyph,
        rowTop: Float? = nil
    ) -> Quad {
        let left = 10 + Float(column) * 8
        let top = rowTop ?? 8 + Float(row) * 16
        let baseline = top + 12
        return Quad(
            origin: SIMD2(
                left + FakeAtlas.glyphBearing.x,
                baseline - FakeAtlas.glyphBearing.y - FakeAtlas.glyphSize.y
            ),
            size: FakeAtlas.glyphSize,
            color: CellColors.rgba(color),
            uvOrigin: SIMD2(Float(generation), 0.5),
            uvSize: SIMD2(0.25, 0.125),
            kind: kind
        )
    }

    var description: String {
        "\(kind)(origin: \(origin.x),\(origin.y) size: \(size.x)×\(size.y) "
            + "color: \(color.x),\(color.y),\(color.z) uv: \(uvOrigin.x))"
    }
}

extension SurfaceFrame {
    var quads: [Quad] { instances.map(Quad.init) }
}
