//
//  AppSettings.swift
//  TerminalLinux
//
//  Ported from terminal/AppSettings.swift (`AppSettings`, `ToolbarVisibility`,
//  `TOML`), the `AppTheme` enum and theme name lists in terminal/Theme.swift,
//  and `TerminalCursorShape` in terminal/TerminalCursorSettings.swift at
//  c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation

/// Light/dark override; `system` follows the desktop's preference.
public nonisolated enum AppTheme: String, CaseIterable, Sendable {
    case system
    case light
    case dark
}

/// Whether the repository toolbar under the panes follows project context
/// (`auto`: only in a Git repository), always shows, or stays hidden.
public nonisolated enum ToolbarVisibility: String, CaseIterable, Sendable {
    case auto
    case always
    case hide
}

/// The cursor shown until a program picks its own with DECSCUSR.
public nonisolated enum TerminalCursorShape: String, CaseIterable, Sendable {
    case block
    case bar
    case underline
}

/// The app's language, as macOS's Settings offers it: the system's, or one
/// the String Catalogs translate into. The raw values are the codes macOS
/// keeps in `AppleLanguages` and the catalogs are keyed by.
public nonisolated enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case japanese = "ja"

    /// The code lookups should prefer; nil follows the environment.
    public var code: String? { self == .system ? nil : rawValue }

    /// The language's own name, as macOS's picker shows it so the choice
    /// stays readable whatever language the app is in now; nil for the
    /// system's, whose title is translated.
    public var autonym: String? {
        switch self {
        case .system: nil
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .japanese: "日本語"
        }
    }

    /// The language a saved identifier names, as macOS's `from(identifier:)`
    /// reads one: `zh-Hans`, `zh-CN` and `zh-SG` are Simplified Chinese,
    /// any `ja` and `en` region its language; anything else none.
    public init?(identifier: String) {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-")
        if normalized == "zh-Hans" || normalized.hasPrefix("zh-Hans-") || normalized.hasPrefix("zh-CN")
            || normalized.hasPrefix("zh-SG") {
            self = .simplifiedChinese
        } else if normalized == "ja" || normalized.hasPrefix("ja-") {
            self = .japanese
        } else if normalized == "en" || normalized.hasPrefix("en-") {
            self = .english
        } else {
            return nil
        }
    }

    /// The `AppleLanguages` entry's language: its first identifier, which
    /// is the one macOS reads. A bare string, as a hand-written file might
    /// have it, reads the same. Anything else is the system's.
    init(saved value: TOML.Value?) {
        let first: String? = switch value {
        case .strings(let identifiers): identifiers.first
        case .string(let identifier): identifier
        case .number, .bool, nil: nil
        }
        self = first.flatMap(AppLanguage.init(identifier:)) ?? .system
    }
}

/// The colour themes Settings offers: Terminal's two defaults plus the
/// catalog themes both macOS backends render, 30 per appearance. The names
/// are the settings file's values, so a config written on a Mac selects the
/// same theme here; whether the Linux app can draw one yet is the theme
/// package's business, which falls back to the default without
/// rewriting the setting.
public nonisolated enum ThemeNames {
    public static let defaultDark = "Default Dark"
    public static let defaultLight = "Default Light"

    /// Terminal's default first, then the catalog's, in the macOS picker's
    /// order.
    public static let dark = [defaultDark] + [
        "Adwaita Dark", "Afterglow", "Atom One Dark", "Ayu", "Ayu Mirage", "Catppuccin Frappe",
        "Catppuccin Macchiato", "Catppuccin Mocha", "Dark+", "Dracula", "Everforest Dark Hard",
        "Flexoki Dark", "GitHub Dark", "GitHub Dark Dimmed", "Gruvbox Dark", "Gruvbox Material",
        "iTerm2 Solarized Dark", "Kanagawa Dragon", "Kanagawa Wave", "Material Dark", "Monokai Pro",
        "Night Owl", "Nord", "Nvim Dark", "Rose Pine", "Rose Pine Moon", "TokyoNight",
        "TokyoNight Storm", "Vesper",
    ]

    public static let light = [defaultLight] + [
        "Adwaita", "Alabaster", "Apple System Colors Light", "Atom One Light", "Ayu Light",
        "Bluloco Light", "Catppuccin Latte", "Dawnfox", "Dayfox", "Everforest Light Med",
        "Flexoki Light", "GitHub", "GitHub Light High Contrast", "GitLab Light", "Gruvbox Light",
        "Gruvbox Material Light", "Iceberg Light", "iTerm2 Solarized Light", "Kanagawa Lotus",
        "Light Owl", "Material", "Modus Operandi", "Monokai Pro Light", "Nord Light", "Nvim Light",
        "One Half Light", "Rose Pine Dawn", "TokyoNight Day", "Tomorrow",
    ]

    public static func isCommonTheme(named name: String, dark isDark: Bool) -> Bool {
        (isDark ? dark : light).contains(name)
    }
}

