//
//  SyntheticAtlas.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface

/// An atlas of hand-placed texel blocks with known values, standing in for
/// the Pango atlas so the renderer's check depends on nothing but the
/// interfaces. Pixels follow the `GlyphAtlasPixels` contract: BGRA,
/// premultiplied, top row first.
final class SyntheticAtlas: GlyphAtlasPixels {
    /// What the atlas reports: its real size unless `reportedDimension` says
    /// otherwise.
    var dimension: Int { reportedDimension ?? actualDimension }
    private(set) var actualDimension: Int
    private(set) var generation: UInt64 = 0
    private var pixels: [UInt8]
    private var dirtyRows: Range<Int>?

    /// A dimension to report instead of the real one, so a check can make
    /// the renderer refuse the atlas as larger than a texture can be.
    var reportedDimension: Int?
    /// Hands the renderer a buffer a texel short, so a check can make the
    /// upload fail on the pixels.
    var truncatesPixels = false

    init(dimension: Int) {
        actualDimension = dimension
        pixels = [UInt8](repeating: 0, count: dimension * dimension * 4)
        dirtyRows = 0..<dimension
    }

    /// The renderer reads UVs from instances, never through lookups.
    func entry(for key: GlyphKey) -> GlyphEntry? { nil }

    func withPixels<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T {
        truncatesPixels ? pixels.dropLast(4).withUnsafeBytes(body) : pixels.withUnsafeBytes(body)
    }

    func takeDirtyRows() -> Range<Int>? {
        defer { dirtyRows = nil }
        return dirtyRows
    }

    /// Fills a texel rectangle with one BGRA value. `marksDirty: false` leaves
    /// the change unreported, which a renderer that uploads only dirty rows
    /// must then never show.
    func fill(
        x: Int, y: Int, width: Int, height: Int, bgra: (UInt8, UInt8, UInt8, UInt8),
        marksDirty: Bool = true
    ) {
        for row in y..<(y + height) {
            for column in x..<(x + width) {
                let index = (row * actualDimension + column) * 4
                pixels[index] = bgra.0
                pixels[index + 1] = bgra.1
                pixels[index + 2] = bgra.2
                pixels[index + 3] = bgra.3
            }
        }
        if marksDirty { markDirty(y..<(y + height)) }
    }

    /// Grows the atlas the way a real one does: old texels keep their
    /// position, every UV is invalidated, and the whole atlas is dirty.
    func grow(to newDimension: Int) {
        var grown = [UInt8](repeating: 0, count: newDimension * newDimension * 4)
        for row in 0..<actualDimension {
            let from = row * actualDimension * 4
            let to = row * newDimension * 4
            grown.replaceSubrange(
                to..<(to + actualDimension * 4), with: pixels[from..<(from + actualDimension * 4)])
        }
        pixels = grown
        actualDimension = newDimension
        generation += 1
        dirtyRows = 0..<newDimension
    }

    private func markDirty(_ rows: Range<Int>) {
        guard let dirtyRows else {
            self.dirtyRows = rows
            return
        }
        self.dirtyRows = min(dirtyRows.lowerBound, rows.lowerBound)..<max(dirtyRows.upperBound, rows.upperBound)
    }
}
