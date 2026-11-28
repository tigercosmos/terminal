//
//  LanguageSettingTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import WorkspaceModel

/// Settings → Language: macOS's choice, kept in the settings file under the
/// key macOS keeps it under in its defaults, `AppleLanguages`. Each test's
/// directory is a fresh temporary one, left behind.
struct LanguageSettingTests {
    private func write(_ text: String, to temporary: TemporaryPaths) throws {
        try FileManager.default.createDirectory(at: temporary.paths.configDirectory, withIntermediateDirectories: true)
        try text.write(to: temporary.paths.settingsFile, atomically: true, encoding: .utf8)
    }

    private func fileText(_ temporary: TemporaryPaths) throws -> String {
        try String(contentsOf: temporary.paths.settingsFile, encoding: .utf8)
    }

    @Test func aChoiceIsWrittenAsMacOSKeepsItAndReadBack() throws {
        let temporary = TemporaryPaths()
        let settings = AppSettings(paths: temporary.paths)
        #expect(settings.language == .system && settings.activeLanguage == .system)
        #expect(!(try fileText(temporary)).contains("AppleLanguages"), "the system's is the key's absence")

        settings.language = .japanese
        #expect(try fileText(temporary).hasSuffix("AppleLanguages = [\"ja\"]\n"))
        #expect(settings.languageRequiresRelaunch, "the running process keeps the language it launched in")
        #expect(settings.activeLanguage == .system)

        let relaunched = AppSettings(paths: temporary.paths)
        #expect(relaunched.language == .japanese && relaunched.activeLanguage == .japanese)
        #expect(!relaunched.languageRequiresRelaunch)
        #expect(AppSettings.savedLanguage(paths: temporary.paths) == .japanese)

        relaunched.language = .simplifiedChinese
        #expect(try fileText(temporary).contains("AppleLanguages = [\"zh-Hans\"]\n"))
        relaunched.resetToDefaults()
        #expect(relaunched.language == .system, "Reset to Defaults goes back to the system's, as on macOS")
        #expect(!(try fileText(temporary)).contains("AppleLanguages"))
    }

    /// The first identifier is the language, read as macOS reads one;
    /// a hand-written bare string reads the same; anything else is the
    /// system's.
    @Test func savedIdentifiersReadAsMacOSReadsThem() throws {
        let cases: [(String, AppLanguage)] = [
            (#"AppleLanguages = ["ja"]"#, .japanese),
            (#"AppleLanguages = ["ja-JP", "en"]"#, .japanese),
            (#"AppleLanguages = ['zh_CN', ]"#, .simplifiedChinese),
            ("AppleLanguages = [\n  \"zh-Hans-CN\", # a comment\n  \"ja\",\n]", .simplifiedChinese),
            (#"AppleLanguages = ["zh-SG"]"#, .simplifiedChinese),
            (#"AppleLanguages = ["en-GB"]"#, .english),
            (#"AppleLanguages = "ja""#, .japanese),
            (#"AppleLanguages = ["zh-TW"]"#, .system),
            (#"AppleLanguages = ["fr", "ja"]"#, .system),
            (#"AppleLanguages = []"#, .system),
            (#"AppleLanguages = [1]"#, .system),
            (#"AppleLanguages = ["ja", ["en"]]"#, .system),
            (#"AppleLanguages = ["ja" "en"]"#, .system),
            (#"AppleLanguages = [, "ja"]"#, .system),
        ]
        for (line, expected) in cases {
            let temporary = TemporaryPaths()
            try write("font-size = 13\n\(line)\n", to: temporary)
            #expect(AppSettings(paths: temporary.paths).language == expected, "\(line)")
            #expect(AppSettings.savedLanguage(paths: temporary.paths) == expected, "\(line)")
        }
    }

    /// The launch reads the language before anything else, and must not
    /// write a settings file the model would have written with its defaults.
    @Test func theLaunchsReadWritesNothing() {
        let temporary = TemporaryPaths()
        #expect(AppSettings.savedLanguage(paths: temporary.paths) == .system)
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.settingsFile.path))
    }

    /// Rewriting a file keeps the key in one place and the other settings
    /// around it, and a Mac's file without it is unchanged by reading it.
    @Test func theKeyIsKnownSoARewriteKeepsItOnce() throws {
        let temporary = TemporaryPaths()
        try write("font-size = 15\nAppleLanguages = [\"ja\"]\nkept = 'yes'\n", to: temporary)
        let settings = AppSettings(paths: temporary.paths)
        settings.cursorBlinking = false
        #expect(try fileText(temporary) == """
            font-size = 15
            terminal.cursor-blinking = false
            AppleLanguages = ["ja"]
            kept = 'yes'

            """)
    }

    @Test func stringArraysParseAndOtherArraysDoNot() {
        let table = TOML.parse("""
            a = ["x", 'y']
            b = []
            c = ["x", 1]
            d = [["x"]]
            e = ["unclosed
            f = [\"\"\"multi\"\"\"]
            """)
        #expect(table["a"] == .strings(["x", "y"]))
        #expect(table["b"] == .strings([]))
        #expect(table["c"] == nil)
        #expect(table["d"] == nil)
        #expect(table["e"] == nil)
        #expect(table["f"] == nil, "a multi-line string in an array is not a value this model reads")
    }

    @Test func autonymsAreTheMacOSPickers() {
        #expect(AppLanguage.allCases.map(\.autonym) == [nil, "English", "简体中文", "日本語"])
        #expect(AppLanguage.allCases.map(\.code) == [nil, "en", "zh-Hans", "ja"])
    }
}
