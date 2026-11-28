//
//  TerminalAppearance.swift
//  TerminalLinux
//

import AlacrittyHost
import CTerminalAlacritty
import PaneGlyphs
import TerminalPane

/// What every terminal shares: font, the two palettes it switches between
/// with the system's light and dark, the default cursor, and paste
/// protection. The settings piece owns the values and the sessions piece
/// applies them to every live terminal; it lives here because those two
/// never import one another.
public struct TerminalAppearance {
    /// Nil is the bundled JetBrains Mono at `PaneFont.defaultSize`.
    public var font: PaneFont?
    public var darkPalette: AlacrittyPalette
    public var lightPalette: AlacrittyPalette
    /// 0 block, 1 underline, 2 beam; a program's DECSCUSR overrides it.
    public var cursorShape: UInt8
    public var cursorBlinking: Bool
    /// Ask before a paste that could run a command on its own — the macOS
    /// "Warn before pasting a command". Off by default, as there.
    public var pasteProtection: Bool

    /// macOS's defaults: Default Dark and Default Light, a blinking block,
    /// no paste protection.
    public init(
        font: PaneFont? = nil, darkPalette: AlacrittyPalette = TerminalPalette.dark,
        lightPalette: AlacrittyPalette = TerminalPalette.light, cursorShape: UInt8 = 0,
        cursorBlinking: Bool = true, pasteProtection: Bool = false
    ) {
        self.font = font
        self.darkPalette = darkPalette
        self.lightPalette = lightPalette
        self.cursorShape = cursorShape
        self.cursorBlinking = cursorBlinking
        self.pasteProtection = pasteProtection
    }

    public var resolvedFont: PaneFont {
        font ?? PaneFont(family: "", size: PaneFont.defaultSize)
    }

    public func palette(dark: Bool) -> AlacrittyPalette {
        dark ? darkPalette : lightPalette
    }
}
