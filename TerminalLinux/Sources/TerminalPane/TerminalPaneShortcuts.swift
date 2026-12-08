//
//  TerminalPaneShortcuts.swift
//  TerminalLinux
//

import SurfaceKeys

/// One entry in the pane's own shortcut table, which every key press is
/// checked against after translation and before the encoder or the input
/// method sees it — the place Command-key handling has in the macOS
/// `keyDown`. A match consumes the key: the program never sees it.
public struct TerminalPaneShortcut {
    public enum Trigger: Equatable, Sendable {
        /// A character key, compared without ASCII case so CapsLock does not
        /// defeat it, with exactly these modifiers.
        case character(Unicode.Scalar, TerminalKeyModifiers)
        /// A named key with exactly these modifiers.
        case key(TerminalKey, TerminalKeyModifiers)

        func matches(_ press: TerminalKeyPress) -> Bool {
            switch self {
            case let .character(character, modifiers):
                press.matches(character, modifiers: modifiers)
            case let .key(key, modifiers):
                press.matches(key, modifiers: modifiers)
            }
        }
    }

    public var trigger: Trigger
    public var action: @MainActor (TerminalPane) -> Void

    public init(_ trigger: Trigger, action: @escaping @MainActor (TerminalPane) -> Void) {
        self.trigger = trigger
        self.action = action
    }

    /// The defaults, and nothing else — the macOS view's, with Alt for ⌘:
    /// Alt+PageUp/PageDown scroll a page, Alt+Home/End jump to the top and
    /// bottom of the scrollback, and Alt+C/V/A call the pane's copy, paste
    /// and select-all actions, which are no-ops until clipboard handling is
    /// attached. Ctrl+Shift+C/V, the Linux terminals' copy and paste, work
    /// beside them.
    public static let defaults: [TerminalPaneShortcut] = [
        TerminalPaneShortcut(.key(.pageUp, .alt)) { $0.scrollPage(up: true) },
        TerminalPaneShortcut(.key(.pageDown, .alt)) { $0.scrollPage(up: false) },
        TerminalPaneShortcut(.key(.home, .alt)) { $0.scrollToTop() },
        TerminalPaneShortcut(.key(.end, .alt)) { $0.scrollToBottom() },
        TerminalPaneShortcut(.character("c", .alt)) { $0.copyAction() },
        TerminalPaneShortcut(.character("v", .alt)) { $0.pasteAction() },
        TerminalPaneShortcut(.character("a", .alt)) { $0.selectAllAction() },
        TerminalPaneShortcut(.character("c", [.control, .shift])) { $0.copyAction() },
        TerminalPaneShortcut(.character("v", [.control, .shift])) { $0.pasteAction() },
    ]
}

/// The character a hardware key types in the first keyboard layout that
/// types ASCII on it, which is what makes Ctrl+C work on a Cyrillic or Greek
/// layout whose `С` has no control code. GDK's `gdk_display_map_keycode` lists
/// every (group, level, keyval) a keycode has; this picks from that list.
public nonisolated enum KeyboardLayoutFallback {
    public struct Mapping: Equatable, Sendable {
        public var group: Int
        public var level: Int
        public var unicode: UInt32

        public init(group: Int, level: Int, unicode: UInt32) {
            self.group = group
            self.level = level
            self.unicode = unicode
        }
    }

    /// The first group's printable ASCII character at the Shift level the
    /// press used — level 1 with Shift, 0 without — or 0 when no group has
    /// one. Groups are tried in order, as the layouts are listed.
    public static func asciiCharacter(in mappings: [Mapping], shifted: Bool) -> UInt32 {
        let level = shifted ? 1 : 0
        let candidates = mappings.filter { $0.level == level }.sorted { $0.group < $1.group }
        return candidates.first { (0x21...0x7e).contains($0.unicode) }?.unicode ?? 0
    }
}
