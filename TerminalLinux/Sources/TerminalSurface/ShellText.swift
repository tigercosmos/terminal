//
//  ShellText.swift
//  TerminalLinux
//

import Foundation

/// Text Terminal types into a shell on someone's behalf — a launch script, a
/// `cd` from a panel, a dropped path, an automation's argv — quoted and
/// checked by one rule, since getting either wrong runs something else.
///
/// Here, below every piece, because the pane, the session model, the panels,
/// the clipboard and automation all type into a shell and may not import one
/// another. Toolkit-free and nonisolated: a launch is planned off the main
/// actor too.
public nonisolated enum ShellText {
    /// `value` as one word for a POSIX shell: in single quotes, which keep
    /// everything literal, with each embedded `'` written `'\''` — close the
    /// quote, an escaped quote, reopen. macOS's `shellQuote`.
    public static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Whether `text` can be typed into a terminal as it is: no C0 control
    /// (newline and tab included), no DEL, no C1 control. Quoting does not
    /// make such text safe: the line editor reads control characters before
    /// the shell parses any quote — a Ctrl-C, a Ctrl-U or an escape sequence
    /// inside a word acts on the terminal instead of travelling as text — so
    /// text that has one is refused rather than escaped.
    public static func isSafeToType(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }
}
