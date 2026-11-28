//
//  LocalizationTests.swift
//  TerminalLinux
//

import Foundation
import Testing
@testable import AgentModel
@testable import PaneClipboardGtk
@testable import PanelCompare
@testable import PanelFiles
@testable import PanelGit
@testable import PanelInfo
@testable import ShellBrowser
@testable import ShellDiff
@testable import ShellInterfaces
@testable import ShellLayout
@testable import ShellEditor
@testable import ShellPalette
@testable import ShellPanels
@testable import ShellSessions
@testable import ShellSettings
@testable import ShellSidebar
@testable import ShellToolbar
@testable import TerminalApp
@testable import TerminalCore
@testable import TerminalResources
import WorkspaceModel

/// Every piece's text against the app's two String Catalogs.
///
/// The walk calls every accessor of every `…Text` enum — each branch of a
/// `switch`, each side of a condition — with `AppLocalization.observer`
/// recording the key and the call site of each lookup. Then three things
/// must hold: each key is in one of the catalogs; each call site in the
/// text files was reached, so the walk cannot quietly fall behind a new
/// string; and nothing in those files looks text up around the shared
/// lookup. The observer only records, so another suite's lookups running
/// at the same time add to the evidence rather than spoil it.
@Suite(.serialized)
struct LocalizationTests {
    @Test func everyKeyIsInACatalog() throws {
        let catalogs = AppLocalization.catalogs
        try #require(
            catalogs.map(\.url.lastPathComponent) == ["Localizable.xcstrings", "LocalizableLinux.xcstrings"],
            "both catalogs are found from the checkout: \(catalogs.map(\.url.path))"
        )
        let lookups = Self.recordedWalk()
        let missing = Set(lookups.map(\.key)).filter { key in !catalogs.contains { $0.keys.contains(key) } }
        #expect(missing.isEmpty, "keys in neither catalog:\n\(missing.sorted().joined(separator: "\n"))")

