//
//  CommandTableTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// The command table's rules: unique names and keys, the macOS keys with Alt
/// for ⌘ and Ctrl for ⌥, the Linux Ctrl+Shift keys beside them, no key the
/// desktop or typing needs, titles that
/// carry their translations over from macOS, and the model commands doing
/// what they say.
struct CommandTableTests {
    // MARK: - Names and keys

    @Test func namesAreUniqueAndValidActionNames() {
        let names = Command.all.map(\.name)
        #expect(Set(names).count == names.count)
        // GAction names: ASCII alphanumerics, '-' and '.'.
        for name in names {
            #expect(name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }, "\(name)")
        }
    }

    @Test func everyAcceleratorParses() {
        for command in Command.all {
            for accelerator in command.accelerators {
                #expect(Accelerator(accelerator) != nil, "\(command.name): \(accelerator)")
            }
        }
    }

    @Test func noScopeBindsOneKeyTwice() {
        for scope in Command.Scope.allCases {
            var seen: [Accelerator: String] = [:]
            for command in Command.commands(in: scope) {
                for accelerator in command.accelerators.compactMap(Accelerator.init) {
                    if let other = seen[accelerator] {
                        Issue.record("\(accelerator) is both \(other) and \(command.name)")
                    }
                    seen[accelerator] = command.name
                }
            }
        }
    }

    /// An application accelerator fires in the capture phase before any
    /// widget, so it would shadow the same key anywhere else — in the pane,
    /// the editor, or the find bar.
    @Test func appKeysAreTakenNowhereElse() {
        let app = Set(Command.commands(in: .app).flatMap(\.accelerators).compactMap(Accelerator.init))
        let elsewhere = Command.all.filter { $0.scope != .app }.flatMap(\.accelerators)
            + Command.paneReservedAccelerators
        for accelerator in elsewhere.compactMap(Accelerator.init) {
            #expect(!app.contains(accelerator), "\(accelerator) is an app key and a local one")
        }
    }

    /// The keys typing and control characters need, and the ones the
    /// desktop takes before the app could see them. Alt+letter, the shell's
    /// Meta, is the app's by design: Alt is ⌘.
    @Test func noAppKeyStealsFromTypingOrTheDesktop() {
        var deliberate: Set<String> = []
        for command in Command.commands(in: .app) {
            for name in command.accelerators {
                guard let accelerator = Accelerator(name), let reason = accelerator.conflict else { continue }
                if Command.deliberateDesktopAccelerators.contains(name) {
                    deliberate.insert(name)
                } else {
                    Issue.record("\(command.name) takes \(accelerator): \(reason)")
                }
            }
        }
        // The exceptions are exactly the keys that need one: an entry nothing
        // uses, or one that no longer conflicts, has no business in the list.
        #expect(deliberate == Command.deliberateDesktopAccelerators)
    }

    /// The pane's own keys obey the same rules: Alt+C and V, and the
    /// scrollback's Alt+PageUp and friends.
    @Test func paneKeysStealNothingEither() {
        for accelerator in (Command.commands(in: .pane).flatMap(\.accelerators)
            + Command.paneReservedAccelerators).compactMap(Accelerator.init) {
            #expect(accelerator.conflict == nil, "\(accelerator)")
        }
    }

