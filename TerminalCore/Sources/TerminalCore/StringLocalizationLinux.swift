//
//  StringLocalizationLinux.swift
//  TerminalCore
//

#if os(Linux)
import Foundation

// Foundation on Linux has no `String(localized:)` and no
// `String.LocalizationValue`, and SwiftPM on Linux has no String Catalog
// compiler: it copies `Localizable.xcstrings` into the resource bundle as the
// JSON Xcode edits. This file supplies the initializer with the same shape as
// Darwin's, so every call site compiles unchanged, and answers it from that
// copied catalog. Only what the package's catalog uses is supported — plain
// strings, `%@` and `%lld` placeholders, and plural variations on the first
// integer — which is all `make test-swift`'s catalog checks let into it —
// plus Xcode's substitutions (`%#@name@`), which the Linux app's own catalog
// needs for a string with two counts: a plural variation can only follow one.

extension String {
    /// The key and arguments of a localized string, built from a literal the
    /// way Xcode's extraction builds them: each interpolated integer becomes
    /// `%lld`, anything else `%@`, and a literal `%` is escaped so the key
    /// matches the one in the catalog.
    public nonisolated struct LocalizationValue: ExpressibleByStringInterpolation {
        public nonisolated struct StringInterpolation: StringInterpolationProtocol {
            var key = ""
            var arguments: [any CVarArg] = []

            public init(literalCapacity: Int, interpolationCount: Int) {
                key.reserveCapacity(literalCapacity + 4 * interpolationCount)
            }

            public mutating func appendLiteral(_ literal: String) {
                key += literal.replacingOccurrences(of: "%", with: "%%")
            }

            public mutating func appendInterpolation(_ value: String) {
                key += "%@"
                arguments.append(value)
            }

            public mutating func appendInterpolation<Value: BinaryInteger>(_ value: Value) {
                key += "%lld"
                arguments.append(Int64(value))
            }

            public mutating func appendInterpolation<Value>(_ value: Value) {
                key += "%@"
                arguments.append(String(describing: value))
            }
        }

        let key: String
        let arguments: [any CVarArg]

        public init(stringLiteral value: String) {
            var interpolation = StringInterpolation(literalCapacity: value.count, interpolationCount: 0)
            interpolation.appendLiteral(value)
            self.init(stringInterpolation: interpolation)
        }

        public init(stringInterpolation: StringInterpolation) {
            key = stringInterpolation.key
            arguments = stringInterpolation.arguments
        }
    }

    /// Darwin's `String(localized:table:bundle:locale:comment:)`, looked up in
    /// the bundle's String Catalog for the languages the environment asks for.
    public nonisolated init(
        localized value: LocalizationValue,
        table: String? = nil,
        bundle: Bundle? = nil,
        locale: Locale = .current,
        comment: StaticString? = nil
    ) {
        let format = StringCatalog.format(
            for: value.key,
            arguments: value.arguments,
            table: table ?? "Localizable",
            bundle: bundle ?? .main,
            languages: StringCatalog.preferredLanguages
        )
        self = String(format: format, arguments: value.arguments)
    }
}

/// The languages `String(localized:)` answers in on Linux, when an app has a
/// language setting of its own — the Linux counterpart of the per-app
/// `AppleLanguages` that Darwin's lookup reads.
public nonisolated enum StringLocalization {
    /// The language codes every lookup prefers instead of the environment's,
    /// most wanted first; nil, the default, follows the environment. Set it
    /// at launch, before the first lookup: text already shown stays in the
    /// language it was looked up in, which is why a change asks for a
    /// relaunch. Only this process reads it — unlike `LANGUAGE`, it never
    /// reaches the programs the app starts.
    public static var preferredLanguagesOverride: [String]? {
        get { override.value }
        set { override.value = newValue }
    }

    private static let override = Override()

    // Lookups run on worker queues as well as the main actor.
    private final class Override: @unchecked Sendable {
        private let lock = NSLock()
        private var languages: [String]?

        var value: [String]? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return languages
            }
            set {
                lock.lock()
                languages = newValue
                lock.unlock()
            }
        }
    }
}

