//
//  CellColors.swift
//  TerminalLinux
//

import CTerminalAlacritty

/// How a cell's stored colours become the colours it is drawn in.
///
/// A port of the colour rules in the macOS `AlacrittyRenderer`. Inverse video,
/// SGR 2 and selection are resolved here rather than in the bridge, so the
/// snapshot keeps the terminal's own colours and the renderer decides how to
/// present them.
public nonisolated enum CellColors {
    /// The colour a cell's glyph and decorations take.
    ///
    /// `background` is the pane's default background: selection inverts, so
    /// selected text takes it.
    public static func foreground(of cell: TerminalCell, default background: UInt32) -> UInt32 {
        var color = cell.flags & UInt16(TERMINAL_CELL_INVERSE) != 0 ? cell.bg : cell.fg
        if cell.flags & UInt16(TERMINAL_CELL_DIM) != 0 {
            color = dim(color)
        }
        if cell.flags & UInt16(TERMINAL_CELL_SELECTED) != 0 {
            color = background
        }
        return color
    }

    /// The colour a cell's background quad takes. A cell whose result equals
    /// the pane's default draws nothing: the clear colour already covers it.
    ///
    /// Selection shows the text colour behind the text, which un-inverts an
    /// inverse cell — the same rule Alacritty itself applies.
    public static func background(of cell: TerminalCell, default background: UInt32) -> UInt32 {
        if cell.flags & UInt16(TERMINAL_CELL_SELECTED) != 0 {
            return cell.flags & UInt16(TERMINAL_CELL_INVERSE) != 0 ? cell.bg : cell.fg
        }
        return cell.flags & UInt16(TERMINAL_CELL_INVERSE) != 0 ? cell.fg : cell.bg
    }

    /// SGR 2: two thirds of each channel. Applied to the foreground only.
    public static func dim(_ value: UInt32) -> UInt32 {
        let scale = { (channel: UInt32) in (channel * 2 / 3) & 0xff }
        return (scale((value >> 16) & 0xff) << 16)
            | (scale((value >> 8) & 0xff) << 8)
            | scale(value & 0xff)
    }

    /// Packed 0x00RRGGBB as the opaque, straight-alpha RGBA a `CellInstance`
    /// carries.
    public static func rgba(_ packed: UInt32) -> SIMD4<Float> {
        SIMD4(
            Float((packed >> 16) & 0xff) / 255,
            Float((packed >> 8) & 0xff) / 255,
            Float(packed & 0xff) / 255,
            1
        )
    }
}
