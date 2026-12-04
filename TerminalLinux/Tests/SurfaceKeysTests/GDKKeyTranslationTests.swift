//
//  GDKKeyTranslationTests.swift
//  TerminalLinux
//

import SurfaceKeys
import Testing

// Keyvals and state bits as `key-pressed` delivers them, written as the raw
// numbers from GTK 4.6's `gdkkeysyms.h` and `gdkenums.h` so the tests do not
// lean on the constants they are checking.

private nonisolated let shift: UInt32 = 1 << 0
private nonisolated let lock: UInt32 = 1 << 1
private nonisolated let control: UInt32 = 1 << 2
private nonisolated let alt: UInt32 = 1 << 3
private nonisolated let numLock: UInt32 = 1 << 4
private nonisolated let level3: UInt32 = 1 << 7
private nonisolated let button1: UInt32 = 1 << 8
private nonisolated let superKey: UInt32 = 1 << 26
private nonisolated let hyper: UInt32 = 1 << 27
private nonisolated let meta: UInt32 = 1 << 28

nonisolated struct GDKCase: Sendable, CustomTestStringConvertible {
    let name: String
    let keyval: UInt32
    let state: UInt32
    let unicode: UInt32
    let asciiFallback: UInt32
    let mode: TerminalInputMode
    let isComposing: Bool
    let expected: KeyDisposition

    init(
        _ name: String, _ keyval: UInt32, _ state: UInt32, unicode: UInt32 = 0,
        fallback: UInt32 = 0, mode: TerminalInputMode = [], composing: Bool = false,
        _ expected: KeyDisposition
    ) {
        self.name = name
        self.keyval = keyval
        self.state = state
        self.unicode = unicode
        asciiFallback = fallback
        self.mode = mode
        self.isComposing = composing
        self.expected = expected
    }

    /// No modifier held.
    init(
        _ name: String, _ keyval: UInt32, unicode: UInt32 = 0, fallback: UInt32 = 0,
        mode: TerminalInputMode = [], composing: Bool = false, _ expected: KeyDisposition
    ) {
        self.init(
            name, keyval, 0, unicode: unicode, fallback: fallback, mode: mode,
            composing: composing, expected
        )
    }

    var testDescription: String { name }

    func disposition(extraState: UInt32 = 0) -> KeyDisposition {
        GDKKeyTranslation.disposition(
            keyval: keyval, state: state | extraState, unicode: unicode,
            asciiFallback: asciiFallback, mode: mode, isComposing: isComposing
        )
    }
}

private nonisolated func send(_ text: String) -> KeyDisposition { .send(Array(text.utf8)) }
private nonisolated func offer(_ text: String?) -> KeyDisposition {
    .offerToInputMethod(fallback: text.map { Array($0.utf8) })
}

