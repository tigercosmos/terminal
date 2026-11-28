//
//  TerminalKeyEncoderTests.swift
//  TerminalLinux
//

import SurfaceKeys
import Testing

/// One encoder case: a key with modifiers in a mode, and the bytes it must
/// produce — nil meaning "not the terminal's; the input method decides".
nonisolated struct KeyCase: Sendable, CustomTestStringConvertible {
    let key: TerminalKey
    let modifiers: TerminalKeyModifiers
    let mode: TerminalInputMode
    let expected: String?

    init(
        _ key: TerminalKey, _ modifiers: TerminalKeyModifiers = [],
        _ mode: TerminalInputMode = [], _ expected: String?
    ) {
        self.key = key
        self.modifiers = modifiers
        self.mode = mode
        self.expected = expected
    }

    var testDescription: String {
        "\(key) \(modifiers.rawValue) mode=\(mode.rawValue) → \(expected.map(visible) ?? "nil")"
    }
}

/// Control bytes spelled out, so a failing case names what it expected.
nonisolated func visible(_ text: String) -> String {
    text.unicodeScalars.map { scalar in
        switch scalar.value {
        case 0x1b: "ESC"
        case 0..<0x20, 0x7f: "<\(String(scalar.value, radix: 16))>"
        default: String(scalar)
        }
    }.joined(separator: " ")
}

private nonisolated let applicationCursor = TerminalInputMode.applicationCursor
private nonisolated let applicationKeypad = TerminalInputMode.applicationKeypad

/// xterm's modifier parameter for each combination: 1 + shift(1) + alt(2) +
/// control(4). Spelled out rather than computed so the table, not the code
/// under test, is the reference.
private nonisolated let modifierParameters: [(TerminalKeyModifiers, Int)] = [
    ([.shift], 2),
    ([.alt], 3),
    ([.shift, .alt], 4),
    ([.control], 5),
    ([.shift, .control], 6),
    ([.alt, .control], 7),
    ([.shift, .alt, .control], 8),
]

// MARK: - Cursor keys: arrows, Home, End, Begin

/// Every cursor key, unmodified and with every modifier combination, in
/// normal and application cursor mode.
private nonisolated let cursorKeyCases: [KeyCase] = {
    let keys: [(TerminalKey, String)] = [
        (.up, "A"), (.down, "B"), (.right, "C"), (.left, "D"),
        (.home, "H"), (.end, "F"), (.begin, "E"),
    ]
    var cases: [KeyCase] = []
    for (key, final) in keys {
        cases.append(KeyCase(key, [], [], "\u{1b}[\(final)"))
        cases.append(KeyCase(key, [], applicationCursor, "\u{1b}O\(final)"))
        for (modifiers, parameter) in modifierParameters {
            // Alt alone on Left/Right is word movement, below.
            if modifiers == [.alt], key == .left || key == .right { continue }
            // A modifier always wins over application cursor mode.
            for mode in [TerminalInputMode(), applicationCursor] {
                cases.append(KeyCase(key, modifiers, mode, "\u{1b}[1;\(parameter)\(final)"))
            }
        }
    }
    return cases
}()

// MARK: - Tilde keys: Insert, Delete, Page Up, Page Down

private nonisolated let tildeKeyCases: [KeyCase] = {
    let keys: [(TerminalKey, Int)] = [(.insert, 2), (.delete, 3), (.pageUp, 5), (.pageDown, 6)]
    var cases: [KeyCase] = []
    for (key, number) in keys {
        // Application cursor mode does not touch the tilde keys.
        for mode in [TerminalInputMode(), applicationCursor] {
            cases.append(KeyCase(key, [], mode, "\u{1b}[\(number)~"))
            for (modifiers, parameter) in modifierParameters {
                cases.append(KeyCase(key, modifiers, mode, "\u{1b}[\(number);\(parameter)~"))
            }
        }
    }
    return cases
}()

// MARK: - Function keys