    /// The keys are the Mac's, read with Alt for ⌘ and Ctrl for ⌥: a sample
    /// from each menu, so a key drifting from the Mac's is caught.
    @Test func keysAreTheMacOnesWithAltForCommand() {
        let expected: [(CommandID, String)] = [
            (.newProject, "<Alt>n"), (.newSession, "<Alt>t"), (.newWindow, "<Shift><Alt>n"),
            (.closePane, "<Alt>w"), (.quit, "<Alt>q"), (.settings, "<Alt>comma"), (.commandPalette, "<Alt>p"),
            (.nextProject, "<Control><Alt>bracketright"), (.selectProject(2), "<Alt>2"),
            (.nextAgentNeedingAttention, "<Shift><Alt>a"), (.copy, "<Alt>c"), (.paste, "<Alt>v"),
            (.clearTerminal, "<Alt>k"), (.find, "<Alt>f"), (.save, "<Alt>s"),
            (.findAndReplace, "<Control><Alt>f"), (.findNext, "<Alt>g"),
            (.toggleLeftSidebar, "<Alt>b"), (.toggleRightSidebar, "<Shift><Alt>b"),
            (.toggleFilesPanel, "<Shift><Alt>e"), (.toggleGitPanel, "<Shift><Alt>g"),
            (.toggleComparePanel, "<Shift><Alt>c"), (.toggleInfoPanel, "<Shift><Alt>i"),
            (.zoomIn, "<Alt>plus"), (.zoomOut, "<Alt>minus"), (.zoomReset, "<Alt>0"),
            (.focusAddressBar, "<Alt>l"), (.reloadPage, "<Alt>r"),
            (.splitRight, "<Alt>d"), (.splitDown, "<Shift><Alt>d"),
            (.focusPane(.left), "<Control><Alt>Left"), (.focusPreviousPane, "<Alt>bracketleft"),
            (.togglePaneZoom, "<Shift><Alt>Return"), (.equalizePanes, "<Control><Alt>equal"),
            (.nextTab, "<Shift><Alt>bracketright"), (.selectTab(3), "<Control>3"), (.tabSwitcher, "<Control>Tab"),
        ]
        for (id, accelerator) in expected {
            #expect(Command.named(id)?.accelerators.first == accelerator, "\(id)")
        }
    }

    /// Beside the Mac's key, each command keeps the Ctrl+Shift key Linux
    /// terminals give it: both work, and the Mac's stays first, the one the
    /// menus show.
    @Test func theLinuxControlShiftKeysWorkBesideTheMacOnes() {
        let expected: [(CommandID, String)] = [
            (.newProject, "<Control><Shift>n"), (.newSession, "<Control><Shift>t"),
            (.newWindow, "<Control><Shift><Alt>n"), (.closePane, "<Control><Shift>w"),
            (.quit, "<Control><Shift>q"), (.commandPalette, "<Control><Shift>p"),
            (.nextProject, "<Control><Shift><Alt>Page_Down"), (.previousProject, "<Control><Shift><Alt>Page_Up"),
            (.nextAgentNeedingAttention, "<Control><Shift>a"), (.copy, "<Control><Shift>c"),
            (.paste, "<Control><Shift>v"), (.clearTerminal, "<Control><Shift>k"), (.find, "<Control><Shift>f"),
            (.toggleLeftSidebar, "<Control><Shift>b"), (.toggleRightSidebar, "<Control><Shift><Alt>b"),
            (.toggleFilesPanel, "<Control><Shift>e"), (.toggleGitPanel, "<Control><Shift>g"),
            (.toggleComparePanel, "<Control><Shift>m"), (.toggleInfoPanel, "<Control><Shift>i"),
            (.focusPreviousPane, "<Control><Shift>bracketleft"), (.focusNextPane, "<Control><Shift>braceright"),
            (.togglePaneZoom, "<Control><Shift>Return"), (.equalizePanes, "<Control><Shift><Alt>equal"),
            (.focusAddressBar, "<Control><Shift>l"), (.reloadPage, "<Control><Shift>r"),
        ]
        for (id, accelerator) in expected {
            let accelerators = Command.named(id)?.accelerators ?? []
            #expect(accelerators.dropFirst().contains(accelerator), "\(id)")
        }
    }

    @Test func theRulesCatchWhatTheyShould() {
        let stolen = [
            "a", "F10", "Return", "<Shift>a", "<Control>c", "<Control>bracketleft",
            "<Control><Shift>u", "<Control><Alt>Left", "<Control><Shift><Alt>r",
            "<Control><Alt>t", "<Alt>F4", "<Super>t", "<Alt>Tab", "<Alt>grave", "<Alt>space",
        ]
        for accelerator in stolen {
            #expect(Accelerator(accelerator)?.conflict != nil, "\(accelerator)")
        }
        for accelerator in [
            "<Alt>t", "<Shift><Alt>b", "<Alt>1", "<Control>1", "<Control><Alt>f", "<Control><Alt>bracketright",
            "<Alt>minus", "<Shift><Alt>Up",
        ] {
            #expect(Accelerator(accelerator)?.conflict == nil, "\(accelerator)")
        }
    }