private nonisolated let gdkCases: [GDKCase] = [
    // Cursor keys and their keypad twins (NumLock off).
    GDKCase("Left", 0xff51, offer("\u{1b}[D")),
    GDKCase("Shift+Left", 0xff51, shift, offer("\u{1b}[1;2D")),
    GDKCase("Ctrl+Left", 0xff51, control, mode: .applicationCursor, offer("\u{1b}[1;5D")),
    GDKCase("Alt+Left", 0xff51, alt, send("\u{1b}b")),
    GDKCase("Alt+Left with Alt's Meta", 0xff51, alt | meta, send("\u{1b}b")),
    GDKCase("Alt+Right", 0xff53, alt, send("\u{1b}f")),
    GDKCase("Up, application cursor", 0xff52, mode: .applicationCursor, offer("\u{1b}OA")),
    GDKCase("Down", 0xff54, offer("\u{1b}[B")),
    GDKCase("Home", 0xff50, offer("\u{1b}[H")),
    GDKCase("End, application cursor", 0xff57, mode: .applicationCursor, offer("\u{1b}OF")),
    GDKCase("Begin", 0xff58, offer("\u{1b}[E")),
    GDKCase("KP_Up", 0xff97, mode: .applicationCursor, offer("\u{1b}OA")),
    GDKCase("KP_Home, application keypad", 0xff95, mode: .applicationKeypad, offer("\u{1b}[H")),
    GDKCase("KP_Begin", 0xff9d, offer("\u{1b}[E")),
    GDKCase("KP_Insert", 0xff9e, offer("\u{1b}[2~")),
    GDKCase("KP_Delete", 0xff9f, offer("\u{1b}[3~")),
    GDKCase("KP_Page_Up", 0xff9a, offer("\u{1b}[5~")),
    GDKCase("KP_Page_Down", 0xff9b, shift, offer("\u{1b}[6;2~")),

    // Tilde keys.
    GDKCase("Insert", 0xff63, offer("\u{1b}[2~")),
    GDKCase("Delete", 0xffff, offer("\u{1b}[3~")),
    GDKCase("Shift+Page_Up", 0xff55, shift, offer("\u{1b}[5;2~")),
    GDKCase("Ctrl+Page_Down", 0xff56, control, offer("\u{1b}[6;5~")),

    // Function keys.
    GDKCase("F1", 0xffbe, offer("\u{1b}OP")),
    GDKCase("Shift+F4", 0xffc1, shift, offer("\u{1b}[1;2S")),
    GDKCase("F5", 0xffc2, offer("\u{1b}[15~")),
    GDKCase("Ctrl+F12", 0xffc9, control, offer("\u{1b}[24;5~")),
    GDKCase("F13", 0xffca, offer("\u{1b}[25~")),
    GDKCase("Shift+F14", 0xffcb, shift, offer("\u{1b}[26;2~")),
    GDKCase("F20", 0xffd1, offer("\u{1b}[34~")),
    GDKCase("F21", 0xffd2, offer("\u{1b}[42~")),
    GDKCase("Ctrl+F35", 0xffe0, control, offer("\u{1b}[56;5~")),
    GDKCase("KP_F1", 0xff91, offer("\u{1b}OP")),

    // Enter, Tab, Escape, Backspace.
    GDKCase("Return", 0xff0d, unicode: 0x0d, offer("\r")),
    GDKCase("Shift+Return", 0xff0d, shift, unicode: 0x0d, offer("\u{1b}[27;2;13~")),
    // Layouts that put another Enter keysym on the key: still Return.
    GDKCase("ISO_Enter", 0xfe34, offer("\r")),
    GDKCase("Shift+ISO_Enter", 0xfe34, shift, offer("\u{1b}[27;2;13~")),
    GDKCase("3270_Enter", 0xfd1e, offer("\r")),
    GDKCase("Tab", 0xff09, unicode: 0x09, offer("\t")),
    GDKCase("Shift+Tab", 0xfe20, shift, offer("\u{1b}[Z")),
    GDKCase("ISO_Left_Tab without the Shift bit", 0xfe20, offer("\u{1b}[Z")),
    GDKCase("Ctrl+Shift+Tab", 0xfe20, shift | control, offer("\u{1b}[27;6;9~")),
    GDKCase("Alt+Tab", 0xff09, alt, unicode: 0x09, send("\u{1b}\t")),
    GDKCase("Escape", 0xff1b, unicode: 0x1b, offer("\u{1b}")),
    GDKCase("Alt+Escape", 0xff1b, alt, unicode: 0x1b, send("\u{1b}\u{1b}")),
    GDKCase("BackSpace", 0xff08, unicode: 0x08, offer("\u{7f}")),
    GDKCase("Ctrl+BackSpace", 0xff08, control, unicode: 0x08, offer("\u{08}")),
    GDKCase("Alt+BackSpace", 0xff08, alt, unicode: 0x08, send("\u{1b}\u{7f}")),

    // The keypad with NumLock on: digits and operators keep their identity.
    GDKCase("KP_8", 0xffb8, unicode: 0x38, offer(nil)),
    GDKCase("KP_8, application keypad", 0xffb8, unicode: 0x38, mode: .applicationKeypad,
            send("\u{1b}Ox")),
    GDKCase("KP_0, application keypad", 0xffb0, unicode: 0x30, mode: .applicationKeypad,
            send("\u{1b}Op")),
    GDKCase("KP_Decimal, application keypad", 0xffae, unicode: 0x2e, mode: .applicationKeypad,
            send("\u{1b}On")),
    GDKCase("KP_Separator, application keypad", 0xffac, unicode: 0x2c,
            mode: .applicationKeypad, send("\u{1b}Ol")),
    GDKCase("KP_Add", 0xffab, unicode: 0x2b, offer(nil)),
    GDKCase("KP_Add, application keypad", 0xffab, unicode: 0x2b, mode: .applicationKeypad,
            send("\u{1b}Ok")),
    GDKCase("KP_Equal, application keypad", 0xffbd, unicode: 0x3d, mode: .applicationKeypad,
            send("\u{1b}OX")),
    GDKCase("Shift+KP_Divide, application keypad", 0xffaf, shift, unicode: 0x2f,
            mode: .applicationKeypad, send("\u{1b}O2o")),
    GDKCase("KP_Enter", 0xff8d, unicode: 0x0d, send("\r")),
    GDKCase("KP_Enter, application keypad", 0xff8d, unicode: 0x0d, mode: .applicationKeypad,
            send("\u{1b}OM")),
    GDKCase("Ctrl+KP_5", 0xffb5, control, unicode: 0x35, send("\u{1d}")),
    GDKCase("KP_Space", 0xff80, unicode: 0x20, offer(nil)),
    // The rows above that use the application keypad have NumLock off — a
    // keypad keysym can still arrive so, Shift inverting NumLock on some
    // layouts. With NumLock on, see `numLockCases`.

    // Characters.
    GDKCase("a", 0x61, unicode: 0x61, offer(nil)),
    GDKCase("Shift+a", 0x41, shift, unicode: 0x41, offer(nil)),
    GDKCase("é", 0xe9, unicode: 0xe9, offer(nil)),
    GDKCase("AltGr+q on a German layout", 0x40, level3, unicode: 0x40, offer(nil)),
    GDKCase("Ctrl+c", 0x63, control, unicode: 0x63, offer("\u{3}")),
    GDKCase("Ctrl+Shift+c", 0x43, control | shift, unicode: 0x43, offer("\u{3}")),
    GDKCase("Ctrl+c while a button is down", 0x63, control | button1, unicode: 0x63,
            offer("\u{3}")),
    GDKCase("Ctrl+Space", 0x20, control, unicode: 0x20, offer("\u{0}")),
    GDKCase("Ctrl+2", 0x32, control, unicode: 0x32, offer("\u{0}")),
    GDKCase("Ctrl+Shift+2 (@)", 0x40, control | shift, unicode: 0x40, offer("\u{0}")),
    GDKCase("Ctrl+[", 0x5b, control, unicode: 0x5b, offer("\u{1b}")),
    GDKCase("Ctrl+-", 0x2d, control, unicode: 0x2d, offer("\u{1f}")),
    GDKCase("Ctrl+=", 0x3d, control, unicode: 0x3d, offer(nil)),
    GDKCase("Alt+a", 0x61, alt, unicode: 0x61, send("\u{1b}a")),
    GDKCase("Alt+a with Alt's Meta", 0x61, alt | meta, unicode: 0x61, send("\u{1b}a")),
    GDKCase("Alt+Shift+a", 0x41, alt | shift, unicode: 0x41, send("\u{1b}A")),
    GDKCase("Ctrl+Alt+a", 0x61, alt | control, unicode: 0x61, send("\u{1b}\u{1}")),
    GDKCase("Alt+é", 0xe9, alt, unicode: 0xe9, send("\u{1b}é")),
    GDKCase("Alt+a composing", 0x61, alt, unicode: 0x61, composing: true, offer("\u{1b}a")),

    // A non-Latin layout: Ctrl uses the ASCII twin when the caller has one.
    GDKCase("Ctrl+Cyrillic es", 0x6d3, control, unicode: 0x441, offer(nil)),
    GDKCase("Ctrl+Cyrillic es with fallback", 0x6d3, control, unicode: 0x441, fallback: 0x63,
            offer("\u{3}")),
    GDKCase("Alt+Cyrillic es with fallback", 0x6d3, alt, unicode: 0x441, fallback: 0x63,
            send("\u{1b}с")),
    GDKCase("Cyrillic es with fallback", 0x6d3, unicode: 0x441, fallback: 0x63, offer(nil)),

    // Desktop modifiers: never encoded.
    GDKCase("Super+a", 0x61, superKey, unicode: 0x61, offer(nil)),
    GDKCase("Super+Left", 0xff51, superKey, offer(nil)),
    GDKCase("Super+Return", 0xff0d, superKey, unicode: 0x0d, offer(nil)),
    GDKCase("Super+Ctrl+c", 0x63, superKey | control, unicode: 0x63, offer(nil)),
    GDKCase("Super+Alt+a", 0x61, superKey | alt, unicode: 0x61, offer(nil)),
    GDKCase("Hyper+a", 0x61, hyper, unicode: 0x61, offer(nil)),
    GDKCase("Meta without Alt +a", 0x61, meta, unicode: 0x61, offer(nil)),
    GDKCase("Meta without Alt +Left", 0xff51, meta, offer(nil)),

    // Keys only the input method understands, even with Alt held.
    GDKCase("dead_acute", 0xfe51, unicode: 0xb4, offer(nil)),
    GDKCase("Alt+dead_acute", 0xfe51, alt, unicode: 0xb4, offer(nil)),
    GDKCase("Multi_key", 0xff20, offer(nil)),
    GDKCase("Henkan", 0xff23, offer(nil)),
    GDKCase("Hangul", 0xff31, offer(nil)),
    GDKCase("Shift_L", 0xffe1, shift, offer(nil)),
    GDKCase("ISO_Level3_Shift", 0xfe03, offer(nil)),
    GDKCase("Num_Lock", 0xff7f, offer(nil)),
    GDKCase("Print", 0xff61, offer(nil)),
    GDKCase("Menu", 0xff67, offer(nil)),
    GDKCase("VoidSymbol", 0xffffff, offer(nil)),
]

