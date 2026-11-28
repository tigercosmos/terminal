//
//  KittyImageLayout.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import TerminalSurface

/// Turns the bridge's Kitty graphics placements into a frame's images: the
/// image cache of the macOS view's `updateKittyGraphics`, and the geometry of
/// its renderer's `drawKittyGraphics`.
///
/// The bridge's PNG bytes are valid only until its next call, so each image
/// is copied out once, the first frame it appears in, and shared by every
/// frame after; an image is forgotten the first frame it is gone from. One
/// instance per pane.
///
/// Threading: main actor, like the session the snapshot comes from.
public final class KittyImageLayout {
    private var imageData: [SurfaceImageKey: Data] = [:]

    public init() {}

    /// Images whose bytes are held.
    public var cachedImageCount: Int { imageData.count }

    /// Forgets every image: for a pane whose session is gone.
    public func removeAll() {
        imageData = [:]
    }

    /// The most placements a frame is given: `SurfaceImageCap`'s, which
    /// the renderer draws too. A program places images without limit, and
    /// macOS lays out and draws every one each frame.
    public nonisolated static let maximumPlacements = SurfaceImageCap.maximumPlacements

    /// The frame's images.
    ///
    /// Placements that would draw the very same thing — the same image, from
    /// the same source rectangle, to the same cells and offsets, in the same
    /// layer — are drawn once, by the copy drawn last; past
    /// `maximumPlacements`, those drawn first are left out
    /// (`SurfaceImageCap`). Those kept are drawn in the bridge's order.
    ///
    /// - Parameters:
    ///   - snapshot: What `AlacrittySession.withKittySnapshot` handed over;
    ///     read only during this call. The bridge sorts it by z-index, then
    ///     image, placement and serial — the order drawn within each layer.
    ///   - geometry: The pane's padding and cell metrics.
    ///   - columns, rows: The grid the frame's cells were laid out in, which
    ///     is the snapshot's even when a resize has not reached it yet.
    ///   - scrollOffset: The frame's translation, y down; images move with
    ///     the text.
    ///   - hasOverscan: Whether the frame draws the row below the viewport,
    ///     which the clip then takes in as the grid's.
    public func images(
        from snapshot: TerminalKittySnapshot,
        geometry: PaneGeometry,
        columns: Int,
        rows: Int,
        scrollOffset: CGFloat = 0,
        hasOverscan: Bool = false
    ) -> SurfaceImages {
        guard snapshot.placements_len > 0, let placements = snapshot.placements else {
            imageData = [:]
            return .none
        }

        let kept = Self.drawnPlacements(
            UnsafeBufferPointer(start: placements, count: snapshot.placements_len),
            limit: Self.maximumPlacements
        )
        var shown = Set<SurfaceImageKey>()
        var images = SurfaceImages(
            belowText: [], aboveText: [],
            clip: Self.clip(
                geometry: geometry, columns: columns, rows: rows,
                scrollOffset: scrollOffset, hasOverscan: hasOverscan
            )
        )
        for placement in kept {
            let key = SurfaceImageKey(imageID: placement.image_id, generation: placement.image_generation)
            shown.insert(key)
            let png: Data
            if let cached = imageData[key] {
                png = cached
            } else if placement.png_len > 0, let bytes = placement.png {
                png = Data(bytes: bytes, count: placement.png_len)
                imageData[key] = png
            } else {
                continue
            }
            guard let laidOut = Self.layout(placement, png: png, geometry: geometry) else { continue }
            if placement.z_index < 0 {
                images.belowText.append(laidOut)
            } else {
                images.aboveText.append(laidOut)
            }
        }
        imageData = imageData.filter { shown.contains($0.key) }
        return images
    }