private nonisolated let functionKeyCases: [KeyCase] = {
    var cases: [KeyCase] = []
    for (number, final) in [(1, "P"), (2, "Q"), (3, "R"), (4, "S")] {
        // SS3 even outside application cursor mode, as xterm sends them.
        cases.append(KeyCase(.function(number), [], [], "\u{1b}O\(final)"))
        cases.append(KeyCase(.function(number), [], applicationCursor, "\u{1b}O\(final)"))
        for (modifiers, parameter) in modifierParameters {
            cases.append(KeyCase(.function(number), modifiers, [], "\u{1b}[1;\(parameter)\(final)"))
        }
    }
    // F5–F20 are the VT220 codes; F21–F35 are xterm's own, numbered on from
    // 42 (`decfuncvalue` in xterm's input.c).
    let tildeCodes = [
        5: 15, 6: 17, 7: 18, 8: 19, 9: 20, 10: 21, 11: 23, 12: 24,
        13: 25, 14: 26, 15: 28, 16: 29, 17: 31, 18: 32, 19: 33, 20: 34,
        21: 42, 22: 43, 23: 44, 24: 45, 25: 46, 26: 47, 27: 48, 28: 49,
        29: 50, 30: 51, 31: 52, 32: 53, 33: 54, 34: 55, 35: 56,
    ]
    for (number, code) in tildeCodes.sorted(by: { $0.key < $1.key }) {
        cases.append(KeyCase(.function(number), [], [], "\u{1b}[\(code)~"))
        cases.append(KeyCase(.function(number), [], applicationCursor, "\u{1b}[\(code)~"))
        for (modifiers, parameter) in modifierParameters {
            cases.append(KeyCase(.function(number), modifiers, [], "\u{1b}[\(code);\(parameter)~"))
        }
    }
    // Numbers no key has.
    for number in [0, 36, 48] {
        cases.append(KeyCase(.function(number), [], [], nil))
        cases.append(KeyCase(.function(number), [.shift], [], nil))
    }
    return cases
}()

// MARK: - Enter, Tab, Escape, Backspace, word movement

private nonisolated let editingKeyCases: [KeyCase] = [
    // Return and keypad Enter: modifyOtherKeys once anything is held, so a
    // TUI can tell Shift-Return from Return.
    KeyCase(.enter, [], [], "\r"),
    KeyCase(.enter, [], applicationCursor, "\r"),
    KeyCase(.enter, [.shift], [], "\u{1b}[27;2;13~"),
    KeyCase(.enter, [.alt], [], "\u{1b}[27;3;13~"),
    KeyCase(.enter, [.control], [], "\u{1b}[27;5;13~"),
    KeyCase(.enter, [.shift, .control], [], "\u{1b}[27;6;13~"),
    KeyCase(.keypad(.enter), [], [], "\r"),
    KeyCase(.keypad(.enter), [.shift], [], "\u{1b}[27;2;13~"),
    KeyCase(.keypad(.enter), [.control], [], "\u{1b}[27;5;13~"),

    // Tab: back-tab for Shift, ESC-Tab for Alt, modifyOtherKeys otherwise.
    KeyCase(.tab, [], [], "\t"),
    KeyCase(.tab, [.shift], [], "\u{1b}[Z"),
    KeyCase(.tab, [.alt], [], "\u{1b}\t"),
    KeyCase(.tab, [.control], [], "\u{1b}[27;5;9~"),
    KeyCase(.tab, [.shift, .control], [], "\u{1b}[27;6;9~"),
    KeyCase(.tab, [.shift, .alt], [], "\u{1b}[27;4;9~"),
    KeyCase(.tab, [.alt, .control], [], "\u{1b}[27;7;9~"),

    // Escape: ESC-ESC for Alt, modifyOtherKeys otherwise.
    KeyCase(.escape, [], [], "\u{1b}"),
    KeyCase(.escape, [.alt], [], "\u{1b}\u{1b}"),
    KeyCase(.escape, [.shift], [], "\u{1b}[27;2;27~"),
    KeyCase(.escape, [.control], [], "\u{1b}[27;5;27~"),
    KeyCase(.escape, [.shift, .alt], [], "\u{1b}[27;4;27~"),

    // Backspace: DEL, BS with Control, ESC-prefixed with Alt; Shift ignored.
    KeyCase(.backspace, [], [], "\u{7f}"),
    KeyCase(.backspace, [.shift], [], "\u{7f}"),
    KeyCase(.backspace, [.control], [], "\u{08}"),
    KeyCase(.backspace, [.shift, .control], [], "\u{08}"),
    KeyCase(.backspace, [.alt], [], "\u{1b}\u{7f}"),
    KeyCase(.backspace, [.alt, .control], [], "\u{1b}\u{08}"),
    KeyCase(.backspace, [.shift, .alt], [], "\u{1b}\u{7f}"),

    // Alt-Left/Right move by word the way Ghostty binds Option-arrows, in
    // either cursor mode; with anything else held they are xterm's again.
    KeyCase(.left, [.alt], [], "\u{1b}b"),
    KeyCase(.right, [.alt], [], "\u{1b}f"),
    KeyCase(.left, [.alt], applicationCursor, "\u{1b}b"),
    KeyCase(.right, [.alt], applicationCursor, "\u{1b}f"),
    KeyCase(.left, [.shift, .alt], [], "\u{1b}[1;4D"),
    KeyCase(.right, [.alt, .control], [], "\u{1b}[1;7C"),
    KeyCase(.up, [.alt], [], "\u{1b}[1;3A"),
]