/// User settings, kept in `AppPaths.settingsFile` —
/// `~/.config/terminal/config.toml`, the macOS app's file, in its format, so
/// one file can be shared between the two.
///
/// Every change writes the file at once, as on macOS. Views observe the
/// published properties; the app re-themes and re-fonts live panes from
/// them.
///
/// The file is rewritten from these properties, also as on macOS, so
/// comments and blank lines are not kept, and a key this model knows is
/// written in the encoder's dotted form wherever it was. Unlike macOS, keys
/// this model does not know — a newer build's settings, on either platform —
/// are kept verbatim after the known ones, under the `[table]` headers they
/// were written under (`TOML.unknownEntries`). Settings that mean nothing on
/// Linux are still read and written back unchanged, so sharing the file with
/// a Mac loses none of them: `macosOptionAsAlt`, `terminalBackend`
/// (libghostty) and `denyProtectedFolders` (macOS privacy prompts).
///
/// The app language is here too, under the key macOS keeps it under in its
/// defaults, `AppleLanguages`, as the same one-entry array (`["ja"]`; absent
/// for the system's): Linux has no defaults domain, and this is the file the
/// app reads before anything else at launch (`savedLanguage(paths:)`). A Mac
/// sharing the file ignores the key, and drops it when it rewrites the file.
public final class AppSettings: nonisolated ObservableObject {
    public static let defaultFontSize: Double = 13
    public static let fontSizeRange: ClosedRange<Double> = 8...32
    public static let defaultSidebarFontSize: Double = 13
    /// Wider at the top than the sidebars were first designed for, so
    /// zooming keeps giving something back; both sidebars can be resized, so
    /// the text has somewhere to go.
    public static let sidebarFontSizeRange: ClosedRange<Double> = 9...24
    public static let defaultToolbarVisibility = ToolbarVisibility.hide
    /// `terminal.backend` values the macOS app accepts. Anything else reads
    /// as the fallback, which is never written.
    public static let terminalBackends = ["libghostty", "alacritty"]
    public static let fallbackTerminalBackend = "alacritty"

    /// Every key the model reads, the legacy `font-thicken` included. Only
    /// these are dropped from the file when it is rewritten; see
    /// `encoded()`.
    static let knownKeys: Set<String> = [
        "theme", "theme-dark", "theme-light", "font-family", "font-size", "sidebar.font-size",
        "toolbar.visibility", "terminal.font-thicken", "font-thicken", "terminal.cursor-shape",
        "terminal.cursor-blinking", "terminal.macos-option-as-alt", "terminal.paste-protection",
        "editor.wrap-lines", "editor.compare-line-blame", "terminal.restore-history", "ai.enabled",
        "agents.remote-discovery", "agents.resume-on-restore", "terminal.backend",
        "privacy.deny-protected-folders", "AppleLanguages",
    ]

    /// Larger files are not read, and count as unreadable: a hand-written
    /// settings file is a few hundred bytes.
    public static let maximumFileSize = 1024 * 1024

    public let fileURL: URL
    /// Why the file could not be read, when it exists but could not be.
    /// Defaults are used and nothing is written until a setting changes, so a
    /// file the app cannot read is never replaced unasked; the first change
    /// moves it to `movedAsideFile` before writing.
    public private(set) var loadError: (any Error)?
    /// Where the unreadable file was moved, `config.toml.unreadable` beside
    /// it, once a change has been saved; the app may tell the user.
    public private(set) var movedAsideFile: URL?
    /// The last write's failure, nil once a write succeeds.
    public private(set) var lastSaveError: (any Error)?
    /// The file's entries for keys this model does not know, written back
    /// after its own; see `TOML.unknownEntries`.
    private let unknownEntries: String

