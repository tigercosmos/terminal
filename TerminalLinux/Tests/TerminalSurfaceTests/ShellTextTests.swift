//
//  ShellTextTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing

import TerminalSurface

/// The one quoting rule and the one "safe to type" rule. The tables are
/// what the five quoting copies and the two predicates this replaced
/// answered, input for input.
struct ShellTextTests {
    static let quoted: [(String, String)] = [
        ("", #"''"#),
        ("plain", #"'plain'"#),
        ("a'b", #"'a'\''b'"#),
        ("'", #"''\'''"#),
        ("''", #"''\'''\'''"#),
        ("it's $HOME", #"'it'\''s $HOME'"#),
        (#"back\slash "double" `tick` $(x)"#, #"'back\slash "double" `tick` $(x)'"#),
        ("new\nline\ttab", "'new\nline\ttab'"),
        ("日本語 🙂 e\u{301}", "'日本語 🙂 e\u{301}'"),
    ]

    static let safeToType: [(String, Bool)] = [
        ("", true), ("abc", true), (" ", true), ("~", true), ("\u{A0}", true),
        ("日本 🙂", true), ("e\u{301}", true), ("\u{200B}", true),
        ("\u{0}", false), ("\u{1F}", false), ("\t", false), ("\n", false), ("\r", false),
        ("\r\n", false), ("\u{7F}", false), ("\u{80}", false), ("\u{9F}", false),
        ("ls\u{1B}[0m", false), ("a\u{15}rm -rf ~", false),
    ]

    @Test func quotingKeepsEveryCharacterLiteral() {
        for (input, expected) in Self.quoted {
            #expect(ShellText.quoted(input) == expected, "\(input.debugDescription)")
        }
    }

    /// And `sh` reads each quoted word back as the input it was made from.
    @Test func theShellReadsAQuotedWordBackAsItWas() throws {
        for (input, _) in Self.quoted {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "printf '%s' " + ShellText.quoted(input)]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.runWithDefaultSignals()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(String(decoding: output, as: UTF8.self) == input, "\(input.debugDescription)")
        }
    }

    @Test func noControlCharacterIsSafeToType() {
        for (input, expected) in Self.safeToType {
            #expect(ShellText.isSafeToType(input) == expected, "\(input.debugDescription)")
        }
    }
}
