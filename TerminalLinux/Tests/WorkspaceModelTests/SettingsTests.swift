//
//  SettingsTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import WorkspaceModel

/// The settings file, shared with the macOS app.
struct SettingsTests {
    /// Every setting away from its default, as the macOS encoder
    /// (`AppSettings.save()` in terminal/AppSettings.swift) writes it: only
    /// non-defaults, except `font-size`, always written; whole numbers
    /// without a point; in the encoder's order.
    static let macOSConfig = """
        theme = "dark"
        theme-dark = "Dracula"
        theme-light = "Nord Light"
        font-family = "JetBrains Mono \\"NL\\""
        font-size = 14.5
        sidebar.font-size = 15
        toolbar.visibility = "auto"
        terminal.font-thicken = true
        terminal.cursor-shape = "bar"
        terminal.cursor-blinking = false
        terminal.macos-option-as-alt = true
        terminal.paste-protection = true
        editor.wrap-lines = true
        editor.compare-line-blame = false
        terminal.restore-history = true
        ai.enabled = true
        agents.remote-discovery = false
        agents.resume-on-restore = false
        terminal.backend = "libghostty"
        privacy.deny-protected-folders = true

        """

    private func settings(_ temporary: TemporaryPaths, writing text: String? = nil) throws -> AppSettings {
        if let text {
            try FileManager.default.createDirectory(
                at: temporary.paths.configDirectory, withIntermediateDirectories: true
            )
            try text.write(to: temporary.paths.settingsFile, atomically: true, encoding: .utf8)
        }
        return AppSettings(paths: temporary.paths)
    }

    private func fileText(_ temporary: TemporaryPaths) throws -> String {
        try String(contentsOf: temporary.paths.settingsFile, encoding: .utf8)
    }

