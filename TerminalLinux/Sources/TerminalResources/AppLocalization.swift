//
//  AppLocalization.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// The one lookup every piece's text goes through.
///
/// Two String Catalogs answer it: the macOS app's
/// `terminal/Localizable.xcstrings`, read in place, and
/// `TerminalLinux/Resources/LocalizableLinux.xcstrings`, which holds only the
/// keys the Linux app shows and macOS does not translate — so the macOS file
/// stays the single source of every translation the two apps share. A key is
/// looked up in the first catalog that answers it (`Catalog.keys`), through
/// TerminalCore's
/// `String(localized:table:bundle:)` — its gettext language order, its
/// `%@`/`%lld` formatting, its plurals on the first integer. A key in
/// neither reads as its English text, which is what the development
/// language means.
///
/// A call site reads as `String(localized:)` does on macOS:
///
///     AppLocalization.string("Commit \(count) Staged Files", comment: "…")
///
/// The literal is a `LocalizedText`, which builds the catalog key exactly as
/// Xcode's extraction does, so the key is known here: TerminalCore's
/// `LocalizationValue` keeps its key to itself, and the key is what decides
/// the catalog and what the catalog tests check.
///
/// Safe from any thread: lookups run on worker queues as well as the main
/// actor, as TerminalCore's do.
public nonisolated enum AppLocalization {
    /// One catalog file: where it is, and the keys it answers.
    public struct Catalog: @unchecked Sendable {
        public let url: URL
        /// Every key with an entry, except an entry that is empty: no
        /// localization and not marked `shouldTranslate: false`. Xcode
        /// writes one when it extracts a new string, and it says only that
        /// nobody has translated the key yet — so a later catalog that has
        /// the translation answers it. The macOS catalog has a few, which
        /// the Linux one fills in without the macOS file being edited.
        public let keys: Set<String>
        // Immutable after `init`; `Bundle` is not marked Sendable on Linux.
        let bundle: Bundle
        let table: String

        /// Nil when the file cannot be read as a String Catalog.
        public init?(url: URL) {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let strings = object["strings"] as? [String: Any],
                  let bundle = Bundle(url: url.deletingLastPathComponent())
            else { return nil }
            self.url = url
            self.bundle = bundle
            keys = Set(strings.compactMap { key, entry in
                let entry = entry as? [String: Any] ?? [:]
                let localizations = entry["localizations"] as? [String: Any] ?? [:]
                let isEmpty = localizations.isEmpty && entry["shouldTranslate"] as? Bool != false
                return isEmpty ? nil : key
            })
            table = url.deletingPathExtension().lastPathComponent
        }
    }

    /// The catalogs every lookup consults, in order: those
    /// `AppResources.current` finds unless set. Tests set their own.
    public static var catalogs: [Catalog] {
        get { state.withLock { $0.catalogs } }
        set { state.withLock { $0.catalogs = newValue } }
    }

    /// Called with every key looked up and the call site it came from, for
    /// the test that checks each piece's text has a catalog entry.
    public static var observer: (@Sendable (_ key: String, _ file: String, _ line: UInt) -> Void)? {
        get { state.withLock { $0.observer } }
        set { state.withLock { $0.observer = newValue } }
    }

    /// Makes every lookup from now on — this one's and TerminalCore's own —
    /// answer in `language` (a catalog code such as `ja`), or in the
    /// environment's languages for nil: Settings' Language, which the app
    /// applies at launch before anything is looked up. Text already shown
    /// keeps its language, so a change takes a relaunch, as on macOS.
    public static func useLanguage(_ language: String?) {
        StringLocalization.preferredLanguagesOverride = language.map { [$0] }
    }

    /// `text` in the user's language.
    public static func string(
        _ text: LocalizedText, comment: StaticString? = nil, file: StaticString = #fileID, line: UInt = #line
    ) -> String {
        let (catalogs, observer) = state.withLock { ($0.catalogs, $0.observer) }
        observer?(text.key, "\(file)", line)
        return string(text, in: catalogs)
    }

    /// `text` from `catalogs` rather than the app's: what the tests read
    /// derived catalogs through, without touching the lookup every other
    /// suite running beside them uses.
    static func string(_ text: LocalizedText, in catalogs: [Catalog]) -> String {
        guard let catalog = catalogs.first(where: { $0.keys.contains(text.key) }) else {
            return String(format: text.key, arguments: text.arguments.map(\.value))
        }
        return String(localized: text.localizationValue, table: catalog.table, bundle: catalog.bundle)
    }

    /// The text for a catalog key spelled out at run time, such as a
    /// command's `titleKey` or the clipboard's raw values, its placeholders
    /// filled from `arguments` in order. A placeholder left without an
    /// argument stays in the result as `%@` or `%lld`, for a caller that
    /// formats the text itself — and then an English plural reads as its
    /// "other" form, since the count is not known here.
    public static func string(
        forKey key: String, arguments: [LocalizedText.Argument] = [],
        file: StaticString = #fileID, line: UInt = #line
    ) -> String {
        let text = LocalizedText(key: key, arguments: arguments)
        let result = string(text, file: file, line: line)
        return text.restoringUnfilledPlaceholders(in: result)
    }

    private static let state = Mutex(State())

    private struct State {
        var catalogs: [Catalog] = (AppResources.current?.stringCatalogs ?? []).compactMap(Catalog.init(url:))
        var observer: (@Sendable (String, String, UInt) -> Void)?
    }

    /// A lock around a value: `Synchronization.Mutex` needs a deployment
    /// target this package's macOS platform line does not promise.
    private final class Mutex<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }
}

