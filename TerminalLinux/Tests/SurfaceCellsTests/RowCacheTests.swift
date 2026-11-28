//
//  RowCacheTests.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import SurfaceCells
import Testing
import TerminalSurface

/// Which rows a frame rebuilds, seen through the fake atlas's lookups: each
/// row of the grid carries one glyph, so a rebuilt row is a lookup of its
/// letter. Pinned against the macOS `TerminalMetalRenderer`'s row cache.
struct RowCacheTests {
    private func letterGrid() -> Grid {
        var grid = Grid()
        grid[0, 0] = cell("a")
        grid[1, 0] = cell("b")
        grid[2, 0] = cell("c")
        return grid
    }

    /// Damaged rows are rebuilt in the order named; every other row is
    /// reused verbatim — even when its cells changed, which is why a host
    /// must report changes the emulator never saw as full damage. Rows
    /// outside the grid are ignored.
    @Test func partialDamageRebuildsOnlyTheNamedRows() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        var grid = letterGrid()

        let first = render(builder, grid, atlas: atlas, damage: nil)
        #expect(atlas.takeLookups().map(\.content) == [scalar("a"), scalar("b"), scalar("c")])

        grid[1, 0] = cell("b", fg: blue)
        let stale = render(builder, grid, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().isEmpty)
        #expect(stale.quads == first.quads)

        let rebuilt = render(builder, grid, atlas: atlas, damage: [1])
        #expect(atlas.takeLookups().map(\.content) == [scalar("b")])
        #expect(rebuilt.quads[1] == .glyph(row: 1, column: 0, color: blue))

        _ = render(builder, grid, atlas: atlas, damage: [-1, 3, 99])
        #expect(atlas.takeLookups().isEmpty)