/// A String Catalog read at run time, the Linux stand-in for the `.strings`
/// and `.stringsdict` files Xcode compiles it into on Darwin.
nonisolated enum StringCatalog {
    /// The language codes the user asked for, most wanted first: the app's
    /// own choice (`StringLocalization.preferredLanguagesOverride`) when it
    /// made one, else the environment's.
    static var preferredLanguages: [String] {
        preferredLanguages(override: StringLocalization.preferredLanguagesOverride, environment: environmentLanguages)
    }

    static func preferredLanguages(override: [String]?, environment: [String]) -> [String] {
        override ?? environment
    }

    /// The environment's languages. Foundation on Linux reports the same
    /// fixed list whatever the environment says, so this follows gettext's
    /// order instead: `LANGUAGE` (a colon-separated preference list,
    /// honoured only when a locale is set at all), then `LC_ALL`,
    /// `LC_MESSAGES`, and `LANG`. Read once: the environment of a running
    /// process does not change its language.
    static let environmentLanguages: [String] = {
        let environment = ProcessInfo.processInfo.environment
        let locale = ["LC_ALL", "LC_MESSAGES", "LANG"].lazy
            .compactMap { environment[$0] }.first { !$0.isEmpty }
        guard let locale, locale != "C", locale != "POSIX" else { return [] }
        let list = environment["LANGUAGE"].map { $0.split(separator: ":").map(String.init) } ?? []
        return list.filter { !$0.isEmpty } + [locale]
    }()

    /// The format string for `key` in the first of `languages` the catalog
    /// has, or the key itself — the development-language text — when none
    /// match or the catalog cannot be read. `arguments` are what it will be
    /// formatted with: plurals are chosen from their integers.
    ///
    /// The catalog is a file on disk — installed under the user's prefix —
    /// and what it says goes to `String(format:)`, which reads its arguments
    /// as the format's placeholders say: a translation with a placeholder
    /// more, or of another type, than its key reads memory that was never
    /// passed, or crashes. So the format is checked against the key's own
    /// placeholders (`isSafe`) as it is chosen — after the plural variant is
    /// picked and the substitutions are spliced in, since that composed text
    /// is exactly what will be formatted — and one that fails is not used:
    /// the source language's text is, if it passes, else the key, which
    /// `LocalizationValue` built to match its arguments.
    static func format(
        for key: String, arguments: [any CVarArg], table: String, bundle: Bundle, languages: [String]
    ) -> String {
        guard let catalog = catalog(named: table, in: bundle),
              let entry = catalog.strings[key],
              let declared = placeholders(in: key).map({ $0.map(\.kind) })
        else { return key }
        func source() -> String {
            entry.localizations?[catalog.sourceLanguage]?.value(arguments: arguments)
                .flatMap { isSafe($0, declared: declared) ? $0 : nil } ?? key
        }
        for language in languages {
            guard let code = catalog.match(language),
                  let value = entry.localizations?[code]?.value(arguments: arguments)
            else { continue }
            return isSafe(value, declared: declared) ? value : source()
        }
        return source()
    }

    /// What a placeholder reads its argument as. The three integer lengths
    /// are kinds of their own: `LocalizationValue` passes every integer as
    /// an `Int64`, and `%d` reads only a C `int` of it — a count above 32
    /// bits comes out wrong, and the variadic types no longer match — so a
    /// translation must read each integer at its key's length.
    enum ArgumentKind: Equatable {
        case object, longLongInteger, longInteger, integer, double
    }

    /// The specifiers a catalog may use, and what each reads: what
    /// `LocalizationValue` writes (`%@`, `%lld`) and the integer and
    /// floating forms Xcode's catalogs also hold. No flags, width or
    /// precision, and never `%s`, `%n` or any other.
    static let specifiers: [(String, ArgumentKind)] = [
        ("lld", .longLongInteger), ("ld", .longInteger), ("d", .integer), ("@", .object), ("f", .double),
    ]

    /// The placeholders of `format` in order, each with its position when it
    /// names one (`%2$@`); nil when `format` holds a `%` that is none of the
    /// allowed specifiers, `%%` aside.
    static func placeholders(in format: String) -> [(position: Int?, kind: ArgumentKind)]? {
        var found: [(position: Int?, kind: ArgumentKind)] = []
        var rest = format[...]
        while let percent = rest.firstIndex(of: "%") {
            rest = rest[percent...].dropFirst()
            if rest.hasPrefix("%") {
                rest = rest.dropFirst()
                continue
            }
            var position: Int?
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            if !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix("$") {
                guard let number = Int(digits), number >= 1 else { return nil }
                position = number
                rest = rest.dropFirst(digits.count + 1)
            }
            guard let (specifier, kind) = specifiers.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            found.append((position, kind))
            rest = rest.dropFirst(specifier.count)
        }
        return found
    }

    /// Whether `format` reads only arguments its key passes, each as the
    /// type the key passes it: every specifier allowed, all sequential or
    /// all positional, no more arguments than `declared`, each of its kind —
    /// and positions with no gap, since Foundation cannot tell the type of
    /// an argument no placeholder names and reads the ones after it wrongly.
    /// Fewer arguments than declared are fine: a plural's "one" may leave
    /// out its count, and the arguments after the last are never read.
    static func isSafe(_ format: String, declared: [ArgumentKind]) -> Bool {
        guard let found = placeholders(in: format) else { return false }
        let positions = found.compactMap(\.position)
        if positions.isEmpty {
            return found.count <= declared.count && zip(found, declared).allSatisfy { $0.kind == $1 }
        }
        guard positions.count == found.count,
              found.allSatisfy({ $0.position! <= declared.count && $0.kind == declared[$0.position! - 1] })
        else { return false }
        let used = Set(positions)
        return used == Set(1...used.count)
    }

    /// Parsed catalogs by file, read once: the file ships inside the app and
    /// does not change while it runs.
    private static let cache = Cache()

    private static func catalog(named table: String, in bundle: Bundle) -> Catalog? {
        guard let url = bundle.url(forResource: table, withExtension: "xcstrings") else {
            return nil
        }
        return cache.catalog(at: url)
    }

    private final class Cache: @unchecked Sendable {
        // Lookups run on worker queues as well as the main actor.
        private let lock = NSLock()
        private var catalogs: [URL: Catalog?] = [:]

        func catalog(at url: URL) -> Catalog? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = catalogs[url] { return cached }
            let parsed = (try? Data(contentsOf: url))
                .flatMap { try? JSONDecoder().decode(Catalog.self, from: $0) }
            catalogs[url] = parsed
            return parsed
        }
    }

    struct Catalog: Decodable {
        let sourceLanguage: String
        let strings: [String: Entry]
        /// Every language any entry is translated into, plus the source.
        let languages: Set<String>

        private enum CodingKeys: String, CodingKey {
            case sourceLanguage, strings
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            sourceLanguage = try container.decode(String.self, forKey: .sourceLanguage)
            strings = try container.decode([String: Entry].self, forKey: .strings)
            languages = strings.values.reduce(into: [sourceLanguage]) { found, entry in
                found.formUnion(entry.localizations.map { Array($0.keys) } ?? [])
            }
        }

        /// The catalog language that serves `requested`, a POSIX locale such
        /// as `zh_CN.UTF-8` or a BCP 47 tag such as `zh-Hans`. Script before
        /// region, because the catalog is keyed by script — `zh_CN` and
        /// `zh_SG` both read `zh-Hans`, and `zh_TW` reads none of these.
        func match(_ requested: String) -> String? {
            let identifier = requested
                .prefix { $0 != "." && $0 != "@" }
                .replacingOccurrences(of: "_", with: "-")
            let language = Locale.Language(identifier: identifier)
            guard let code = language.languageCode?.identifier else { return nil }
            let candidates = [
                language.script.map { "\(code)-\($0.identifier)" },
                identifier,
                code,
            ]
            return candidates.lazy.compactMap { $0 }.first { languages.contains($0) }
        }
    }

    struct Entry: Decodable {
        let localizations: [String: Localization]?
    }

    struct Localization: Decodable {
        struct Unit: Decodable {
            let value: String
        }

        struct Variations: Decodable {
            let plural: [String: Localization]?
        }

        /// One `%#@name@` of the value: which argument it reads (1-based),
        /// formatted how, and its plural variants, which write it as `%arg`.
        struct Substitution: Decodable {
            let argNum: Int?
            let formatSpecifier: String?
            let variations: Variations?
        }

        let stringUnit: Unit?
        let variations: Variations?
        let substitutions: [String: Substitution]?

        /// The text for this language. Plural variants are chosen on the
        /// first integer argument with the one-or-other rule, which is exact
        /// for English and for the languages that only have `other` (Japanese
        /// and Chinese); a language with more categories would need CLDR's
        /// rules here.
        func value(arguments: [any CVarArg]) -> String? {
            if let plural = variations?.plural {
                let count = arguments.lazy.compactMap { $0 as? Int64 }.first
                return (plural[Self.category(count)] ?? plural["other"])?.value(arguments: arguments)
            }
            guard let value = stringUnit?.value, !value.isEmpty else { return nil }
            guard let substitutions, value.contains("%#@") else { return value }
            return Self.substituting(substitutions, in: value, arguments: arguments)
        }

        private static func category(_ count: Int64?) -> String {
            count == 1 ? "one" : "other"
        }

        /// `value` with each `%#@name@` replaced by its substitution's
        /// variant for the argument it names, and every placeholder made
        /// positional (`%2$lld`): a variant reads its argument by number, and
        /// `String(format:)` takes positional and sequential ones together
        /// in no reliable way. A `%#@name@` takes an argument position as any
        /// placeholder does, as Xcode compiles it into a `.stringsdict`.
        static func substituting(
            _ substitutions: [String: Substitution], in value: String, arguments: [any CVarArg]
        ) -> String {
            var result = ""
            var next = 1
            var rest = value[...]
            while let percent = rest.firstIndex(of: "%") {
                result += rest[..<percent]
                rest = rest[percent...].dropFirst()
                if rest.hasPrefix("%") {
                    result += "%%"
                    rest = rest.dropFirst()
                } else if rest.hasPrefix("#@"), let end = rest.dropFirst(2).firstIndex(of: "@") {
                    let name = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<end])
                    rest = rest[end...].dropFirst()
                    let substitution = substitutions[name]
                    let number = substitution?.argNum ?? next
                    next += 1
                    let count = arguments.indices.contains(number - 1) ? arguments[number - 1] as? Int64 : nil
                    let plural = substitution?.variations?.plural
                    let variant = (plural?[category(count)] ?? plural?["other"])?.stringUnit?.value ?? ""
                    // Spliced in as the catalog says: `format(for:)` checks
                    // the composed text, so a specifier other than the
                    // allowed ones makes the whole text unused.
                    let specifier = substitution?.formatSpecifier ?? "lld"
                    result += variant.replacingOccurrences(of: "%arg", with: "%\(number)$\(specifier)")
                } else if let digits = rest.firstIndex(where: { !$0.isNumber }), rest[digits] == "$",
                          digits != rest.startIndex {
                    // Already positional.
                    result += "%"
                } else {
                    result += "%\(next)$"
                    next += 1
                }
            }
            return result + rest
        }
    }
}
#endif