/// A localized string's catalog key and arguments, built from a literal the
/// way Xcode's extraction and TerminalCore's `String.LocalizationValue`
/// build them: each interpolated integer becomes `%lld`, anything else
/// `%@`, and a literal `%` is escaped as `%%`.
public nonisolated struct LocalizedText: ExpressibleByStringInterpolation, Sendable {
    public enum Argument: Sendable, Equatable {
        case string(String)
        case integer(Int64)

        var value: any CVarArg {
            switch self {
            case .string(let string): string
            case .integer(let integer): integer
            }
        }
    }

    public struct StringInterpolation: StringInterpolationProtocol, Sendable {
        fileprivate var segments: [Segment] = []

        public init(literalCapacity: Int, interpolationCount: Int) {
            segments.reserveCapacity(2 * interpolationCount + 1)
        }

        public mutating func appendLiteral(_ literal: String) {
            segments.append(.literal(literal))
        }

        public mutating func appendInterpolation(_ value: String) {
            segments.append(.argument(.string(value)))
        }

        public mutating func appendInterpolation<Value: BinaryInteger>(_ value: Value) {
            segments.append(.argument(.integer(Int64(value))))
        }

        public mutating func appendInterpolation<Value>(_ value: Value) {
            segments.append(.argument(.string(String(describing: value))))
        }
    }

    fileprivate enum Segment: Sendable {
        case literal(String)
        case argument(Argument)
        /// A placeholder the caller left for itself: `string(forKey:)`.
        case unfilled(Argument)
    }

    private let segments: [Segment]

    public init(stringLiteral value: String) {
        segments = [.literal(value)]
    }

    public init(stringInterpolation: StringInterpolation) {
        segments = stringInterpolation.segments
    }

    /// The text whose catalog key is `key` verbatim — placeholders and `%%`
    /// as the catalog spells them — filled from `arguments` in order.
    init(key: String, arguments: [LocalizedText.Argument]) {
        var segments: [Segment] = []
        var literal = ""
        var remaining = arguments[...]
        var rest = key[...]
        while let percent = rest.firstIndex(of: "%") {
            literal += rest[..<percent]
            let after = rest[percent...].dropFirst()
            if after.hasPrefix("%") {
                literal += "%"
                rest = after.dropFirst()
            } else if after.hasPrefix("@") || after.hasPrefix("lld") {
                if !literal.isEmpty { segments.append(.literal(literal)) }
                literal = ""
                let isInteger = after.hasPrefix("lld")
                if let argument = remaining.popFirst() {
                    segments.append(.argument(argument))
                } else {
                    segments.append(.unfilled(isInteger ? .integer(Self.unfilledInteger) : .string("%@")))
                }
                rest = after.dropFirst(isInteger ? 3 : 1)
            } else {
                literal += "%"
                rest = after
            }
        }
        literal += rest
        if !literal.isEmpty { segments.append(.literal(literal)) }
        self.segments = segments
    }

    /// The catalog key.
    public var key: String {
        segments.map { segment in
            switch segment {
            case .literal(let text): text.replacingOccurrences(of: "%", with: "%%")
            case .argument(.string), .unfilled(.string): "%@"
            case .argument(.integer), .unfilled(.integer): "%lld"
            }
        }.joined()
    }

    public var arguments: [Argument] {
        segments.compactMap { segment in
            switch segment {
            case .literal: nil
            case .argument(let argument), .unfilled(let argument): argument
            }
        }
    }

    /// The same text as TerminalCore's lookup takes it.
    var localizationValue: String.LocalizationValue {
        var interpolation = String.LocalizationValue.StringInterpolation(
            literalCapacity: 0, interpolationCount: segments.count
        )
        for segment in segments {
            switch segment {
            case .literal(let text): interpolation.appendLiteral(text)
            case .argument(.string(let string)), .unfilled(.string(let string)): interpolation.appendInterpolation(string)
            case .argument(.integer(let integer)), .unfilled(.integer(let integer)): interpolation.appendInterpolation(integer)
            }
        }
        return String.LocalizationValue(stringInterpolation: interpolation)
    }

    /// The number an unfilled `%lld` is formatted with, then turned back
    /// into `%lld`: TerminalCore's lookup always formats, and with no
    /// argument at all a `%lld` would read whatever is on the stack. No
    /// translation writes this number itself.
    static let unfilledInteger = Int64.min

    /// `text` with the unfilled `%lld`s back as placeholders (an unfilled
    /// `%@` was formatted with itself).
    func restoringUnfilledPlaceholders(in text: String) -> String {
        let hasUnfilledInteger = segments.contains {
            if case .unfilled(.integer) = $0 { return true }
            return false
        }
        return hasUnfilledInteger ? text.replacingOccurrences(of: String(Self.unfilledInteger), with: "%lld") : text
    }
}
