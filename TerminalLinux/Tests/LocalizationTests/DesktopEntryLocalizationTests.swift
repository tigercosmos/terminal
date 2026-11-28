//
//  DesktopEntryLocalizationTests.swift
//  TerminalLinux
//

import Foundation
import TestScratch
import Testing
@testable import TerminalApp
@testable import TerminalResources

/// The desktop entry's text in the languages the catalogs already have it
/// in, and only those: a launcher in Japanese or Chinese reads the entry's
/// localized keys, and falls back to the English ones for the rest.
struct DesktopEntryLocalizationTests {
    /// A catalog of the test's own, in a new directory left behind.
    private func catalog(_ strings: [String: Any]) throws -> URL {
        let url = ScratchDirectory.make(prefix: "desktop-entry-test").appendingPathComponent("Localizable.xcstrings")
        let object: [String: Any] = ["sourceLanguage": "en", "version": "1.0", "strings": strings]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    private func translated(_ values: [String: String]) -> [String: Any] {
        ["localizations": values.mapValues { ["stringUnit": ["state": "translated", "value": $0]] }]
    }

    @Test func theAppsCatalogsGiveTheGenericNameInJapaneseAndChinese() throws {
        let catalogs = try #require(AppResources.current?.stringCatalogs)
        let translations = DesktopEntry.translations(catalogs: catalogs)
        #expect(translations["GenericName"] == ["ja": "ターミナル", "zh_CN": "终端"], "\(translations)")
        let entry = DesktopEntry.contents(executable: "/opt/terminal-linux", icon: "x", translations: translations)
        let lines = entry.split(separator: "\n").map(String.init)
        #expect(lines.contains("GenericName[ja]=ターミナル") && lines.contains("GenericName[zh_CN]=终端"), "\(entry)")
        #expect(!lines.contains { $0.hasPrefix("Name[") }, "the product's name stays as macOS has it")
        #expect(DesktopEntry.isGenerated(entry), "the localized lines are under the marker's checksum")
    }

    /// Only text a catalog has: a language with no value, or a key no
    /// catalog has, adds nothing; the first catalog with a key decides it.
    @Test func onlyWhatTheCatalogsTranslateIsAdded() throws {
        let first = try catalog([
            "Terminal": translated(["ja": "端末"]),
        ])
        let second = try catalog([
            "Terminal": translated(["ja": "ignored", "zh-Hans": "ignored"]),
            "Projects, tabs and split panes of terminals": translated(["zh-Hans": "项目"]),
        ])
        let translations = DesktopEntry.translations(catalogs: [first, second])
        #expect(translations == ["GenericName": ["ja": "端末"], "Comment": ["zh_CN": "项目"]], "\(translations)")
        #expect(DesktopEntry.translations(catalogs: [try catalog([:])]).isEmpty)
        let entry = DesktopEntry.contents(executable: "/t", icon: "x", translations: [:])
        #expect(!entry.contains("]="), "none at all without translations: \(entry)")
    }

    /// A translation is a value like any other: it cannot end its line and
    /// add a key of its own.
    @Test func aTranslationCannotAddALine() throws {
        let hostile = try catalog(["Terminal": translated(["ja": "a\nExec=/bin/evil\\"])])
        let entry = DesktopEntry.contents(
            executable: "/t", icon: "x", translations: DesktopEntry.translations(catalogs: [hostile])
        )
        let lines = entry.split(separator: "\n").map(String.init)
        #expect(lines.contains(#"GenericName[ja]=a\nExec=/bin/evil\\"#), "\(entry)")
        #expect(lines.filter { $0.hasPrefix("Exec=") } == ["Exec=/t %F"], "\(entry)")
    }
}