    /// What decides how a placement draws; equal for exact duplicates.
    private nonisolated struct DrawnPlacement: Hashable {
        let imageID: UInt32
        let generation: UInt64
        let zIndex: Int32
        let viewportRow: Int32
        let column: Int
        let source: SIMD4<UInt32>
        let display: SIMD2<UInt32>
        let offset: SIMD2<UInt32>

        init(_ placement: TerminalKittyPlacement) {
            imageID = placement.image_id
            generation = placement.image_generation
            zIndex = placement.z_index
            viewportRow = placement.viewport_row
            column = placement.column
            source = SIMD4(placement.source_x, placement.source_y, placement.source_width, placement.source_height)
            display = SIMD2(placement.display_columns, placement.display_rows)
            offset = SIMD2(placement.x_offset, placement.y_offset)
        }
    }

    /// The placements a frame draws, in the bridge's order: the last
    /// `limit` in that order, one for each set of exact duplicates, where
    /// its last member stood — `SurfaceImageCap`'s rule, which the renderer
    /// applies too.
    nonisolated static func drawnPlacements(
        _ placements: UnsafeBufferPointer<TerminalKittyPlacement>, limit: Int
    ) -> [TerminalKittyPlacement] {
        SurfaceImageCap.drawnIndices(count: placements.count, limit: limit) { DrawnPlacement(placements[$0]) }
            .map { placements[$0] }
    }

    /// One placement's rectangle and source, or nil for one with nothing to
    /// show — the macOS renderer's guard.
    ///
    /// The pane tells the bridge its cell size in device pixels, so a
    /// placement's pixel offsets within its cell are device pixels and are
    /// divided by the scale; its size is in cells, so it follows the font.
    public nonisolated static func layout(
        _ placement: TerminalKittyPlacement, png: Data, geometry: PaneGeometry
    ) -> SurfaceImagePlacement? {
        guard placement.image_width > 0, placement.image_height > 0,
              placement.source_width > 0, placement.source_height > 0,
              placement.display_columns > 0, placement.display_rows > 0
        else { return nil }
        let metrics = geometry.metrics
        let cellWidth = Float(metrics.cellWidth)
        let cellHeight = Float(metrics.cellHeight)
        let scale = Float(max(metrics.scale, 1))
        let imageWidth = Float(placement.image_width)
        let imageHeight = Float(placement.image_height)
        return SurfaceImagePlacement(
            key: SurfaceImageKey(imageID: placement.image_id, generation: placement.image_generation),
            png: png,
            pixelWidth: Int(placement.image_width),
            pixelHeight: Int(placement.image_height),
            origin: SIMD2(
                Float(geometry.padding.x) + Float(placement.column) * cellWidth
                    + Float(placement.x_offset) / scale,
                Float(geometry.padding.y) + Float(placement.viewport_row) * cellHeight
                    + Float(placement.y_offset) / scale
            ),
            size: SIMD2(Float(placement.display_columns) * cellWidth, Float(placement.display_rows) * cellHeight),
            uvOrigin: SIMD2(Float(placement.source_x) / imageWidth, Float(placement.source_y) / imageHeight),
            uvSize: SIMD2(Float(placement.source_width) / imageWidth, Float(placement.source_height) / imageHeight)
        )
    }

    /// The grid's rectangle as the frame draws it: shifted by the smooth
    /// scroll, one row taller while the overscan row shows, and never past
    /// the view. Text slides into the padding during a smooth scroll and the
    /// images on its rows go with it; what a placement hangs off the grid by
    /// — above the viewport, past the last column — is cut.
    public nonisolated static func clip(
        geometry: PaneGeometry, columns: Int, rows: Int, scrollOffset: CGFloat, hasOverscan: Bool
    ) -> CGRect {
        let metrics = geometry.metrics
        let grid = CGRect(
            x: geometry.padding.x,
            y: geometry.padding.y + scrollOffset,
            width: CGFloat(columns) * metrics.cellWidth,
            height: CGFloat(rows + (hasOverscan ? 1 : 0)) * metrics.cellHeight
        )
        let visible = grid.intersection(CGRect(origin: .zero, size: geometry.viewSize))
        return visible.isNull ? .zero : visible
    }
}
