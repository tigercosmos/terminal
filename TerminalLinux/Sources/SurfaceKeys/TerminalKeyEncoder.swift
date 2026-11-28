//
//  TerminalKeyEncoder.swift
//  TerminalLinux
//

// The Linux port of the macOS `AlacrittyKeyMap`, keyed by what a key means
// rather than by which hardware key it is. Nothing here knows about GTK:
// `GDKKeyTranslation` turns a GDK key press into the `TerminalKey` and
// `TerminalKeyModifiers` this file encodes, so every encoding is testable
// with no display.
//
// The encodings are xterm's, as the macOS map has them. The Kitty keyboard
// protocol is deliberately not implemented, matching the
// `kitty_keyboard: false` default the bridge configures.
// Reference: https://invisible-island.net/xterm/ctlseqs/ctlseqs.html

/// Terminal modes that change how input is encoded, mirroring the
/// `TERMINAL_MODE_*` bits the Rust bridge reports, so
/// `TerminalInputMode(rawValue: session.mode)` needs no conversion.
///
/// The mouse and focus bits do not affect keys; they are here so the set
/// mirrors the bridge bit for bit, as the macOS `AlacrittyTerminalMode` does.
public nonisolated struct TerminalInputMode: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let applicationCursor = TerminalInputMode(rawValue: 1 << 0)
    public static let applicationKeypad = TerminalInputMode(rawValue: 1 << 1)
    public static let alternateScreen = TerminalInputMode(rawValue: 1 << 2)
    public static let bracketedPaste = TerminalInputMode(rawValue: 1 << 3)
    public static let mouseReporting = TerminalInputMode(rawValue: 1 << 4)
    public static let focusReporting = TerminalInputMode(rawValue: 1 << 5)
    public static let mouseClick = TerminalInputMode(rawValue: 1 << 6)
    public static let mouseDrag = TerminalInputMode(rawValue: 1 << 7)
    public static let mouseMotion = TerminalInputMode(rawValue: 1 << 8)
    public static let sgrMouse = TerminalInputMode(rawValue: 1 << 9)
    public static let alternateScroll = TerminalInputMode(rawValue: 1 << 10)
}

/// The modifiers that change a terminal encoding. CapsLock is not here: it
/// acts through the key itself (an uppercase letter), never through a
/// modifier parameter. NumLock mostly does too — a keypad digit instead of
/// keypad Home — but is here as well, because it also decides whether
/// application keypad mode applies; see `numLock`.
public nonisolated struct TerminalKeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = TerminalKeyModifiers(rawValue: 1 << 0)
    /// Alt, which is also Meta to a terminal: it ESC-prefixes text. This is
    /// the macOS Option key with "Option as Alt" on — Linux has no Option
    /// that composes text (AltGr does that, and arrives already applied to
    /// the key), so Alt is always Alt here.
    public static let alt = TerminalKeyModifiers(rawValue: 1 << 1)
    public static let control = TerminalKeyModifiers(rawValue: 1 << 2)
    /// Super, Hyper, or a Meta key that is not Alt. These belong to the
    /// desktop and to Terminal's own shortcuts, the way Command does on
    /// macOS; a key carrying one is never encoded.
    public static let desktop = TerminalKeyModifiers(rawValue: 1 << 3)
    /// NumLock is lit. A lock, not a modifier: it never adds to a CSI
    /// parameter, and a shortcut matches with it on or off. It only takes
    /// the keypad out of application keypad mode, as xterm and VTE let it.
    public static let numLock = TerminalKeyModifiers(rawValue: 1 << 4)
}

/// A key, by meaning.
public nonisolated enum TerminalKey: Hashable, Sendable {
    /// A key that types a character: the character with Shift and the
    /// keyboard layout already applied, and Control and Alt not applied.
    /// This is what macOS's `charactersIgnoringModifiers` carries.
    case character(Unicode.Scalar)
    case enter
    case tab
    case backspace
    case escape
    case insert
    /// Forward delete.
    case delete
    case home
    case end
    case pageUp
    case pageDown
    /// The keypad's centre key with NumLock off — xterm's "Begin".
    case begin
    case up
    case down
    case left
    case right
    /// F1 is 1. F1–F35 encode, as in xterm; the macOS map stops at F12,
    /// which a Mac keyboard tops out near anyway.
    case function(Int)
    /// A keypad key that keeps its keypad identity: the digits and decimal
    /// with NumLock on, and the operators and keypad Enter either way. With
    /// NumLock off the digit keys are navigation keys and arrive as `.home`,
    /// `.up`, and so on instead.
    case keypad(KeypadKey)
}

