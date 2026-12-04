//
//  GDKKeyTranslation.swift
//  TerminalLinux
//

// What `GtkEventControllerKey::key-pressed` delivers, turned into the
// `TerminalKey` and `TerminalKeyModifiers` the encoder takes. Written against
// numbers rather than GDK's headers so it builds and tests with no GTK; every
// constant is checked against GTK 4.6's `gdk/gdkkeysyms.h` and
// `gdk/gdkenums.h`.
//
// Where the macOS map reads a hardware key code, this reads the keysym: GDK
// keyvals are X11 keysyms, which name the key's meaning (`Left`, `KP_5`,
// `ISO_Left_Tab`) after the layout and the lock keys have been applied. Where
// the macOS map reads `charactersIgnoringModifiers`, this reads the keyval's
// Unicode value, which likewise has Shift and the layout applied but not
// Control or Alt — X11 has no keysym level for either.

/// A key press, translated.
public nonisolated struct TerminalKeyPress: Hashable, Sendable {
    /// Nil when the press has no terminal meaning: a dead key, Compose, an
    /// input-method key, a modifier pressed on its own.
    public var key: TerminalKey?
    public var modifiers: TerminalKeyModifiers

    public init(key: TerminalKey?, modifiers: TerminalKeyModifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Whether this press is the shortcut `character` with exactly
    /// `modifiers`, for an app shortcut table checked before the encoder.
    ///
    /// Letters compare without case: Shift+Alt+C arrives as `C`, but as `c`
    /// when CapsLock is on too, and both are the same shortcut. NumLock is a
    /// lock as well, so it is ignored on both sides.
    public func matches(_ character: Unicode.Scalar, modifiers: TerminalKeyModifiers) -> Bool {
        guard Self.sameModifiers(self.modifiers, modifiers), case .character(let typed) = key
        else { return false }
        return Self.foldingASCIICase(typed) == Self.foldingASCIICase(character)
    }

    /// Whether this press is the named key with exactly `modifiers`.
    public func matches(_ key: TerminalKey, modifiers: TerminalKeyModifiers) -> Bool {
        self.key == key && Self.sameModifiers(self.modifiers, modifiers)
    }

    private static func sameModifiers(_ lhs: TerminalKeyModifiers, _ rhs: TerminalKeyModifiers) -> Bool {
        lhs.subtracting(.numLock) == rhs.subtracting(.numLock)
    }

    private static func foldingASCIICase(_ scalar: Unicode.Scalar) -> UInt32 {
        ("A"..."Z").contains(scalar) ? scalar.value + 0x20 : scalar.value
    }
}

public nonisolated enum GDKKeyTranslation {
    /// `GdkModifierType` bits, as `key-pressed` reports them in `state`.
    public enum ModifierBit {
        /// `GDK_SHIFT_MASK`.
        public static let shift: UInt32 = 1 << 0
        /// `GDK_LOCK_MASK`: CapsLock. Ignored — it already chose the keysym.
        public static let lock: UInt32 = 1 << 1
        /// `GDK_CONTROL_MASK`.
        public static let control: UInt32 = 1 << 2
        /// `GDK_ALT_MASK`: X11's Mod1.
        public static let alt: UInt32 = 1 << 3
        /// X11's Mod2, which is NumLock on every stock layout. Not a named
        /// `GdkModifierType` in GTK 4, but GDK passes it through, and on X11
        /// it is set on every key event while NumLock is on. It has already
        /// chosen between `KP_5` and `KP_Begin`; it is kept as
        /// `TerminalKeyModifiers.numLock` because it also overrides
        /// application keypad mode, which xterm and VTE decide from this
        /// state bit rather than from the keysym.
        public static let numLock: UInt32 = 1 << 4
        /// X11's Mod5: ISO_Level3_Shift (AltGr) on stock layouts. Ignored —
        /// AltGr picks a character, which arrives in the keysym.
        public static let level3: UInt32 = 1 << 7
        /// `GDK_SUPER_MASK`.
        public static let superKey: UInt32 = 1 << 26
        /// `GDK_HYPER_MASK`.
        public static let hyper: UInt32 = 1 << 27
        /// `GDK_META_MASK`.
        public static let meta: UInt32 = 1 << 28
    }

    /// The modifiers in a `key-pressed` `state`, with CapsLock, AltGr,
    /// pointer buttons, and GDK's private bits dropped. NumLock is kept, as
    /// a lock the encoder reads but no encoding carries.
    ///
    /// Meta counts as Alt when Alt is held too. X11 puts `Meta_L` on Mod1
    /// beside `Alt_L` in the stock modifier map, and GDK reports the virtual
    /// Meta modifier for any real modifier carrying a Meta keysym, so an Alt
    /// press can arrive as Alt + Meta; VTE treats Meta as Alt for the same
    /// reason. A Meta with no Alt is a real, separate Meta key, and belongs to
    /// the desktop like Super and Hyper.
    public static func modifiers(state: UInt32) -> TerminalKeyModifiers {
        var modifiers: TerminalKeyModifiers = []
        if state & ModifierBit.shift != 0 { modifiers.insert(.shift) }
        if state & ModifierBit.control != 0 { modifiers.insert(.control) }
        if state & ModifierBit.alt != 0 { modifiers.insert(.alt) }
        if state & ModifierBit.numLock != 0 { modifiers.insert(.numLock) }
        let ownMeta = state & ModifierBit.meta != 0 && state & ModifierBit.alt == 0
        if state & (ModifierBit.superKey | ModifierBit.hyper) != 0 || ownMeta {
            modifiers.insert(.desktop)
        }
        return modifiers
    }

    /// The key a keyval names.
    ///
    /// - Parameters:
    ///   - keyval: The keysym `key-pressed` delivered: already shifted, and
    ///     already resolved by NumLock for the keypad.
    ///   - unicode: `gdk_keyval_to_unicode(keyval)`, which the caller computes
    ///     because it needs GDK; 0 when the keyval has no character.
    public static func key(keyval: UInt32, unicode: UInt32) -> TerminalKey? {
        if let named = namedKeys[keyval] { return named }
        // The rest of the 0xfe00 and 0xff00 pages — dead keys, Compose, the
        // input-method keys (Henkan, Hangul, ...), lock and modifier keys,
        // and function keys with no encoding — have nothing to type and must
        // reach the input method untouched. The page is checked before the
        // Unicode value so none of them reads as text whatever
        // `gdk_keyval_to_unicode` makes of it: GTK 4.6 gives dead keys 0, but
        // gives the keypad's keysyms their characters, and Linefeed 0x0a.
        guard !(0xfe00...0xffff).contains(keyval) else { return nil }
        return printable(unicode).map(TerminalKey.character)
    }

    /// Translates a `key-pressed` emission.
    ///
    /// - Parameters:
    ///   - keyval: The `keyval` argument.
    ///   - state: The `state` argument's raw `GdkModifierType` bits.
    ///   - unicode: `gdk_keyval_to_unicode(keyval)`.
    ///   - asciiFallback: The character the same hardware key types in the
    ///     first keyboard layout that types ASCII on it, at the same Shift
    ///     level, or 0. A caller that looks it up (with
    ///     `gdk_display_map_keycode`) makes Ctrl+C work on a Cyrillic or Greek
    ///     layout, whose `С` has no control code. Used only with Control;
    ///     `shortcutPress` uses it with Alt too.
    public static func translate(
        keyval: UInt32,
        state: UInt32,
        unicode: UInt32,
        asciiFallback: UInt32 = 0
    ) -> TerminalKeyPress {
        var modifiers = modifiers(state: state)
        // Shift+Tab is its own keysym on X11; make sure the encoder sees the
        // Shift even on a layout that consumed the bit to pick it.
        if keyval == Keysym.isoLeftTab { modifiers.insert(.shift) }

        var key = key(keyval: keyval, unicode: unicode)
        if modifiers.contains(.control),
           case .character(let typed)? = key, !typed.isASCII,
           let fallback = printable(asciiFallback), fallback.isASCII {
            key = .character(fallback)
        }
        return TerminalKeyPress(key: key, modifiers: modifiers)
    }

    /// The press as the pane's own shortcuts see it: `translate`'s, but a
    /// non-ASCII letter typed with Alt is the ASCII letter of the same
    /// hardware key, so Alt+C copies on a Cyrillic or Greek layout as it does
    /// on a Latin one — the Mac's ⌘C works whatever the input source. What
    /// the program is sent stays `translate`'s: Meta with the letter typed.
    public static func shortcutPress(
        keyval: UInt32,
        state: UInt32,
        unicode: UInt32,
        asciiFallback: UInt32 = 0
    ) -> TerminalKeyPress {
        var press = translate(keyval: keyval, state: state, unicode: unicode, asciiFallback: asciiFallback)
        if press.modifiers.contains(.alt),
           case .character(let typed)? = press.key, !typed.isASCII,
           let fallback = printable(asciiFallback), fallback.isASCII {
            press.key = .character(fallback)
        }
        return press
    }

    /// The whole decision for one `key-pressed` emission. See
    /// `TerminalKeyEncoder.disposition(for:modifiers:mode:isComposing:)`.
    ///
    /// The pane's handler checks its own shortcuts first (with
    /// `shortcutPress(...)` and `TerminalKeyPress.matches`), then acts on this:
    /// `.send` writes and returns true; `.offerToInputMethod` calls
    /// `gtk_im_context_filter_keypress` and returns true if it did, else
    /// writes the fallback and returns true, else returns false. That order
    /// needs the pane to call the input method itself:
    /// `gtk_event_controller_key_set_im_context` would filter every key
    /// before `key-pressed` and leave nothing to send ahead of it.
    public static func disposition(
        keyval: UInt32,
        state: UInt32,
        unicode: UInt32,
        asciiFallback: UInt32 = 0,
        mode: TerminalInputMode,
        isComposing: Bool
    ) -> KeyDisposition {
        let press = translate(
            keyval: keyval, state: state, unicode: unicode, asciiFallback: asciiFallback
        )
        return TerminalKeyEncoder.disposition(
            for: press.key, modifiers: press.modifiers, mode: mode, isComposing: isComposing
        )
    }

    /// A character worth typing: not NUL, not a C0 or C1 control. A keyval
    /// whose Unicode value is a control (BackSpace's 0x08, Return's 0x0d) is
    /// named above instead.
    private static func printable(_ value: UInt32) -> Unicode.Scalar? {
        guard let scalar = Unicode.Scalar(value),
              value >= 0x20, !(0x7f...0x9f).contains(value)
        else { return nil }
        return scalar
    }

    // MARK: - Keysyms

    /// The X11 keysyms this file names, from `gdk/gdkkeysyms.h`
    /// (`GDK_KEY_<name>`).
    public enum Keysym {
        public static let backSpace: UInt32 = 0xff08
        public static let tab: UInt32 = 0xff09
        public static let returnKey: UInt32 = 0xff0d
        public static let escape: UInt32 = 0xff1b
        public static let delete: UInt32 = 0xffff
        public static let home: UInt32 = 0xff50
        public static let left: UInt32 = 0xff51
        public static let up: UInt32 = 0xff52
        public static let right: UInt32 = 0xff53
        public static let down: UInt32 = 0xff54
        /// Also `GDK_KEY_Prior`.
        public static let pageUp: UInt32 = 0xff55
        /// Also `GDK_KEY_Next`.
        public static let pageDown: UInt32 = 0xff56
        public static let end: UInt32 = 0xff57
        public static let begin: UInt32 = 0xff58
        public static let insert: UInt32 = 0xff63
        /// What Shift+Tab produces on X11 layouts.
        public static let isoLeftTab: UInt32 = 0xfe20
        /// `ISO_Enter` and `3270_Enter`: what some XKB layouts put on the
        /// Return key in place of `Return`. Either means Return.
        public static let isoEnter: UInt32 = 0xfe34
        public static let enter3270: UInt32 = 0xfd1e
        /// `GDK_KEY_F1`; F2 through F35 follow consecutively to 0xffe0.
        public static let f1: UInt32 = 0xffbe
        public static let f35: UInt32 = 0xffe0

        // The keypad. With NumLock on the digit keys are `KP_0`–`KP_9`; off,
        // they are the navigation keysyms `KP_Insert`, `KP_End`, ...
        public static let kpSpace: UInt32 = 0xff80
        public static let kpTab: UInt32 = 0xff89
        public static let kpEnter: UInt32 = 0xff8d
        public static let kpF1: UInt32 = 0xff91
        public static let kpF4: UInt32 = 0xff94
        public static let kpHome: UInt32 = 0xff95
        public static let kpLeft: UInt32 = 0xff96
        public static let kpUp: UInt32 = 0xff97
        public static let kpRight: UInt32 = 0xff98
        public static let kpDown: UInt32 = 0xff99
        /// Also `GDK_KEY_KP_Prior`.
        public static let kpPageUp: UInt32 = 0xff9a
        /// Also `GDK_KEY_KP_Next`.
        public static let kpPageDown: UInt32 = 0xff9b
        public static let kpEnd: UInt32 = 0xff9c
        public static let kpBegin: UInt32 = 0xff9d
        public static let kpInsert: UInt32 = 0xff9e
        public static let kpDelete: UInt32 = 0xff9f
        public static let kpMultiply: UInt32 = 0xffaa
        public static let kpAdd: UInt32 = 0xffab
        public static let kpSeparator: UInt32 = 0xffac
        public static let kpSubtract: UInt32 = 0xffad
        public static let kpDecimal: UInt32 = 0xffae
        public static let kpDivide: UInt32 = 0xffaf
        /// `GDK_KEY_KP_0`; `KP_1`–`KP_9` follow consecutively.
        public static let kp0: UInt32 = 0xffb0
        public static let kpEqual: UInt32 = 0xffbd
    }

    private static let namedKeys: [UInt32: TerminalKey] = {
        var keys: [UInt32: TerminalKey] = [
            Keysym.backSpace: .backspace,
            Keysym.tab: .tab,
            Keysym.isoLeftTab: .tab,
            Keysym.kpTab: .tab,
            Keysym.returnKey: .enter,
            Keysym.isoEnter: .enter,
            Keysym.enter3270: .enter,
            Keysym.escape: .escape,
            Keysym.insert: .insert,
            Keysym.delete: .delete,
            Keysym.home: .home,
            Keysym.end: .end,
            Keysym.pageUp: .pageUp,
            Keysym.pageDown: .pageDown,
            Keysym.begin: .begin,
            Keysym.up: .up,
            Keysym.down: .down,
            Keysym.right: .right,
            Keysym.left: .left,

            // NumLock off: the keypad's navigation keys are the same keys.
            Keysym.kpInsert: .insert,
            Keysym.kpDelete: .delete,
            Keysym.kpHome: .home,
            Keysym.kpEnd: .end,
            Keysym.kpPageUp: .pageUp,
            Keysym.kpPageDown: .pageDown,
            Keysym.kpBegin: .begin,
            Keysym.kpUp: .up,
            Keysym.kpDown: .down,
            Keysym.kpRight: .right,
            Keysym.kpLeft: .left,
            Keysym.kpSpace: .character(" "),

            Keysym.kpEnter: .keypad(.enter),
            Keysym.kpDecimal: .keypad(.decimal),
            Keysym.kpSeparator: .keypad(.separator),
            Keysym.kpAdd: .keypad(.add),
            Keysym.kpSubtract: .keypad(.subtract),
            Keysym.kpMultiply: .keypad(.multiply),
            Keysym.kpDivide: .keypad(.divide),
            Keysym.kpEqual: .keypad(.equal),
        ]
        let digits: [KeypadKey] = [.zero, .one, .two, .three, .four, .five, .six, .seven, .eight, .nine]
        for (offset, digit) in digits.enumerated() {
            keys[Keysym.kp0 + UInt32(offset)] = .keypad(digit)
        }
        for keyval in Keysym.f1...Keysym.f35 {
            keys[keyval] = .function(Int(keyval - Keysym.f1) + 1)
        }
        for keyval in Keysym.kpF1...Keysym.kpF4 {
            keys[keyval] = .function(Int(keyval - Keysym.kpF1) + 1)
        }
        return keys
    }()
}