    // MARK: - Titles

    @Test func everyTitleIsInTheMacOSCatalogOrListedAsNew() throws {
        let catalog = try Self.macOSCatalogKeys()
        for command in Command.all where !Command.newTitleKeys.contains(command.titleKey) {
            #expect(catalog.contains(command.titleKey), "\(command.name): \(command.titleKey)")
        }
        for key in Command.newTitleKeys {
            #expect(!catalog.contains(key), "\(key) is in the catalog now; take it off the new list")
            #expect(Command.all.contains { $0.titleKey == key }, "\(key) is listed as new but unused")
        }
    }

    @Test func numberedTitlesCarryTheirNumber() {
        for command in Command.all {
            #expect(command.titleKey.contains("%lld") == (command.titleArgument != nil), "\(command.name)")
        }
    }

    /// The app's String Catalog, read from the macOS sources beside this
    /// package.
    private static func macOSCatalogKeys() throws -> Set<String> {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repository.appendingPathComponent("terminal/Localizable.xcstrings"))
        let catalog = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let strings = try #require(catalog?["strings"] as? [String: Any])
        return Set(strings.keys)
    }

    // MARK: - Running

    @Test func hookCommandsAreDisabledUntilTheirPackageInstallsOne() {
        let (workspace, _) = makeWorkspace()
        let settings = Command.named(.settings)
        #expect(settings?.isEnabled(in: workspace) == false)
        var opened = 0
        workspace.setHook({ _ in opened += 1 }, for: .settings)
        #expect(settings?.isEnabled(in: workspace) == true)
        settings?.run(in: workspace)
        #expect(opened == 1)
    }

    @Test func modelCommandsActOnTheSelection() throws {
        let (workspace, factory) = makeWorkspace()
        func run(_ id: CommandID) {
            Command.named(id)?.run(in: workspace)
        }

        run(.splitRight)
        run(.splitDown)
        #expect(workspace.tab?.allPanes.count == 3)
        run(.togglePaneZoom)
        #expect(workspace.tab?.isZoomed == true)
        run(.focusPane(.left))
        #expect(workspace.tab?.isZoomed == false)
        run(.clearTerminal)
        #expect(factory.surface(for: workspace.focusedSession)?.clearCount == 1)

        run(.newSession)
        run(.selectTab(1))
        #expect(workspace.selectedProject?.selectedTabID == workspace.selectedProject?.tabs[0].id)
        #expect(Command.named(.selectTab(3))?.isEnabled(in: workspace) == false)

        run(.newProject)
        run(.selectProject(1))
        #expect(workspace.selectedProjectID == workspace.projects[0].id)

        // Panels are reserved but inert until the app has them.
        run(.toggleGitPanel)
        #expect(!workspace.isRightPanelVisible)
        workspace.availablePanels = [.git]
        run(.toggleGitPanel)
        #expect(workspace.isRightPanelVisible && workspace.rightPanel == .git)

        run(.closePane)
        #expect(workspace.tab?.allPanes.count == 2)
    }

    /// Rule 4: a command enabled while it can do nothing still eats its
    /// key, and the program in the terminal never sees it — Ctrl+1 with one
    /// tab. In states where navigation has nowhere to go, every enabled app
    /// command whose key a terminal program can read must change something
    /// when run. Alt keys too: an Alt key the app has no use for at the
    /// moment is the program's Meta key (Emacs's M-g with nothing searched).
    @Test func noCommandHoldsAShellKeyWhileItCanDoNothing() throws {
        // Hooks act outside the model, so the model cannot see whether they
        // did anything; these do (font size, the Settings window) — zoom
        // whenever the condition Settings installs with it says so.
        // The palette, a new window and Quit always act; Find… always opens
        // a bar; Next Agent's hook carries its own condition, from the agent
        // monitor, which these hooks stand in for.
        let alwaysUseful: Set<CommandID> = [
            .zoomIn, .zoomOut, .zoomReset, .settings, .commandPalette, .newWindow, .quit, .find,
            .nextAgentNeedingAttention,
        ]
        let states: [(String, (Workspace) -> Void)] = [
            ("an empty window", { _ in }),
            ("one pane", { $0.newProject() }),
            ("panes side by side", { $0.newProject().split(toward: .right) }),
            ("panes stacked", { $0.newProject().split(toward: .bottom) }),
            ("a split, the first pane focused", { workspace in
                workspace.newProject().split(toward: .right)
                workspace.tab?.focusPrevious()
            }),
        ]
        let shellCommands = Command.commands(in: .app).filter { !$0.accelerators.isEmpty }
        #expect(shellCommands.contains { $0.id == .selectTab(1) }, "the rule covers Ctrl+digits")

        for (name, build) in states {
            for command in shellCommands {
                let factory = FakeSurfaceFactory()
                let workspace = Workspace()
                workspace.surfaceFactory = factory
                build(workspace)
                for hooked in Command.all { workspace.setHook({ _ in }, for: hooked.id) }
                guard command.isEnabled(in: workspace) else { continue }
                if case .hook = command.action {
                    #expect(alwaysUseful.contains(command.id), "\(command.name) is enabled with \(name)")
                    continue
                }
                let before = fingerprint(workspace, factory)
                command.run(in: workspace)
                #expect(fingerprint(workspace, factory) != before, "\(command.name) is enabled with \(name) but does nothing")
            }
        }
    }

    /// Everything a command could change, as text.
    private func fingerprint(_ workspace: Workspace, _ factory: FakeSurfaceFactory) -> String {
        var parts = [
            "\(workspace.selectedProjectID?.uuidString ?? "-") \(workspace.isLeftSidebarVisible)"
                + " \(workspace.isRightPanelVisible) \(workspace.rightPanel)",
            "clears \(factory.surfaces.values.map(\.clearCount).reduce(0, +))",
        ]
        for project in workspace.projects {
            parts.append("project \(project.id) \(project.selectedTabID?.uuidString ?? "-") \(project.name)")
            for tab in project.tabs {
                let layout = describe(tab.layout) { $0.id.uuidString }
                parts.append("tab \(tab.id) \(tab.focusedPaneID) \(tab.isZoomed) \(layout)")
            }
        }
        return parts.joined(separator: "\n")
    }

    @Test func resizeAndFocusAreEnabledOnlyTowardSomething() throws {
        let (workspace, _) = makeWorkspace()
        func enabled(_ id: CommandID) -> Bool { Command.named(id)?.isEnabled(in: workspace) == true }
        #expect(!enabled(.focusPane(.left)) && !enabled(.resizePane(.left)) && !enabled(.nextTab))
        workspace.selectedProject?.split(toward: .right)
        #expect(enabled(.focusPane(.left)) && !enabled(.focusPane(.right)) && !enabled(.focusPane(.up)))
        #expect(enabled(.resizePane(.left)) && !enabled(.resizePane(.up)))
        // At the limit, the divider has nowhere left to go.
        for _ in 0..<20 { Command.named(.resizePane(.left))?.run(in: workspace) }
        #expect(!enabled(.resizePane(.left)) && enabled(.resizePane(.right)))
    }

    /// A hook's owner knows when its command can act; the table cannot.
    @Test func aHookCarriesItsOwnersCondition() {
        let (workspace, _) = makeWorkspace()
        let command = Command.named(.zoomOut)
        var canAct = false
        var runs = 0
        workspace.setHook({ _ in runs += 1 }, isEnabled: { _ in canAct }, for: .zoomOut)
        #expect(command?.isEnabled(in: workspace) == false)
        command?.run(in: workspace)
        #expect(runs == 0)
        canAct = true
        #expect(command?.isEnabled(in: workspace) == true)
        command?.run(in: workspace)
        #expect(runs == 1)

        // A hook set without one has none, whatever came before.
        canAct = false
        workspace.setHook({ _ in runs += 1 }, for: .zoomOut)
        #expect(command?.isEnabled(in: workspace) == true)
        workspace.setHook(nil, for: .zoomOut)
        #expect(command?.isEnabled(in: workspace) == false)
    }

    /// Alt+minus at the smallest size is ESC -, readline's negative
    /// argument, and must reach the shell; the same for Zoom In at the largest and Actual Size
    /// at the default. The conditions are the ones Settings installs.
    @Test func zoomAtItsLimitsLetsTheKeyThrough() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = AppSettings(paths: temporary.paths)
        let (workspace, _) = makeWorkspace()
        workspace.setHook(
            { _ in settings.adjustFontSize(by: 1) }, isEnabled: { _ in settings.canAdjustFontSize(by: 1) },
            for: .zoomIn
        )
        workspace.setHook(
            { _ in settings.adjustFontSize(by: -1) }, isEnabled: { _ in settings.canAdjustFontSize(by: -1) },
            for: .zoomOut
        )
        workspace.setHook(
            { _ in settings.resetFontSize() }, isEnabled: { _ in settings.canResetFontSize }, for: .zoomReset
        )
        func enabled(_ id: CommandID) -> Bool { Command.named(id)?.isEnabled(in: workspace) == true }

        #expect(enabled(.zoomIn) && enabled(.zoomOut) && !enabled(.zoomReset))
        settings.fontSize = AppSettings.fontSizeRange.lowerBound
        #expect(!enabled(.zoomOut) && enabled(.zoomIn) && enabled(.zoomReset))
        settings.fontSize = AppSettings.fontSizeRange.upperBound
        #expect(!enabled(.zoomIn) && enabled(.zoomOut))
        // A hand-edited fractional size still steps to the limit.
        settings.fontSize = 8.4
        #expect(enabled(.zoomOut), "8.4 rounds to 8, which is a change")
        #expect(settings.canAdjustSidebarFontSize(by: 1) && !settings.canResetSidebarFontSize)
        settings.sidebarFontSize = AppSettings.sidebarFontSizeRange.upperBound
        #expect(!settings.canAdjustSidebarFontSize(by: 1) && settings.canResetSidebarFontSize)
    }

    /// Find is enabled only where something can be searched, so its key
    /// is not swallowed by a diff or a file before its editor exists.
    @Test func findIsEnabledOnlyForWhatCanBeSearched() {
        let (workspace, _) = makeWorkspace()
        workspace.setHook({ _ in }, for: .find)
        func findEnabled() -> Bool { Command.named(.find)?.isEnabled(in: workspace) == true }
        #expect(findEnabled(), "a terminal with a surface")

        let project = workspace.projects[0]
        let diff = CompareTab(repositoryPath: "/r", path: "a", sides: .unstaged)
        project.adopt(.diff(diff))
        project.append(PaneTab(content: .diff(diff)))
        #expect(!findEnabled(), "a diff before the editor")

        let file = FileTab(path: "/tmp/notes.md")
        project.adopt(.file(file))
        project.append(PaneTab(content: .file(file)))
        #expect(!findEnabled(), "a file before the editor")
        workspace.performEditorFind = { _, _ in }
        #expect(findEnabled(), "a file once the editor can search it")
        project.select(tabID: project.tabs[1].id)
        #expect(findEnabled(), "and a diff's editable column")

        let bare = Workspace()
        bare.setHook({ _ in }, for: .find)
        bare.newProject()
        #expect(Command.named(.find)?.isEnabled(in: bare) == false, "a terminal without a surface")
    }

    /// Unsaved content with no prompt installed never closes, so Close Pane
    /// on it would do nothing.
    @Test func closePaneIsDisabledForUnsavedContentWithNothingToAsk() {
        let (workspace, _) = makeWorkspace()
        let close = Command.named(.closePane)
        let project = workspace.projects[0]
        let file = FileTab(path: "/tmp/notes.md")
        project.adopt(.file(file))
        project.append(PaneTab(content: .file(file)))
        #expect(close?.isEnabled(in: workspace) == true)
        file.isDirty = true
        #expect(close?.isEnabled(in: workspace) == false)
        workspace.confirmUnsavedClose = { _ in false }
        #expect(close?.isEnabled(in: workspace) == true)
        workspace.confirmUnsavedClose = nil

        // A project with no tabs closes itself.
        project.closeAll()
        project.select(tabID: project.tabs[0].id)
        file.isDirty = false
        project.closeAll()
        #expect(project.tabs.isEmpty)
        #expect(close?.isEnabled(in: workspace) == true)
        close?.run(in: workspace)
        #expect(workspace.projects.isEmpty)
    }

    /// Every command is safe to run in any state — from an empty window
    /// on, one after another — since a key can arrive at any time.
    @Test func everyCommandRunsFromAnEmptyWindow() {
        let workspace = Workspace()
        for command in Command.all {
            command.run(in: workspace)
        }
        #expect(!workspace.projects.isEmpty, "New Project ran")
    }
}