/// The keypad keys application keypad mode re-encodes.
public nonisolated enum KeypadKey: Hashable, Sendable, CaseIterable {
    case zero, one, two, three, four, five, six, seven, eight, nine
    case decimal, separator, add, subtract, multiply, divide, equal, enter

    /// What the key types outside application keypad mode. Nil for Enter,
    /// which encodes as Return does.
    public var character: Unicode.Scalar? {
        switch self {
        case .zero: "0"
        case .one: "1"
        case .two: "2"
        case .three: "3"
        case .four: "4"
        case .five: "5"
        case .six: "6"
        case .seven: "7"
        case .eight: "8"
        case .nine: "9"
        case .decimal: "."
        case .separator: ","
        case .add: "+"
        case .subtract: "-"
        case .multiply: "*"
        case .divide: "/"
        case .equal: "="
        case .enter: nil
        }
    }

    /// The final byte of the key's `ESC O` form in application keypad mode.
    var applicationSuffix: String {
        switch self {
        case .zero: "p"
        case .one: "q"
        case .two: "r"
        case .three: "s"
        case .four: "t"
        case .five: "u"
        case .six: "v"
        case .seven: "w"
        case .eight: "x"
        case .nine: "y"
        case .decimal: "n"
        case .separator: "l"
        case .add: "k"
        case .subtract: "m"
        case .multiply: "j"
        case .divide: "o"
        case .equal: "X"
        case .enter: "M"
        }
    }
}

/// What the pane does with a key press, given that GTK delivers text through
/// the input method's `commit` signal rather than through `key-pressed`.
public nonisolated enum KeyDisposition: Hashable, Sendable {
    /// Write these bytes to the PTY and report the key handled, without
    /// offering it to the input method first.
    case send([UInt8])
    /// Offer the key to the input method first. If the input method takes
    /// it, that is the end of it. If it declines, write `fallback` when there
    /// is one; when there is none the key is not the terminal's, so report
    /// it unhandled and let GTK propagate it.
    case offerToInputMethod(fallback: [UInt8]?)
}

