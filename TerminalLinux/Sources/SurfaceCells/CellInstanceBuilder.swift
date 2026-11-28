//
//  CellInstanceBuilder.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import TerminalSurface

/// Turns a grid snapshot into one frame's draw instances: every cell
/// background, glyph, underline, strikethrough and the cursor as a quad.
///
/// A port of the instance-building half of the macOS `TerminalMetalRenderer`.
/// The order instances come out in is the draw order, and it matches macOS
/// exactly: per viewport row its coalesced backgrounds, then each cell's glyph
/// and decorations; the cursor; then the overscan row smooth scrolling
/// reveals. A block cursor is the exception — it goes between its own row's
/// backgrounds and glyphs, so the glyph beneath it stays visible.
///
/// The builder owns a per-row cache and is meant to live as long as the pane:
/// one instance per view, fed every frame.
///
/// Threading: main actor, like the session the snapshot comes from.
public final class CellInstanceBuilder {
    private struct RowInstances {
        var instances: [CellInstance]
        var backgroundCount: Int
        /// The column whose glyph this row drew in its background colour for
        /// a block cursor. The inversion is baked into the cached instances,
        /// so a row whose cursor came or went must be rebuilt.
        var blockCursorColumn: Int?

        static let empty = RowInstances(instances: [], backgroundCount: 0, blockCursorColumn: nil)
    }

    /// Which view edges a row's background runs out to, so the padding around
    /// the grid takes the colour of the row beside it instead of the default.
    private struct RowBleed: OptionSet {
        let rawValue: Int
        static let top = RowBleed(rawValue: 1 << 0)
        static let bottom = RowBleed(rawValue: 1 << 1)
    }

    /// What every cached row was built against. Positions, edge bleeds and
    /// the default background are baked into the instances, so a change to
    /// any of these leaves every cached row wrong.
    private struct CacheKey: Equatable {
        var columns: Int
        var rows: Int
        /// The last viewport row bleeds into the bottom padding only when no
        /// overscan row is drawn below it, so its cached instances go stale
        /// when smooth scrolling starts or stops.
        var hasOverscan: Bool
        var geometry: PaneGeometry
        var defaultBackground: UInt32
    }

    /// Draw instances per grid row, kept between frames.
    ///
    /// Building a row means an atlas lookup, a colour unpack and a flag test
    /// per cell — the bulk of a frame's CPU cost. Almost every change touches
    /// one row (a prompt redraw, a cursor blink), so rows the emulator did not
    /// damage are reused verbatim and only the dirty ones are rebuilt.
    private var rowInstances: [RowInstances] = []
    private var cacheKey: CacheKey?
    /// The atlas the cached rows' UVs point into. Weak, and compared by
    /// identity rather than `ObjectIdentifier`: a replacement atlas can be
    /// allocated at the address its freed predecessor had, with the same
    /// generation, and must still rebuild every row.
    private weak var cachedAtlas: (any GlyphAtlas)?
    /// The atlas generation the cached rows' UVs belong to.
    private var cachedAtlasGeneration: UInt64?
    /// The row whose cached instances carry a block cursor's inverted glyph.
    private var bakedBlockCursorRow: Int?
    private var instances: [CellInstance] = []

    public init() {}

    /// Drops every cached row, so the next frame rebuilds the whole grid.
    /// Equivalent to passing nil damage once.
    public func invalidate() {
        cacheKey = nil
        rowInstances = []
        bakedBlockCursorRow = nil
    }

    /// The instances for one frame.
    ///
    /// - Parameters:
    ///   - snapshot: The grid as the bridge reported it. Its pointers are read
    ///     only during this call; nothing is kept that points into them.
    ///   - overscanRow: The row below the viewport, while a smooth scroll is
    ///     in flight; nil otherwise.
    ///   - geometry: The view's size, padding and cell metrics. The grid's own
    ///     size comes from the snapshot, which is what the cells are laid out
    ///     in even when a resize has not reached the emulator yet.
    ///   - damagedRows: What `AlacrittySession.takeDamage()` returned: nil
    ///     rebuilds every row, `[]` none. Pass nil as well for a change to the
    ///     cells the emulator never saw — the selection, a hovered link's
    ///     underline — as the macOS view does. Geometry, the atlas, the
    ///     default background and the cursor's visibility, shape and focus
    ///     need no help: the builder notices those itself.
    ///   - cursorVisible: False during the hidden half of a cursor blink.
    ///   - hasFocus: An unfocused pane draws its block cursor hollow.
    ///   - scrollOffset: The whole grid's vertical shift in points, y down;
    ///     negative while a smooth scroll slides it up to reveal the overscan
    ///     row. Carried in the frame's translation, never in the instances.
    public func frame(
        snapshot: TerminalSnapshot,
        overscanRow: TerminalOverscanRow? = nil,
        geometry: PaneGeometry,
        atlas: any GlyphAtlas,
        damagedRows: [Int]?,
        cursorVisible: Bool = true,
        hasFocus: Bool = true,
        scrollOffset: CGFloat = 0
    ) -> SurfaceFrame {
        let snapshot = Self.presentingCursor(
            of: snapshot, visible: cursorVisible, hasFocus: hasFocus
        )
        build(
            snapshot: snapshot, overscanRow: overscanRow,
            geometry: geometry, atlas: atlas, damagedRows: damagedRows
        )
        if let cachedAtlasGeneration, atlas.generation != cachedAtlasGeneration {
            // The atlas outgrew its texture while building this frame. Its
            // old UVs are invalid, including those in cached clean rows, so
            // rebuild the complete grid once against the new atlas.
            build(
                snapshot: snapshot, overscanRow: overscanRow,
                geometry: geometry, atlas: atlas, damagedRows: nil
            )
        }
        return SurfaceFrame(
            instances: instances,
            clearColor: snapshot.background,
            viewportSize: geometry.viewSize,
            translation: CGPoint(x: 0, y: scrollOffset)
        )
    }