/// The keypad with NumLock on, in application keypad mode: what xterm and
/// VTE send, the keys typing what they say. Text goes to the input method
/// as it does in normal keypad mode; keypad Enter is CR.
private nonisolated let numLockCases: [GDKCase] = [
    GDKCase("KP_8", 0xffb8, numLock, unicode: 0x38, mode: .applicationKeypad, offer(nil)),
    GDKCase("KP_0", 0xffb0, numLock, unicode: 0x30, mode: .applicationKeypad, offer(nil)),
    GDKCase("KP_Decimal", 0xffae, numLock, unicode: 0x2e, mode: .applicationKeypad, offer(nil)),
    GDKCase("KP_Separator", 0xffac, numLock, unicode: 0x2c, mode: .applicationKeypad, offer(nil)),
    GDKCase("KP_Add", 0xffab, numLock, unicode: 0x2b, mode: .applicationKeypad, offer(nil)),
    GDKCase("KP_Equal", 0xffbd, numLock, unicode: 0x3d, mode: .applicationKeypad, offer(nil)),
    GDKCase("Shift+KP_Divide", 0xffaf, numLock | shift, unicode: 0x2f, mode: .applicationKeypad,
            offer(nil)),
    GDKCase("KP_Enter", 0xff8d, numLock, unicode: 0x0d, mode: .applicationKeypad, send("\r")),
    GDKCase("Ctrl+KP_5", 0xffb5, numLock | control, unicode: 0x35, mode: .applicationKeypad,
            send("\u{1d}")),
    GDKCase("Alt+KP_7", 0xffb7, numLock | alt, unicode: 0x37, mode: .applicationKeypad,
            send("\u{1b}7")),
    // NumLock off: the same keys are navigation, and the mode never applied.
    GDKCase("KP_Home", 0xff95, mode: .applicationKeypad, offer("\u{1b}[H")),
    GDKCase("KP_Delete", 0xff9f, mode: .applicationKeypad, offer("\u{1b}[3~")),
]