/// Encodes keys into the bytes a PTY expects.
///
/// `alacritty_terminal` parses output but does not encode input — that
/// belongs to whatever owns the keyboard, which here is the pane.
public nonisolated enum TerminalKeyEncoder {
    /// Bytes for `key`, or nil when the key is not the terminal's to encode:
    /// text the input method should commit (an unmodified or Shift-only
    /// character), a key carrying a desktop modifier, or a combination with
    /// no terminal encoding.
    public static func bytes(
        for key: TerminalKey,
        modifiers: TerminalKeyModifiers,
        mode: TerminalInputMode
    ) -> [UInt8]? {
        // Super and its kin are Command's counterpart: the desktop's and the
        // app's, never the program's.
        guard !modifiers.contains(.desktop) else { return nil }

        let shift = modifiers.contains(.shift)
        let control = modifiers.contains(.control)
        let alt = modifiers.contains(.alt)
        // NumLock overrides application keypad mode, so the keypad types
        // what its keys say. See the table at `specialKey`.
        let mode = modifiers.contains(.numLock) ? mode.subtracting(.applicationKeypad) : mode

        if let special = specialKey(key, mode: mode, shift: shift, control: control, alt: alt) {
            return special
        }

        let character: Unicode.Scalar
        switch key {
        case .character(let scalar):
            character = scalar
        case .keypad(let keypad):
            // Outside application keypad mode a keypad digit or operator is
            // just its character, so Ctrl and Alt combine with it as they
            // would with the main-row key.
            guard let scalar = keypad.character else { return nil }
            character = scalar
        default:
            return nil
        }

        if control, let encoded = controlled(character) {
            return alt ? [0x1b] + encoded : encoded
        }

        // Alt ESC-prefixes the character. The input method never sees it:
        // Alt is a Meta modifier here, matching Ghostty's
        // `macos-option-as-alt` on macOS and every Linux terminal.
        if alt {
            return [0x1b] + Array(String(character).utf8)
        }

        // Unmodified (and Shift-only) text belongs to the input method so
        // CJK input methods can compose. Writing the key's character straight
        // to the PTY starves composition: Latin keycaps still report "n"/"i"
        // while the input method is building 你. Committed text arrives
        // through the input method's `commit` signal.
        return nil
    }

    /// Who handles `key` and what to write. `key` is nil for a press with no
    /// terminal meaning — a dead key, a modifier on its own, an input-method
    /// key — which always goes to the input method.
    ///
    /// The input method sees almost every key first, as VTE arranges it, so
    /// it can compose with any key it likes and its Ctrl+Shift+U Unicode
    /// entry works. Two kinds of key skip it, because an input method that is
    /// not composing would commit the key's plain character for them and the
    /// program would never see the encoding: Alt combinations, and keypad
    /// keys the encoder claims (application keypad mode, keypad Enter,
    /// Ctrl- or Alt-keypad). While `isComposing`, nothing skips it — every
    /// key, arrows and Enter included, may be selecting or confirming a
    /// candidate.
    public static func disposition(
        for key: TerminalKey?,
        modifiers: TerminalKeyModifiers,
        mode: TerminalInputMode,
        isComposing: Bool
    ) -> KeyDisposition {
        guard let key, let bytes = bytes(for: key, modifiers: modifiers, mode: mode) else {
            return .offerToInputMethod(fallback: nil)
        }
        guard !isComposing else { return .offerToInputMethod(fallback: bytes) }

        if modifiers.contains(.alt) { return .send(bytes) }
        if case .keypad = key { return .send(bytes) }
        return .offerToInputMethod(fallback: bytes)
    }

    /// Ctrl-<key> for the range a terminal encodes as a C0 control code.
    ///
    /// The digit rows follow the VT220 convention xterm keeps: Ctrl-2 is NUL
    /// like Ctrl-@, Ctrl-3 through Ctrl-7 are ESC, FS, GS, RS, US, and
    /// Ctrl-8 is DEL. Ctrl-0, Ctrl-1, and Ctrl-9 have no control code and
    /// send the digit itself.
    private static func controlled(_ scalar: Unicode.Scalar) -> [UInt8]? {
        switch scalar {
        case "a"..."z":
            return [UInt8(scalar.value - 0x60)]
        case "A"..."Z":
            return [UInt8(scalar.value - 0x40)]
        case "@", " ", "2":
            return [0x00]
        case "[", "3":
            return [0x1b]
        case "\\", "4":
            return [0x1c]
        case "]", "5":
            return [0x1d]
        case "^", "6":
            return [0x1e]
        // Ctrl+minus too: US is Ctrl+_, and `_` is Shift+minus, so readline's
        // undo is habitually typed without the Shift. VTE and the macOS
        // Terminal send US for it; sending nothing would leave the key dead.
        case "_", "/", "7", "-":
            return [0x1f]
        case "?", "8":
            return [0x7f]
        case "0", "1", "9":
            return [UInt8(scalar.value)]
        default:
            return nil
        }
    }

    private static func specialKey(
        _ key: TerminalKey,
        mode: TerminalInputMode,
        shift: Bool,
        control: Bool,
        alt: Bool
    ) -> [UInt8]? {
        // The CSI parameter xterm uses to carry modifiers: 1 + a bitmask of
        // shift/alt/control. Only emitted when something is actually held.
        let modifier = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (control ? 4 : 0)
        let modified = modifier > 1

        // Match Ghostty's explicit Option-arrow word movement bindings rather
        // than relying on each shell to understand xterm modifier parameters.
        // Kept on Linux so Alt-arrow moves by word in a shell without an
        // inputrc binding for `CSI 1;3D`, the same as in the macOS app.
        if alt, !shift, !control {
            switch key {
            case .left: return [0x1b, UInt8(ascii: "b")]
            case .right: return [0x1b, UInt8(ascii: "f")]
            default: break
            }
        }

        func csi(_ final: String, applicationCapable: Bool = false) -> [UInt8] {
            if modified {
                return Array("\u{1b}[1;\(modifier)\(final)".utf8)
            }
            if applicationCapable, mode.contains(.applicationCursor) {
                return Array("\u{1b}O\(final)".utf8)
            }
            return Array("\u{1b}[\(final)".utf8)
        }

        func tilde(_ number: Int) -> [UInt8] {
            modified
                ? Array("\u{1b}[\(number);\(modifier)~".utf8)
                : Array("\u{1b}[\(number)~".utf8)
        }

        func modifyOtherKeys(_ codepoint: Int) -> [UInt8] {
            Array("\u{1b}[27;\(modifier);\(codepoint)~".utf8)
        }

        // Application keypad mode (DECKPAM) re-encodes only keypad keys that
        // still are keypad keys, and only with NumLock off — `bytes` has
        // already dropped the mode when it is on:
        //
        //   key                  NumLock on    NumLock off,      NumLock off,
        //                        (either mode) normal keypad     application
        //   KP_0–KP_9            digit         (arrive as Home,  (same; DECKPAM
        //                                      Up, ... Insert)   does not apply)
        //   KP_Decimal           "."           (arrives as       (same)
        //                                      Delete: CSI 3 ~)
        //   + - * / , =          character     character         ESC O k m j o l X
        //   KP_Enter             CR            CR                ESC O M
        //
        // That is xterm's rule: with its `numLock` resource on, the default,
        // a keypad key that types one character sends the `kypd_num` table
        // whatever DECKPAM says, so numeric entry keeps working in a program
        // that set it. VTE agrees for the operators and Enter, whose
        // application form it sends only without its NumLock mask, and sends
        // the digits as digits in both modes. Alacritty does not implement
        // DECKPAM at all. A digit keysym with NumLock off — Shift inverting
        // it on some layouts — still gets the application form, as in xterm.
        // Kitty keyboard protocol forms are not produced: the encoder does
        // not implement that protocol (see the top of this file).
        if mode.contains(.applicationKeypad), case .keypad(let keypad) = key {
            let suffix = keypad.applicationSuffix
            return modified
                ? Array("\u{1b}O\(modifier)\(suffix)".utf8)
                : Array("\u{1b}O\(suffix)".utf8)
        }

        switch key {
        case .enter, .keypad(.enter):
            // Ghostty distinguishes modified Return with xterm's
            // modifyOtherKeys encoding. TUIs such as Claude use this to make
            // Shift-Return insert a newline without changing plain Return.
            return modified ? modifyOtherKeys(13) : [0x0d]
        case .tab:
            if shift, !control, !alt { return Array("\u{1b}[Z".utf8) }
            if alt, !shift, !control { return [0x1b, 0x09] }
            return modified ? modifyOtherKeys(9) : [0x09]
        case .backspace:
            // Terminals send DEL, and Ctrl-Backspace is conventionally the
            // "delete previous word" BS.
            let byte: UInt8 = control ? 0x08 : 0x7f
            return alt ? [0x1b, byte] : [byte]
        case .escape:
            if alt, !shift, !control { return [0x1b, 0x1b] }
            return modified ? modifyOtherKeys(27) : [0x1b]
        case .insert:
            return tilde(2)
        case .delete:
            return tilde(3)
        case .home:
            return csi("H", applicationCapable: true)
        case .end:
            return csi("F", applicationCapable: true)
        case .begin:
            return csi("E", applicationCapable: true)
        case .pageUp:
            return tilde(5)
        case .pageDown:
            return tilde(6)
        case .up:
            return csi("A", applicationCapable: true)
        case .down:
            return csi("B", applicationCapable: true)
        case .right:
            return csi("C", applicationCapable: true)
        case .left:
            return csi("D", applicationCapable: true)
        case .function(let number):
            return functionKey(number, modifier: modifier, tilde: tilde)
        case .character, .keypad:
            return nil
        }
    }

    /// F1–F4 are SS3 when plain and CSI with a modifier; F5–F20 are the
    /// VT220 tilde codes, which skip 16, 22, 27, 30 and 35, and which
    /// Alacritty sends too. F21–F35 have no VT220 key, so xterm's
    /// `decfuncvalue` numbers them on from 42 ("made up", in its words); they
    /// are sent so a program that binds them sees the key, where Alacritty
    /// sends nothing.
    private static func functionKey(
        _ number: Int, modifier: Int, tilde: (Int) -> [UInt8]
    ) -> [UInt8]? {
        let ss3Finals: [Int: String] = [1: "P", 2: "Q", 3: "R", 4: "S"]
        if let final = ss3Finals[number] {
            return modifier > 1
                ? Array("\u{1b}[1;\(modifier)\(final)".utf8)
                : Array("\u{1b}O\(final)".utf8)
        }
        let tildeCodes: [Int: Int] = [
            5: 15, 6: 17, 7: 18, 8: 19, 9: 20, 10: 21, 11: 23, 12: 24,
            13: 25, 14: 26, 15: 28, 16: 29, 17: 31, 18: 32, 19: 33, 20: 34,
        ]
        if let code = tildeCodes[number] { return tilde(code) }
        return (21...35).contains(number) ? tilde(42 + number - 21) : nil
    }

    /// The cursor key a wheel notch sends to a full-screen program on the
    /// alternate screen with alternate scroll on.
    public static func cursor(up: Bool, mode: TerminalInputMode) -> [UInt8] {
        let final = up ? "A" : "B"
        let sequence = mode.contains(.applicationCursor)
            ? "\u{1b}O\(final)" : "\u{1b}[\(final)"
        return Array(sequence.utf8)
    }
}