    /// The cursor the frame draws: none during the hidden half of a blink,
    /// and a hollow block in a pane without focus. The macOS view applies the
    /// same rule to its snapshot before rendering.
    nonisolated static func presentingCursor(
        of snapshot: TerminalSnapshot, visible: Bool, hasFocus: Bool
    ) -> TerminalSnapshot {
        var snapshot = snapshot
        if !visible {
            snapshot.cursor_line = -1
            snapshot.cursor_column = -1
        } else if !hasFocus, snapshot.cursor_shape == 0 {
            snapshot.cursor_shape = 3
        }
        return snapshot
    }

    // MARK: - Building

    private func build(
        snapshot: TerminalSnapshot,
        overscanRow: TerminalOverscanRow?,
        geometry: PaneGeometry,
        atlas: any GlyphAtlas,
        damagedRows: [Int]?
    ) {
        instances.removeAll(keepingCapacity: true)
        // macOS guards only on the cells, and would still place a cursor on a
        // grid with no rows. The bridge never reports one, but a frame of
        // nothing is the only sensible drawing of it.
        guard let cells = snapshot.cells, snapshot.columns > 0, snapshot.rows > 0 else { return }

        let columns = snapshot.columns
        let rows = snapshot.rows
        let metrics = geometry.metrics

        // A geometry change invalidates every cached row: positions are baked
        // into the instances. Rebuild every row even if the emulator only
        // reported partial damage for this frame. So does a new atlas
        // generation, which moves every UV.
        let key = CacheKey(
            columns: columns, rows: rows, hasOverscan: overscanRow != nil,
            geometry: geometry, defaultBackground: snapshot.background
        )
        let atlasGeneration = atlas.generation
        let invalidated = key != cacheKey || cachedAtlas !== atlas
            || atlasGeneration != cachedAtlasGeneration
        if invalidated {
            rowInstances = Array(repeating: .empty, count: rows)
            cacheKey = key
            cachedAtlas = atlas
            bakedBlockCursorRow = nil
        }
        // Read before building, so a generation the atlas moves to mid-build
        // differs from this and `frame` rebuilds against it.
        cachedAtlasGeneration = atlasGeneration

        let blockCursorRow = snapshot.cursor_shape == 0 && snapshot.cursor_line >= 0
            && snapshot.cursor_line < rows ? snapshot.cursor_line : nil
        func blockCursorColumn(row: Int) -> Int? {
            row == blockCursorRow ? snapshot.cursor_column : nil
        }

        // nil means rebuild everything — a full-damage frame, or a host-side
        // change the emulator never saw.
        var rowsToBuild: [Int]
        if invalidated {
            rowsToBuild = Array(0..<rows)
        } else if let damagedRows {
            rowsToBuild = damagedRows.filter { $0 >= 0 && $0 < rows }
            // Not on macOS, whose view passes nil damage whenever the cursor
            // blinks or focus moves. Here that view is another module, so the
            // rows whose baked cursor inversion went stale are caught here
            // too. It only ever adds rows; output is unchanged.
            for row in [bakedBlockCursorRow, blockCursorRow].compactMap({ $0 })
            where rowInstances[row].blockCursorColumn != blockCursorColumn(row: row)
                && !rowsToBuild.contains(row) {
                rowsToBuild.append(row)
            }
        } else {
            rowsToBuild = Array(0..<rows)
        }
        for row in rowsToBuild {
            var bleed: RowBleed = []
            if row == 0 { bleed.insert(.top) }
            // With an overscan row below, that row owns the bottom padding.
            if row + 1 == rows, overscanRow == nil { bleed.insert(.bottom) }
            rowInstances[row] = buildRow(
                row: row,
                top: Float(geometry.padding.y) + Float(row) * Float(metrics.cellHeight),
                cells: cells,
                columns: columns,
                text: snapshot.text,
                textLength: snapshot.text_len,
                defaultBackground: snapshot.background,
                blockCursorColumn: blockCursorColumn(row: row),
                bleed: bleed,
                geometry: geometry,
                atlas: atlas
            )
        }
        bakedBlockCursorRow = blockCursorRow

        instances.reserveCapacity(
            rowInstances.reduce(0) { $0 + $1.instances.count } + 4
        )
        // A block cursor on the grid goes after its row's backgrounds and
        // before its glyphs, placed while the flattening passes that row. The
        // boundary is the one captured with the cached row, so partial damage
        // cannot mix current snapshot backgrounds with stale instance counts.
        let inlineBlockRow = blockCursorRow.flatMap { row in
            snapshot.cursor_column >= 0 && snapshot.cursor_column < columns ? row : nil
        }
        for (index, row) in rowInstances.enumerated() {
            if index == inlineBlockRow {
                instances.append(contentsOf: row.instances[..<row.backgroundCount])
                instances.append(cursorQuad(snapshot: snapshot, geometry: geometry))
                instances.append(contentsOf: row.instances[row.backgroundCount...])
            } else {
                instances.append(contentsOf: row.instances)
            }
        }
        if inlineBlockRow == nil {
            appendCursor(snapshot: snapshot, geometry: geometry)
        }
        // After the cursor, which belongs to the viewport rows only.
        if let overscanRow, let overscanCells = overscanRow.cells, overscanRow.columns == columns {
            instances.append(contentsOf: buildRow(
                row: 0,
                top: Float(geometry.padding.y) + Float(rows) * Float(metrics.cellHeight),
                cells: overscanCells,
                columns: columns,
                text: overscanRow.text,
                textLength: overscanRow.text_len,
                defaultBackground: snapshot.background,
                blockCursorColumn: nil,
                bleed: .bottom,
                geometry: geometry,
                atlas: atlas
            ).instances)
        }
    }

