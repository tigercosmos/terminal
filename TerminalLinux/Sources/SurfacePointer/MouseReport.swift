//
//  MouseReport.swift
//  TerminalLinux
//

import Foundation

/// xterm mouse reports: the bytes a program that switched on mouse tracking
/// reads for a press, a release, motion or a wheel step.
///
/// The macOS view's `sendMouse`, apart from any event so it can be tested on
/// its own. Two encodings, chosen by DECSET 1006:
///
/// - SGR: `CSI < Cb ; Cx ; Cy M` for a press or motion, with a final `m` for
///   a release that keeps the button's number in `Cb`.
/// - Legacy (X10/normal): `CSI M` and three bytes, each value plus 32; a
///   release is button 3, since the encoding has no room to say which.
///
/// `Cb` is the button (0 primary, 1 middle, 2 secondary), plus 32 for motion
/// and 64 for the wheel, plus 4 for Shift, 8 for Alt and 16 for Control.
public nonisolated enum MouseReport {
    public static let motionFlag = 32
    public static let wheelUp = 64
    public static let wheelDown = 65
    /// Motion with no button held: "button 3" plus the motion flag.
    public static let hoverMotion = 35

    /// The modifier bits of `Cb`. Super has none in the protocol.
    public static func modifierBits(_ modifiers: PointerModifiers) -> Int {
        (modifiers.contains(.shift) ? 4 : 0)
            + (modifiers.contains(.alt) ? 8 : 0)
            + (modifiers.contains(.control) ? 16 : 0)
    }

    /// The report for one event at a zero-based viewport cell, or nil when the
    /// program is not tracking the mouse or the legacy form cannot express it.
    ///
    /// The legacy form carries each value in one byte, so it ends at 223
    /// columns or rows (255 − 32). Past that edge the event is dropped, as on
    /// macOS, rather than clamped into a coordinate that points somewhere the
    /// user did not click. A program that wants wide panes asks for SGR.
    public static func encode(
        code: Int, column: Int, row: Int, modifiers: Int, released: Bool,
        mode: PointerTerminalMode
    ) -> [UInt8]? {
        guard mode.contains(.mouseReporting) else { return nil }
        let x = column + 1
        let y = row + 1

        if mode.contains(.sgrMouse) {
            let suffix = released ? "m" : "M"
            return Array("\u{1b}[<\(code + modifiers);\(x);\(y)\(suffix)".utf8)
        }

        let legacyCode = (released ? 3 : code) + modifiers + 32
        let legacyX = x + 32
        let legacyY = y + 32
        guard legacyCode <= 255, legacyX <= 255, legacyY <= 255 else { return nil }
        return [0x1b, UInt8(ascii: "["), UInt8(ascii: "M"),
                UInt8(legacyCode), UInt8(legacyX), UInt8(legacyY)]
    }
}
