//
//  SurfaceInterfaces.swift
//  TerminalLinux
//

import Foundation

// The seams of the terminal pane.
//
// On macOS the pane is one view, one renderer and one atlas that know each
// other's internals. Here the same work is split into modules that meet only
// at the types in this file — the instance builder, the GL renderer, the glyph
// atlas and the pointer logic — so each can be built and tested without the
// others, and the pure ones without a display.
//
// Every length is in points with y running down from the view's top-left,
// which on GTK is the widget's own coordinate space. Device pixels appear in
// exactly two places: the atlas rasterizes at `CellMetrics.scale`, and the
// renderer sizes its viewport from it.

// MARK: - Metrics and geometry

/// Cell geometry: what the macOS `AlacrittyMetrics` carries besides its fonts.
public nonisolated struct CellMetrics: Equatable, Sendable {
    /// Whole points, so column positions stay on pixel boundaries.
    public var cellWidth: CGFloat
    public var cellHeight: CGFloat
    /// Baseline measured down from the top of the cell.
    public var baseline: CGFloat
    /// Device pixels per point: GTK's scale factor.
    public var scale: CGFloat

    public init(cellWidth: CGFloat, cellHeight: CGFloat, baseline: CGFloat, scale: CGFloat) {
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.baseline = baseline
        self.scale = scale
    }
}

/// Where the grid sits in the view, and the mapping between points and cells.
public nonisolated struct PaneGeometry: Equatable, Sendable {
    /// The margin the macOS view keeps around the grid.
    public static let defaultPadding = CGPoint(x: 10, y: 8)

    public var metrics: CellMetrics
    /// From the view's top-left to the grid's top-left.
    public var padding: CGPoint
    public var viewSize: CGSize
    public var columns: Int
    public var rows: Int

    /// Fits as many whole cells as the view holds inside its padding, never
    /// fewer than one each way — a pane being dragged shut still has a grid.
    public init(viewSize: CGSize, metrics: CellMetrics, padding: CGPoint = PaneGeometry.defaultPadding) {
        self.metrics = metrics
        self.padding = padding
        self.viewSize = viewSize
        columns = max(1, Int((viewSize.width - padding.x * 2) / max(metrics.cellWidth, 1)))
        rows = max(1, Int((viewSize.height - padding.y * 2) / max(metrics.cellHeight, 1)))
    }

    /// The viewport cell under `point`, clamped into the grid, and whether the
    /// point is in the cell's right half — which decides the side of a
    /// character a selection starts on.
    ///
    /// `scrollOffset` is the sub-row distance the grid is currently drawn
    /// shifted by (`SurfaceFrame.translation.y`); passing it lands the pointer
    /// on the row actually under it while a smooth scroll is in flight.
    public func cell(
        at point: CGPoint, scrollOffset: CGFloat = 0
    ) -> (line: Int, column: Int, rightHalf: Bool) {
        let exactColumn = (point.x - padding.x) / max(metrics.cellWidth, 1)
        let exactLine = (point.y - padding.y - scrollOffset) / max(metrics.cellHeight, 1)
        let column = min(max(Int(exactColumn.rounded(.down)), 0), max(columns - 1, 0))
        let line = min(max(Int(exactLine.rounded(.down)), 0), max(rows - 1, 0))
        return (line, column, exactColumn - CGFloat(column) > 0.5)
    }

    /// Top-left of a viewport cell.
    public func origin(line: Int, column: Int) -> CGPoint {
        CGPoint(
            x: padding.x + CGFloat(column) * metrics.cellWidth,
            y: padding.y + CGFloat(line) * metrics.cellHeight
        )
    }
}

// MARK: - Glyphs

/// What a cell asks the atlas to draw: one scalar, or the UTF-8 of a cluster
/// when the cell carries combining marks.
public nonisolated enum GlyphContent: Hashable, Sendable {
    case scalar(UInt32)
    case cluster(Data)

    public var string: String? {
        switch self {
        case .scalar(let value):
            Unicode.Scalar(value).map(String.init)
        case .cluster(let data):
            String(data: data, encoding: .utf8)
        }
    }
}

public nonisolated struct GlyphKey: Hashable, Sendable {
    public let content: GlyphContent
    public let bold: Bool
    public let italic: Bool

    public init(content: GlyphContent, bold: Bool, italic: Bool) {
        self.content = content
        self.bold = bold
        self.italic = italic
    }
}

