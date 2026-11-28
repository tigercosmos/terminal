//
//  MaterialFileIconTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import FileIconTable

/// The Linux table against the macOS one, and the lookup against the
/// answers macOS gives.
struct MaterialFileIconTests {
    // MARK: - The two tables

    /// Read here independently of `scripts/derive-linux-file-icons.ts`, so a
    /// mistake in the script does not hide in the test that checks it.
    @Test func everyEntryMatchesTheMacOSTable() throws {
        let macOS = try MacOSTable.read()
        #expect(MaterialFileIcon.curatedIconCount == macOS.curatedIconCount)
        #expect(MaterialFileIcon.lightIconNames == macOS.lightIconNames)
        for (name, table, theirs) in [
            ("fileNames", MaterialFileIcon.fileNames, macOS.fileNames),
            ("pathFileNames", MaterialFileIcon.pathFileNames, macOS.pathFileNames),
            ("fileExtensions", MaterialFileIcon.fileExtensions, macOS.fileExtensions),
        ] {
            #expect(table.count == theirs.count, "\(name): \(table.count) entries here, \(theirs.count) on macOS")
            for (key, icon) in theirs where table[key] != icon {
                Issue.record("\(name)[\(key)]: \(table[key] ?? "missing") here, \(icon) on macOS")
            }
            for key in table.keys where theirs[key] == nil {
                Issue.record("\(name)[\(key)] is not in the macOS table")
            }
        }
        // A guard against both readers going wrong the same way.
        #expect(macOS.fileNames.count > 1000 && macOS.fileExtensions.count > 900 && macOS.pathFileNames.count > 100)
    }

    // MARK: - The lookup

    @Test func examplesAnswerAsOnMacOS() {
        let cases: [(String, String)] = [
            ("package.json", "nodejs"),
            ("Dockerfile", "docker"),
            (".gitignore", "git"),
            ("foo.test.ts", "test-ts"),
            ("Makefile", "makefile"),
            ("README.md", "readme"),
            ("notes.md", "markdown"),
            ("main.swift", "swift"),
            ("lib.rs", "rust"),
            ("index.d.ts", "typescript-def"),
            ("App.tsx", "react_ts"),
            ("archive.tar.gz", "zip"),
            ("unknown.qqqzzz", "file"),
            ("no-extension-at-all", "file"),
            ("", "file"),
        ]
        for (path, icon) in cases {
            #expect(MaterialFileIcon.iconName(forPath: path) == icon, "\(path)")
        }
    }

    @Test func caseDoesNotMatter() {
        #expect(MaterialFileIcon.iconName(forPath: "PACKAGE.JSON") == "nodejs")
        #expect(MaterialFileIcon.iconName(forPath: "Photo.SWIFT") == "swift")
        #expect(MaterialFileIcon.iconName(forPath: "/Src/MAKEFILE") == "makefile")
    }

    /// Only the end of a path is read: the directories above a name never
    /// change its icon, unless the table knows the name under one of them.
    @Test func aPathIsReadFromItsEnd() {
        #expect(MaterialFileIcon.iconName(forPath: "/home/someone/project/package.json") == "nodejs")
        #expect(MaterialFileIcon.iconName(forPath: "src/components/App.tsx") == "react_ts")
        #expect(MaterialFileIcon.iconName(forPath: "/repo/.config/stylelintrc.json") == "stylelint")
        // The same name elsewhere is only a JSON file.
        #expect(MaterialFileIcon.iconName(forPath: "/repo/stylelintrc.json") == "json")
        // Windows separators read as directories.
        #expect(MaterialFileIcon.iconName(forPath: #"C:\repo\.config\stylelintrc.json"#) == "stylelint")
        // A directory named like a file type does not lend its type.
        #expect(MaterialFileIcon.iconName(forPath: "/tmp/build.swift/notes") == "file")
    }

    /// A whole name wins over its extension, and the longest extension
    /// over a shorter one.
    @Test func precedenceIsNameThenLongestExtension() throws {
        #expect(MaterialFileIcon.fileNames["package.json"] != MaterialFileIcon.fileExtensions["json"])
        #expect(MaterialFileIcon.iconName(forPath: "package.json") == "nodejs")
        #expect(MaterialFileIcon.iconName(forPath: "foo.spec.ts") == "test-ts")
        #expect(MaterialFileIcon.iconName(forPath: "foo.ts") == "typescript")
    }

