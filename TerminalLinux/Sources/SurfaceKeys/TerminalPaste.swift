//
//  TerminalPaste.swift
//  TerminalLinux
//

/// Pasted text to PTY bytes: the macOS `AlacrittyKeyMap` paste functions,
/// with VTE's handling of control characters.
///
/// Everything works on bytes or Unicode scalars rather than on `String`'s
/// `Character`s, whose `\r\n` is a single `Character`: neither can be fooled
/// by grapheme clustering into missing a line feed or a control.
public nonisolated enum TerminalPaste {
    /// The sequence that ends a bracketed paste, in both the ESC [ and C1 CSI
    /// forms a terminal accepts.
    public static let bracketedPasteTerminators = ["\u{1b}[201~", "\u{9b}201~"]

    private static let terminatorBytes = bracketedPasteTerminators.map { Array($0.utf8) }

    /// Whether pasting `text` could submit a command on its own.
    ///
    /// A carriage return is the obvious way, and the only one left once
    /// `paste` has replaced every other control character. The end-of-paste
    /// marker is asked about too, as on macOS: `paste` defuses it, but a
    /// clipboard carrying one was built to break out of a bracketed paste,
    /// and that is worth a look before it goes anywhere.
    public static func pasteNeedsConfirmation(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.contains(0x0a) || bytes.contains(0x0d)
            || terminatorBytes.contains { firstIndex(of: $0, in: bytes) != nil }
    }

    /// Wraps pasted text in bracketed-paste markers when the program asked for
    /// them, so an editor can tell a paste from fast typing.
    ///
    /// Control characters other than tab and the line breaks are replaced
    /// with something visible, bracketed or not, because outside brackets a
    /// pasted control is a keystroke: Ctrl+O (0x0f) runs the line in bash,
    /// ETX and EOT interrupt and hang up, ESC starts a key sequence or leaves
    /// vi's insert mode. This is VTE's rule (`pastify_string`): C0 controls
    /// become their Control Pictures (U+2400 + n), DEL becomes U+2421, and C1
    /// controls become U+FFFD. VTE leaves NUL alone; it is replaced here too,
    /// as xterm's default `disallowedPasteControls` does. macOS passes them
    /// through and Alacritty strips only ESC and ETX inside brackets; xterm
    /// turns only BS, DEL, ENQ, EOT, ESC, NUL and the stty characters into
    /// spaces. VTE's is the broadest of these and the one a GNOME user
    /// already has, and a visible picture can neither join its neighbours
    /// into a different word, as removing would, nor hide that the
    /// clipboard held something odd. Paste protection is off by default, so
    /// this has to hold without a prompt.
    ///
    /// It also closes the bracket for good: both end-of-paste markers begin
    /// with ESC or C1 CSI, so no terminator survives to end a paste early.
    ///
    /// That holds per character, read as UTF-8, which is what a terminal
    /// program reads. At the byte level 0x9B still occurs, as a continuation
    /// byte: in the ESC picture U+241B (`E2 90 9B`) and in ordinary text
    /// such as せ (`E3 81 9B`). A reader that takes a raw 0x9B for CSI, or a
    /// line discipline that strips the eighth bit (ISTRIP) and makes it ESC,
    /// already garbles any non-ASCII paste, and no rule on pasted text could
    /// guard it without refusing such text, so none is attempted.
    public static func paste(_ text: String, mode: TerminalInputMode) -> [UInt8] {
        // Carriage returns are what a terminal delivers for Enter; a raw \n
        // pasted into a shell reads as a literal newline instead of submit.
        var body: [UInt8] = []
        body.reserveCapacity(text.utf8.count)
        var previous: UInt32 = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0a:
                if previous != 0x0d { body.append(0x0d) }
            case 0x09, 0x0d:
                body.append(UInt8(scalar.value))
            case 0x00...0x1f:
                append(Unicode.Scalar(0x2400 + scalar.value)!, to: &body)
            case 0x7f:
                append("\u{2421}", to: &body)
            case 0x80...0x9f:
                append("\u{fffd}", to: &body)
            default:
                append(scalar, to: &body)
            }
            previous = scalar.value
        }
        guard mode.contains(.bracketedPaste) else { return body }
        return Array("\u{1b}[200~".utf8) + body + Array("\u{1b}[201~".utf8)
    }

    private static func append(_ scalar: Unicode.Scalar, to bytes: inout [UInt8]) {
        UTF8.encode(scalar) { bytes.append($0) }
    }

    private static func firstIndex(of pattern: [UInt8], in bytes: [UInt8]) -> Int? {
        guard !pattern.isEmpty, bytes.count >= pattern.count else { return nil }
        for start in 0...(bytes.count - pattern.count)
        where bytes[start..<start + pattern.count].elementsEqual(pattern) {
            return start
        }
        return nil
    }
}