// MARK: - Accelerators

/// A GTK accelerator string reduced to what matters for a clash: modifiers
/// and key, with letters lowercased and modifier spellings unified. Enough of
/// `gtk_accelerator_parse` for the table, not all of it.
struct Accelerator: Hashable, CustomStringConvertible {
    enum Modifier: String, Hashable, CaseIterable {
        case control = "Control", shift = "Shift", alt = "Alt", superKey = "Super"
    }

    let modifiers: Set<Modifier>
    let key: String

    init?(_ text: String) {
        var rest = Substring(text)
        var modifiers = Set<Modifier>()
        while rest.hasPrefix("<") {
            guard let close = rest.firstIndex(of: ">") else { return nil }
            let name = rest[rest.index(after: rest.startIndex)..<close].lowercased()
            switch name {
            case "control", "ctrl", "primary": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            case "alt", "mod1": modifiers.insert(.alt)
            case "super": modifiers.insert(.superKey)
            default: return nil
            }
            rest = rest[rest.index(after: close)...]
        }
        guard !rest.isEmpty, rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
        else { return nil }
        self.modifiers = modifiers
        key = rest.count == 1 ? rest.lowercased() : String(rest)
    }

    var description: String {
        Modifier.allCases.filter(modifiers.contains).map { "<\($0.rawValue)>" }.joined() + key
    }

