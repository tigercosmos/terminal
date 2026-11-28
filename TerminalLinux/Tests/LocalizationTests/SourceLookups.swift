//
//  SourceLookups.swift
//  TerminalLinux
//

import Foundation

/// The literals the sources hand to `AppLocalization.string`, read from the
/// files the way the compiler reads a string literal — escapes, multi-line
/// literals and their indentation, interpolations — into the catalog key
/// each would build, an interpolation standing for whichever placeholder.
enum SourceLookups {
    struct Lookup {
        let key: String
        let line: Int
    }

    /// What an interpolation reads as in a key: its type, and so `%@` or
    /// `%lld`, is the compiler's to know.
    static let placeholder: Character = "\u{0}"

    /// Every Swift file under `Sources`, by its path below it.
    static func files() throws -> [(id: String, url: URL)] {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        guard let walker = FileManager.default.enumerator(atPath: sources.path) else { return [] }
        return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
            .map { ($0, sources.appendingPathComponent($0)) }
    }

    /// `key` with each `%@` and `%lld` as `placeholder`, `%%` kept.
    static func loose(_ key: String) -> String {
        var result = ""
        var rest = key[...]
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let after = rest[percent...].dropFirst()
            if after.hasPrefix("%") {
                result += "%%"
                rest = after.dropFirst()
            } else if after.hasPrefix("@") || after.hasPrefix("lld") {
                result.append(placeholder)
                rest = after.dropFirst(after.hasPrefix("@") ? 1 : 3)
            } else {
                result += "%"
                rest = after
            }
        }
        return result + rest
    }

    /// The literal lookups in one file. A lookup whose key is spelled out at
    /// run time (`string(forKey:)`) has no literal and is skipped.
    static func literals(in url: URL) throws -> [Lookup] {
        let text = Array(try String(contentsOf: url, encoding: .utf8))
        let call = Array("AppLocalization.string(")
        var lookups: [Lookup] = []
        var index = 0
        var line = 1
        var lineStart = 0
        while index < text.count {
            if text[index] == "\n" {
                line += 1
                lineStart = index + 1
                index += 1
                continue
            }
            guard text[index...].starts(with: call),
                  !String(text[lineStart..<index]).trimmingCharacters(in: .whitespaces).hasPrefix("//")
            else {
                index += 1
                continue
            }
            var cursor = index + call.count
            var literalLine = line
            while cursor < text.count, text[cursor].isWhitespace {
                if text[cursor] == "\n" { literalLine += 1 }
                cursor += 1
            }
            if let key = literal(text, at: cursor) {
                lookups.append(Lookup(key: key, line: literalLine))
            }
            index += call.count
        }
        return lookups
    }

    /// The key the literal starting at `start` builds, or nil when no
    /// literal starts there.
    static func literal(_ text: [Character], at start: Int) -> String? {
        guard start < text.count, text[start] == "\"" else { return nil }
        if text[start...].starts(with: Array("\"\"\"")) {
            // The content is the lines between the delimiters, less the
            // closing delimiter's indentation.
            guard let open = text[start...].firstIndex(of: "\n") else { return nil }
            var lines: [String] = []
            var lineStart = open + 1
            while lineStart < text.count {
                let end = text[lineStart...].firstIndex(of: "\n") ?? text.count
                let content = String(text[lineStart..<end])
                if content.trimmingCharacters(in: .whitespaces).hasPrefix("\"\"\"") {
                    let indentation = content.prefix { $0 == " " || $0 == "\t" }
                    let body = lines.map { $0.hasPrefix(indentation) ? String($0.dropFirst(indentation.count)) : $0 }
                    return unescaped(Array(body.joined(separator: "\n")), multiline: true)
                }
                lines.append(content)
                lineStart = end + 1
            }
            return nil
        }
        return unescaped(Array(text[(start + 1)...]), multiline: false)
    }

    /// The literal's characters up to its end (a single-line literal's
    /// closing quote, or all of a multi-line one's content) as a key.
    private static func unescaped(_ text: [Character], multiline: Bool) -> String? {
        var key = ""
        var index = 0
        while index < text.count {
            let character = text[index]
            index += 1
            switch character {
            case "\"" where !multiline:
                return key
            case "%":
                key += "%%"
            case "\\":
                guard index < text.count else { return nil }
                let escaped = text[index]
                index += 1
                switch escaped {
                case "(":
                    index = endOfInterpolation(text, from: index)
                    key.append(placeholder)
                case "n": key += "\n"
                case "t": key += "\t"
                case "r": key += "\r"
                case "0": key += "\0"
                case "\n" where multiline: break
                case "u":
                    guard let close = text[index...].firstIndex(of: "}"),
                          let value = UInt32(String(text[(index + 1)..<close]), radix: 16),
                          let scalar = Unicode.Scalar(value)
                    else { return nil }
                    key.unicodeScalars.append(scalar)
                    index = close + 1
                default: key.append(escaped)
                }
            default:
                key.append(character)
            }
        }
        return multiline ? key : nil
    }

    /// Where the interpolation whose `\(` ends just before `start` ends:
    /// past its balancing `)`, stepping over any literal inside it.
    private static func endOfInterpolation(_ text: [Character], from start: Int) -> Int {
        var depth = 1
        var index = start
        while index < text.count, depth > 0 {
            switch text[index] {
            case "(": depth += 1
            case ")": depth -= 1
            case "\"":
                index += 1
                while index < text.count, text[index] != "\"" {
                    if text[index] == "\\" { index += 1 }
                    index += 1
                }
            default: break
            }
            index += 1
        }
        return index
    }
}
