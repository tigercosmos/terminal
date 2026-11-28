//
//  TerminalPaneCapture.swift
//  TerminalLinux
//

import CGtk
import CTerminalAlacritty
import Foundation
import TerminalSurface

/// One drawn frame as the framebuffer holds it, beside the grid it was drawn
/// from: what lets a check compare pixels with cells without a screenshot.
public struct TerminalPaneCapture: Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Int
    public let geometry: PaneGeometry
    /// The grid's vertical shift this frame, in points.
    public let translation: CGFloat
    /// The grid the frame drew. For a frame held back by a synchronized
    /// update, the grid of the frame it repeated — when `keepsFrameGrid` was
    /// on while that frame was built.
    public let grid: TerminalPaneGrid?
    public let wasHeldForSynchronizedUpdate: Bool
    public let hasFocus: Bool
    public let cursorVisible: Bool
    /// RGBA, bottom row first, as `glReadPixels` returns it.
    public let rgba: [UInt8]

    /// Reads the bound framebuffer — inside `render`, the area's own.
    init(
        pixelWidth: Int, pixelHeight: Int, scale: Int, geometry: PaneGeometry,
        translation: CGFloat, grid: TerminalPaneGrid?, wasHeldForSynchronizedUpdate: Bool,
        hasFocus: Bool, cursorVisible: Bool
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.geometry = geometry
        self.translation = translation
        self.grid = grid
        self.wasHeldForSynchronizedUpdate = wasHeldForSynchronizedUpdate
        self.hasFocus = hasFocus
        self.cursorVisible = cursorVisible
        var rgba = [UInt8](repeating: 0, count: pixelWidth * pixelHeight * 4)
        epoxy_glPixelStorei!(GLenum(GL_PACK_ALIGNMENT), 1)
        rgba.withUnsafeMutableBytes { bytes in
            epoxy_glReadPixels!(
                0, 0, GLsizei(pixelWidth), GLsizei(pixelHeight), GLenum(GL_RGBA),
                GLenum(GL_UNSIGNED_BYTE), bytes.baseAddress
            )
        }
        // GTK's own downloads read with GL's default pack state.
        epoxy_glPixelStorei!(GLenum(GL_PACK_ALIGNMENT), 4)
        self.rgba = rgba
    }

    /// The device pixel at (`x`, `y`), counted from the top-left, as packed
    /// 0x00RRGGBB.
    public func pixel(x: Int, y: Int) -> UInt32? {
        guard x >= 0, x < pixelWidth, y >= 0, y < pixelHeight else { return nil }
        let index = ((pixelHeight - 1 - y) * pixelWidth + x) * 4
        return UInt32(rgba[index]) << 16 | UInt32(rgba[index + 1]) << 8 | UInt32(rgba[index + 2])
    }

    /// The device-pixel rectangle a viewport cell covers, top-left origin,
    /// with the frame's translation applied.
    public func pixelRect(line: Int, column: Int, columns: Int = 1) -> (x: Int, y: Int, width: Int, height: Int) {
        let origin = geometry.origin(line: line, column: column)
        let metrics = geometry.metrics
        return (
            x: Int((origin.x * CGFloat(scale)).rounded()),
            y: Int(((origin.y + translation) * CGFloat(scale)).rounded()),
            width: Int((metrics.cellWidth * CGFloat(columns) * CGFloat(scale)).rounded()),
            height: Int((metrics.cellHeight * CGFloat(scale)).rounded())
        )
    }

    /// Writes the frame as a PNG. GL rows run bottom-up in RGBA; Cairo's
    /// ARGB32 is top-down BGRA in memory.
    @discardableResult
    public func writePNG(to path: String) -> Bool {
        guard let surface = cairo_image_surface_create(
            CAIRO_FORMAT_ARGB32, Int32(pixelWidth), Int32(pixelHeight)
        ) else { return false }
        defer { cairo_surface_destroy(surface) }
        let stride = Int(cairo_image_surface_get_stride(surface))
        guard let data = cairo_image_surface_get_data(surface) else { return false }
        for row in 0..<pixelHeight {
            let source = (pixelHeight - 1 - row) * pixelWidth * 4
            for column in 0..<pixelWidth {
                let from = source + column * 4
                let to = row * stride + column * 4
                data[to] = rgba[from + 2]
                data[to + 1] = rgba[from + 1]
                data[to + 2] = rgba[from]
                data[to + 3] = 255
            }
        }
        cairo_surface_mark_dirty(surface)
        return cairo_surface_write_to_png(surface, path) == CAIRO_STATUS_SUCCESS
    }
}

/// A copy of a snapshot's cells, owned, so it can outlive the bridge's
/// buffers.
public struct TerminalPaneGrid: Sendable {
    public struct Cell: Sendable {
        public var character: UInt32
        public var foreground: UInt32
        public var background: UInt32
        public var flags: UInt16
        /// The whole cluster when the cell carries combining marks.
        public var cluster: String?

        public var text: String {
            cluster ?? Unicode.Scalar(character).map(String.init) ?? ""
        }

        public func has(_ flag: UInt32) -> Bool { flags & UInt16(flag) != 0 }
    }

    public let columns: Int
    public let rows: Int
    public let cells: [Cell]
    /// The cursor as drawn: -1 when hidden by the blink, shape 3 when a block
    /// was drawn hollow for an unfocused pane.
    public let cursorLine: Int
    public let cursorColumn: Int
    public let cursorShape: UInt32
    public let cursorColor: UInt32
    public let background: UInt32
    public let displayOffset: Int

    init(snapshot: TerminalSnapshot, cursorVisible: Bool, hasFocus: Bool) {
        columns = snapshot.columns
        rows = snapshot.rows
        var cells: [Cell] = []
        if let source = snapshot.cells {
            cells.reserveCapacity(columns * rows)
            for index in 0..<(columns * rows) {
                let cell = source[index]
                var cluster: String?
                if cell.text_len > 0, let text = snapshot.text,
                   Int(cell.text_offset) + Int(cell.text_len) <= snapshot.text_len {
                    cluster = String(
                        decoding: UnsafeBufferPointer(
                            start: text.advanced(by: Int(cell.text_offset)), count: Int(cell.text_len)
                        ),
                        as: UTF8.self
                    )
                }
                cells.append(Cell(
                    character: cell.ch, foreground: cell.fg, background: cell.bg,
                    flags: cell.flags, cluster: cluster
                ))
            }
        }
        self.cells = cells
        let drawsCursor = cursorVisible && snapshot.cursor_line >= 0
        cursorLine = drawsCursor ? snapshot.cursor_line : -1
        cursorColumn = drawsCursor ? snapshot.cursor_column : -1
        cursorShape = !hasFocus && snapshot.cursor_shape == 0 ? 3 : snapshot.cursor_shape
        cursorColor = snapshot.cursor_color
        background = snapshot.background
        displayOffset = Int(snapshot.display_offset)
    }

    public subscript(line: Int, column: Int) -> Cell {
        cells[line * columns + column]
    }

    /// A row's text, wide-character spacers skipped and trailing blanks
    /// trimmed — the reading `AlacrittySession.visibleLines()` gives.
    public func text(line: Int) -> String {
        var text = ""
        for column in 0..<columns {
            let cell = self[line, column]
            if cell.has(TERMINAL_CELL_WIDE_SPACER) { continue }
            text += cell.has(TERMINAL_CELL_HIDDEN) ? " " : cell.text
        }
        while text.last == " " { text.removeLast() }
        return text
    }
}