/// Where a glyph lives in the atlas, and how to place it in its cell.
///
/// The placement fields keep the macOS atlas's meaning exactly, so the
/// instance builder's arithmetic ports without change.
public nonisolated struct GlyphEntry: Sendable {
    /// Normalized texture coordinates; the origin is the glyph's top-left
    /// texel and v grows downward, matching the atlas's top-row-first pixels.
    public let uvOrigin: SIMD2<Float>
    public let uvSize: SIMD2<Float>
    /// Size of the rasterized box in points, including its bleed padding.
    public let size: SIMD2<Float>
    /// From the cell's text origin — the left edge of the cell, on the
    /// baseline — to the box's bottom-left corner, in points with **y up**:
    /// `x` is the left side bearing, and `y` is negative by the depth of a
    /// descender. This is the CoreText convention the macOS atlas uses; an
    /// atlas built on a y-down text stack converts.
    public let bearing: SIMD2<Float>
    /// Color glyphs (emoji) carry their own RGB instead of taking the cell's
    /// foreground.
    public let isColor: Bool

    public init(
        uvOrigin: SIMD2<Float>, uvSize: SIMD2<Float>, size: SIMD2<Float>,
        bearing: SIMD2<Float>, isColor: Bool
    ) {
        self.uvOrigin = uvOrigin
        self.uvSize = uvSize
        self.size = size
        self.bearing = bearing
        self.isColor = isColor
    }
}

/// The half of an atlas the instance builder sees: lookups, and a way to know
/// its cached rows went stale.
public protocol GlyphAtlas: AnyObject {
    /// The entry for a glyph, rasterizing it on first use. Nil for a glyph
    /// with no ink (a space) or once the atlas is full.
    func entry(for key: GlyphKey) -> GlyphEntry?

    /// Bumped whenever every previously returned UV becomes invalid — a reset
    /// for a new font or scale, or the texture growing. The builder rebuilds
    /// all its cached rows when this moves.
    var generation: UInt64 { get }
}

/// The half the renderer sees: the pixels to keep on the GPU.
///
/// The atlas holds its pixels on the CPU and never touches GL, which is what
/// lets it be tested with no display; the renderer owns the texture and
/// uploads what changed.
public protocol GlyphAtlasPixels: GlyphAtlas {
    /// Width and height of the square atlas, in texels.
    var dimension: Int { get }

    /// Runs `body` with `dimension * dimension * 4` bytes: BGRA, premultiplied
    /// alpha, top row first — Cairo's `ARGB32` on a little-endian machine, and
    /// the layout the macOS atlas uploads. A monochrome glyph is white scaled
    /// by its coverage, so its alpha channel is the coverage.
    func withPixels<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T

    /// The rows written since the last call, as one covering range, clearing
    /// it. Nil when nothing changed. After a reset or a growth this covers the
    /// whole atlas; a renderer that sees `dimension` change reallocates its
    /// texture before uploading.
    func takeDirtyRows() -> Range<Int>?
}

// MARK: - Drawing

/// One quad. Field order, types and padding mirror `Instance` in the macOS
/// Metal shader, so the two renderers can be compared field for field.
///
/// The renderer reads offsets and stride from `MemoryLayout`, never from
/// literals: `SIMD4` raises the struct's alignment past what the fields sum to.
public nonisolated struct CellInstance: Sendable {
    /// Top-left of the quad in points, y down.
    public var origin: SIMD2<Float>
    public var size: SIMD2<Float>
    /// Straight (not premultiplied) RGBA.
    public var color: SIMD4<Float>
    public var uvOrigin: SIMD2<Float>
    public var uvSize: SIMD2<Float>
    /// A `CellInstance.Kind` raw value.
    public var kind: UInt32
    public var padding: UInt32 = 0

    public enum Kind: UInt32, Sendable {
        /// A filled rectangle of `color`: backgrounds, underlines, the cursor.
        case solid = 0
        /// A glyph whose coverage is the atlas's alpha, tinted with `color`.
        case glyph = 1
        /// A glyph that brings its own color; `color` is ignored.
        case colorGlyph = 2
        /// A Kitty graphics image, sampled from that image's own texture
        /// rather than the atlas. The renderer makes these itself from a
        /// frame's `SurfaceImagePlacement`s; an instance array that carries
        /// one draws it with whatever texture is bound, so builders never do.
        case image = 3
    }

    public init(
        origin: SIMD2<Float>, size: SIMD2<Float>, color: SIMD4<Float>,
        uvOrigin: SIMD2<Float> = .zero, uvSize: SIMD2<Float> = .zero, kind: Kind
    ) {
        self.origin = origin
        self.size = size
        self.color = color
        self.uvOrigin = uvOrigin
        self.uvSize = uvSize
        self.kind = kind.rawValue
    }
}