    /// The language this process launched in, read with the rest at
    /// `init`, which follows the launch's own read (`savedLanguage`):
    /// `language` differing from it is a choice that waits for a relaunch.
    public let activeLanguage: AppLanguage
    /// The language chosen in Settings, which the next launch applies.
    @Published public var language: AppLanguage { didSet { save() } }
    /// Light/dark override.
    @Published public var theme: AppTheme { didSet { save() } }
    /// Colour theme names, one per appearance; see `ThemeNames`.
    @Published public var themeDark: String { didSet { save() } }
    @Published public var themeLight: String { didSet { save() } }
    /// Terminal font family; empty means the app's default font.
    @Published public var fontFamily: String { didSet { save() } }
    @Published public var fontSize: Double { didSet { save() } }
    /// Base text size of both sidebars.
    @Published public var sidebarFontSize: Double { didSet { save() } }
    /// The repository toolbar under the panes: `toolbar.visibility`.
    @Published public var toolbarVisibility: ToolbarVisibility { didSet { save() } }
    /// Slightly heavier glyph strokes. `terminal.font-thicken`.
    @Published public var fontThicken: Bool { didSet { save() } }
    @Published public var cursorShape: TerminalCursorShape { didSet { save() } }
    /// Whether the default cursor blinks; a program's own DECSCUSR choice
    /// carries its own.
    @Published public var cursorBlinking: Bool { didSet { save() } }
    /// macOS only (Option as Meta); read and kept, not acted on.
    @Published public var macosOptionAsAlt: Bool { didSet { save() } }
    /// Soft-wrap editor lines.
    @Published public var wrapLines: Bool { didSet { save() } }
    /// Blame on the cursor's line in a comparison.
    @Published public var compareLineBlame: Bool { didSet { save() } }
    /// Ask before pasting text that could run a command by itself. Off by
    /// default: a paste is the user's own act. OSC 52 reads are asked about
    /// regardless.
    @Published public var pasteProtection: Bool { didSet { save() } }
    /// Replay each terminal's scrollback after a relaunch. Off by default:
    /// opt in, since it writes terminal output to disk.
    @Published public var restoreTerminalHistory: Bool { didSet { save() } }
    /// Agent integrations are installed. Changed only through
    /// `recordAIEnabled(_:)`, after the installers (`AgentModel`) succeed,
    /// so the setting never claims an install that did not happen.
    @Published public private(set) var aiEnabled: Bool { didSet { save() } }
    @Published public var remoteAgentDiscovery: Bool { didSet { save() } }
    @Published public var resumeAgentsOnRestore: Bool { didSet { save() } }
    /// macOS privacy prompts; read and kept, not acted on.
    @Published public var denyProtectedFolders: Bool { didSet { save() } }
    /// The macOS emulator choice; read and kept, not acted on — Linux has
    /// only the Alacritty core.
    @Published public var terminalBackend: String { didSet { save() } }

    /// Loads `fileURL`, or the defaults when it is missing — and then writes
    /// them, as macOS does on first launch.
    public init(fileURL: URL) {
        self.fileURL = fileURL
        let table: [String: TOML.Value]
        var isMissing = false
        do {
            // Bounded, and never from a FIFO or device: see
            // `PrivateFile.readRegularFile`.
            let data = try PrivateFile.readRegularFile(at: fileURL, maximumSize: Self.maximumFileSize)
            guard let text = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            table = TOML.parse(text)
            unknownEntries = TOML.unknownEntries(in: text, known: Self.knownKeys)
        } catch {
            isMissing = (error as? POSIXError)?.code == .ENOENT
            if !isMissing { loadError = error }
            table = [:]
            unknownEntries = ""
        }

        let savedLanguage = AppLanguage(saved: table["AppleLanguages"])
        language = savedLanguage
        activeLanguage = savedLanguage
        theme = table["theme"]?.string.flatMap(AppTheme.init(rawValue:)) ?? .system
        themeDark = Self.knownTheme(table["theme-dark"]?.string, dark: true)
        themeLight = Self.knownTheme(table["theme-light"]?.string, dark: false)
        fontFamily = table["font-family"]?.string ?? ""
        // Out of range is the default, not the nearest bound: a hand-edited
        // 200 is more likely a typo than a wish for 32.
        let size = table["font-size"]?.double ?? Self.defaultFontSize
        fontSize = Self.fontSizeRange.contains(size) ? size : Self.defaultFontSize
        let sidebarSize = table["sidebar.font-size"]?.double ?? Self.defaultSidebarFontSize
        sidebarFontSize = Self.sidebarFontSizeRange.contains(sidebarSize) ? sidebarSize : Self.defaultSidebarFontSize
        toolbarVisibility = ToolbarVisibility(rawValue: table["toolbar.visibility"]?.string ?? "")
            ?? Self.defaultToolbarVisibility
        // `font-thicken` is where releases before the `terminal.` prefix
        // kept it.
        fontThicken = table["terminal.font-thicken"]?.bool ?? table["font-thicken"]?.bool ?? false
        cursorShape = TerminalCursorShape(rawValue: table["terminal.cursor-shape"]?.string ?? "") ?? .block
        cursorBlinking = table["terminal.cursor-blinking"]?.bool ?? true
        macosOptionAsAlt = table["terminal.macos-option-as-alt"]?.bool ?? false
        pasteProtection = table["terminal.paste-protection"]?.bool ?? false
        wrapLines = table["editor.wrap-lines"]?.bool ?? false
        compareLineBlame = table["editor.compare-line-blame"]?.bool ?? true
        restoreTerminalHistory = table["terminal.restore-history"]?.bool ?? false
        aiEnabled = table["ai.enabled"]?.bool ?? false
        remoteAgentDiscovery = table["agents.remote-discovery"]?.bool ?? true
        resumeAgentsOnRestore = table["agents.resume-on-restore"]?.bool ?? true
        terminalBackend = table["terminal.backend"]?.string.flatMap {
            Self.terminalBackends.contains($0) ? $0 : nil
        } ?? Self.fallbackTerminalBackend
        denyProtectedFolders = table["privacy.deny-protected-folders"]?.bool ?? false

        if isMissing { save() }
    }