    private func buildRow(
        row: Int,
        top: Float,
        cells: UnsafePointer<TerminalCell>,
        columns: Int,
        text: UnsafePointer<UInt8>?,
        textLength: Int,
        defaultBackground: UInt32,
        blockCursorColumn: Int?,
        bleed: RowBleed,
        geometry: PaneGeometry,
        atlas: any GlyphAtlas
    ) -> RowInstances {
        var instances: [CellInstance] = []
        let metrics = geometry.metrics
        let cellWidth = Float(metrics.cellWidth)
        let cellHeight = Float(metrics.cellHeight)
        let originX = Float(geometry.padding.x)
        let viewWidth = Float(geometry.viewSize.width)
        let viewHeight = Float(geometry.viewSize.height)

        var column = 0

        // Backgrounds first, coalescing equal-coloured runs into one quad, so
        // a glyph that overhangs its cell is never covered by the next cell's
        // background.
        while column < columns {
            let cell = cells[row * columns + column]
            let background = CellColors.background(of: cell, default: defaultBackground)
            var span = 1
            while column + span < columns {
                let next = cells[row * columns + column + span]
                guard CellColors.background(of: next, default: defaultBackground)
                    == background else { break }
                span += 1
            }
            if background != defaultBackground {
                let left = column == 0
                    ? 0 : originX + Float(column) * cellWidth
                let right = column + span == columns
                    ? viewWidth
                    : originX + Float(column + span) * cellWidth
                // A bleeding edge overshoots the view by a row: smooth
                // scrolling shifts the whole grid by up to a row, and the
                // padding must stay covered at either extreme.
                let runTop = bleed.contains(.top) ? -cellHeight : top
                let bottom = bleed.contains(.bottom)
                    ? viewHeight + cellHeight : top + cellHeight
                instances.append(CellInstance(
                    origin: SIMD2(left, runTop),
                    size: SIMD2(max(right - left, 0), max(bottom - runTop, 0)),
                    color: CellColors.rgba(background),
                    kind: .solid
                ))
            }
            column += span
        }
        let backgroundCount = instances.count

        for column in 0..<columns {
            let cell = cells[row * columns + column]
            // A wide char's trailing spacer carries no glyph of its own; the
            // wide glyph in the cell before it covers both.
            guard cell.flags & UInt16(TERMINAL_CELL_HIDDEN) == 0,
                  cell.flags & UInt16(TERMINAL_CELL_WIDE_SPACER) == 0
            else { continue }

            var foreground = CellColors.foreground(of: cell, default: defaultBackground)
            // A block cursor inverts the glyph beneath it so the character
            // stays legible instead of being painted over.
            if blockCursorColumn == column {
                foreground = CellColors.background(of: cell, default: defaultBackground)
            }
            let color = CellColors.rgba(foreground)
            let left = originX + Float(column) * cellWidth

            if cell.ch != 0,
               cell.text_len > 0 || cell.ch != UInt32(UInt8(ascii: " ")) {
                let content: GlyphContent
                let offset = Int(cell.text_offset)
                let length = Int(cell.text_len)
                if length > 0, let text, offset + length <= textLength {
                    content = .cluster(Data(bytes: text.advanced(by: offset), count: length))
                } else {
                    content = .scalar(cell.ch)
                }
                let key = GlyphKey(
                    content: content,
                    bold: cell.flags & UInt16(TERMINAL_CELL_BOLD) != 0,
                    italic: cell.flags & UInt16(TERMINAL_CELL_ITALIC) != 0
                )
                if let entry = atlas.entry(for: key) {
                    // The atlas stores bearings relative to the text origin
                    // with y up; y grows downward here, so the ascent above
                    // the baseline becomes a negative offset.
                    let baseline = top + Float(metrics.baseline)
                    instances.append(CellInstance(
                        origin: SIMD2(
                            left + entry.bearing.x,
                            baseline - entry.bearing.y - entry.size.y
                        ),
                        size: entry.size,
                        color: color,
                        uvOrigin: entry.uvOrigin,
                        uvSize: entry.uvSize,
                        kind: entry.isColor ? .colorGlyph : .glyph
                    ))
                }
            }

            if cell.flags & UInt16(TERMINAL_CELL_UNDERLINE) != 0 {
                instances.append(CellInstance(
                    origin: SIMD2(left, top + Float(metrics.baseline) + cellHeight * 0.12),
                    size: SIMD2(cellWidth, 1),
                    color: color,
                    kind: .solid
                ))
            }
            if cell.flags & UInt16(TERMINAL_CELL_STRIKEOUT) != 0 {
                instances.append(CellInstance(
                    origin: SIMD2(left, top + Float(metrics.baseline) - cellHeight * 0.22),
                    size: SIMD2(cellWidth, 1),
                    color: color,
                    kind: .solid
                ))
            }
        }

        return RowInstances(
            instances: instances,
            backgroundCount: backgroundCount,
            blockCursorColumn: blockCursorColumn
        )
    }