/// One decoded image: a Kitty image ID and the bridge's generation for it,
/// which moves whenever a program replaces the pixels under the same ID. What
/// the renderer keys a texture by, as the macOS renderer does.
public nonisolated struct SurfaceImageKey: Hashable, Sendable {
    public let imageID: UInt32
    public let generation: UInt64

    public init(imageID: UInt32, generation: UInt64) {
        self.imageID = imageID
        self.generation = generation
    }
}

/// One Kitty graphics placement, laid out: which image, which part of it, and
/// the rectangle it covers.
public nonisolated struct SurfaceImagePlacement: Sendable {
    public var key: SurfaceImageKey
    /// The image as the bridge stores it — always PNG, whatever the program
    /// sent — written by an untrusted program. Shared between frames, never
    /// copied; the renderer decodes it once per key.
    public var png: Data
    /// The image's size in pixels as the bridge reported it; the decoder
    /// refuses a PNG whose header disagrees.
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Top-left and size in points, y down, before the frame's translation —
    /// the same space as `CellInstance.origin`.
    public var origin: SIMD2<Float>
    public var size: SIMD2<Float>
    /// The part of the image shown, normalized; v grows downward.
    public var uvOrigin: SIMD2<Float>
    public var uvSize: SIMD2<Float>

    public init(
        key: SurfaceImageKey, png: Data, pixelWidth: Int, pixelHeight: Int,
        origin: SIMD2<Float>, size: SIMD2<Float>, uvOrigin: SIMD2<Float>, uvSize: SIMD2<Float>
    ) {
        self.key = key
        self.png = png
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.origin = origin
        self.size = size
        self.uvOrigin = uvOrigin
        self.uvSize = uvSize
    }
}

/// A frame's Kitty images, split by the side of the text they go on.
public nonisolated struct SurfaceImages: Sendable {
    /// Negative z-index: drawn before every instance, so cell backgrounds
    /// and glyphs cover them. The macOS renderer's order, which puts them
    /// below non-default backgrounds too.
    public var belowText: [SurfaceImagePlacement]
    /// Zero or positive z-index: drawn after every instance, cursor and
    /// overscan row included.
    public var aboveText: [SurfaceImagePlacement]
    /// Images are cut to this rectangle, in points in the view's space —
    /// already shifted by the frame's translation — so a placement hanging
    /// off the grid never paints the padding around it.
    public var clip: CGRect

    public static let none = SurfaceImages(belowText: [], aboveText: [], clip: .zero)

    public var isEmpty: Bool { belowText.isEmpty && aboveText.isEmpty }

    public init(belowText: [SurfaceImagePlacement], aboveText: [SurfaceImagePlacement], clip: CGRect) {
        self.belowText = belowText
        self.aboveText = aboveText
        self.clip = clip
    }
}

/// Everything one frame draws, in draw order: what the instance builder hands
/// the renderer.
public nonisolated struct SurfaceFrame: Sendable {
    /// Drawn back to front in array order with straight-alpha blending.
    public var instances: [CellInstance]
    /// Packed 0x00RRGGBB; the framebuffer is cleared to it, opaque.
    public var clearColor: UInt32
    /// The view's size in points.
    public var viewportSize: CGSize
    /// Whole-grid shift in points, y down. Smooth scrolling lives here so a
    /// sub-row offset never invalidates cached per-row instances.
    public var translation: CGPoint
    /// Kitty graphics, drawn below and above `instances`, shifted by
    /// `translation` like them.
    public var images: SurfaceImages

    public init(
        instances: [CellInstance], clearColor: UInt32, viewportSize: CGSize,
        translation: CGPoint = .zero, images: SurfaceImages = .none
    ) {
        self.instances = instances
        self.clearColor = clearColor
        self.viewportSize = viewportSize
        self.translation = translation
        self.images = images
    }
}
