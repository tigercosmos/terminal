//
//  PaneClipboardPolicy.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface

/// The decisions the macOS app makes about clipboard text, with no toolkit in
/// them: how a path is quoted for the shell, how a prompt shows what it asks
/// about, and what a link in the terminal points at.
public nonisolated enum PaneClipboardPolicy {
    /// Quotes `path` as one shell word, as the macOS view's `shellToken`:
    /// left bare when it is made only of characters no shell treats
    /// specially, otherwise single-quoted with each `'` written `'\''`.
    public static func shellToken(for path: String) -> String {
        let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/")
        if !path.isEmpty, path.allSatisfy({ safe.contains($0) }) {
            return path
        }
        return ShellText.quoted(path)
    }

    /// Paths as the macOS view inserts them: each quoted, separated by one
    /// space. A drop adds a trailing space after the last; a paste does not.
    public static func shellWords(for paths: [String]) -> String {
        paths.map(shellToken(for:)).joined(separator: " ")
    }

    /// How much of the text under decision a prompt shows. A pathological
    /// clipboard can be arbitrarily large; the decision only needs a glimpse.
    public static let previewLimit = 4096

    /// The prompt's preview of `contents`: the first `previewLimit`
    /// characters, with control characters made visible.
    public static func preview(of contents: String) -> String {
        visibleControlCharacters(in: String(contents.prefix(previewLimit)))
    }

    /// How many characters of `contents` the preview leaves out. Approving
    /// sends them too, so a prompt must say they are there: otherwise a
    /// harmless first screenful could stand in for a command, or a secret,
    /// further down.
    public static func charactersBeyondPreview(in contents: String) -> Int {
        contents.dropFirst(previewLimit).count
    }

    /// Renders C0/C1 control characters as their Control Pictures glyphs —
    /// `TerminalSession.visibleControlCharacters` on macOS — and invisible
    /// formatting characters as their code points, `<U+202E>`.
    ///
    /// The point of the prompt is that the user approves what will actually
    /// be sent. An escape character draws as nothing, so text carrying a
    /// bracketed paste terminator or a cursor-movement sequence would
    /// otherwise preview as something quite different from what the terminal
    /// receives. Bidirectional overrides, embeddings and isolates go further:
    /// Pango obeys them, so the preview would show the bytes in another order
    /// than the one they are sent in. Zero-width characters hide text between
    /// visible ones. macOS shows neither kind yet.
    public static func visibleControlCharacters(in contents: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in contents.unicodeScalars {
            switch scalar.value {
            // Line breaks and tabs are the shape of the text, not hidden state.
            case 0x09, 0x0a:
                output.append(scalar)
            case 0x0d:
                // A lone CR would redraw over the line it previews.
                output.append(Unicode.Scalar(0x240d)!)
            case 0x00...0x1f:
                output.append(Unicode.Scalar(0x2400 + scalar.value)!)
            case 0x7f:
                output.append(Unicode.Scalar(0x2421)!)
            case 0x80...0x9f:
                // No pictures exist for C1; mark them rather than drop them.
                output.append(contentsOf: "\u{fffd}".unicodeScalars)
            // The Arabic letter mark; zero-width spaces and joiners and the
            // directional marks; embeddings, overrides and their pop; the
            // word joiner, invisible operators and isolates; the zero-width
            // no-break space; and the tag characters, which draw as nothing.
            case 0x061c, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2069, 0xfeff, 0xe0000...0xe007f:
                let hex = String(scalar.value, radix: 16, uppercase: true)
                let padded = String(repeating: "0", count: max(4 - hex.count, 0)) + hex
                output.append(contentsOf: "<U+\(padded)>".unicodeScalars)
            default:
                output.append(scalar)
            }
        }
        return String(output)
    }
}

/// Where the app should split the pane: the macOS `SplitMenuTarget` items.
public nonisolated enum PaneSplitDirection: Sendable, CaseIterable {
    case right
    case left
    case up
    case down
}