    @Test func lightVariantsOnlyWhereTheThemeHasOne() {
        #expect(MaterialFileIcon.variant(of: "next", light: true) == "next_light")
        #expect(MaterialFileIcon.variant(of: "next", light: false) == "next")
        #expect(MaterialFileIcon.variant(of: "toml", light: true) == "toml_light")
        #expect(MaterialFileIcon.variant(of: "swift", light: true) == "swift")
        #expect(MaterialFileIcon.variant(of: MaterialFileIcon.iconName(forPath: "vercel.json"), light: true) == "vercel_light")
        #expect(MaterialFileIcon.fileName(ofVariant: "next_light") == "material-file-icon-next_light.svg")
    }

    /// Every drawing the table can ask for is in the checkout: the 300
    /// icons, the default among them, and a drawing for each light variant,
    /// 328 SVGs. (`FileIconsGtkTests` decodes them.)
    @Test func everyVariantHasItsSVG() throws {
        let directory = MacOSTable.checkout.appendingPathComponent("terminal/MaterialFileIcons")
        let svgs = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".svg") })
        let needed = Set(MaterialFileIcon.allVariants.map(MaterialFileIcon.fileName(ofVariant:)))
        #expect(MaterialFileIcon.allVariants.contains("file"))
        #expect(needed.subtracting(svgs).sorted() == [])
        #expect(svgs.count == MaterialFileIcon.curatedIconCount + MaterialFileIcon.lightIconNames.count)
        // The one icon of the curated 300 that no name or extension in the
        // generated table leads to; macOS ships it unused as well.
        #expect(svgs.subtracting(needed).sorted() == ["material-file-icon-qwik.svg"])
    }
}

/// `terminal/MaterialFileIcon.swift`, parsed from the checkout this test was
/// built from.
private struct MacOSTable {
    var curatedIconCount = 0
    var lightIconNames: Set<String> = []
    var fileNames: [String: String] = [:]
    var pathFileNames: [String: String] = [:]
    var fileExtensions: [String: String] = [:]

    /// The repository: four levels above this file.
    static var checkout: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    struct Malformed: Error, CustomStringConvertible {
        let description: String
    }

    static func read() throws -> MacOSTable {
        let source = try String(
            contentsOf: checkout.appendingPathComponent("terminal/MaterialFileIcon.swift"), encoding: .utf8
        )
        var table = MacOSTable()
        // The table whose entries are being read, between its `= [` and `]`.
        var inside: String?
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let name = inside else {
                if trimmed.hasPrefix("static let curatedIconCount = ") {
                    table.curatedIconCount = Int(trimmed.split(separator: " ").last ?? "") ?? -1
                }
                inside = ["lightIconNames", "fileNames", "pathFileNames", "fileExtensions"].first {
                    trimmed.hasPrefix("private static let \($0):") && trimmed.hasSuffix("= [")
                }
                continue
            }
            if trimmed == "]" {
                inside = nil
                continue
            }
            guard trimmed.hasSuffix(",") else { throw Malformed(description: "\(name): \(line)") }
            let entry = trimmed.dropLast()
            if name == "lightIconNames" {
                guard let icon = unquote(entry) else { throw Malformed(description: "\(name): \(line)") }
                table.lightIconNames.insert(icon)
                continue
            }
            let pair = entry.components(separatedBy: "\": \"")
            guard pair.count == 2, let key = unquote(Substring(pair[0] + "\"")),
                  let icon = unquote(Substring("\"" + pair[1])) else {
                throw Malformed(description: "\(name): \(line)")
            }
            switch name {
            case "fileNames": table.fileNames[key] = icon
            case "pathFileNames": table.pathFileNames[key] = icon
            default: table.fileExtensions[key] = icon
            }
        }
        return table
    }

    /// `"name"` → `name`; nil for anything else, or for an escape — the
    /// table's names are plain.
    private static func unquote(_ text: Substring) -> String? {
        guard text.count >= 2, text.first == "\"", text.last == "\"" else { return nil }
        let inner = text.dropFirst().dropLast()
        guard !inner.contains("\""), !inner.contains("\\") else { return nil }
        return String(inner)
    }
}