        let commandKeys = Set(Command.all.map(\.titleKey)).filter { key in !catalogs.contains { $0.keys.contains(key) } }
        #expect(commandKeys.isEmpty, "command titles in neither catalog: \(commandKeys.sorted())")
    }

    @Test func everyCallSiteIsWalked() throws {
        let reached = Set(Self.recordedWalk().map { "\($0.file):\($0.line)" })
        var unreached: [String] = []
        var bypassing: [String] = []
        for file in try Self.textFiles() {
            let lines = try String(contentsOf: file.url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let site = "\(file.id):\(index + 1)"
                if line.contains("AppLocalization.string("), !line.trimmingCharacters(in: .whitespaces).hasPrefix("//"),
                   !reached.contains(site) {
                    unreached.append(site)
                }
                if line.contains("String(localized"), !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    bypassing.append(site)
                }
            }
        }
        #expect(unreached.isEmpty, "lookups the walk below never reaches — add them to it:\n\(unreached.joined(separator: "\n"))")
        #expect(bypassing.isEmpty, "text looked up around AppLocalization:\n\(bypassing.joined(separator: "\n"))")
    }

    /// Every lookup in every source file, read from the source rather than
    /// run: the lookups outside the text files — the `terminal` command's
    /// messages and help, the document model's bars and placeholders — sit
    /// on error paths no walk can reach. An interpolation's type is not known
    /// from the source, so a placeholder matches `%@` and `%lld` alike; the
    /// walk above checks the text files' keys exactly.
    @Test func everyLiteralLookedUpIsInACatalog() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        let keys = Set(catalogs.flatMap(\.keys).map(SourceLookups.loose))
        var missing: [String] = []
        var count = 0
        for file in try SourceLookups.files() {
            for lookup in try SourceLookups.literals(in: file.url) {
                count += 1
                if !keys.contains(SourceLookups.loose(lookup.key)) {
                    missing.append("\(file.id):\(lookup.line): \(lookup.key.debugDescription)")
                }
            }
        }
        #expect(count > 400, "the scan found the lookups (\(count))")
        #expect(missing.isEmpty, "looked up in neither catalog:\n\(missing.joined(separator: "\n"))")
    }

    /// Nothing anywhere in the sources looks text up but through
    /// `AppLocalization`: TerminalCore's `String(localized:)` on its own
    /// reads `Bundle.main`, which on Linux is the binary's directory and
    /// holds no catalog, so its text would always be English.
    @Test func nothingLooksTextUpAroundAppLocalization() throws {
        var bypassing: [String] = []
        for file in try SourceLookups.files() where file.id != "TerminalResources/AppLocalization.swift" {
            let lines = try String(contentsOf: file.url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                let next = index + 1 < lines.count ? lines[index + 1].trimmingCharacters(in: .whitespaces) : ""
                if code.contains("String(localized") || code.contains("NSLocalizedString(")
                    || (code.hasSuffix("String(") && next.hasPrefix("localized:")) {
                    bypassing.append("\(file.id):\(index + 1)")
                }
            }
        }
        #expect(bypassing.isEmpty, "text looked up around AppLocalization:\n\(bypassing.joined(separator: "\n"))")
    }

    /// The keys each piece lists as new on Linux are the Linux catalog's,
    /// and only its: a key macOS has keeps macOS's translations.
    @Test func newKeysAreTheLinuxCatalogs() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        let (shared, linux) = (catalogs[0], catalogs[1])
        let listed = SessionText.newKeys.union(SettingsText.newKeys).union(EditorText.newKeys).union(AgentText.newKeys)
            .union(BrowserText.newKeys)
        #expect(listed.subtracting(linux.keys).isEmpty, "listed as new but not in the Linux catalog: \(listed.subtracting(linux.keys).sorted())")
        #expect(shared.keys.intersection(linux.keys).isEmpty, "in both catalogs: \(shared.keys.intersection(linux.keys).sorted())")
    }

    /// Every title the app gives a window or a dialog, looked up as Japanese
    /// reads it — through the catalog that answers its key, for `ja`, without
    /// switching the language every other suite reads — is not the English.
    /// The Settings window's once was: macOS titles it through SwiftUI's own
    /// Settings scene, so its catalog has no "Settings" to carry over.
    @Test func everyWindowAndDialogTitleReadsInJapanese() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        let entry = GitStatusModel.Entry(path: "a.txt", staged: ".", unstaged: "M")
        let target = GitCompareModel.Target(kind: .branch, name: "main", oid: "0123456789abcdef")
        let changed = GitCompareModel.Entry(path: "a.txt", status: "M")
        let titles: [(String, () -> String)] = [
            ("the Settings window", { SettingsText.settings }),
            ("the command palette", { PaletteText.commandPalette }),
            ("the main window, empty", { AppText.appName }),
            ("the project directory chooser", { SidebarText.chooseDirectory(for: "web") }),
            ("the relaunch failure", { SettingsText.relaunchFailed }),
            ("an unsafe link in a pane", { SessionText.unsafeLinkTitle }),
            ("unsaved changes at close", { EditorText.saveChangesTitle("a.txt") }),
            ("the session not saved at quit", { AppText.sessionNotSavedTitle }),
            ("a new branch", { GitText.createNewBranch }),
            ("a discard", { GitText.discardTitle(for: entry) }),
            ("discarding all", { GitText.discardAllTitle(count: 2) }),
            ("a revert", { CompareText.revertTitle(for: changed, target: target) }),
            ("a revert to nothing", { CompareText.revertTitle(for: GitCompareModel.Entry(path: "a.txt", status: "A"), target: target) }),
            ("an unsafe paste", { AppText.lookup(PaneClipboardText.unsafePasteTitle.rawValue) }),
            ("a program reading the clipboard", { AppText.lookup(PaneClipboardText.programReadTitle.rawValue) }),
        ]

        let recorder = Recorder()
        AppLocalization.observer = { key, file, line in recorder.add(Lookup(key: key, file: file, line: line)) }
        defer { AppLocalization.observer = nil }
        var english: [String] = []
        for (name, title) in titles {
            let before = recorder.lookups.count
            _ = title()
            guard let key = recorder.lookups.dropFirst(before).last?.key,
                  let catalog = catalogs.first(where: { $0.keys.contains(key) })
            else {
                Issue.record("\(name): its title is in neither catalog")
                continue
            }
            let arguments: [any CVarArg] = key.contains("%lld") ? [2] : key.contains("%@") ? ["a.txt"] : []
            let read = { (language: String) in
                StringCatalog.format(
                    for: key, arguments: arguments, table: catalog.table, bundle: catalog.bundle, languages: [language]
                )
            }
            // The app's name is the one title the macOS app keeps in English.
            if key == "Terminal" { continue }
            if read("ja") == read("en") { english.append("\(name): \(key.debugDescription)") }
        }
        #expect(english.isEmpty, "titles that stay English under Japanese:\n\(english.joined(separator: "\n"))")
    }

    /// The plurals as a user reads them, through the pieces' own accessors.
    /// English only, and only where the environment asks for English or for
    /// nothing: the language list is fixed when the process starts.
    @Test func pluralsReadRightInEnglish() {
        guard Self.environmentReadsEnglish else { return }
        #expect(GitText.commitStagedFiles(1) == "Commit 1 Staged File")
        #expect(GitText.commitStagedFiles(2) == "Commit 2 Staged Files")
        #expect(GitText.incoming(1) == "1 incoming commit")
        #expect(GitText.outgoing(5) == "5 outgoing commits")
        #expect(GitText.resolveConflicts(1) == "Resolve and stage 1 conflicted file")
        #expect(GitText.sectionLabel("CHANGES", count: 1) == "CHANGES, 1 item")
        #expect(GitText.fileCount(0) == "0 files")
        #expect(GitText.fileCount(1) == "1 file")
        #expect(GitText.discardAllTitle(count: 1).hasPrefix("Discard the 1 reviewed change?"))
        #expect(SidebarText.sessionCount(1) == "1 session")
        #expect(SidebarText.sessionCount(2) == "2 sessions")
        // Two counts, each with its own plural: the catalog's substitutions.
        #expect(CompareText.lineCounts(added: 1, removed: 2) == "1 line added, 2 lines removed")
        #expect(CompareText.lineCounts(added: 2, removed: 1) == "2 lines added, 1 line removed")
        #expect(CompareText.lineCounts(added: 1, removed: 1) == "1 line added, 1 line removed")
        // The clipboard formats the count itself, so its text comes back
        // with the placeholder in it.
        let omitted = PaneClipboardText.previewOmitted.rawValue
        #expect(AppText.lookup(omitted) == omitted)
    }

    /// Every key only the Linux catalog has reads in Japanese and Simplified
    /// Chinese, as every macOS key does: the Linux app once showed its own
    /// text in English beside the macOS catalog's translations. Each
    /// translation keeps its key's placeholders, in order, and is what the
    /// lookup answers — a unit still marked `needs_review` included, as
    /// Xcode shows one at run time.
    @Test func everyLinuxKeyIsTranslatedWithItsPlaceholders() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        let linux = catalogs[1]
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: linux.url)) as? [String: Any]
        let strings = try #require(object?["strings"] as? [String: [String: Any]])
        try #require(strings.count > 100, "the Linux catalog is read (\(strings.count) keys)")
        var problems: [String] = []
        for (key, entry) in strings.sorted(by: { $0.key < $1.key }) {
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            for language in ["ja", "zh-Hans"] {
                // Japanese and Chinese have only the plural category
                // `other`, which the macOS catalog writes as a plain unit.
                guard let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any],
                      let value = unit["value"] as? String, !value.isEmpty
                else {
                    problems.append("no \(language): \(key.debugDescription) — add a translation beside the English")
                    continue
                }
                if Self.placeholders(in: value) != Self.placeholders(in: key) {
                    problems.append("\(language) placeholders differ from the key's: \(value.debugDescription)")
                }
                let read = StringCatalog.format(
                    for: key, arguments: [], table: linux.table, bundle: linux.bundle, languages: [language]
                )
                if read != value { problems.append("\(language) lookup reads \(read.debugDescription), not \(value.debugDescription)") }
            }
        }
        #expect(problems.isEmpty, "Linux catalog:\n\(problems.joined(separator: "\n"))")
    }

    /// Every key the Linux app shows — each the walk reaches, each command
    /// title, each literal any source file looks up — reads in Japanese and
    /// in Simplified Chinese as something other than its English, through
    /// whichever catalog answers it: a macOS entry with a language missing
    /// or left empty would otherwise show English beside translated rows,
    /// and nothing else checks the macOS catalog's side. The few strings
    /// that read as their English on purpose are `keptInEnglish`.
    @Test func everyKeyShownReadsTranslatedInJapaneseAndChinese() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        var keys = Set(Self.recordedWalk().map(\.key)).union(Command.all.map(\.titleKey))
        let byLooseKey = Dictionary(grouping: catalogs.flatMap(\.keys), by: SourceLookups.loose)
        for file in try SourceLookups.files() {
            for lookup in try SourceLookups.literals(in: file.url) {
                keys.formUnion(byLooseKey[SourceLookups.loose(lookup.key)] ?? [])
            }
        }
        try #require(keys.count > 500, "the sweep found the app's keys (\(keys.count))")

        var english: [String] = []
        for key in keys.sorted() {
            // A key in neither catalog is `everyKeyIsInACatalog`'s to report.
            guard let catalog = catalogs.first(where: { $0.keys.contains(key) }) else { continue }
            let arguments: [any CVarArg] = Self.placeholders(in: key).map { $0 == "lld" ? Int64(2) as CVarArg : "x" }
            let read = { (language: String) in
                StringCatalog.format(
                    for: key, arguments: arguments, table: catalog.table, bundle: catalog.bundle, languages: [language]
                )
            }
            let source = read("en")
            for language in ["ja", "zh-Hans"] where read(language) == source {
                guard Self.keptInEnglish[key]?.languages.contains(language) != true else { continue }
                english.append("\(language), \(catalog.url.lastPathComponent): \(key.debugDescription)")
            }
        }
        #expect(english.isEmpty, "shown in English under another language:\n\(english.joined(separator: "\n"))")
        let unused = Set(Self.keptInEnglish.keys).subtracting(keys)
        #expect(unused.isEmpty, "allowed to stay English but no longer shown: \(unused.sorted())")
    }

    /// The keys that read as their English on purpose, in which languages,
    /// and why — kept short: anything else needs a translation.
    static let keptInEnglish: [String: (languages: Set<String>, reason: String)] = [
        "%@%% · %@": (["ja", "zh-Hans"], "format only: a CPU share and a memory size"),
        "%lld fps": (["ja", "zh-Hans"], "a unit, which macOS marks not to be translated"),
        "Git": (["ja", "zh-Hans"], "a product name"),
        "ssh": (["ja", "zh-Hans"], "a command's name: the Files header badge"),
        "OK": (["ja"], "Japanese buttons read OK, as macOS's Japanese has it"),
        "Detached HEAD": (["ja"], "Git's own term, which macOS's Japanese keeps"),
        "detached HEAD": (["ja"], "Git's own term, which macOS's Japanese keeps"),
    ]

    /// The Linux catalog's plurals in the languages with no `one`: the same
    /// sentence for every count, the count in it.
    @Test func pluralsReadRightInJapaneseAndChinese() throws {
        let catalogs = AppLocalization.catalogs
        try #require(catalogs.count == 2)
        let linux = catalogs[1]
        func read(_ key: String, _ counts: [Int], _ language: String) -> String {
            let arguments: [any CVarArg] = counts.map { Int64($0) }
            let format = StringCatalog.format(
                for: key, arguments: arguments, table: linux.table, bundle: linux.bundle, languages: [language]
            )
            return String(format: format, arguments: arguments)
        }
        for count in [0, 1, 2, 5] {
            #expect(read("%lld panes", [count], "ja") == "\(count) 個のペイン")
            #expect(read("%lld panes", [count], "zh-Hans") == "\(count) 个窗格")
            #expect(read("%lld lines added, %lld lines removed", [count, 5 - count], "ja") == "\(count) 行追加、\(5 - count) 行削除")
            #expect(read("%lld lines added, %lld lines removed", [count, 5 - count], "zh-Hans") == "添加了 \(count) 行，删除了 \(5 - count) 行")
            let omitted = "%lld more characters are not shown. They are included too."
            #expect(read(omitted, [count], "ja") == "ほかに \(count) 文字が表示されていません。これらも含まれます。")
            #expect(read(omitted, [count], "zh-Hans") == "另有 \(count) 个字符未显示，它们也会包含在内。")
        }
    }

    /// The types of a format's placeholders in argument order: `%@` and
    /// `%lld`, sequential or positional (`%2$@`).
    static func placeholders(in format: String) -> [String] {
        let expression = try! NSRegularExpression(pattern: "%(?:([0-9]+)\\$)?(lld|@|%)")
        let text = format as NSString
        var next = 0
        var found: [(Int, String)] = []
        for match in expression.matches(in: format, range: NSRange(location: 0, length: text.length)) {
            let type = text.substring(with: match.range(at: 2))
            guard type != "%" else { continue }
            if match.range(at: 1).location != NSNotFound {
                found.append((Int(text.substring(with: match.range(at: 1))) ?? 0, type))
            } else {
                next += 1
                found.append((next, type))
            }
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    // MARK: - The walk

    struct Lookup: Sendable {
        let key: String
        let file: String
        let line: UInt
    }

    /// The walk, run once with the observer on; every test reads its record.
    static func recordedWalk() -> [Lookup] {
        walkOnce.value
    }

    private static let walkOnce = WalkRecord()

    private final class WalkRecord: @unchecked Sendable {
        private let lock = NSLock()
        private var lookups: [Lookup]?

        var value: [Lookup] {
            lock.lock()
            defer { lock.unlock() }
            if let lookups { return lookups }
            let recorder = Recorder()
            AppLocalization.observer = { key, file, line in recorder.add(Lookup(key: key, file: file, line: line)) }
            LocalizationTests.walk()
            AppLocalization.observer = nil
            lookups = recorder.lookups
            return recorder.lookups
        }
    }

    private nonisolated final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Lookup] = []

        func add(_ lookup: Lookup) {
            lock.lock()
            recorded.append(lookup)
            lock.unlock()
        }

        var lookups: [Lookup] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    static func walk() {
        var texts: [String] = []
        func add(_ text: String) { texts.append(text) }

        // The clipboard's, through its own accessor.
        for text in PaneClipboardText.allCases { add(text.localized) }

        walkSessions(add)
        walkSidebar(add)
        walkSettings(add)
        walkAgents(add)
        walkPanels(add)
        walkFiles(add)
        walkGit(add)
        walkCompare(add)
        walkInfo(add)
        walkEditor(add)
        walkDiff(add)
        walkPalette(add)
        walkLayout(add)
        walkToolbar(add)
        walkApp(add)
        walkBrowser(add)
        #expect(texts.allSatisfy { !$0.isEmpty })
    }

    static func walkBrowser(_ add: (String) -> Void) {
        [
            BrowserText.back, BrowserText.forward, BrowserText.reloadPage, BrowserText.stop, BrowserText.share,
            BrowserText.copyAddress, BrowserText.openInDefaultBrowser, BrowserText.addressPlaceholder,
            BrowserText.couldNotLoad, BrowserText.tryAgain, BrowserText.stoppedResponding,
            BrowserText.untrustedCertificate, BrowserText.sandboxDisabled, BrowserText.downloadRefused, BrowserText.close,
            BrowserText.webpage, BrowserText.ok, BrowserText.cancel, BrowserText.stopDialogs,
            BrowserText.openLinkInNewTab, BrowserText.openLinkInNewPane, BrowserText.openLinkInNewWindow,
        ].forEach(add)
    }

    static func walkSessions(_ add: (String) -> Void) {
        [
            SessionText.appName, SessionText.shellFailedTitle, SessionText.restoredBannerLabel,
            SessionText.findPlaceholder, SessionText.nextMatch, SessionText.previousMatch,
            SessionText.closeFindBar, SessionText.bellNotification, SessionText.unsafeLinkTitle,
            SessionText.unsafeLinkMessage, SessionText.openLink, SessionText.cancel,
        ].forEach(add)
    }

    static func walkSidebar(_ add: (String) -> Void) {
        [
            SidebarText.projects, SidebarText.newProject, SidebarText.newSession, SidebarText.noOpenProjects,
            SidebarText.noOpenSessions, SidebarText.renameEllipsis, SidebarText.rename,
            SidebarText.useAutomaticTitle, SidebarText.setProjectDirectory, SidebarText.useAutomaticDirectory,
            SidebarText.closeProject, SidebarText.closeProject(named: "web"), SidebarText.sessionCount(2),
            SidebarText.choose, SidebarText.cancel, SidebarText.chooseDirectory(for: "web"),
            SidebarText.settings, SidebarText.unsavedChanges, SidebarText.tabs, SidebarText.close,
            SidebarText.closeOthers, SidebarText.closeTabsToTheRight, SidebarText.closeFiles,
            SidebarText.closeDiffs, SidebarText.closeAll, SidebarText.tabSwitcher, SidebarText.tabNumber(3),
            SidebarText.tabAccessibilityLabel(3, "zsh"), SidebarText.untitled, SidebarText.paneCount(2),
            SidebarText.revealInFileManager, SidebarText.copyAbsolutePath, SidebarText.openInDefaultBrowser,
            SidebarText.copyAddress,
            SidebarText.agents, SidebarText.agentsHeader(2), SidebarText.collapsed, SidebarText.expanded,
            SidebarText.renameAgent, SidebarText.useAgentName, SidebarText.revealPane,
        ].forEach(add)
    }

    static func walkAgents(_ add: (String) -> Void) {
        KeroAgentPhase.allCases.map(\.rosterLabel).forEach(add)
        [
            AgentText.settingUp, AgentText.setupFailed, AgentText.restartAgent, AgentText.waitingForHooks,
            AgentText.remoteHooksReady, AgentText.remoteHooksFailed, AgentText.needsAttention("claude"),
            AgentText.finished("claude"), AgentText.codexCommandMissing, AgentText.codexPrepareFailed("x"),
            AgentText.codexCommandFailed("plugin add", "x"), AgentText.didNotFinish(seconds: 60),
            AgentText.outsideHome("/x"), AgentText.integrationsMissing, AgentText.notManaged("/x"),
            AgentText.skillHasLocalChanges("/x"), AgentText.skillNotSafelyManaged("/x"), AgentText.skillNotAFolder("/x"),
        ].forEach(add)
        for phase in AgentBadgeState.Phase.allCases {
            add(AgentBadgeText.description(phase: phase, count: 1))
            add(AgentBadgeText.description(phase: phase, count: 3))
        }
        add(AgentBadgeText.rowLabel(name: "claude", state: "working", project: "web", tab: "zsh", subagents: 0))
        add(AgentBadgeText.rowLabel(name: "claude", state: "working", project: "web", tab: "zsh", subagents: 2))
    }

    static func walkSettings(_ add: (String) -> Void) {
        [
            SettingsText.settings, SettingsText.appearance, SettingsText.colors, SettingsText.font,
            SettingsText.sidebar, SettingsText.preview, SettingsText.terminal, SettingsText.textEditing,
            SettingsText.agents, SettingsText.theme, SettingsText.darkTheme, SettingsText.lightTheme,
            SettingsText.colorsDescription, SettingsText.themeUnavailable, SettingsText.family,
            SettingsText.size, SettingsText.bundled("JetBrains Mono"), SettingsText.fontSize,
            SettingsText.sidebarFontSize, SettingsText.cursorShape, SettingsText.blinkCursor,
            SettingsText.blinkCursorHelp, SettingsText.thickenFontStrokes, SettingsText.thickenFontStrokesHelp,
            SettingsText.pasteProtection, SettingsText.pasteProtectionHelp, SettingsText.restoreHistory,
            SettingsText.restoreHistoryHelp, SettingsText.wrapLines, SettingsText.remoteAgentDiscovery,
            SettingsText.remoteAgentDiscoveryHelp, SettingsText.resumeAgents, SettingsText.resumeAgentsHelp,
            SettingsText.resetToDefaults, SettingsText.agentIntegrations, SettingsText.agentIntegrationsHelp,
        ].forEach(add)
        AppTheme.allCases.map(SettingsText.title(of:)).forEach(add)
        [
            SettingsText.language, SettingsText.relaunchToApplyLanguage, SettingsText.relaunch,
            SettingsText.relaunchFailed, SettingsText.ok,
        ].forEach(add)
        AppLanguage.allCases.map(SettingsText.title(of:)).forEach(add)
        add(SettingsText.toolbar)
        ToolbarVisibility.allCases.map(SettingsText.title(of:)).forEach(add)
        ToolbarVisibility.allCases.map(SettingsText.description(of:)).forEach(add)
        TerminalCursorShape.allCases.map(SettingsText.title(of:)).forEach(add)
    }

    static func walkPanels(_ add: (String) -> Void) {
        PanelKind.order.map(PanelKind.title(of:)).forEach(add)
        [
            PanelText.toggleRightSidebar, PanelText.cancel, PanelText.panels, PanelText.resizeRightSidebar,
            PanelText.panelUnavailable,
        ].forEach(add)
    }

    static func walkFiles(_ add: (String) -> Void) {
        [
            FilesText.open, FilesText.openToSide, FilesText.openInDefaultApp, FilesText.revealInFileManager,
            FilesText.copyPath, FilesText.copyPathWithHost, FilesText.cdHere, FilesText.newFile,
            FilesText.newFolder, FilesText.rename, FilesText.moveToTrash, FilesText.name, FilesText.fileName,
            FilesText.folderName, FilesText.connecting, FilesText.loading, FilesText.unreachable, FilesText.tryAgain,
            FilesText.nothingToFollow, FilesText.protectedFolder, FilesText.sshBadge,
            FilesText.sshBadgeDescription, FilesText.worktreeBadge, FilesText.worktreeBadgeDescription,
            FilesText.jobBadge, FilesText.jobBadgeDescription, FilesText.cannotTypePath("notes"),
            FilesText.noTerminal,
        ].forEach(add)
        let decorations: [GitStatusModel.FileDecoration] = [
            .modified, .added, .untracked, .deleted, .renamed, .copied, .conflict, .ignored,
        ]
        decorations.map(FilesText.decorationName).forEach(add)
    }

    static func walkGit(_ add: (String) -> Void) {
        let untracked = GitStatusModel.Entry(path: "src/new.swift", staged: "?", unstaged: "?")
        let renamed = GitStatusModel.Entry(path: "src/b.swift", staged: ".", unstaged: "R", origPath: "src/a.swift")
        let copied = GitStatusModel.Entry(path: "src/c.swift", staged: ".", unstaged: "C", origPath: "src/a.swift")
        let modified = GitStatusModel.Entry(path: "src/m.swift", staged: ".", unstaged: "M")
        [
            GitText.finding, GitText.refreshing, GitText.filterChangedFiles, GitText.refresh,
            GitText.readOnly(host: "devbox"), GitText.detachedHEADTitle, GitText.currentBranch(nil),
            GitText.currentBranch("main"), GitText.createNewBranchEllipsis, GitText.switchOrCreateBranch,
            GitText.filterBranches, GitText.copyChangedPaths, GitText.copyRepositoryPath,
            GitText.copyRepositoryPathWithHost, GitText.revealRepository, GitText.moreActionsHelp,
            GitText.moreGitActions, GitText.fetch, GitText.pull, GitText.push, GitText.publishBranchTo,
            GitText.publishBranch, GitText.syncChanges, GitText.stashAll, GitText.popStash(count: 1),
            GitText.popStash(count: 3), GitText.unpublishedBranch, GitText.incoming(2), GitText.outgoing(2),
            GitText.finishOrAbort, GitText.resolveConflicts(2), GitText.hideOutput, GitText.showOutput,
            GitText.dismiss, GitText.dismissError, GitText.gitOutput, GitText.createNewBranch,
            GitText.enterBranchName, GitText.branchName, GitText.create, GitText.cancel, GitText.commitHelp,
            GitText.syncHelp, GitText.commitStaged, GitText.stageAllAndCommit, GitText.amendLastCommit,
            GitText.stageAllAndAmend, GitText.commitOptions, GitText.commitStagedFiles(2),
            GitText.placeholderStageFirst, GitText.placeholderStageOrAmend, GitText.placeholderCommit(on: "main"),
            GitText.placeholderCommit, GitText.filterPlaceholder, GitText.mergeChanges, GitText.stagedChanges,
            GitText.changes, GitText.recentCommits, GitText.unstageAll, GitText.discardAll, GitText.stageAll,
            GitText.noMatch("zz"), GitText.loading, GitText.showMore, GitText.cleanSyncPending, GitText.clean,
            GitText.sectionLabel("CHANGES", count: 2), GitText.collapsed, GitText.expanded,
            GitText.discardAllTitle(count: 2), GitText.discardChanges, GitText.cantTellWhere,
            GitText.noRepository, GitText.initializeRepository,
            GitText.remoteLoginDetail(host: "devbox", directory: "~"), GitText.remoteNotRepository("devbox:~/x"),
            GitText.initializeDetail, GitText.statusUnavailable, GitText.retry, GitText.noFileChanges,
            GitText.copyCommitHash, GitText.copyCommitMessage,
            GitText.commitLabel(subject: "Fix", shortHash: "abc1234", author: "Ada", date: "today"),
            GitText.hideChangedFiles, GitText.showChangedFiles, GitText.fileCount(2), GitText.renamedFrom("a"),
            GitText.openAsChanged(in: "abc1234"), GitText.markResolved, GitText.unstageChanges,
            GitText.stageChanges, GitText.openChanges, GitText.openConflictedFile, GitText.openFile,
            GitText.openFileToSide, GitText.reveal, GitText.copyPath, GitText.copyPathWithHost,
            GitText.copyRelativePath, GitText.insertPath, GitText.opensConflict, GitText.opensChanges,
        ].forEach(add)
        for entry in [untracked, renamed, copied, modified] {
            add(GitText.discardTitle(for: entry))
            add(GitText.discardAction(for: entry))
            add(GitText.discardMenuTitle(for: entry))
        }
        "MA?DRCUX".map(GitText.statusName).forEach(add)
    }

    static func walkCompare(_ add: (String) -> Void) {
        let added = GitCompareModel.Entry(path: "new.txt", status: "A")
        let changed = GitCompareModel.Entry(path: "old.txt", status: "M")
        let target = GitCompareModel.Target(kind: .branch, name: "main", oid: "0123456789abcdef")
        [
            CompareText.compare, CompareText.findingRepository, CompareText.openRepository,
            CompareText.reverting, CompareText.refreshing, CompareText.cancel, CompareText.filter,
            CompareText.refresh, CompareText.clearTarget, CompareText.dismiss, CompareText.followsTip,
            CompareText.pinned, CompareText.changeTarget, CompareText.readOnly(host: "devbox"),
            CompareText.prompt, CompareText.chooseTarget, CompareText.pickerPlaceholder,
            CompareText.noChoiceMatches, CompareText.compareWith("HEAD~2"), CompareText.revisionDetail,
            CompareText.targets, CompareText.leadingDash, CompareText.controlCharacter,
            CompareText.searchPlaceholder, CompareText.matchCase, CompareText.wholeWord, CompareText.regex,
            CompareText.include, CompareText.exclude, CompareText.globHelp, CompareText.searchTooSlow,
            CompareText.globTooSlow, CompareText.comparing, CompareText.treeMatches("main"),
            CompareText.noFilterMatches, CompareText.changedFiles, CompareText.lineCounts(added: 3, removed: 1),
            CompareText.binary, CompareText.rowLabel("a.txt", "Modified"), CompareText.openComparison,
            CompareText.openFile, CompareText.openToSide, CompareText.revertMenu, CompareText.revertTooltip,
            CompareText.revertLabel, CompareText.reveal, CompareText.copyPath, CompareText.copyPathWithHost,
            CompareText.copyRelativePath, CompareText.revertTitle(for: added, target: target),
            CompareText.revertTitle(for: changed, target: target), CompareText.revertAction(for: added),
            CompareText.revertAction(for: changed), CompareText.targetChangedDuringConfirmation,
            CompareText.targetMovedDuringConfirmation("main"),
        ].forEach(add)
        "MA?DRCTX".map(CompareText.statusName).forEach(add)
    }

    static func walkInfo(_ add: (String) -> Void) {
        [
            InfoText.session, InfoText.refresh, InfoText.remoteSession(host: "devbox"), InfoText.currentDirectory,
            InfoText.projectDirectory, InfoText.projectDirectoryAuto, InfoText.projectDirectoryWorktree,
            InfoText.projectDirectoryJob, InfoText.projectDirectoryHelp, InfoText.copyPath, InfoText.copy,
            InfoText.reveal, InfoText.revealInFileManager, InfoText.openIn("VS Code"), InfoText.processes,
            InfoText.noProcesses, InfoText.ports, InfoText.noPorts, InfoText.sectionLabel("PORTS", count: 2),
            InfoText.collapsed, InfoText.expanded, InfoText.usage(cpu: "3", memory: "11.8 MB"),
            InfoText.terminateProcess, InfoText.terminate, InfoText.forceKill, InfoText.copyPID,
            InfoText.copyExecutablePath, InfoText.open("http://localhost:3000"), InfoText.openInBrowser,
            InfoText.copyURL, InfoText.killProcess("node"), InfoText.exited("sleep"), InfoText.notOwned("sudo"),
            InfoText.signalFailed("sleep", at: .send, reason: "Operation not permitted"),
            InfoText.signalFailed("sleep", at: .hold, reason: "Function not implemented"),
            InfoText.signalFailed("sleep", at: .probe, reason: "Operation not permitted"),
            InfoText.moreProcesses, InfoText.morePorts, InfoText.moreConnections,
        ].forEach(add)
    }

    static func walkEditor(_ add: (String) -> Void) {
        [
            EditorText.binaryFile, EditorText.couldNotSave("disk full"),
            EditorText.overwrite, EditorText.reload, EditorText.keepMine, EditorText.changedOnDiskWhileDirty,
            EditorText.readOnly, EditorText.longLines, EditorText.saveChangesTitle("a.txt"),
            EditorText.saveChangesBody, EditorText.save, EditorText.dontSave, EditorText.cancel,
            EditorText.find, EditorText.nextMatch, EditorText.previousMatch, EditorText.closeFindBar,
            EditorText.replace, EditorText.replaceAll, EditorText.showReplace, EditorText.matchCase,
            EditorText.wholeWords, EditorText.regularExpression, EditorText.splitRight, EditorText.splitDown,
        ].forEach(add)
    }

    static func walkDiff(_ add: (String) -> Void) {
        let local = "/nonexistent-repository"
        let comparisons = [
            CompareTab(repositoryPath: local, path: "a.txt", sides: .unstaged),
            CompareTab(repositoryPath: local, path: "a.txt", sides: .revision(oid: "0123456789abcdef", name: "main")),
            CompareTab(repositoryPath: local, path: "a.txt", sides: .staged),
            CompareTab(repositoryPath: local, path: "a.txt", sides: .commit(oid: "0123456789", parent: nil, shortHash: "0123456")),
            CompareTab(repositoryPath: local, path: "a.txt", sides: .unstaged, remoteHost: "devbox"),
        ]
        for compare in comparisons {
            add(DiffText.targetHelp(compare))
            add(DiffText.workingHelp(compare))
        }
        [
            DiffText.unsavedChanges, DiffText.couldNotSave("disk full"), DiffText.overwrite, DiffText.reload,
            DiffText.keepMine, DiffText.changedOnDisk, DiffText.unaligned, DiffText.notInTarget("main"),
            DiffText.deletedFromWorkingTree, DiffText.loading, DiffText.previousChange, DiffText.nextChange,
        ].forEach(add)
    }

    static func walkPalette(_ add: (String) -> Void) {
        [
            PaletteText.commands, PaletteText.files, PaletteText.sessions, PaletteText.searchPlaceholder,
            PaletteText.noMatches, PaletteText.closeProject("web"), PaletteText.switchToProject("web"),
            PaletteText.commandPalette, PaletteText.hideFPSCounter, PaletteText.notOpened("src/main.swift"),
        ].forEach(add)
        Command.all.map(PaletteText.title(of:)).forEach(add)
    }

    static func walkToolbar(_ add: (String) -> Void) {
        [
            ToolbarText.toolbar, ToolbarText.noRepository, ToolbarText.detachedHEAD, ToolbarText.switchBranch,
            ToolbarText.currentBranch(nil), ToolbarText.currentBranch("main"), ToolbarText.clean,
            ToolbarText.lineCounts(added: 3, removed: 1), ToolbarText.openChanges, ToolbarText.filterBranches,
            ToolbarText.noMatches, ToolbarText.defaultBadge, ToolbarText.hide, ToolbarText.readOnly(host: "devbox"),
            ToolbarText.dismiss, ToolbarText.gitOutput,
        ].forEach(add)
    }

    static func walkLayout(_ add: (String) -> Void) {
        [PaneLayoutText.splitRight, PaneLayoutText.splitDown].forEach(add)
    }

    static func walkApp(_ add: (String) -> Void) {
        [
            AppText.appName, AppText.tabsMenu, AppText.projectsMenu, AppText.resizePane,
            AppText.mainMenu, AppText.toggleLeftSidebar, AppText.unreadableSession(preservedAt: nil),
            AppText.unreadableSession(preservedAt: "/tmp/x"), AppText.unrestorableSession(preservedAt: "/tmp/x"),
            AppText.unreadableSettings(preservedAt: "/tmp/x"), AppText.settingsNotSaved(reason: "disk full"),
            AppText.sessionNotSavedTitle, AppText.sessionNotSaved(layoutSaved: true, reason: "disk full"),
            AppText.sessionNotSaved(layoutSaved: false, reason: "disk full"), AppText.keepWorking,
            AppText.quitAnyway, AppText.recoveredUnsavedCopies(at: "/tmp/x"), AppText.findMenu, AppText.browserMenu,
            AppText.tabNumber(2),
            AppText.framesPerSecond(60), AppText.windowClosedSessionNotSaved(reason: "disk full"),
            AppText.unknownOption("--shell-check"), AppText.needsSeconds("--quit-after", maximum: 86_400),
            AppText.needsValue("--exec"), AppText.resourceSampleShared, AppText.resourceSampleLinux,
        ].forEach(add)
        PaneFocusDirection.allCases.map(AppText.direction).forEach(add)
        // The menus' command titles, through the app's lookup.
        Command.all.map(AppCommands.title(of:)).forEach(add)
    }

    // MARK: - Support

    /// Each piece's text file, by the `#fileID` its lookups report.
    static func textFiles() throws -> [(id: String, url: URL)] {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        var files: [(id: String, url: URL)] = []
        for module in try FileManager.default.contentsOfDirectory(atPath: sources.path).sorted() {
            let directory = sources.appendingPathComponent(module, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names.sorted() where name.hasSuffix("Text.swift") {
                // The clipboard's keys are its raw values, walked above.
                guard name != "PaneClipboardText.swift" else { continue }
                let moduleName = module.replacingOccurrences(of: "-", with: "_")
                files.append(("\(moduleName)/\(name)", directory.appendingPathComponent(name)))
            }
        }
        return files
    }

    /// Whether TerminalCore's lookup reads English here: the first language
    /// the environment asks for, in gettext's order, is English, or none is
    /// asked for at all.
    static var environmentReadsEnglish: Bool {
        let environment = ProcessInfo.processInfo.environment
        let locale = ["LC_ALL", "LC_MESSAGES", "LANG"].lazy.compactMap { environment[$0] }.first { !$0.isEmpty }
        guard let locale, locale != "C", locale != "POSIX" else { return true }
        let first = environment["LANGUAGE"]?.split(separator: ":").first.map(String.init) ?? locale
        return first.hasPrefix("en")
    }
}