    // MARK: - Cursor

    /// Places an outline cursor above all cell content, as well as a block
    /// cursor `build` could not put inside its row.
    private func appendCursor(snapshot: TerminalSnapshot, geometry: PaneGeometry) {
        guard snapshot.cursor_line >= 0, snapshot.cursor_column >= 0 else { return }
        let cellWidth = Float(geometry.metrics.cellWidth)
        let cellHeight = Float(geometry.metrics.cellHeight)
        let left = Float(geometry.padding.x) + Float(snapshot.cursor_column) * cellWidth
        let top = Float(geometry.padding.y) + Float(snapshot.cursor_line) * cellHeight
        let color = CellColors.rgba(snapshot.cursor_color)

        if snapshot.cursor_shape == 3 {
            // A hollow cursor is four narrow quads.
            instances.append(contentsOf: [
                CellInstance(origin: SIMD2(left, top), size: SIMD2(cellWidth, 1), color: color, kind: .solid),
                CellInstance(
                    origin: SIMD2(left, top + cellHeight - 1), size: SIMD2(cellWidth, 1),
                    color: color, kind: .solid
                ),
                CellInstance(origin: SIMD2(left, top), size: SIMD2(1, cellHeight), color: color, kind: .solid),
                CellInstance(
                    origin: SIMD2(left + cellWidth - 1, top), size: SIMD2(1, cellHeight),
                    color: color, kind: .solid
                ),
            ])
            return
        }

        instances.append(cursorQuad(snapshot: snapshot, geometry: geometry))
    }

    /// The one quad of an underline, beam or block cursor.
    private func cursorQuad(snapshot: TerminalSnapshot, geometry: PaneGeometry) -> CellInstance {
        let cellWidth = Float(geometry.metrics.cellWidth)
        let cellHeight = Float(geometry.metrics.cellHeight)
        let left = Float(geometry.padding.x) + Float(snapshot.cursor_column) * cellWidth
        let top = Float(geometry.padding.y) + Float(snapshot.cursor_line) * cellHeight
        let (origin, size): (SIMD2<Float>, SIMD2<Float>) = switch snapshot.cursor_shape {
        case 1: (SIMD2(left, top + cellHeight - 2), SIMD2(cellWidth, 2))
        case 2: (SIMD2(left, top), SIMD2(2, cellHeight))
        default: (SIMD2(left, top), SIMD2(cellWidth, cellHeight))
        }
        return CellInstance(origin: origin, size: size, color: CellColors.rgba(snapshot.cursor_color), kind: .solid)
    }
}