// MARK: - Control and Alt with characters

private nonisolated let controlCharacterCases: [KeyCase] = {
    var cases: [KeyCase] = []
    for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".unicodeScalars.enumerated() {
        let code = String(UnicodeScalar(UInt8(offset + 1)))
        cases.append(KeyCase(.character(letter), [.control], [], code))
        // Ctrl+Shift+letter arrives uppercase and is the same control code.
        let upper = Unicode.Scalar(letter.value - 0x20)!
        cases.append(KeyCase(.character(upper), [.shift, .control], [], code))
    }
    let table: [(Unicode.Scalar, String)] = [
        (" ", "\u{0}"), ("@", "\u{0}"),
        ("[", "\u{1b}"), ("\\", "\u{1c}"), ("]", "\u{1d}"),
        ("^", "\u{1e}"), ("_", "\u{1f}"), ("/", "\u{1f}"), ("-", "\u{1f}"), ("?", "\u{7f}"),
        // The VT220 digit row: 2 is NUL, 3–7 are ESC FS GS RS US, 8 is DEL,
        // and 0, 1, 9 have no control code and send themselves.
        ("0", "0"), ("1", "1"), ("2", "\u{0}"), ("3", "\u{1b}"), ("4", "\u{1c}"),
        ("5", "\u{1d}"), ("6", "\u{1e}"), ("7", "\u{1f}"), ("8", "\u{7f}"), ("9", "9"),
    ]
    for (character, code) in table {
        cases.append(KeyCase(.character(character), [.control], [], code))
    }
    // No control code: the input method may still want them, and an app
    // shortcut (Ctrl+= to zoom in) may be waiting behind it. Ctrl+- is not
    // among them: it is US, readline's undo typed without the Shift.
    for character: Unicode.Scalar in ["=", ".", ",", ";", "'", "{", "*", "é", "с"] {
        cases.append(KeyCase(.character(character), [.control], [], nil))
    }
    return cases
}()

private nonisolated let altCharacterCases: [KeyCase] = [
    KeyCase(.character("a"), [.alt], [], "\u{1b}a"),
    KeyCase(.character("A"), [.shift, .alt], [], "\u{1b}A"),
    KeyCase(.character("."), [.alt], [], "\u{1b}."),
    KeyCase(.character(" "), [.alt], [], "\u{1b} "),
    KeyCase(.character("é"), [.alt], [], "\u{1b}é"),
    // Ctrl+Alt: the ESC-prefixed control code.
    KeyCase(.character("a"), [.alt, .control], [], "\u{1b}\u{1}"),
    KeyCase(.character("A"), [.shift, .alt, .control], [], "\u{1b}\u{1}"),
    KeyCase(.character("["), [.alt, .control], [], "\u{1b}\u{1b}"),
    KeyCase(.character("-"), [.alt, .control], [], "\u{1b}\u{1f}"),
    // Ctrl+Alt with no control code falls back to Alt alone, as on macOS.
    KeyCase(.character("="), [.alt, .control], [], "\u{1b}="),
]

/// Text belongs to the input method; so does anything held with Super.
private nonisolated let notMineCases: [KeyCase] = [
    KeyCase(.character("a"), [], [], nil),
    KeyCase(.character("A"), [.shift], [], nil),
    KeyCase(.character(" "), [], [], nil),
    KeyCase(.character(" "), [.shift], [], nil),
    KeyCase(.character("é"), [], [], nil),
    KeyCase(.character("日"), [], [], nil),
    KeyCase(.character("a"), [.desktop], [], nil),
    KeyCase(.character("c"), [.desktop, .control], [], nil),
    KeyCase(.character("a"), [.desktop, .alt], [], nil),
    KeyCase(.left, [.desktop], [], nil),
    KeyCase(.up, [.desktop, .shift], [], nil),
    KeyCase(.enter, [.desktop], [], nil),
    KeyCase(.tab, [.desktop], [], nil),
    KeyCase(.backspace, [.desktop], [], nil),
    KeyCase(.function(1), [.desktop], [], nil),
    KeyCase(.keypad(.five), [.desktop], applicationKeypad, nil),
]

