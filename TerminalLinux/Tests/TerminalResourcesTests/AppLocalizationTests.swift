//
//  AppLocalizationTests.swift
//  TerminalLinux
//

import Foundation
import Testing
@testable import TerminalResources

/// The shared lookup: the keys it builds, the placeholders it keeps, and the
/// plurals it reads from the app's two catalogs.
struct AppLocalizationTests {
    @Test func keysAreBuiltAsXcodeExtractsThem() {
        let count = 2
        let name = "main"
        let text: LocalizedText = "Commit \(count) Staged Files on \(name), 100%"
        #expect(text.key == "Commit %lld Staged Files on %@, 100%%")
        #expect(text.arguments == [.integer(2), .string("main")])

        let typed = LocalizedText(key: "Tab %lld, %@ — 50%%", arguments: [.integer(3), .string("zsh")])
        #expect(typed.key == "Tab %lld, %@ — 50%%")
        #expect(AppLocalization.string(typed, in: []) == "Tab 3, zsh — 50%")
    }

    /// A caller that formats the text itself gets its placeholders back.
    @Test func unfilledPlaceholdersStay() {
        #expect(AppLocalization.string(forKey: "Tab %lld") == "Tab %lld")
        #expect(AppLocalization.string(forKey: "Tab %lld", arguments: [.integer(4)]) == "Tab 4")
        #expect(AppLocalization.string(forKey: "Close Project: %@") == "Close Project: %@")
    }