    public convenience init(paths: AppPaths) {
        self.init(fileURL: paths.settingsFile)
    }

    /// Whether the language chosen in Settings waits for a relaunch.
    public var languageRequiresRelaunch: Bool { language != activeLanguage }

    /// The language the settings file at `paths` chooses, read without
    /// making a model — which would write the defaults to a missing file —
    /// for the launch to apply before any text is looked up. The system's
    /// when the file is missing or unreadable.
    public static func savedLanguage(paths: AppPaths) -> AppLanguage {
        guard let data = try? PrivateFile.readRegularFile(at: paths.settingsFile, maximumSize: maximumFileSize),
              let text = String(data: data, encoding: .utf8)
        else { return .system }
        return AppLanguage(saved: TOML.parse(text)["AppleLanguages"])
    }

    /// A saved theme name, or the default when it is absent or not one
    /// Settings offers for that appearance, so the picker never shows an
    /// empty selection.
    private static func knownTheme(_ name: String?, dark: Bool) -> String {
        guard let name, ThemeNames.isCommonTheme(named: name, dark: dark) else {
            return dark ? ThemeNames.defaultDark : ThemeNames.defaultLight
        }
        return name
    }

    // MARK: - Font size

    /// Steps the terminal font size by whole points within `fontSizeRange`.
    /// Steps from the rounded size, so a hand-edited fractional size still
    /// moves a full point and lands on the whole sizes the slider offers.
    public func adjustFontSize(by points: Double) {
        fontSize = Self.stepped(fontSize, by: points, within: Self.fontSizeRange)
    }

    public func resetFontSize() {
        fontSize = Self.defaultFontSize
    }

    /// Whether `adjustFontSize(by:)` would change the size: false at the
    /// limit it steps toward. What the zoom commands' hooks are enabled by,
    /// so a key with nothing to do reaches the shell.
    public func canAdjustFontSize(by points: Double) -> Bool {
        Self.stepped(fontSize, by: points, within: Self.fontSizeRange) != fontSize
    }

    public var canResetFontSize: Bool { fontSize != Self.defaultFontSize }

    /// The sidebar size, stepped the same way. A separate setting: zooming
    /// the sidebars should not resize the terminals beside them.
    public func adjustSidebarFontSize(by points: Double) {
        sidebarFontSize = Self.stepped(sidebarFontSize, by: points, within: Self.sidebarFontSizeRange)
    }

    public func resetSidebarFontSize() {
        sidebarFontSize = Self.defaultSidebarFontSize
    }

    public func canAdjustSidebarFontSize(by points: Double) -> Bool {
        Self.stepped(sidebarFontSize, by: points, within: Self.sidebarFontSizeRange) != sidebarFontSize
    }

    public var canResetSidebarFontSize: Bool { sidebarFontSize != Self.defaultSidebarFontSize }

    private static func stepped(_ size: Double, by points: Double, within range: ClosedRange<Double>) -> Double {
        min(max(size.rounded() + points, range.lowerBound), range.upperBound)
    }

    public func resetFont() {
        fontFamily = ""
        fontSize = Self.defaultFontSize
        sidebarFontSize = Self.defaultSidebarFontSize
        fontThicken = false
    }

    /// Everything back to its default except `aiEnabled`: turning that off
    /// means uninstalling the integrations, which macOS does here; on Linux
    /// the installers are outside the model, and the settings window's
    /// Reset to Defaults runs them.
    public func resetToDefaults() {
        resetFont()
        language = .system
        theme = .system
        themeDark = ThemeNames.defaultDark
        themeLight = ThemeNames.defaultLight
        toolbarVisibility = Self.defaultToolbarVisibility
        cursorShape = .block
        cursorBlinking = true
        macosOptionAsAlt = false
        pasteProtection = false
        wrapLines = false
        compareLineBlame = true
        restoreTerminalHistory = false
        remoteAgentDiscovery = true
        resumeAgentsOnRestore = true
        terminalBackend = Self.fallbackTerminalBackend
        denyProtectedFolders = false
    }