// MARK: - Keypad

private nonisolated let keypadCases: [KeyCase] = {
    let suffixes: [(KeypadKey, String)] = [
        (.zero, "p"), (.one, "q"), (.two, "r"), (.three, "s"), (.four, "t"),
        (.five, "u"), (.six, "v"), (.seven, "w"), (.eight, "x"), (.nine, "y"),
        (.decimal, "n"), (.separator, "l"), (.add, "k"), (.subtract, "m"),
        (.multiply, "j"), (.divide, "o"), (.equal, "X"), (.enter, "M"),
    ]
    var cases: [KeyCase] = []
    for (key, suffix) in suffixes {
        cases.append(KeyCase(.keypad(key), [], applicationKeypad, "\u{1b}O\(suffix)"))
        for (modifiers, parameter) in modifierParameters {
            cases.append(KeyCase(.keypad(key), modifiers, applicationKeypad, "\u{1b}O\(parameter)\(suffix)"))
        }
        // Outside application keypad mode a keypad character is text for the
        // input method, and Ctrl or Alt combine with it like the main-row key.
        if let character = key.character {
            cases.append(KeyCase(.keypad(key), [], [], nil))
            cases.append(KeyCase(.keypad(key), [.alt], [], "\u{1b}\(character)"))
        }
    }
    cases.append(KeyCase(.keypad(.five), [.control], [], "\u{1d}"))
    cases.append(KeyCase(.keypad(.divide), [.control], [], "\u{1f}"))
    cases.append(KeyCase(.keypad(.add), [.control], [], nil))
    // Application cursor mode is not application keypad mode.
    cases.append(KeyCase(.keypad(.five), [], applicationCursor, nil))
    cases.append(KeyCase(.keypad(.enter), [], applicationCursor, "\r"))
    return cases
}()

/// With NumLock on, application keypad mode does not apply: every keypad key
/// encodes as it does in normal keypad mode, as xterm's `numLock` resource
/// and VTE's NumLock entries have it.
private nonisolated let numLockKeypadCases: [KeyCase] = {
    var cases: [KeyCase] = []
    for key in KeypadKey.allCases {
        if let character = key.character {
            cases.append(KeyCase(.keypad(key), [.numLock], applicationKeypad, nil))
            cases.append(KeyCase(.keypad(key), [.numLock, .shift], applicationKeypad, nil))
            cases.append(KeyCase(.keypad(key), [.numLock, .alt], applicationKeypad, "\u{1b}\(character)"))
        }
    }
    cases.append(KeyCase(.keypad(.enter), [.numLock], applicationKeypad, "\r"))
    cases.append(KeyCase(.keypad(.enter), [.numLock, .shift], applicationKeypad, "\u{1b}[27;2;13~"))
    cases.append(KeyCase(.keypad(.five), [.numLock, .control], applicationKeypad, "\u{1d}"))
    cases.append(KeyCase(.keypad(.divide), [.numLock, .control], applicationKeypad, "\u{1f}"))
    cases.append(KeyCase(.keypad(.add), [.numLock, .control], applicationKeypad, nil))
    return cases
}()

/// Every table above, in one array: one `+` chain in a `@Test` attribute is
/// more than the type checker will take.
private nonisolated let allKeyCases: [KeyCase] = {
    var cases: [KeyCase] = cursorKeyCases
    cases += tildeKeyCases
    cases += functionKeyCases
    cases += editingKeyCases
    cases += controlCharacterCases
    cases += altCharacterCases
    cases += notMineCases
    cases += keypadCases
    return cases
}()

@Suite struct TerminalKeyEncoderTests {
    @Test(arguments: cursorKeyCases + tildeKeyCases + functionKeyCases + editingKeyCases)
    func specialKeys(_ row: KeyCase) {
        expectEncoding(row)
    }

    @Test(arguments: controlCharacterCases + altCharacterCases + notMineCases)
    func characters(_ row: KeyCase) {
        expectEncoding(row)
    }