    @Test func aMacOSConfigLoadsAndIsWrittenBackByteForByte() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: Self.macOSConfig)

        #expect(settings.theme == .dark)
        #expect(settings.themeDark == "Dracula")
        #expect(settings.themeLight == "Nord Light")
        #expect(settings.fontFamily == #"JetBrains Mono "NL""#)
        #expect(settings.fontSize == 14.5)
        #expect(settings.sidebarFontSize == 15)
        #expect(settings.toolbarVisibility == .auto)
        #expect(settings.fontThicken)
        #expect(settings.cursorShape == .bar)
        #expect(!settings.cursorBlinking)
        #expect(settings.macosOptionAsAlt)
        #expect(settings.pasteProtection)
        #expect(settings.wrapLines)
        #expect(!settings.compareLineBlame)
        #expect(settings.restoreTerminalHistory)
        #expect(settings.aiEnabled)
        #expect(!settings.remoteAgentDiscovery)
        #expect(!settings.resumeAgentsOnRestore)
        #expect(settings.terminalBackend == "libghostty")
        #expect(settings.denyProtectedFolders)
        #expect(settings.loadError == nil)

        // Loading writes nothing; the next change writes it all back, the
        // settings Linux does not act on included.
        #expect(try fileText(temporary) == Self.macOSConfig)
        settings.fontSize = 14.5
        #expect(try fileText(temporary) == Self.macOSConfig)
        #expect(settings.lastSaveError == nil)
    }

    @Test func aMissingFileIsCreatedWithTheDefaults() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary)
        #expect(settings.theme == .system)
        #expect(settings.themeDark == ThemeNames.defaultDark)
        #expect(settings.themeLight == ThemeNames.defaultLight)
        #expect(settings.fontSize == 13)
        #expect(settings.cursorShape == .block)
        #expect(settings.cursorBlinking)
        #expect(settings.compareLineBlame)
        #expect(settings.remoteAgentDiscovery)
        #expect(settings.resumeAgentsOnRestore)
        #expect(!settings.restoreTerminalHistory)
        #expect(settings.terminalBackend == "alacritty")
        // As macOS does on first launch.
        #expect(try fileText(temporary) == "font-size = 13\n")
    }

    @Test func tablesAndCommentsReadButOnlyUnknownKeysAreKeptAsWritten() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: """
            # Shared with my Mac.
            font-size = 16 # bigger
            font-thicken = true
            future-setting = "kept"

            [terminal]
            cursor-shape = "underline"
            restore-history = true
            [editor]
            wrap-lines = true
            """)
        #expect(settings.fontSize == 16)
        #expect(settings.fontThicken, "the key before the terminal. prefix still reads")
        #expect(settings.cursorShape == .underline)
        #expect(settings.restoreTerminalHistory)
        #expect(settings.wrapLines)

        // The macOS encoder rewrites the file from what it knows: comments,
        // and tables holding only known keys, go, as they do on a Mac. The
        // unknown key stays.
        settings.pasteProtection = true
        #expect(try fileText(temporary) == """
            font-size = 16
            terminal.font-thicken = true
            terminal.cursor-shape = "underline"
            terminal.paste-protection = true
            editor.wrap-lines = true
            terminal.restore-history = true
            future-setting = "kept"

            """)
    }

    /// A newer build — on either platform — writes settings this one does
    /// not know, in any TOML syntax. Changing a setting here keeps them.
    @Test func aNewerBuildsSettingsSurviveAChange() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: """
            font-size = 14
            terminal.scrollback-lines = 20000
            editor.rulers = [80, 120]

            [keybindings]
            # Comments are dropped.
            copy = "cmd+c"
            paste = { key = "v", modifiers = ["cmd"] }
            [terminal]
            cursor-shape = "bar"
            bell = "visual"
            palette = [
              "#000000",
              "#ffffff",
            ]
            [editor]
            wrap-lines = true
            """)
        #expect(settings.cursorShape == .bar)
        settings.fontSize = 15
        let expected = """
            font-size = 15
            terminal.cursor-shape = "bar"
            editor.wrap-lines = true
            terminal.scrollback-lines = 20000
            editor.rulers = [80, 120]
            terminal.bell = "visual"
            terminal.palette = [
              "#000000",
              "#ffffff",
            ]
            [keybindings]
            copy = "cmd+c"
            paste = { key = "v", modifiers = ["cmd"] }

            """
        // The `[terminal]` table's unknown keys become dotted keys: TOML
        // forbids a `[terminal]` header after `terminal.cursor-shape`
        // defined the table.
        #expect(try fileText(temporary) == expected)
        // Both parsers read the rewritten file as they read the original.
        let table = TOML.parse(expected)
        #expect(table["terminal.cursor-shape"] == .string("bar"))
        #expect(table["terminal.bell"] == .string("visual"))
        #expect(table["keybindings.copy"] == .string("cmd+c"))
        // Written again, nothing doubles up.
        settings.fontSize = 15.5
        #expect(try fileText(temporary) == expected.replacingOccurrences(of: "font-size = 15\n", with: "font-size = 15.5\n"))
    }

    @Test func outOfRangeAndUnknownValuesFallBackToTheDefaults() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: """
            theme = "sepia"
            theme-dark = "Nord Light"
            theme-light = "No Such Theme"
            font-size = 99
            sidebar.font-size = 8
            toolbar.visibility = "sometimes"
            terminal.cursor-shape = "beam"
            terminal.backend = "metal"
            terminal.restore-history = "yes"
            """)
        #expect(settings.theme == .system)
        #expect(settings.themeDark == ThemeNames.defaultDark, "a light theme is not a dark one")
        #expect(settings.themeLight == ThemeNames.defaultLight)
        #expect(settings.fontSize == AppSettings.defaultFontSize)
        #expect(settings.sidebarFontSize == AppSettings.defaultSidebarFontSize)
        #expect(settings.toolbarVisibility == .hide)
        #expect(settings.cursorShape == .block)
        #expect(settings.terminalBackend == "alacritty")
        #expect(!settings.restoreTerminalHistory)

        settings.resetFont()
        #expect(try fileText(temporary) == "font-size = 13\n")
    }

    @Test func zoomStepsWholePointsWithinTheRange() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: "font-size = 12.6\nsidebar.font-size = 23.5\n")
        settings.adjustFontSize(by: 1)
        #expect(settings.fontSize == 14)
        settings.fontSize = 31.7
        settings.adjustFontSize(by: 1)
        #expect(settings.fontSize == 32)
        settings.fontSize = 8
        settings.adjustFontSize(by: -1)
        #expect(settings.fontSize == 8)
        settings.adjustSidebarFontSize(by: 1)
        #expect(settings.sidebarFontSize == 24)
        settings.resetFontSize()
        settings.resetSidebarFontSize()
        #expect(settings.fontSize == 13)
        #expect(settings.sidebarFontSize == 13)
    }

    @Test func resettingKeepsTheAgentInstallRecord() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: Self.macOSConfig)
        settings.resetToDefaults()
        #expect(try fileText(temporary) == "font-size = 13\nai.enabled = true\n")
        settings.recordAIEnabled(false)
        #expect(try fileText(temporary) == "font-size = 13\n")
    }

    @Test func anUnreadableFileIsNotReplacedUnasked() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        try FileManager.default.createDirectory(at: temporary.paths.configDirectory, withIntermediateDirectories: true)
        let bytes = Data([0x66, 0x6f, 0xff, 0xfe, 0x0a])
        try bytes.write(to: temporary.paths.settingsFile)
        let settings = AppSettings(paths: temporary.paths)
        #expect(settings.loadError != nil)
        #expect(settings.fontSize == 13)
        #expect(try Data(contentsOf: temporary.paths.settingsFile) == bytes)

        // A change is written — after the file is moved aside, once.
        settings.wrapLines = true
        let aside = try #require(settings.movedAsideFile)
        #expect(aside.lastPathComponent == "config.toml.unreadable")
        #expect(try Data(contentsOf: aside) == bytes)
        #expect(try fileText(temporary) == "font-size = 13\neditor.wrap-lines = true\n")
        settings.wrapLines = false
        #expect(try Data(contentsOf: aside) == bytes)
        #expect(settings.lastSaveError == nil)
    }

    /// When the unreadable file cannot be moved aside, nothing is written
    /// over it.
    @Test func anUnreadableFileThatCannotMoveIsNeverOverwritten() throws {
        let temporary = TemporaryPaths()
        let directory = temporary.paths.configDirectory
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            temporary.remove()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data([0xff, 0x0a])
        try bytes.write(to: temporary.paths.settingsFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let settings = AppSettings(paths: temporary.paths)
        settings.wrapLines = true
        #expect(settings.lastSaveError != nil)
        #expect(settings.movedAsideFile == nil)
        #expect(try Data(contentsOf: temporary.paths.settingsFile) == bytes)
    }

    @Test func aSymlinkedFileIsWrittenThroughTheLink() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let dotfiles = temporary.root.appendingPathComponent("dotfiles/config.toml")
        try FileManager.default.createDirectory(
            at: dotfiles.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "font-size = 15\n".write(to: dotfiles, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: temporary.paths.configDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: temporary.paths.settingsFile, withDestinationURL: dotfiles)

        let settings = AppSettings(paths: temporary.paths)
        settings.wrapLines = true
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: temporary.paths.settingsFile.path)
            == dotfiles.path)
        #expect(try String(contentsOf: dotfiles, encoding: .utf8) == "font-size = 15\neditor.wrap-lines = true\n")
    }

    @Test func themeListsMatchTheMacOSPickers() {
        #expect(ThemeNames.dark.count == 30)
        #expect(ThemeNames.light.count == 30)
        #expect(ThemeNames.dark.first == "Default Dark")
        #expect(ThemeNames.light.first == "Default Light")
        #expect(Set(ThemeNames.dark).isDisjoint(with: ThemeNames.light))
        #expect(ThemeNames.isCommonTheme(named: "Dracula", dark: true))
        #expect(!ThemeNames.isCommonTheme(named: "Dracula", dark: false))
    }

    @Test func tomlValuesParseAsTheMacOSParserDoes() {
        let table = TOML.parse("""
            a = "tab\\there \\"q\\" # not a comment"
            b = -2.5
            c = false # trailing
            d = "unterminated
            e =
            = 3
            f = bare
            """)
        #expect(table["a"] == .string("tab\there \"q\" # not a comment"))
        #expect(table["b"] == .number(-2.5))
        #expect(table["c"] == .bool(false))
        #expect(table["d"] == nil)
        #expect(table["e"] == nil)
        #expect(table["f"] == nil)
        #expect(table.count == 3)
        #expect(TOML.quote("a\"b\\c\nd") == #""a\"b\\c\nd""#)
        #expect(TOML.number(14) == "14")
        #expect(TOML.number(14.5) == "14.5")
    }

    // MARK: - Values over several lines

    /// A hand-written file with every multi-line form TOML has, holding
    /// lines that look like settings.
    static let awkwardConfig = #"""
        font-size = 14
        notes = """
        Hand-written help.
        font-size = 8
        terminal.paste-protection = true
        [terminal]
        """
        recipe = '''
        literal \n "quotes" """ and
        cursor-shape = "underline"
        '''
        ends-in-quotes = """two more""""" # trailing
        joined = """\
            one \
            line"""
        servers = [
          "a=b", # a comment holding = and ]
          ["nested", "]"],
          { name = "x", port = 9 },
        ]

        [terminal]
        cursor-shape = "bar"
        bell = """
        restore-history = true
        """
        [[profiles]]
        name = "work"
        font-size = 30
        """#

    /// What this build writes for it after a change: the unknown values
    /// whole, and the `[terminal]` table's unknown key dotted, since the
    /// known `terminal.` keys come first. A conforming parser (tomli)
    /// accepts it; keep it that way when changing this.
    static let awkwardRewrite = #"""
        font-size = 15
        terminal.cursor-shape = "bar"
        notes = """
        Hand-written help.
        font-size = 8
        terminal.paste-protection = true
        [terminal]
        """
        recipe = '''
        literal \n "quotes" """ and
        cursor-shape = "underline"
        '''
        ends-in-quotes = """two more""""" # trailing
        joined = """\
            one \
            line"""
        servers = [
          "a=b", # a comment holding = and ]
          ["nested", "]"],
          { name = "x", port = 9 },
        ]
        terminal.bell = """
        restore-history = true
        """
        [[profiles]]
        name = "work"
        font-size = 30

        """#

    /// The macOS parser reads such a file line by line: the body of a
    /// multi-line value sets settings, and its rewrite cuts the value
    /// short. Here each value is one statement, read whole and kept whole.
    @Test func multiLineValuesAreNeverReadAsSettingsAndSurviveARewrite() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(temporary, writing: Self.awkwardConfig)
        #expect(settings.fontSize == 14, "not the 8 or 30 inside other values and tables")
        #expect(!settings.pasteProtection)
        #expect(!settings.restoreTerminalHistory)
        #expect(settings.cursorShape == .bar, "the [terminal] table's, not the literal string's")

        settings.fontSize = 15
        #expect(try fileText(temporary) == Self.awkwardRewrite)
        // Read back, the rewrite means what the original did, and a second
        // rewrite changes nothing.
        let again = AppSettings(paths: temporary.paths)
        #expect(again.fontSize == 15 && again.cursorShape == .bar && !again.pasteProtection)
        again.cursorBlinking = true
        #expect(try fileText(temporary) == Self.awkwardRewrite)

        let table = TOML.parse(Self.awkwardConfig)
        #expect(table["notes"] == .string(
            "Hand-written help.\nfont-size = 8\nterminal.paste-protection = true\n[terminal]\n"
        ))
        #expect(table["recipe"] == .string("literal \\n \"quotes\" \"\"\" and\ncursor-shape = \"underline\"\n"))
        #expect(table["ends-in-quotes"] == .string("two more\"\""))
        #expect(table["joined"] == .string("one line"))
        #expect(table["terminal.bell"] == .string("restore-history = true\n"))
        #expect(table["[profiles].font-size"] == .number(30), "an array of tables is never a known key")
        #expect(table["servers"] == nil, "arrays are not values this model reads")
    }

    @Test func knownKeysReadInEveryStringForm() {
        let table = TOML.parse(#"""
            font-family = 'C:\Fonts\Mono'
            theme = """
            dark"""
            "font-size" = 12
            terminal . cursor-shape = '''bar'''
            """#)
        #expect(table["font-family"] == .string(#"C:\Fonts\Mono"#))
        #expect(table["theme"] == .string("dark"))
        #expect(table["font-size"] == .number(12))
        #expect(table["terminal.cursor-shape"] == .string("bar"))
    }

    /// An unknown value that never closes is dropped on a rewrite rather
    /// than kept to make the whole file unreadable; and CRLF line ends read
    /// as LF ones do.
    @Test func brokenUnknownValuesAreDroppedAndCRLFReads() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try settings(
            temporary, writing: "font-size = 16\r\nkept = 'yes' # c\r\nhalf = \"open\r\n[editor]\r\nwrap-lines = true\r\n"
        )
        #expect(settings.fontSize == 16)
        #expect(settings.wrapLines, "a broken one-line string ends with its line")
        settings.fontSize = 17
        #expect(try fileText(temporary) == "font-size = 17\neditor.wrap-lines = true\nkept = 'yes' # c\n")

        let unclosed = TOML.unknownEntries(in: "a = \"\"\"\nb = 1\n", known: [])
        #expect(unclosed.isEmpty, "the string swallowed the rest, and closes nowhere")
    }
}
