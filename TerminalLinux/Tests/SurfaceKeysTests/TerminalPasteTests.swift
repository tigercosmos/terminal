//
//  TerminalPasteTests.swift
//  TerminalLinux
//

import SurfaceKeys
import Testing

private nonisolated let start = "\u{1b}[200~"
private nonisolated let end = "\u{1b}[201~"

@Suite struct TerminalPasteTests {
    @Test(arguments: [
        ("ls", "ls"),
        ("", ""),
        // Enter is CR, so a pasted LF or CRLF becomes CR — once per line
        // break, never twice.
        ("a\nb", "a\rb"),
        ("a\r\nb", "a\rb"),
        ("a\rb", "a\rb"),
        ("\n\n", "\r\r"),
        ("a\r\r\nb", "a\r\rb"),
        ("a\n\r\nb\n", "a\r\rb\r"),
        ("日本語\n", "日本語\r"),
        ("a\tb", "a\tb"),
        // With no brackets a terminator has nothing to close, but its ESC
        // would still start a key sequence.
        ("x\u{1b}[201~y", "x\u{241b}[201~y"),
    ])
    func unbracketed(text: String, expected: String) {
        #expect(TerminalPaste.paste(text, mode: []) == Array(expected.utf8))
    }

    @Test(arguments: [
        ("ls", "ls"),
        ("", ""),
        ("a\nb", "a\rb"),
        ("a\r\nb\n", "a\rb\r"),
        ("a\tb", "a\tb"),
        // An embedded end marker, in either form, loses the ESC or C1 CSI it
        // starts with, so the paste cannot close its own bracket.
        ("x\u{1b}[201~y", "x\u{241b}[201~y"),
        ("x\u{9b}201~y", "x\u{fffd}201~y"),
        ("\u{1b}[20\u{1b}[201~1~", "\u{241b}[20\u{241b}[201~1~"),
        ("日本\u{1b}[201~語", "日本\u{241b}[201~語"),
        // A partial marker, and the start marker, are defused the same way.
        ("\u{1b}[201", "\u{241b}[201"),
        ("x\u{1b}[200~y", "x\u{241b}[200~y"),
    ])
    func bracketed(text: String, expected: String) {
        let pasted = TerminalPaste.paste(text, mode: .bracketedPaste)
        #expect(pasted == Array((start + expected + end).utf8))
    }

    /// Control characters other than tab and the line breaks are keystrokes
    /// outside brackets — Ctrl+O runs the line in bash — so they reach the
    /// program as VTE sends them, bracketed or not: C0 as its Control
    /// Picture, DEL as U+2421, C1 as U+FFFD. NUL too, unlike VTE.
    @Test(arguments: [TerminalInputMode(), .bracketedPaste])
    func otherControlCharactersArePictured(mode: TerminalInputMode) {
        let text = "a\u{3}b\u{1b}[31mc\u{7f}\td\u{0f}\u{9b}31m\u{0}\u{4}\u{8}\u{85}e\u{1f}"
        let expected = "a\u{2403}b\u{241b}[31mc\u{2421}\td\u{240f}\u{fffd}31m\u{2400}\u{2404}\u{2408}\u{fffd}e\u{241f}"
        let body = Array(expected.utf8)
        let pasted = mode.contains(.bracketedPaste)
            ? Array(start.utf8) + body + Array(end.utf8) : body
        #expect(TerminalPaste.paste(text, mode: mode) == pasted)
    }

    /// Every C0 control but tab, LF and CR, DEL, and every C1 control, is
    /// replaced: nothing in the body is a control a program could act on.
    @Test(arguments: [TerminalInputMode(), .bracketedPaste])
    func noControlSurvives(mode: TerminalInputMode) {
        let controls = (UInt32(0)...0x1f).map { $0 } + [0x7f] + (UInt32(0x80)...0x9f).map { $0 }
        let text = String(String.UnicodeScalarView(controls.map { Unicode.Scalar($0)! }))
        var body = TerminalPaste.paste(text, mode: mode)
        if mode.contains(.bracketedPaste) {
            #expect(body.starts(with: Array(start.utf8)) && body.suffix(end.utf8.count).elementsEqual(end.utf8))
            body = Array(body.dropFirst(start.utf8.count).dropLast(end.utf8.count))
        }
        let scalars = String(decoding: body, as: UTF8.self).unicodeScalars.map(\.value)
        #expect(scalars.allSatisfy { $0 == 0x09 || $0 == 0x0d || ($0 >= 0x20 && !(0x7f...0x9f).contains($0)) })
        // Tab stays; LF and CR are each one Enter.
        #expect(scalars.filter { $0 == 0x09 }.count == 1)
        #expect(scalars.filter { $0 == 0x0d }.count == 2)
    }

    @Test(arguments: [
        ("ls -la", false),
        ("", false),
        ("ls\n", true),
        ("ls\r", true),
        ("a\r\nb", true),
        ("x\u{1b}[201~", true),
        ("x\u{9b}201~", true),
        ("x\u{1b}[200~", false),
        ("日本語", false),
        // Not flagged: `paste` writes it as a picture, so it cannot run the
        // line the way a typed Ctrl+O (operate-and-get-next) would.
        ("ls\u{0f}", false),
        ("ls\u{3}\u{1b}x", false),
    ])
    func confirmation(text: String, needsConfirmation: Bool) {
        #expect(TerminalPaste.pasteNeedsConfirmation(text) == needsConfirmation)
    }

    @Test func terminatorsAreBothForms() {
        #expect(TerminalPaste.bracketedPasteTerminators == ["\u{1b}[201~", "\u{9b}201~"])
    }
}