    /// Every plural of both catalogs, read for 0, 1, 2 and 5 in English,
    /// Japanese and Simplified Chinese, against what the catalog file says.
    ///
    /// The process's languages are fixed at launch, so each language is read
    /// through a copy of the catalogs that has that language in English's
    /// place — falling back to English where it has no translation, as the
    /// real lookup does — rather than by changing the environment.
    @Test(arguments: ["en", "ja", "zh-Hans"])
    func plurals(language: String) throws {
        let originals = AppLocalization.catalogs
        try #require(originals.count == 2, "both catalogs: \(originals.map(\.url.path))")
        let scratch = try Scratch()
        defer { scratch.remove() }
        var derived: [AppLocalization.Catalog] = []
        var plurals: [(key: String, entry: [String: Any])] = []
        for original in originals {
            let object = try #require(
                JSONSerialization.jsonObject(with: Data(contentsOf: original.url)) as? [String: Any]
            )
            let strings = try #require(object["strings"] as? [String: [String: Any]])
            var collapsed: [String: Any] = [:]
            for (key, entry) in strings {
                let localizations = entry["localizations"] as? [String: Any] ?? [:]
                guard let chosen = localizations[language] ?? localizations["en"] else { continue }
                collapsed[key] = ["localizations": ["en": chosen]]
                if Self.isPlural(localizations["en"]) || Self.isPlural(chosen) {
                    plurals.append((key, ["localizations": ["en": chosen]]))
                }
            }
            let relative = "\(language)/\(original.url.lastPathComponent)"
            try scratch.file(relative, catalog: collapsed)
            derived.append(try #require(AppLocalization.Catalog(url: scratch.url(relative))))
        }
        try #require(plurals.count >= 11, "the macOS catalog's nine plurals and the Linux one's")

        for (key, entry) in plurals {
            for count in [0, 1, 2, 5] {
                let arguments = Self.arguments(for: key, count: count)
                let text = LocalizedText(key: key, arguments: arguments)
                let expected = String(format: Self.value(of: entry, count: count), arguments: arguments.map(\.value))
                #expect(AppLocalization.string(text, in: derived) == expected, "\(language) \(key) \(count)")
            }
        }

        // And by hand, so a test that read the file wrong would still fail.
        let staged = { (count: Int) in AppLocalization.string("Commit \(count) Staged Files", in: derived) }
        let sessions = { (count: Int) in AppLocalization.string("\(count) sessions", in: derived) }
        let lines = { (added: Int, removed: Int) in
            AppLocalization.string("\(added) lines added, \(removed) lines removed", in: derived)
        }
        let files = { (count: Int) in AppLocalization.string("\(count) files", in: derived) }
        switch language {
        case "ja":
            #expect([0, 1, 2, 5].map(staged) == [0, 1, 2, 5].map { "ステージ済みファイル\($0)件をコミット" })
            #expect(sessions(1) == "1件のセッション")
            // Two counts, one sentence: Japanese has no `one` to vary by.
            #expect(lines(2, 1) == "2 行追加、1 行削除")
            #expect(files(1) == "1 件のファイル")
        case "zh-Hans":
            #expect([0, 1, 2, 5].map(staged) == [0, 1, 2, 5].map { "提交 \($0) 个已暂存文件" })
            #expect(sessions(5) == "5 个会话")
            #expect(lines(1, 5) == "添加了 1 行，删除了 5 行")
        default:
            #expect([0, 1, 2, 5].map(staged) == [
                "Commit 0 Staged Files", "Commit 1 Staged File", "Commit 2 Staged Files", "Commit 5 Staged Files",
            ])
            #expect([0, 1, 2, 5].map(sessions) == ["0 sessions", "1 session", "2 sessions", "5 sessions"])
            #expect(lines(1, 1) == "1 line added, 1 line removed")
            #expect(lines(2, 2) == "2 lines added, 2 lines removed")
            #expect(lines(2, 1) == "2 lines added, 1 line removed")
            #expect(lines(1, 5) == "1 line added, 5 lines removed")
            #expect([0, 1, 2].map(files) == ["0 files", "1 file", "2 files"])
        }
    }

    /// An entry Xcode extracted but nobody translated answers nothing, so
    /// the next catalog's translation is read: the macOS catalog's browser
    /// link items once showed English in Japanese and Chinese. An entry
    /// marked not to be translated still answers, as its English.
    @Test func anUntranslatedEntryLeavesTheKeyToTheNextCatalog() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        func unit(_ value: String) -> [String: Any] { ["stringUnit": ["state": "translated", "value": value]] }
        try scratch.file("first/Localizable.xcstrings", catalog: [
            "Open Link in New Tab": [:] as [String: Any],
            "%lld fps": ["shouldTranslate": false],
            "Hide": ["localizations": ["ja": unit("非表示")]],
        ])
        try scratch.file("second/LocalizableLinux.xcstrings", catalog: [
            "Open Link in New Tab": ["localizations": ["en": unit("Open Link in a New Tab")]],
        ])
        let first = try #require(AppLocalization.Catalog(url: scratch.url("first/Localizable.xcstrings")))
        let second = try #require(AppLocalization.Catalog(url: scratch.url("second/LocalizableLinux.xcstrings")))
        #expect(first.keys == ["%lld fps", "Hide"])
        #expect(AppLocalization.string("Open Link in New Tab", in: [first, second]) == "Open Link in a New Tab")
        #expect(AppLocalization.string("\(60) fps", in: [first, second]) == "60 fps")
    }

    /// Only keys macOS lacks or leaves untranslated, each with its English, so the macOS catalog
    /// stays the one source of every shared translation.
    @Test func linuxCatalogHoldsOnlyNewKeys() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        #expect(catalogs[0].keys.intersection(catalogs[1].keys).isEmpty)
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: catalogs[1].url)) as? [String: Any]
        )
        #expect(object["sourceLanguage"] as? String == "en")
        let strings = try #require(object["strings"] as? [String: [String: Any]])
        for (key, entry) in strings {
            let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any]
            #expect(english != nil, "\(key) has no English")
            #expect(entry["comment"] as? String != nil, "\(key) has no comment for its translators")
        }
    }

    // MARK: - Reading the catalog file directly

    /// Arguments for `key`'s placeholders: `count` for the first integer,
    /// which is the one a plural is chosen on, and words for the rest.
    static func arguments(for key: String, count: Int) -> [LocalizedText.Argument] {
        var arguments: [LocalizedText.Argument] = []
        var rest = key[...]
        while let percent = rest.firstIndex(of: "%") {
            let after = rest[percent...].dropFirst()
            if after.hasPrefix("lld") {
                arguments.append(.integer(Int64(count)))
                rest = after.dropFirst(3)
            } else if after.hasPrefix("@") {
                arguments.append(.string("word\(arguments.count)"))
                rest = after.dropFirst()
            } else {
                rest = after.dropFirst()
            }
        }
        return arguments
    }

    /// Whether a language's slot varies with a count: plural variations, or
    /// substitutions (`%#@name@`) that each have their own.
    static func isPlural(_ localization: Any?) -> Bool {
        guard let localization = localization as? [String: Any] else { return false }
        return localization["variations"] != nil || localization["substitutions"] != nil
    }

    /// The English slot's text for `count`: `one` for exactly one where the
    /// entry has plural variations, `other` otherwise, else its one value —
    /// with each substitution's variant for `count` in its place, every
    /// integer being `count` here.
    static func value(of entry: [String: Any], count: Int) -> String {
        let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any] ?? [:]
        func variant(_ plural: [String: Any]) -> String {
            let category = count == 1 && plural["one"] != nil ? "one" : "other"
            return ((plural[category] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String ?? ""
        }
        if let plural = (english["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            return variant(plural)
        }
        var value = (english["stringUnit"] as? [String: Any])?["value"] as? String ?? ""
        for (name, substitution) in english["substitutions"] as? [String: [String: Any]] ?? [:] {
            let plural = (substitution["variations"] as? [String: Any])?["plural"] as? [String: Any] ?? [:]
            let specifier = substitution["formatSpecifier"] as? String ?? "lld"
            value = value.replacingOccurrences(
                of: "%#@\(name)@", with: variant(plural).replacingOccurrences(of: "%arg", with: "%\(specifier)")
            )
        }
        return value
    }
}