private nonisolated let privateBits: UInt32 = (1 << 5) | (1 << 6) | (1 << 13) | (1 << 30)

private nonisolated let modifierCases: [(UInt32, TerminalKeyModifiers)] = [
    (0, []),
    (shift, [.shift]),
    (control, [.control]),
    (alt, [.alt]),
    (shift | control | alt, [.shift, .control, .alt]),
    (alt | meta, [.alt]),
    (meta, [.desktop]),
    (superKey, [.desktop]),
    (hyper, [.desktop]),
    (superKey | hyper, [.desktop]),
    (superKey | control | shift, [.desktop, .control, .shift]),
    (lock, []),
    (numLock, [.numLock]),
    (numLock | control | shift, [.numLock, .control, .shift]),
    (level3, []),
    (button1, []),
    // Bits GDK keeps private, and Mod3: none of them a modifier.
    (privateBits, []),
]

@Suite struct GDKKeyTranslationTests {
    @Test(arguments: gdkCases)
    func disposition(_ row: GDKCase) {
        #expect(row.disposition() == row.expected)
    }

    @Test(arguments: numLockCases)
    func numLockOverridesTheApplicationKeypad(_ row: GDKCase) {
        #expect(row.disposition() == row.expected)
        #expect(row.disposition(extraState: lock) == row.expected)
    }