    @Test(arguments: keypadCases + numLockKeypadCases)
    func keypad(_ row: KeyCase) {
        expectEncoding(row)
    }

    /// NumLock is a lock, not a modifier: outside the application keypad it
    /// changes no encoding, and never adds a CSI parameter.
    @Test(arguments: allKeyCases)
    func numLockChangesOnlyTheApplicationKeypad(_ row: KeyCase) {
        if row.mode.contains(.applicationKeypad), case .keypad = row.key { return }
        let encoded = TerminalKeyEncoder.bytes(
            for: row.key, modifiers: row.modifiers.union(.numLock), mode: row.mode
        )
        #expect(encoded == row.expected.map { Array($0.utf8) })
    }

    /// Modes that are not about keys never change a key's encoding.
    @Test(arguments: cursorKeyCases + editingKeyCases + controlCharacterCases + keypadCases)
    func unrelatedModesChangeNothing(_ row: KeyCase) {
        let unrelated: TerminalInputMode = [
            .alternateScreen, .bracketedPaste, .mouseReporting, .focusReporting,
            .mouseClick, .mouseDrag, .mouseMotion, .sgrMouse, .alternateScroll,
        ]
        let encoded = TerminalKeyEncoder.bytes(
            for: row.key, modifiers: row.modifiers, mode: row.mode.union(unrelated)
        )
        #expect(encoded == row.expected.map { Array($0.utf8) })
    }

    @Test func modeBitsMatchTheBridge() {
        // `TERMINAL_MODE_*` in `Vendor/alacritty-bridge/include/terminal_alacritty.h`.
        #expect(TerminalInputMode.applicationCursor.rawValue == 1 << 0)
        #expect(TerminalInputMode.applicationKeypad.rawValue == 1 << 1)
        #expect(TerminalInputMode.alternateScreen.rawValue == 1 << 2)
        #expect(TerminalInputMode.bracketedPaste.rawValue == 1 << 3)
        #expect(TerminalInputMode.mouseReporting.rawValue == 1 << 4)
        #expect(TerminalInputMode.focusReporting.rawValue == 1 << 5)
        #expect(TerminalInputMode.mouseClick.rawValue == 1 << 6)
        #expect(TerminalInputMode.mouseDrag.rawValue == 1 << 7)
        #expect(TerminalInputMode.mouseMotion.rawValue == 1 << 8)
        #expect(TerminalInputMode.sgrMouse.rawValue == 1 << 9)
        #expect(TerminalInputMode.alternateScroll.rawValue == 1 << 10)
    }

    @Test(arguments: [
        (true, TerminalInputMode(), "\u{1b}[A"),
        (false, TerminalInputMode(), "\u{1b}[B"),
        (true, applicationCursor, "\u{1b}OA"),
        (false, applicationCursor, "\u{1b}OB"),
        (true, TerminalInputMode([.alternateScreen, .alternateScroll]), "\u{1b}[A"),
    ])
    func wheelCursorKeys(up: Bool, mode: TerminalInputMode, expected: String) {
        #expect(TerminalKeyEncoder.cursor(up: up, mode: mode) == Array(expected.utf8))
    }

    private func expectEncoding(_ row: KeyCase) {
        let encoded = TerminalKeyEncoder.bytes(for: row.key, modifiers: row.modifiers, mode: row.mode)
        #expect(
            encoded == row.expected.map { Array($0.utf8) },
            "got \(encoded.map { visible(String(decoding: $0, as: UTF8.self)) } ?? "nil")"
        )
    }
}

// MARK: - Who handles the key

nonisolated struct DispositionCase: Sendable, CustomTestStringConvertible {
    let name: String
    let key: TerminalKey?
    let modifiers: TerminalKeyModifiers
    let mode: TerminalInputMode
    let isComposing: Bool
    let expected: KeyDisposition

    var testDescription: String { name }
}

private nonisolated func send(_ text: String) -> KeyDisposition { .send(Array(text.utf8)) }
private nonisolated func offer(_ text: String?) -> KeyDisposition {
    .offerToInputMethod(fallback: text.map { Array($0.utf8) })
}