    /// Records that the agent integrations were installed or removed. Call it
    /// only once that has succeeded.
    public func recordAIEnabled(_ enabled: Bool) {
        aiEnabled = enabled
    }

    // MARK: - The file

    /// The file's text: only what differs from the defaults, except the font
    /// size, which is always written — the macOS encoder's output, line for
    /// line and in its order — then the entries for unknown keys.
    func encoded() -> String {
        var lines: [String] = []
        if theme != .system { lines.append("theme = \(TOML.quote(theme.rawValue))") }
        // Top-level like `theme`: the colour theme drives the whole window,
        // not just the terminal.
        if themeDark != ThemeNames.defaultDark { lines.append("theme-dark = \(TOML.quote(themeDark))") }
        if themeLight != ThemeNames.defaultLight { lines.append("theme-light = \(TOML.quote(themeLight))") }
        if !fontFamily.isEmpty { lines.append("font-family = \(TOML.quote(fontFamily))") }
        lines.append("font-size = \(TOML.number(fontSize))")
        if sidebarFontSize != Self.defaultSidebarFontSize {
            lines.append("sidebar.font-size = \(TOML.number(sidebarFontSize))")
        }
        if toolbarVisibility != Self.defaultToolbarVisibility {
            lines.append("toolbar.visibility = \(TOML.quote(toolbarVisibility.rawValue))")
        }
        if fontThicken { lines.append("terminal.font-thicken = true") }
        if cursorShape != .block { lines.append("terminal.cursor-shape = \(TOML.quote(cursorShape.rawValue))") }
        if !cursorBlinking { lines.append("terminal.cursor-blinking = false") }
        if macosOptionAsAlt { lines.append("terminal.macos-option-as-alt = true") }
        if pasteProtection { lines.append("terminal.paste-protection = true") }
        if wrapLines { lines.append("editor.wrap-lines = true") }
        if !compareLineBlame { lines.append("editor.compare-line-blame = false") }
        if restoreTerminalHistory { lines.append("terminal.restore-history = true") }
        if aiEnabled { lines.append("ai.enabled = true") }
        if !remoteAgentDiscovery { lines.append("agents.remote-discovery = false") }
        if !resumeAgentsOnRestore { lines.append("agents.resume-on-restore = false") }
        if terminalBackend != Self.fallbackTerminalBackend {
            lines.append("terminal.backend = \(TOML.quote(terminalBackend))")
        }
        if denyProtectedFolders { lines.append("privacy.deny-protected-folders = true") }
        // Last: macOS's encoder never writes it, so nothing of its order to
        // keep.
        if let code = language.code { lines.append("AppleLanguages = [\(TOML.quote(code))]") }
        // Known keys first: they are top-level dotted keys, which a
        // `[table]` header among the unknown entries would otherwise claim.
        return lines.joined(separator: "\n") + "\n" + unknownEntries
    }