    /// NumLock and CapsLock reach `key-pressed` as state bits — on X11 the
    /// NumLock bit is on every event while it is lit — and their effect is
    /// already in the keyval. Neither may change any result, but for the
    /// one thing NumLock does beyond choosing keysyms: overriding
    /// application keypad mode for keypad keys.
    @Test(arguments: gdkCases)
    func lockBitsChangeNothing(_ row: GDKCase) {
        #expect(row.disposition(extraState: lock) == row.expected)
        let isApplicationKeypadKey: Bool
        if row.mode.contains(.applicationKeypad),
           case .keypad? = GDKKeyTranslation.key(keyval: row.keyval, unicode: row.unicode) {
            isApplicationKeypadKey = true
        } else {
            isApplicationKeypadKey = false
        }
        guard !isApplicationKeypadKey else { return }
        #expect(row.disposition(extraState: numLock) == row.expected)
        #expect(row.disposition(extraState: numLock | lock) == row.expected)
    }

    @Test(arguments: modifierCases)
    func modifiers(state: UInt32, expected: TerminalKeyModifiers) {
        #expect(GDKKeyTranslation.modifiers(state: state) == expected)
    }

    @Test func functionKeysAreConsecutive() {
        for number in 1...35 {
            let key = GDKKeyTranslation.key(keyval: 0xffbe + UInt32(number - 1), unicode: 0)
            #expect(key == .function(number))
        }
        for number in 1...4 {
            #expect(GDKKeyTranslation.key(keyval: 0xff90 + UInt32(number), unicode: 0) == .function(number))
        }
    }

    @Test func keypadDigitsAreConsecutive() {
        let digits: [KeypadKey] = [.zero, .one, .two, .three, .four, .five, .six, .seven, .eight, .nine]
        for (offset, digit) in digits.enumerated() {
            let key = GDKKeyTranslation.key(keyval: 0xffb0 + UInt32(offset), unicode: 0x30 + UInt32(offset))
            #expect(key == .keypad(digit))
        }
    }

    @Test(arguments: [
        (UInt32(0x6d3), UInt32(0x441), TerminalKey.character("с")),
        (0x20ac, 0x20ac, .character("€")),
        (0x10020ac, 0x20ac, .character("€")),
        (0x7e, 0x7e, .character("~")),
    ] as [(UInt32, UInt32, TerminalKey)])
    func charactersComeFromTheUnicodeValue(keyval: UInt32, unicode: UInt32, expected: TerminalKey) {
        #expect(GDKKeyTranslation.key(keyval: keyval, unicode: unicode) == expected)
    }

    /// A keyval with no character, or a control character, is not text.
    @Test(arguments: [UInt32(0), 0x01, 0x1f, 0x7f, 0x85, 0x9f, 0xd800, 0x110000])
    func nonCharactersAreNotKeys(unicode: UInt32) {
        #expect(GDKKeyTranslation.key(keyval: 0x1000000 + unicode, unicode: unicode) == nil)
    }