private nonisolated let dispositionCases: [DispositionCase] = [
    .init(name: "plain letter", key: .character("a"), modifiers: [], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Shift letter", key: .character("A"), modifiers: [.shift], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Ctrl letter", key: .character("c"), modifiers: [.control], mode: [],
          isComposing: false, expected: offer("\u{3}")),
    .init(name: "Ctrl+Shift letter", key: .character("U"), modifiers: [.shift, .control], mode: [],
          isComposing: false, expected: offer("\u{15}")),
    .init(name: "Ctrl punctuation", key: .character("["), modifiers: [.control], mode: [],
          isComposing: false, expected: offer("\u{1b}")),
    .init(name: "Ctrl with no code", key: .character("="), modifiers: [.control], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Ctrl minus", key: .character("-"), modifiers: [.control], mode: [],
          isComposing: false, expected: offer("\u{1f}")),
    .init(name: "Ctrl Space", key: .character(" "), modifiers: [.control], mode: [],
          isComposing: false, expected: offer("\u{0}")),
    .init(name: "Alt letter", key: .character("a"), modifiers: [.alt], mode: [],
          isComposing: false, expected: send("\u{1b}a")),
    .init(name: "Alt letter composing", key: .character("a"), modifiers: [.alt], mode: [],
          isComposing: true, expected: offer("\u{1b}a")),
    .init(name: "Ctrl+Alt letter", key: .character("a"), modifiers: [.alt, .control], mode: [],
          isComposing: false, expected: send("\u{1b}\u{1}")),
    .init(name: "Alt Left", key: .left, modifiers: [.alt], mode: [],
          isComposing: false, expected: send("\u{1b}b")),
    .init(name: "arrow", key: .up, modifiers: [], mode: [],
          isComposing: false, expected: offer("\u{1b}[A")),
    .init(name: "arrow composing", key: .up, modifiers: [], mode: [],
          isComposing: true, expected: offer("\u{1b}[A")),
    .init(name: "Enter", key: .enter, modifiers: [], mode: [],
          isComposing: false, expected: offer("\r")),
    .init(name: "Escape", key: .escape, modifiers: [], mode: [],
          isComposing: false, expected: offer("\u{1b}")),
    .init(name: "F5", key: .function(5), modifiers: [], mode: [],
          isComposing: false, expected: offer("\u{1b}[15~")),
    .init(name: "keypad Enter", key: .keypad(.enter), modifiers: [], mode: [],
          isComposing: false, expected: send("\r")),
    .init(name: "keypad Enter composing", key: .keypad(.enter), modifiers: [], mode: [],
          isComposing: true, expected: offer("\r")),
    .init(name: "keypad digit", key: .keypad(.five), modifiers: [], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "keypad digit, application keypad", key: .keypad(.five), modifiers: [],
          mode: applicationKeypad, isComposing: false, expected: send("\u{1b}Ou")),
    .init(name: "keypad digit, application keypad, composing", key: .keypad(.five),
          modifiers: [], mode: applicationKeypad, isComposing: true, expected: offer("\u{1b}Ou")),
    .init(name: "keypad digit, application keypad, NumLock", key: .keypad(.five),
          modifiers: [.numLock], mode: applicationKeypad, isComposing: false, expected: offer(nil)),
    .init(name: "keypad Enter, application keypad, NumLock", key: .keypad(.enter),
          modifiers: [.numLock], mode: applicationKeypad, isComposing: false, expected: send("\r")),
    .init(name: "F13", key: .function(13), modifiers: [], mode: [],
          isComposing: false, expected: offer("\u{1b}[25~")),
    .init(name: "keypad operator", key: .keypad(.add), modifiers: [], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Ctrl keypad digit", key: .keypad(.five), modifiers: [.control], mode: [],
          isComposing: false, expected: send("\u{1d}")),
    .init(name: "no terminal meaning", key: nil, modifiers: [], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "no terminal meaning with Alt", key: nil, modifiers: [.alt], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Super letter", key: .character("a"), modifiers: [.desktop], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Super Alt letter", key: .character("a"), modifiers: [.desktop, .alt], mode: [],
          isComposing: false, expected: offer(nil)),
    .init(name: "Super arrow", key: .left, modifiers: [.desktop], mode: [],
          isComposing: false, expected: offer(nil)),
]

@Suite struct KeyDispositionTests {
    @Test(arguments: dispositionCases)
    func disposition(_ row: DispositionCase) {
        let disposition = TerminalKeyEncoder.disposition(
            for: row.key, modifiers: row.modifiers, mode: row.mode, isComposing: row.isComposing
        )
        #expect(disposition == row.expected)
    }
}
