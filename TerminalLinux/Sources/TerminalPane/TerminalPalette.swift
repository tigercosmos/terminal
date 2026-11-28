//
//  TerminalPalette.swift
//  TerminalLinux
//

import AlacrittyHost
import CTerminalAlacritty

/// The pane's default colours: Terminal's built-in "Default Dark" and
/// "Default Light" themes, which on macOS are the GitHub Dark Default and
/// GitHub Light Default palettes from Ghostty's theme catalog under
/// Terminal's own names (`Theme.defaultDarkDefinition`).
///
/// The catalog is the `GhosttyTheme` target, which the settings piece reads
/// (`ThemeCatalog`); the pane does not depend on it, so a pane drawn before
/// any settings exist — the smoke window, the checks — starts from these
/// values written out. `ShellSettingsTests` pins them to the catalog's.
/// Backgrounds and foregrounds are the ones `Theme.swift` itself falls back
/// to. Indices 16–255 are xterm's, exactly as `AlacrittyTheme` fills a
/// theme's undefined entries.
public nonisolated enum TerminalPalette {
    public static let dark = make(
        ansi: [
            0x484f58, 0xff7b72, 0x3fb950, 0xd29922, 0x58a6ff, 0xbc8cff, 0x39c5cf, 0xb1bac4,
            0x6e7681, 0xffa198, 0x56d364, 0xe3b341, 0x79c0ff, 0xd2a8ff, 0x56d4dd, 0xffffff,
        ],
        foreground: 0xe6edf3, background: 0x0d1117, cursor: 0x2f81f7
    )

    public static let light = make(
        ansi: [
            0x24292f, 0xcf222e, 0x116329, 0x4d2d00, 0x0969da, 0x8250df, 0x1b7c83, 0x6e7781,
            0x57606a, 0xa40e26, 0x1a7f37, 0x633c01, 0x218bff, 0xa475f9, 0x3192aa, 0x8c959f,
        ],
        foreground: 0x1f2328, background: 0xffffff, cursor: 0x0969da
    )

    public static func palette(dark: Bool) -> AlacrittyPalette { dark ? Self.dark : light }

    private static func make(
        ansi: [UInt32], foreground: UInt32, background: UInt32, cursor: UInt32
    ) -> AlacrittyPalette {
        var palette = AlacrittyPalette.xtermDefault(
            foreground: foreground, background: background, cursor: cursor
        )
        withUnsafeMutableBytes(of: &palette.palette) { raw in
            let entries = raw.bindMemory(to: UInt32.self)
            for (index, color) in ansi.enumerated() { entries[index] = color }
        }
        return palette
    }

    /// One palette entry, for checks that compare drawn colours with it.
    public static func color(_ index: Int, in palette: AlacrittyPalette) -> UInt32 {
        var palette = palette
        return withUnsafeBytes(of: &palette.palette) { $0.bindMemory(to: UInt32.self)[index] }
    }
}