    @Test func shortcutsMatchIgnoringLetterCaseAndLocks() {
        let copy: TerminalKeyModifiers = [.control, .shift]
        let pressed = GDKKeyTranslation.translate(keyval: 0x43, state: control | shift | numLock, unicode: 0x43)
        #expect(pressed.matches("c", modifiers: copy))
        #expect(pressed.matches("C", modifiers: copy))
        // CapsLock with Shift: X11 gives back the lowercase letter.
        let capsLocked = GDKKeyTranslation.translate(keyval: 0x63, state: control | shift | lock, unicode: 0x63)
        #expect(capsLocked.matches("c", modifiers: copy))
        // Exact modifiers: Ctrl+C is not Ctrl+Shift+C, and neither is Ctrl+Alt+Shift+C.
        let plainControl = GDKKeyTranslation.translate(keyval: 0x63, state: control, unicode: 0x63)
        #expect(!plainControl.matches("c", modifiers: copy))
        let withAlt = GDKKeyTranslation.translate(keyval: 0x43, state: control | shift | alt, unicode: 0x43)
        #expect(!withAlt.matches("c", modifiers: copy))
        // Alt+С on a Cyrillic layout is Alt+C to the pane's shortcuts, while
        // the press itself, which the program gets, keeps the С.
        let cyrillic = GDKKeyTranslation.shortcutPress(keyval: 0x6d3, state: alt, unicode: 0x441, asciiFallback: 0x63)
        #expect(cyrillic.matches("c", modifiers: [.alt]))
        let typed = GDKKeyTranslation.translate(keyval: 0x6d3, state: alt, unicode: 0x441, asciiFallback: 0x63)
        #expect(!typed.matches("c", modifiers: [.alt]))
        let plain = GDKKeyTranslation.shortcutPress(keyval: 0x6d3, state: 0, unicode: 0x441, asciiFallback: 0x63)
        #expect(!plain.matches("c", modifiers: []))
        // Named keys.
        let pageUp = GDKKeyTranslation.translate(keyval: 0xff55, state: shift | numLock, unicode: 0)
        #expect(pageUp.matches(.pageUp, modifiers: [.shift]))
        #expect(pageUp.matches(.pageUp, modifiers: [.shift, .numLock]))
        #expect(!pageUp.matches(.pageUp, modifiers: []))
        // NumLock off matches a trigger written with it, too.
        let unlocked = GDKKeyTranslation.translate(keyval: 0xff55, state: shift, unicode: 0)
        #expect(unlocked.matches(.pageUp, modifiers: [.shift, .numLock]))
    }

    /// The named constants are the header's values.
    @Test func keysymConstantsMatchTheHeader() {
        typealias Keysym = GDKKeyTranslation.Keysym
        let expected: [(UInt32, UInt32)] = [
            (Keysym.backSpace, 0xff08), (Keysym.tab, 0xff09), (Keysym.returnKey, 0xff0d),
            (Keysym.escape, 0xff1b), (Keysym.delete, 0xffff), (Keysym.home, 0xff50),
            (Keysym.left, 0xff51), (Keysym.up, 0xff52), (Keysym.right, 0xff53),
            (Keysym.down, 0xff54), (Keysym.pageUp, 0xff55), (Keysym.pageDown, 0xff56),
            (Keysym.end, 0xff57), (Keysym.begin, 0xff58), (Keysym.insert, 0xff63),
            (Keysym.isoLeftTab, 0xfe20), (Keysym.isoEnter, 0xfe34), (Keysym.enter3270, 0xfd1e),
            (Keysym.f1, 0xffbe), (Keysym.f35, 0xffe0),
            (Keysym.kpSpace, 0xff80), (Keysym.kpTab, 0xff89), (Keysym.kpEnter, 0xff8d),
            (Keysym.kpF1, 0xff91), (Keysym.kpF4, 0xff94), (Keysym.kpHome, 0xff95),
            (Keysym.kpLeft, 0xff96), (Keysym.kpUp, 0xff97), (Keysym.kpRight, 0xff98),
            (Keysym.kpDown, 0xff99), (Keysym.kpPageUp, 0xff9a), (Keysym.kpPageDown, 0xff9b),
            (Keysym.kpEnd, 0xff9c), (Keysym.kpBegin, 0xff9d), (Keysym.kpInsert, 0xff9e),
            (Keysym.kpDelete, 0xff9f), (Keysym.kpMultiply, 0xffaa), (Keysym.kpAdd, 0xffab),
            (Keysym.kpSeparator, 0xffac), (Keysym.kpSubtract, 0xffad),
            (Keysym.kpDecimal, 0xffae), (Keysym.kpDivide, 0xffaf), (Keysym.kp0, 0xffb0),
            (Keysym.kpEqual, 0xffbd),
        ]
        for (constant, value) in expected {
            #expect(constant == value)
        }
        typealias Bit = GDKKeyTranslation.ModifierBit
        #expect([Bit.shift, Bit.lock, Bit.control, Bit.alt, Bit.numLock, Bit.level3]
            == [shift, lock, control, alt, numLock, level3])
        #expect([Bit.superKey, Bit.hyper, Bit.meta] == [superKey, hyper, meta])
    }
}
