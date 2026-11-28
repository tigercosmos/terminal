//
//  KittyImageLayoutTests.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
@testable import SurfaceCells
import Testing
import TerminalSurface

/// The bridge's Kitty placements laid out over the test grid: 8×16 cells
/// inside the 10×8 padding, 4 columns by 3 rows in a 55×66 view. Pinned
/// against the macOS `drawKittyGraphics` arithmetic, with the one difference
/// the Linux pane makes on purpose: its cell size reaches the bridge in
/// device pixels, so offsets within a cell are divided by the scale.
struct KittyImageLayoutTests {
    /// A 2×2 image's bytes; the layout never decodes them.
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])

    private func placement(
        image: UInt32 = 1, generation: UInt64 = 1, row: Int32 = 0, column: Int = 0,
        columns: UInt32 = 2, rows: UInt32 = 1, xOffset: UInt32 = 0, yOffset: UInt32 = 0,
        source: (x: UInt32, y: UInt32, width: UInt32, height: UInt32) = (0, 0, 2, 2),
        zIndex: Int32 = 0, serial: UInt64 = 1
    ) -> TerminalKittyPlacement {
        TerminalKittyPlacement(
            placement_serial: serial, image_id: image, placement_id: 0, png: nil, png_len: 0,
            image_width: 2, image_height: 2, image_generation: generation,
            viewport_row: row, column: column,
            source_x: source.x, source_y: source.y, source_width: source.width, source_height: source.height,
            display_columns: columns, display_rows: rows, occupied_columns: columns, occupied_rows: rows,
            x_offset: xOffset, y_offset: yOffset, z_index: zIndex
        )
    }

    /// Runs the layout over `placements`, each pointing at `bytes` unless
    /// `withoutBytes` holds its index — the bridge hands every placement its
    /// image's bytes, a test may withhold them to prove the cache is used.
    private func images(
        _ layout: KittyImageLayout, _ placements: [TerminalKittyPlacement],
        bytes: [UInt8] = Array(png), withoutBytes: Set<Int> = [],
        geometry: PaneGeometry = testGeometry, scrollOffset: CGFloat = 0, hasOverscan: Bool = false
    ) -> SurfaceImages {
        bytes.withUnsafeBufferPointer { buffer in
            var placements = placements
            for index in placements.indices where !withoutBytes.contains(index) {
                placements[index].png = buffer.baseAddress
                placements[index].png_len = buffer.count
            }
            return placements.withUnsafeBufferPointer { list in
                var snapshot = TerminalKittySnapshot()
                snapshot.revision = 1
                snapshot.placements = list.baseAddress
                snapshot.placements_len = list.count
                return layout.images(
                    from: snapshot, geometry: geometry, columns: 4, rows: 3,
                    scrollOffset: scrollOffset, hasOverscan: hasOverscan
                )
            }
        }
    }

    /// Cell position plus the in-cell offset, sized in cells, showing the
    /// source rectangle as a fraction of the image.
    @Test func placementCoversItsCellsFromItsOffset() throws {
        let layout = KittyImageLayout()
        let result = images(layout, [
            placement(row: 1, column: 2, columns: 2, rows: 1, xOffset: 2, yOffset: 4, source: (1, 0, 1, 2)),
        ])
        let image = try #require(result.aboveText.first)
        #expect(result.belowText.isEmpty)
        #expect(image.origin == SIMD2<Float>(10 + 16 + 2, 8 + 16 + 4))
        #expect(image.size == SIMD2<Float>(16, 16))
        #expect(image.uvOrigin == SIMD2<Float>(0.5, 0))
        #expect(image.uvSize == SIMD2<Float>(0.5, 1))
        #expect(image.key == SurfaceImageKey(imageID: 1, generation: 1))
        #expect(image.png == Self.png)
        #expect(image.pixelWidth == 2 && image.pixelHeight == 2)
    }

    /// At scale 2 the bridge counts offsets in device pixels; the size is in
    /// cells and so does not change.
    @Test func offsetsAreDevicePixelsAtEveryScale() throws {
        var metrics = testMetrics
        metrics.scale = 2
        let geometry = PaneGeometry(viewSize: testGeometry.viewSize, metrics: metrics)
        let result = images(
            KittyImageLayout(), [placement(row: 1, column: 1, xOffset: 6, yOffset: 10)], geometry: geometry)
        let image = try #require(result.aboveText.first)
        #expect(image.origin == SIMD2<Float>(10 + 8 + 3, 8 + 16 + 5))
        #expect(image.size == SIMD2<Float>(16, 16))
    }

    /// Negative z-index goes under the text, the rest over it, each layer
    /// in the bridge's order — the macOS renderer's two filters.
    @Test func zIndexChoosesTheLayerAndKeepsTheBridgesOrder() {
        let result = images(KittyImageLayout(), [
            placement(image: 1, zIndex: -5),
            placement(image: 2, zIndex: -1),
            placement(image: 3, zIndex: 0),
            placement(image: 4, zIndex: 7),
        ])
        #expect(result.belowText.map(\.key.imageID) == [1, 2])
        #expect(result.aboveText.map(\.key.imageID) == [3, 4])
    }

    /// A placement above the viewport keeps its negative row: the clip, not
    /// the layout, cuts what hangs off the grid.
    @Test func placementAboveTheViewportKeepsItsPosition() throws {
        let result = images(KittyImageLayout(), [placement(row: -1, columns: 1, rows: 2)])
        let image = try #require(result.aboveText.first)
        #expect(image.origin == SIMD2<Float>(10, 8 - 16))
        #expect(image.size == SIMD2<Float>(8, 32))
    }

    /// The bytes are copied the first time an image is seen and reused while
    /// it stays: the bridge's own buffer may change or be withheld after.
    @Test func imageBytesAreCopiedOnceAndKeptWhileShown() throws {
        let layout = KittyImageLayout()
        var bytes = Array(Self.png)
        _ = images(layout, [placement()], bytes: bytes)
        bytes[4] = 99
        let again = images(layout, [placement()], bytes: bytes, withoutBytes: [0])
        #expect(try #require(again.aboveText.first).png == Self.png)
        #expect(layout.cachedImageCount == 1)

        // A new generation is a new image, and the old one is let go.
        let replaced = images(layout, [placement(generation: 2)], bytes: bytes)
        #expect(try #require(replaced.aboveText.first).png[4] == 99)
        #expect(layout.cachedImageCount == 1)
        #expect(images(layout, []).isEmpty)
        #expect(layout.cachedImageCount == 0)
    }

    /// Nothing to show — no bytes and none cached, an empty source, a size
    /// of zero cells — is left out, as the macOS renderer's guard skips it.
    @Test func placementsWithNothingToShowAreLeftOut() {
        let result = images(KittyImageLayout(), [
            placement(image: 1),
            placement(image: 2, columns: 0),
            placement(image: 3, rows: 0),
            placement(image: 4, source: (0, 0, 0, 2)),
            placement(image: 5),
        ], withoutBytes: [0])
        #expect(result.aboveText.map(\.key.imageID) == [5])
    }

    /// The clip is the grid as drawn: shifted with a smooth scroll, a row
    /// taller while the overscan row shows, never past the view.
    @Test func clipIsTheGridAsDrawn() {
        let still = images(KittyImageLayout(), [placement()])
        #expect(still.clip == CGRect(x: 10, y: 8, width: 32, height: 48))
        let scrolled = images(KittyImageLayout(), [placement()], scrollOffset: -5, hasOverscan: true)
        #expect(scrolled.clip == CGRect(x: 10, y: 3, width: 32, height: 63))
        let past = KittyImageLayout.clip(
            geometry: testGeometry, columns: 4, rows: 3, scrollOffset: 100, hasOverscan: false)
        #expect(past == .zero)
    }

    // MARK: - Bounds

    /// One tiny image placed at the same cell a hundred thousand times, as
    /// a program may: every copy would draw the same pixels, and the frame
    /// gets one.
    @Test func exactDuplicatesAreLaidOutOnce() throws {
        let layout = KittyImageLayout()
        let copies = (1...100_000).map { placement(row: 1, column: 1, serial: UInt64($0)) }
        let result = images(layout, copies)
        #expect(result.aboveText.count == 1)
        #expect(result.belowText.isEmpty)
        #expect(layout.cachedImageCount == 1)
    }

    /// Placements that differ in anything that shows — the cells, the
    /// offset, the source, the layer, the image's generation — are not
    /// duplicates.
    @Test func placementsThatDrawDifferentlyAreKept() {
        let layout = KittyImageLayout()
        let result = images(layout, [
            placement(serial: 1),
            placement(serial: 2),
            placement(xOffset: 1, serial: 3),
            placement(source: (1, 0, 1, 2), serial: 4),
            placement(zIndex: -1, serial: 5),
            placement(generation: 2, serial: 6),
            placement(column: 1, serial: 7),
        ])
        #expect(result.aboveText.count + result.belowText.count == 6)
        #expect(result.belowText.count == 1)
    }

    /// Past the cap, the last placements in the bridge's order — the ones
    /// drawn on top — are kept, still in that order, whatever order the
    /// serials run in.
    @Test func pastTheCapTheLastDrawnAreKeptInOrder() {
        let layout = KittyImageLayout()
        let limit = KittyImageLayout.maximumPlacements
        #expect(limit == 1_024 && limit == SurfaceImageCap.maximumPlacements)
        let total = 3_000
        let tail = (total - limit..<total).map { 10 + Float($0) }
        // Each at its own offset; serials descending, then ascending.
        let descending = (0..<total).map { placement(xOffset: UInt32($0), serial: UInt64(total - $0)) }
        #expect(images(layout, descending).aboveText.map(\.origin.x) == tail)
        let ascending = (0..<total).map { placement(xOffset: UInt32($0), serial: UInt64($0 + 1)) }
        #expect(images(layout, ascending).aboveText.map(\.origin.x) == tail)
    }

    /// A full-pane overlay at a high z-index, placed first, and then 1,024
    /// cell images below it: the bridge draws the overlay last, so it is
    /// what stays on top — the cap leaves out the first cell image, not the
    /// overlay its old serial would have dropped.
    @Test func pastTheCapAnOldOverlayOnTopIsKept() {
        let layout = KittyImageLayout()
        let limit = KittyImageLayout.maximumPlacements
        let cells = (0..<limit).map { placement(xOffset: UInt32($0), serial: UInt64($0 + 2)) }
        let overlay = placement(columns: 4, rows: 3, zIndex: 100, serial: 1)
        let result = images(layout, cells + [overlay])
        #expect(result.aboveText.count == limit)
        #expect(result.aboveText.last?.size == SIMD2(32, 48), "the overlay, drawn last")
        #expect(result.aboveText.first?.origin.x == 11, "the first cell image is the one left out")
    }

    /// Translucent copies A and B that draw the same pixels, and C between
    /// them in the bridge's order: the copy kept is B, the last drawn, so C
    /// stays under it as it was — not A, which would put C on top.
    @Test func aDuplicateIsKeptWhereItsLastCopyIsDrawn() {
        let layout = KittyImageLayout()
        let a = placement(serial: 1)
        let c = placement(column: 1, serial: 2)
        let b = placement(serial: 3)
        let result = images(layout, [a, c, b])
        #expect(result.aboveText.map(\.origin.x) == [18, 10], "C, then the copy of A and B")
    }

    /// The walk stops at the cap: a million distinct placements cost the
    /// keys of the last 1,024 only — what a program placing one image at a
    /// million offsets makes each frame — and a million copies of one cost
    /// a lookup each in a set of one.
    @Test func theCapBoundsTheWork() {
        var asked = 0
        let kept = SurfaceImageCap.drawnIndices(count: 1_000_000) { index in
            asked += 1
            return index
        }
        #expect(kept == Array(1_000_000 - 1_024..<1_000_000))
        #expect(asked == 1_024)
        let copies = SurfaceImageCap.drawnIndices(count: 1_000_000) { _ in 0 }
        #expect(copies == [999_999])
        #expect(SurfaceImageCap.drawnIndices(count: 5, limit: 0) { $0 }.isEmpty)
        #expect(SurfaceImageCap.drawnIndices(count: 0) { $0 }.isEmpty)
        // Duplicates left out make room for earlier distinct placements.
        #expect(SurfaceImageCap.drawnIndices(count: 6, limit: 3) { [1, 2, 3, 4, 3, 4][$0] } == [1, 4, 5])
    }

    /// A million copies of one placement after a few distinct ones — what a
    /// program placing one image at one cell over and over makes — cost at
    /// most `examinedPerKept` times the cap's keys, not a million: the walk
    /// stops there, and keeps the copy drawn last.
    @Test func duplicatesDoNotMakeTheWalkUnbounded() {
        var asked = 0
        let started = ContinuousClock.now
        let kept = SurfaceImageCap.drawnIndices(count: 1_000_000) { index in
            asked += 1
            return index < 10 ? index + 1 : 0
        }
        let took = ContinuousClock.now - started
        #expect(kept == [999_999])
        #expect(asked == SurfaceImageCap.examinedPerKept * SurfaceImageCap.maximumPlacements)
        #expect(took < .seconds(1), "took \(took)")
        // Copies of a few, interleaved: the distinct ones within the
        // window are all kept, each where its last copy stood.
        let few = SurfaceImageCap.drawnIndices(count: 1_000_000) { $0 % 3 }
        #expect(few == [999_997, 999_998, 999_999])
        // A limit so large that its window overflows looks at everything.
        #expect(SurfaceImageCap.drawnIndices(count: 4, limit: .max) { [7, 8, 7, 9][$0] } == [1, 2, 3])
    }

    /// The rule as it was, walking every placement: the last `limit`
    /// distinct, each where its last copy stood.
    private func everyPlacementWalked(_ keys: [Int], limit: Int) -> [Int] {
        var seen = Set<Int>()
        var kept: [Int] = []
        for index in keys.indices.reversed() where kept.count < limit {
            if seen.insert(keys[index]).inserted { kept.append(index) }
        }
        return kept.reversed()
    }

    /// For ordinary input — duplicates, but not seven caps' worth after the
    /// last kept — the window changes nothing: the same placements as a
    /// walk over every one, at the default cap and at small ones.
    @Test func theWindowKeepsTheRuleForOrdinaryInput() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        let cases: [(count: Int, distinct: Int, limit: Int)] = [
            (3_000, 2_000, 1_024), (8_192, 5_000, 1_024), (100_000, 50_000, 1_024),
            (5_000, 700, 1_024), (40, 12, 5), (1_000, 30, 7),
        ]
        for (count, distinct, limit) in cases {
            let keys = (0..<count).map { _ in next(distinct) }
            let expected = everyPlacementWalked(keys, limit: limit)
            #expect(SurfaceImageCap.drawnIndices(count: count, limit: limit) { keys[$0] } == expected,
                    "count \(count), \(distinct) keys, limit \(limit)")
        }
        // Each placement three times in a row, a hundred thousand times:
        // the last 1,024 distinct are found within the window.
        let triples = (0..<100_000).map { $0 / 3 }
        #expect(SurfaceImageCap.drawnIndices(count: triples.count) { triples[$0] }
            == everyPlacementWalked(triples, limit: 1_024))
    }
}