    /// Writes the file atomically. A symlinked file — a dotfiles checkout —
    /// is written through the link rather than replaced by a regular file,
    /// which macOS's atomic write would do. A file that could not be read
    /// is moved aside first, once; while it cannot be, nothing is written.
    private func save() {
        let target = fileURL.resolvingSymlinksInPath()
        do {
            if loadError != nil, movedAsideFile == nil, FileManager.default.fileExists(atPath: target.path) {
                let aside = URL(fileURLWithPath: target.path + ".unreadable")
                // Renamed, whatever it is; a directory already aside is
                // refused rather than deleted with its contents.
                try PrivateFile.moveAside(target, to: aside, maximumSize: Self.maximumFileSize)
                movedAsideFile = aside
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try encoded().write(to: target, atomically: true, encoding: .utf8)
            lastSaveError = nil
        } catch {
            lastSaveError = error
        }
    }
}

/// The TOML the settings file uses, and no more: flat and dotted keys
/// (`font-size = 15`, `terminal.restore-history = true`), string, number and
/// boolean values, and `#` comments. `[table]` headers are accepted and
/// flattened to `table.key`, the dotted form.
///
/// The macOS parser's reading of every line it understands, but it works
/// line by line, so the body of a multi-line string or array — a note
/// holding `font-size = 8` — sets settings there, and its rewrite truncates
/// such a value. That is a bug upstream. Here a value is one statement,
/// however many lines it spans (`statements(in:)`), so an unknown key's
/// value of any shape survives a rewrite whole, and `'literal'` and
/// multi-line strings read as TOML says.
public nonisolated enum TOML {
    public enum Value: Equatable, Sendable {
        case string(String)
        case number(Double)
        case bool(Bool)
        /// An array of strings and nothing else, `["ja"]`: what
        /// `AppleLanguages` holds. Any other array is not a value this model
        /// reads.
        case strings([String])

        public var string: String? {
            if case .string(let value) = self { return value }
            return nil
        }

        public var double: Double? {
            if case .number(let value) = self { return value }
            return nil
        }

        public var bool: Bool? {
            if case .bool(let value) = self { return value }
            return nil
        }
    }

    /// Every key the text sets, dotted. A statement that does not parse is
    /// skipped — but a value that runs over several lines is one statement,
    /// so nothing in the body of a multi-line string or array is ever read
    /// as an assignment of its own.
    public static func parse(_ text: String) -> [String: Value] {
        var table = ""
        var result: [String: Value] = [:]
        for statement in statements(in: text) {
            switch statement.kind {
            case .header:
                table = statement.name
            case .entry:
                guard statement.isComplete, !statement.name.isEmpty,
                      let value = parseValue(statement.value.trimmingCharacters(in: .whitespaces))
                else { continue }
                result[table.isEmpty ? statement.name : "\(table).\(statement.name)"] = value
            }
        }
        return result
    }

    /// The entries of `text` that set keys outside `known`, verbatim, under
    /// the `[table]` headers they were written under, ending in a newline;
    /// empty when there are none. What a rewrite keeps so that a newer
    /// build's settings — whatever their value syntax — survive this one.
    ///
    /// Keys are matched as `parse` reads them, the table prefixed. Comments
    /// and blank lines between entries go, as macOS drops them; so do
    /// entries setting a known key, which the encoder writes itself, a
    /// header left with nothing under it, and a value whose string or
    /// bracket never closes, which no parser would accept. A value over
    /// several lines is kept whole, comments inside it included.
    ///
    /// An entry under a table the known keys live in (`[terminal]`) is
    /// written as a dotted key instead (`terminal.x = …`), its value still
    /// verbatim: the encoder defines those tables with dotted keys at the
    /// top level, and TOML forbids a `[table]` header for a table dotted
    /// keys already defined.
    public static func unknownEntries(in text: String, known: Set<String>) -> String {
        let knownTables = Set(known.flatMap { key -> [String] in
            let parts = key.split(separator: ".")
            return (1..<max(parts.count, 1)).map { parts[..<$0].joined(separator: ".") }
        })
        var topLevel: [String] = []
        var tables: [(header: String, lines: [String])] = []
        var table = ""
        var isDotted = false
        for statement in statements(in: text) {
            switch statement.kind {
            case .header:
                table = statement.name
                isDotted = knownTables.contains(table)
                if !isDotted { tables.append((statement.text, [])) }
            case .entry:
                let key = table.isEmpty ? statement.name : "\(table).\(statement.name)"
                guard statement.isComplete, !known.contains(key) else { continue }
                if table.isEmpty {
                    topLevel.append(statement.text)
                } else if isDotted {
                    topLevel.append("\(table).\(statement.key) =\(statement.value)")
                } else {
                    tables[tables.count - 1].lines.append(statement.text)
                }
            }
        }
        let kept = topLevel + tables.filter { !$0.lines.isEmpty }.flatMap { [$0.header] + $0.lines }
        return kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
    }

    // MARK: - Statements

    /// One statement of a TOML document as written.
    struct Statement {
        enum Kind {
            /// A `[table]` or `[[array]]` header.
            case header
            /// `key = value`; the value may run over several lines.
            case entry
        }

        var kind: Kind
        /// A header's table, or an entry's key, dotted, with the quotes of
        /// a simple quoted part removed. An array of tables keeps one pair
        /// of brackets (`[servers]`), so its keys never match a known one.
        var name: String
        /// An entry's key exactly as written.
        var key: String
        /// An entry's text after its `=`, trailing comment included.
        var value: String
        /// The whole statement, verbatim.
        var text: String
        /// False when a string or bracket the value opened never closes.
        var isComplete: Bool
    }

    /// The statements of `text`, in order: comments and blank lines between
    /// them skipped, and a line that is neither a header nor an assignment
    /// dropped. A value ends at the first newline outside any string,
    /// array or inline table (https://toml.io/en/v1.0.0): a multi-line
    /// string runs to its closing `"""` or `'''`, an array to its `]`.
    static func statements(in text: String) -> [Statement] {
        let scalars = Array(text.unicodeScalars)
        func slice(_ range: Range<Int>) -> String {
            String(String.UnicodeScalarView(scalars[range]))
        }
        func lineEnd(from start: Int) -> Int {
            var cursor = start
            while cursor < scalars.count, scalars[cursor] != "\n" { cursor += 1 }
            return cursor
        }
        // `\r` too, so a file with CRLF line ends reads the same.
        let spacing = CharacterSet(charactersIn: " \t\r")

        var statements: [Statement] = []
        var index = 0
        while index < scalars.count {
            switch scalars[index] {
            case " ", "\t", "\r", "\n":
                index += 1
                continue
            case "#":
                index = lineEnd(from: index)
                continue
            case "[":
                let end = lineEnd(from: index)
                let line = slice(index..<end).trimmingCharacters(in: spacing)
                index = end
                let isArray = line.hasPrefix("[[")
                guard let close = line.range(of: isArray ? "]]" : "]") else { continue }
                let inner = line[line.index(line.startIndex, offsetBy: isArray ? 2 : 1)..<close.lowerBound]
                let name = dottedKey(String(inner))
                statements.append(Statement(
                    kind: .header, name: isArray ? "[\(name)]" : name, key: "", value: "", text: line,
                    isComplete: true
                ))
                continue
            default:
                break
            }
            // A key runs to the first `=` outside its quotes, on its line.
            let start = index
            var cursor = index
            var quote: Unicode.Scalar?
            while cursor < scalars.count, scalars[cursor] != "\n" {
                let scalar = scalars[cursor]
                if let open = quote {
                    if scalar == open { quote = nil }
                } else if scalar == "\"" || scalar == "'" {
                    quote = scalar
                } else if scalar == "=" {
                    break
                }
                cursor += 1
            }
            guard cursor < scalars.count, scalars[cursor] == "=" else {
                index = lineEnd(from: index)
                continue
            }
            let key = slice(start..<cursor).trimmingCharacters(in: spacing)
            let (end, isComplete) = valueEnd(in: scalars, from: cursor + 1)
            let text = slice(start..<end).trimmingCharacters(in: spacing)
            let value = slice((cursor + 1)..<end).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            statements.append(Statement(
                kind: .entry, name: dottedKey(key), key: key, value: value, text: text, isComplete: isComplete
            ))
            index = end
        }
        return statements
    }

    /// Where the value starting at `start` ends — at the newline after it,
    /// outside every string and bracket — and whether all of them closed.
    /// An unclosed one-line string ends its statement at the end of its
    /// line; an unclosed multi-line string or bracket runs to the end of
    /// the text, as it would for any parser.
    private static func valueEnd(in scalars: [Unicode.Scalar], from start: Int) -> (end: Int, isComplete: Bool) {
        var cursor = start
        var depth = 0
        while cursor < scalars.count {
            switch scalars[cursor] {
            case "\n":
                if depth == 0 { return (cursor, true) }
                cursor += 1
            case "#":
                while cursor < scalars.count, scalars[cursor] != "\n" { cursor += 1 }
            case "\"", "'":
                let string = stringEnd(in: scalars, at: cursor)
                guard string.isClosed else { return (string.end, false) }
                cursor = string.end
            case "[", "{":
                depth += 1
                cursor += 1
            case "]", "}":
                depth = max(depth - 1, 0)
                cursor += 1
            default:
                cursor += 1
            }
        }
        return (scalars.count, depth == 0)
    }

    /// Where the string whose opening quote is at `index` ends: just after
    /// its closing quote, or — unclosed — at the end of its line for a
    /// one-line string and the end of the text for a multi-line one. Basic
    /// strings (`"`) have backslash escapes; literal ones (`'`) do not.
    private static func stringEnd(in scalars: [Unicode.Scalar], at index: Int) -> (end: Int, isClosed: Bool) {
        let quote = scalars[index]
        let escapes = quote == "\""
        let isMultiLine = index + 2 < scalars.count && scalars[index + 1] == quote && scalars[index + 2] == quote
        var cursor = index + (isMultiLine ? 3 : 1)
        while cursor < scalars.count {
            let scalar = scalars[cursor]
            if scalar == "\n", !isMultiLine { return (cursor, false) }
            if escapes, scalar == "\\" {
                // An escaped quote or backslash is content. A one-line
                // string cannot escape its newline.
                if !isMultiLine, cursor + 1 < scalars.count, scalars[cursor + 1] == "\n" {
                    return (cursor + 1, false)
                }
                cursor += 2
                continue
            }
            guard scalar == quote else {
                cursor += 1
                continue
            }
            guard isMultiLine else { return (cursor + 1, true) }
            guard cursor + 2 < scalars.count, scalars[cursor + 1] == quote, scalars[cursor + 2] == quote else {
                cursor += 1
                continue
            }
            // Up to two more quotes are content: `"""a""""` is `a"`.
            var end = cursor + 3
            while end < scalars.count, end < cursor + 5, scalars[end] == quote { end += 1 }
            return (end, true)
        }
        return (min(cursor, scalars.count), false)
    }

    /// `key` as `parse` matches it: dotted, each part trimmed, and a quoted
    /// part without escapes or dots unquoted, as `"font-size"` names the
    /// same key as `font-size`.
    private static func dottedKey(_ key: String) -> String {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for character in key {
            if let open = quote {
                if character == open { quote = nil }
                current.append(character)
            } else if character == "\"" || character == "'" {
                quote = character
                current.append(character)
            } else if character == "." {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        return parts.map { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 2, let first = trimmed.first, first == "\"" || first == "'",
                  trimmed.last == first else { return trimmed }
            let inner = trimmed.dropFirst().dropLast()
            return inner.contains("\\") || inner.contains(".") ? trimmed : String(inner)
        }.joined(separator: ".")
    }

    // MARK: - Values

    private static func parseValue(_ raw: String) -> Value? {
        if raw.hasPrefix("[") { return stringArray(raw).map(Value.strings) }
        if raw.hasPrefix("\"\"\"") || raw.hasPrefix("'''") {
            return multiLineString(raw).map(Value.string)
        }
        if raw.hasPrefix("'") {
            let body = raw.dropFirst()
            return body.firstIndex(of: "'").map { .string(String(body[..<$0])) }
        }
        if raw.hasPrefix("\"") {
            var output = ""
            var escaped = false
            for character in raw.dropFirst() {
                if escaped {
                    switch character {
                    case "n": output.append("\n")
                    case "t": output.append("\t")
                    default: output.append(character)
                    }
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    return .string(output)
                } else {
                    output.append(character)
                }
            }
            return nil
        }
        // Unquoted: strip a trailing comment, then try boolean and number.
        let bare = raw.split(separator: "#", maxSplits: 1).first.map {
            $0.trimmingCharacters(in: .whitespaces)
        } ?? ""
        switch bare {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return Double(bare).map(Value.number)
        }
    }

    /// The strings of a one-level array of one-line strings — `["a", 'b',]`,
    /// over several lines and with comments if need be — or nil for any
    /// other array: one holding a number, a table or another array.
    private static func stringArray(_ raw: String) -> [String]? {
        let scalars = Array(raw.unicodeScalars)
        var strings: [String] = []
        var index = 1
        var expectsValue = true
        while index < scalars.count {
            switch scalars[index] {
            case " ", "\t", "\r", "\n":
                index += 1
            case "#":
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            case ",":
                // A comma separates two values; two in a row is no array.
                guard !expectsValue else { return nil }
                expectsValue = true
                index += 1
            case "]":
                return strings
            case "\"", "'":
                let isMultiLine = index + 2 < scalars.count && scalars[index + 1] == scalars[index]
                    && scalars[index + 2] == scalars[index]
                let end = stringEnd(in: scalars, at: index)
                guard expectsValue, !isMultiLine, end.isClosed,
                      case .string(let string)? = parseValue(String(String.UnicodeScalarView(scalars[index..<end.end])))
                else { return nil }
                strings.append(string)
                expectsValue = false
                index = end.end
            default:
                return nil
            }
        }
        return nil
    }

    /// The text of a multi-line string, `"""…"""` or `'''…'''`: a newline
    /// right after the opening quotes is dropped, as TOML says, and in the
    /// basic form a backslash ending a line joins it to the next line's
    /// first non-blank character. Escapes are read as in a one-line string.
    /// Nil when it never closes.
    private static func multiLineString(_ raw: String) -> String? {
        let delimiter: Character = raw.first ?? "\""
        let escapes = delimiter == "\""
        var characters = Array(raw.dropFirst(3))
        if characters.first?.isNewline == true { characters.removeFirst() }
        var output = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if escapes, character == "\\", index + 1 < characters.count {
                let next = characters[index + 1]
                switch next {
                case "n": output.append("\n")
                case "t": output.append("\t")
                case _ where next.isWhitespace:
                    // A line-ending backslash: skip to the next text.
                    var cursor = index + 1
                    while cursor < characters.count, characters[cursor].isWhitespace { cursor += 1 }
                    index = cursor
                    continue
                default: output.append(next)
                }
                index += 2
                continue
            }
            if character == delimiter, index + 2 < characters.count,
               characters[index + 1] == delimiter, characters[index + 2] == delimiter {
                // Up to two more delimiters belong to the content.
                var extra = 0
                while extra < 2, index + 3 + extra < characters.count, characters[index + 3 + extra] == delimiter {
                    extra += 1
                }
                return output + String(repeating: delimiter, count: extra)
            }
            output.append(character)
            index += 1
        }
        return nil
    }

    public static func quote(_ string: String) -> String {
        var output = "\""
        for character in string {
            switch character {
            case "\"", "\\": output.append("\\\(character)")
            case "\n": output.append("\\n")
            case "\t": output.append("\\t")
            default: output.append(character)
            }
        }
        return output + "\""
    }

    /// Whole numbers without a decimal point, as the macOS file has them.
    public static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