    private var isLetter: Bool { key.count == 1 && key.first?.isLetter == true }
    private var isArrow: Bool { ["Left", "Right", "Up", "Down"].contains(key) }

    /// Keys that type a control character with Ctrl alone. Ctrl+minus also
    /// sends ^_ in some terminals, but is left off: zoom is Alt+minus, and
    /// the table binds no Ctrl+minus.
    private static let controlCharacterKeys: Set<String> = [
        "bracketleft", "bracketright", "backslash", "slash", "space", "at", "asciicircum", "underscore",
    ]

    /// Why a terminal user would lose this key, or nil when it is safe to
    /// take for an application accelerator.
    var conflict: String? {
        let only = modifiers
        if only.contains(.superKey) { return "GNOME owns Super" }
        if only.isEmpty || only == [.shift] { return "typing" }
        if only == [.control] && (isLetter || Self.controlCharacterKeys.contains(key)) {
            return "a control character"
        }
        // Alt+letter, and Ctrl+Alt+letter, are the shell's Meta keys, and
        // the app's by design: Alt is ⌘ (`Command`).
        if (only == [.alt] || only == [.alt, .shift]) && ["Tab", "ISO_Left_Tab", "grave", "space"].contains(key) {
            return "GNOME's window switcher and window menu"
        }
        if only == [.control, .shift] && key == "u" { return "GTK's Unicode input" }
        if only == [.control, .alt] && (isArrow || key == "t" || key == "d" || key == "Tab") {
            return "GNOME's workspace and launcher keys"
        }
        if only == [.control, .shift, .alt] && (isArrow || key == "r") { return "GNOME's keys" }
        if only == [.alt], key.hasPrefix("F"), let number = Int(key.dropFirst()), (1...10).contains(number) {
            return "GNOME's window keys"
        }
        return nil
    }
}