        let reordered = render(builder, grid, atlas: atlas, damage: [2, 0])
        #expect(atlas.takeLookups().map(\.content) == [scalar("c"), scalar("a")])
        #expect(reordered.quads == rebuilt.quads)
    }

    /// nil damage rebuilds every row, whatever the cache holds.
    @Test func nilDamageRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        #expect(atlas.takeLookups().count == 3)
    }

    /// Positions and edge bleeds are baked into the cached rows, so any
    /// geometry change rebuilds them all despite partial damage. macOS keys
    /// this on the grid size and relies on its view to pass nil damage on a
    /// resize; here the whole `PaneGeometry` is the key.
    @Test func geometryChangeRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        var grid = letterGrid()
        grid[1, 3] = cell(bg: red)
        _ = render(builder, grid, atlas: atlas, damage: nil)
        atlas.takeLookups()

        let wider = PaneGeometry(viewSize: CGSize(width: 57, height: 66), metrics: testMetrics)
        let frame = render(builder, grid, atlas: atlas, geometry: wider, damage: [])
        #expect(atlas.takeLookups().count == 3)
        #expect(frame.quads[1] == .solid(x: 34, y: 24, width: 23, height: 16, color: red))

        let shifted = PaneGeometry(
            viewSize: CGSize(width: 57, height: 66), metrics: testMetrics, padding: CGPoint(x: 4, y: 4)
        )
        _ = render(builder, grid, atlas: atlas, geometry: shifted, damage: [])
        #expect(atlas.takeLookups().count == 3)

        let taller = CellMetrics(cellWidth: 8, cellHeight: 17, baseline: 12, scale: 1)
        _ = render(
            builder, grid, atlas: atlas,
            geometry: PaneGeometry(viewSize: CGSize(width: 57, height: 66), metrics: taller),
            damage: []
        )
        #expect(atlas.takeLookups().count == 3)

        var resized = Grid(columns: 3, rows: 3)
        resized[0, 0] = cell("a")
        _ = render(builder, resized, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 1)
    }

    /// A new atlas generation moves every UV, so every cached row is rebuilt
    /// against it.
    @Test func atlasGenerationChangeRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        atlas.generation += 1
        let frame = render(builder, letterGrid(), atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 3)
        #expect(frame.instances.allSatisfy { $0.uvOrigin.x == 1 })
    }

    /// An atlas that grows while a frame is being built invalidates the UVs
    /// already handed out, so macOS rebuilds the whole grid once more in the
    /// same frame — after the partial pass, or after a full one.
    @Test func atlasGrowthMidFrameRebuildsOnce() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        atlas.growsOnNextLookup = true
        let first = render(builder, letterGrid(), atlas: atlas, damage: nil)
        #expect(atlas.takeLookups().map(\.content) == [
            scalar("a"), scalar("b"), scalar("c"), scalar("a"), scalar("b"), scalar("c"),
        ])
        #expect(first.instances.allSatisfy { $0.uvOrigin.x == 1 })

        atlas.growsOnNextLookup = true
        let second = render(builder, letterGrid(), atlas: atlas, damage: [1])
        #expect(atlas.takeLookups().map(\.content) == [
            scalar("b"), scalar("a"), scalar("b"), scalar("c"),
        ])
        #expect(second.instances.allSatisfy { $0.uvOrigin.x == 2 })

        _ = render(builder, letterGrid(), atlas: atlas, damage: [])
        #expect(atlas.takeLookups().isEmpty)
    }

    /// A different atlas object shares none of the old one's UVs.
    @Test func replacedAtlasRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        _ = render(builder, letterGrid(), atlas: FakeAtlas(), damage: nil)

        let replacement = FakeAtlas()
        _ = render(builder, letterGrid(), atlas: replacement, damage: [])
        #expect(replacement.lookups.count == 3)
    }

    /// The default background decides which cells draw a background and is
    /// what selected text takes, so a theme change rebuilds every row. macOS
    /// gets this from its view passing nil damage; see the builder.
    @Test func defaultBackgroundChangeRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        var grid = letterGrid()
        _ = render(builder, grid, atlas: atlas, damage: nil)
        atlas.takeLookups()

        grid.background = blue
        let frame = render(builder, grid, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 3)
        // Every cell's own background is now off the default.
        #expect(frame.quads.first == .solid(x: 0, y: -16, width: 55, height: 40, color: paneBackground))
    }

    /// Smooth scrolling starting or stopping changes which row owns the
    /// bottom padding, so the overscan row's arrival and departure rebuild
    /// every row. The overscan row itself is never cached: it is rebuilt
    /// every frame it is drawn.
    @Test func overscanArrivalAndDepartureRebuildEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        let overscan = OverscanFixture(cells: [cell("o"), cell(), cell(), cell()])
        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        _ = render(builder, letterGrid(), atlas: atlas, damage: [], overscan: overscan)
        #expect(atlas.takeLookups().map(\.content) == [scalar("a"), scalar("b"), scalar("c"), scalar("o")])

        _ = render(builder, letterGrid(), atlas: atlas, damage: [], overscan: overscan)
        #expect(atlas.takeLookups().map(\.content) == [scalar("o")])

        _ = render(builder, letterGrid(), atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 3)
    }

    /// A sub-row scroll is the frame's translation, never baked into the
    /// rows, so it costs no rebuild.
    @Test func scrollOffsetRebuildsNothing() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        let first = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        let scrolled = render(builder, letterGrid(), atlas: atlas, damage: [], scrollOffset: -7.5)
        #expect(atlas.takeLookups().isEmpty)
        #expect(scrolled.quads == first.quads)
        #expect(scrolled.translation == CGPoint(x: 0, y: -7.5))
    }

    @Test func invalidateRebuildsEveryRow() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        builder.invalidate()
        _ = render(builder, letterGrid(), atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 3)
    }

    /// A frame with no cells leaves the cache alone and does not adopt the
    /// atlas's generation, so the next real frame still sees a moved atlas.
    @Test func emptyFrameDoesNotRefreshTheCache() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        _ = render(builder, letterGrid(), atlas: atlas, damage: nil)
        atlas.takeLookups()

        atlas.generation += 1
        var missing = letterGrid()
        missing.cellsMissing = true
        _ = render(builder, missing, atlas: atlas, damage: [])
        _ = render(builder, letterGrid(), atlas: atlas, damage: [])
        #expect(atlas.takeLookups().count == 3)
    }

    /// A block cursor's inverted glyph is baked into its row. The macOS view
    /// passes nil damage whenever the cursor blinks or focus moves; here the
    /// builder also rebuilds, by itself, the rows a block cursor left or
    /// arrived on, so a host that forgets cannot leave a stale inversion.
    @Test func blockCursorRowsRebuildWithoutDamage() {
        let builder = CellInstanceBuilder()
        let atlas = FakeAtlas()
        var grid = letterGrid()
        grid.placeCursor(line: 0, column: 0, shape: 0)
        _ = render(builder, grid, atlas: atlas, damage: nil)
        atlas.takeLookups()

        grid.placeCursor(line: 2, column: 0, shape: 0)
        let moved = render(builder, grid, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().map(\.content) == [scalar("a"), scalar("c")])
        #expect(moved.quads.contains(.glyph(row: 0, column: 0, color: paneForeground)))
        #expect(moved.quads.contains(.glyph(row: 2, column: 0, color: paneBackground)))

        _ = render(builder, grid, atlas: atlas, damage: [], cursorVisible: false)
        #expect(atlas.takeLookups().map(\.content) == [scalar("c")])
        _ = render(builder, grid, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().map(\.content) == [scalar("c")])
        let unfocused = render(builder, grid, atlas: atlas, damage: [], hasFocus: false)
        #expect(atlas.takeLookups().map(\.content) == [scalar("c")])
        #expect(unfocused.quads.contains(.glyph(row: 2, column: 0, color: paneForeground)))

        // Outline cursors invert nothing, so moving one rebuilds nothing.
        grid.placeCursor(line: 1, column: 0, shape: 1)
        _ = render(builder, grid, atlas: atlas, damage: [])
        grid.placeCursor(line: 0, column: 0, shape: 1)
        _ = render(builder, grid, atlas: atlas, damage: [])
        #expect(atlas.takeLookups().isEmpty)
    }
}
