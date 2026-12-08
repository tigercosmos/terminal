//
//  Commands.swift
//  TerminalLinux
//
//  The command list and the macOS shortcuts are from terminal/TerminalApp.swift
//  (`TerminalCommands`) and terminal/CommandPaletteView.swift at c8401e4. The
//  Linux keys are the macOS ones with Alt for ⌘ and Ctrl for ⌥, and beside
//  them the Ctrl+Shift keys Linux terminals use.
//

import Foundation
import TerminalCore

/// Every command the app has, in one table that the menus, the shortcut
/// installer, the command palette and the CLI's key injection all read. A
/// command reached any other way — a button calling a model method directly —
/// is fine, but its key belongs here, so two features can never claim one.
///
/// Keys follow the macOS app's, read through one translation:
/// 1. Alt is ⌘, Ctrl is ⌥, and the Mac's Control stays Ctrl: ⌘T is Alt+T,
///    ⌥⌘] is Ctrl+Alt+], ⌃1 is Ctrl+1. Alt+letter is the shell's Meta key,
///    so a key ⌘ takes on the Mac no longer reaches readline or Emacs here —
///    the user's choice, for one set of keys on both systems. Where two Mac
///    keys would land on one (⌥⌘← and ⌃⌘← both Ctrl+Alt+Left), the rarer
///    command takes Shift+Alt instead.
///    Beside its Mac key, a command keeps a Ctrl+Shift key in the way of
///    Linux terminals (Ctrl+Shift+C, Ctrl+Shift+T), Ctrl+Shift+Alt for the
///    rarer ones — also the user's choice: both sets work. They are this
///    app's own table, not GNOME Terminal's: Ctrl+Shift+N is New Project
///    and Ctrl+Shift+A is Next Agent. The Mac key comes first, and is the
///    one the menus show.
/// 2. Editor and find-bar commands that are plain keys stay *local* to
///    their own widget, so they never fire while a terminal has focus.
/// 3. Bracket and equals keys list both keyvals (`bracketright` and
///    `braceright`), since which one GTK sees depends on Shift and layout.
/// 4. A command is enabled only while it can do something. A disabled
///    action lets its key through to the terminal, so Ctrl+1 with one tab,
///    Ctrl+Alt+Left with one pane, or Alt+G with nothing searched, still
///    reaches the program.
/// `CommandTableTests` enforces the rules, and the duplicates.
///
/// Application accelerators run in GTK's capture phase with global scope,
/// before the focused terminal sees the key, so an app-scope accelerator wins
/// over every widget. That is why the tests forbid any other command, in any
/// scope, from sharing one.
public struct Command {
    /// Where a command's accelerators are installed.
    public nonisolated enum Scope: String, Sendable, CaseIterable {
        /// `gtk_application_set_accels_for_action` on `app.<name>`: works
        /// wherever focus is.
        case app
        /// A local-scope `GtkShortcutController` on each editor and diff
        /// view, so the key reaches the terminal everywhere else.
        case editor
        /// A local-scope controller on the terminal find bar's entry.
        case terminalFindBar
        /// The terminal pane handles these keys itself
        /// (`TerminalPaneShortcut.defaults`). Listed so the key is reserved
        /// and the palette can offer the command; never installed as an
        /// accelerator.
        case pane
    }

    /// How the command runs.
    public enum Action {
        /// The model runs it: `run` mutates the workspace, `isEnabled` says
        /// whether that would do anything now.
        case model(isEnabled: @MainActor (Workspace) -> Bool, run: @MainActor (Workspace) -> Void)
        /// The feature lives outside the model; `run` calls the handler its
        /// package installed with `Workspace.setHook(_:isEnabled:for:)`.
        /// Disabled until then, and whenever `isEnabled` — or the condition
        /// installed with the hook, for what only its package knows — is
        /// false.
        case hook(isEnabled: @MainActor (Workspace) -> Bool)
    }

    public let id: CommandID
    /// The English source string, exactly as it is keyed in the macOS app's
    /// `terminal/Localizable.xcstrings`, so its translations carry over.
    /// `Command.newTitleKeys` lists the few that are not there yet.
    public let titleKey: String
    /// The value for the key's one `%lld` placeholder ("Tab %lld"), or nil
    /// for a key with none.
    public let titleArgument: Int?
    /// GTK accelerator strings (`gtk_accelerator_parse` syntax), the
    /// preferred one first — the one menus display. Empty for a command with
    /// no default key.
    public let accelerators: [String]
    public let scope: Scope
    public let action: Action

    /// The stable name: the GAction name (`app.split-right`), the palette's
    /// ID, and what a settings file would rebind. Never rename one.
    public var name: String { id.rawValue }

    public func isEnabled(in workspace: Workspace) -> Bool {
        switch action {
        case .model(let isEnabled, _): isEnabled(workspace)
        case .hook(let isEnabled): workspace.hasHook(for: id) && isEnabled(workspace) && workspace.hookIsEnabled(id)
        }
    }

    /// Runs the command if it is enabled; does nothing otherwise, so a stale
    /// menu item or a key pressed mid-change is harmless.
    public func run(in workspace: Workspace) {
        guard isEnabled(in: workspace) else { return }
        switch action {
        case .model(_, let run): run(workspace)
        case .hook: workspace.runHook(id)
        }
    }

    init(
        _ id: CommandID, _ titleKey: String, titleArgument: Int? = nil, _ accelerators: [String],
        scope: Scope = .app, _ action: Action
    ) {
        self.id = id
        self.titleKey = titleKey
        self.titleArgument = titleArgument
        self.accelerators = accelerators
        self.scope = scope
        self.action = action
    }

    public static func named(_ id: CommandID) -> Command? {
        all.first { $0.id == id }
    }

    public static func commands(in scope: Scope) -> [Command] {
        all.filter { $0.scope == scope }
    }

    /// Title keys this table uses that the macOS catalog does not have yet.
    /// Each needs a Japanese and Simplified Chinese entry when it is added.
    /// "Toggle Compare Panel" is missing on macOS too: its menu item and
    /// palette entry use it, but it was never extracted into the catalog.
    public static let newTitleKeys: Set<String> = [
        "Quit Terminal", "Toggle Compare Panel", "Project %lld", "Previous Tab in Switcher",
        // The diff view's change navigation is new on Linux.
        "Next Change", "Previous Change",
    ]

    /// Keys the terminal pane binds in its own shortcut table besides copy
    /// and paste (`TerminalPaneShortcut.defaults`): scrollback paging, the
    /// Mac's ⌘PageUp and friends. No command may take them, or the pane would
    /// never see them.
    public static let paneReservedAccelerators = [
        "<Alt>Page_Up", "<Alt>Page_Down", "<Alt>Home", "<Alt>End",
    ]
}

/// A command's stable name. A struct rather than an enum so the numbered
/// commands (`selectTab(3)`) need no case each.
public nonisolated struct CommandID: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    // Projects and sessions.
    public static let newProject = Self(rawValue: "new-project")
    public static let newSession = Self(rawValue: "new-session")
    public static let newWindow = Self(rawValue: "new-window")
    public static let closePane = Self(rawValue: "close-pane")
    public static let quit = Self(rawValue: "quit")
    public static let settings = Self(rawValue: "settings")
    public static let commandPalette = Self(rawValue: "command-palette")
    public static let nextProject = Self(rawValue: "next-project")
    public static let previousProject = Self(rawValue: "prev-project")
    /// Alt+1 through 9; `index` counts from 1, as the key does.
    public static func selectProject(_ index: Int) -> Self { Self(rawValue: "select-project-\(index)") }
    public static let nextAgentNeedingAttention = Self(rawValue: "next-agent-attention")

    // Browser.
    public static let newBrowserTab = Self(rawValue: "new-browser-tab")
    public static let newBrowserPane = Self(rawValue: "new-browser-pane")
    public static let focusAddressBar = Self(rawValue: "focus-address-bar")
    public static let reloadPage = Self(rawValue: "reload-page")
    public static let stopLoading = Self(rawValue: "stop-loading")
    public static let openInDefaultBrowser = Self(rawValue: "open-in-default-browser")

    // Terminal.
    public static let copy = Self(rawValue: "copy")
    public static let paste = Self(rawValue: "paste")
    public static let clearTerminal = Self(rawValue: "clear-terminal")
    public static let find = Self(rawValue: "find")
    /// Find Next of whatever is focused, the Mac's ⌘G; the bars' own
    /// Return runs `findBarNext`.
    public static let findNext = Self(rawValue: "find-next")
    /// Find and Replace in the focused editor, the Mac's ⌥⌘F, from anywhere
    /// in the window; `editorFindAndReplace` is what it runs there.
    public static let findAndReplace = Self(rawValue: "find-and-replace")
    public static let findBarNext = Self(rawValue: "find-bar-next")
    public static let findBarPrevious = Self(rawValue: "find-bar-previous")
    public static let findBarClose = Self(rawValue: "find-bar-close")

    // Editor.
    public static let save = Self(rawValue: "save-file")
    public static let editorFind = Self(rawValue: "editor-find")
    public static let editorFindAndReplace = Self(rawValue: "editor-find-replace")
    public static let editorFindNext = Self(rawValue: "editor-find-next")
    public static let editorFindPrevious = Self(rawValue: "editor-find-previous")
    /// The diff view's next and previous change, a Linux addition.
    public static let nextChange = Self(rawValue: "next-change")
    public static let previousChange = Self(rawValue: "prev-change")

    // View.
    public static let toggleLeftSidebar = Self(rawValue: "toggle-left-sidebar")
    public static let toggleRightSidebar = Self(rawValue: "toggle-sidebar")
    public static let toggleFilesPanel = Self(rawValue: "toggle-files")
    public static let toggleGitPanel = Self(rawValue: "toggle-git")
    public static let toggleComparePanel = Self(rawValue: "toggle-compare")
    public static let toggleInfoPanel = Self(rawValue: "toggle-info")
    /// The debug FPS badge; the macOS palette's ID.
    public static let toggleFPSCounter = Self(rawValue: "toggle-fps-counter")
    public static let zoomIn = Self(rawValue: "zoom-in")
    public static let zoomOut = Self(rawValue: "zoom-out")
    public static let zoomReset = Self(rawValue: "zoom-reset")

    // Tabs and panes.
    public static let splitRight = Self(rawValue: "split-right")
    public static let splitDown = Self(rawValue: "split-down")
    public static let splitLeft = Self(rawValue: "split-left")
    public static let splitUp = Self(rawValue: "split-up")
    public static func focusPane(_ direction: PaneFocusDirection) -> Self {
        Self(rawValue: "focus-pane-\(direction.name)")
    }
    public static let focusPreviousPane = Self(rawValue: "focus-prev-pane")
    public static let focusNextPane = Self(rawValue: "focus-next-pane")
    public static let togglePaneZoom = Self(rawValue: "toggle-pane-zoom")
    public static let equalizePanes = Self(rawValue: "equalize-panes")
    public static func resizePane(_ direction: PaneFocusDirection) -> Self {
        Self(rawValue: "resize-pane-\(direction.name)")
    }
    public static let nextTab = Self(rawValue: "next-tab")
    public static let previousTab = Self(rawValue: "prev-tab")
    /// Ctrl+1 through 9; `index` counts from 1, as the key does.
    public static func selectTab(_ index: Int) -> Self { Self(rawValue: "select-tab-\(index)") }
    public static let tabSwitcher = Self(rawValue: "tab-switcher")
    public static let tabSwitcherPrevious = Self(rawValue: "tab-switcher-prev")
}

extension PaneFocusDirection {
    /// The direction as command names and titles spell it.
    nonisolated var name: String {
        switch self {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        }
    }

    nonisolated var titleWord: String {
        switch self {
        case .left: "Left"
        case .right: "Right"
        case .up: "Up"
        case .down: "Down"
        }
    }

    /// The GDK keyval name of the arrow key.
    nonisolated var arrowKey: String { titleWord }
}

// MARK: - The table

extension Command {
    /// Every command, grouped as the macOS menus group them.
    public static let all: [Command] = projectCommands + terminalCommands + editorCommands
        + viewCommands + paneCommands + tabCommands + browserCommands

    private static func always(_ workspace: Workspace) -> Bool { true }
    private static func hasProject(_ workspace: Workspace) -> Bool { workspace.selectedProject != nil }
    private static func hasSplit(_ workspace: Workspace) -> Bool { workspace.selectedProject?.hasSplitPanes == true }
    private static func canSplit(_ workspace: Workspace) -> Bool { workspace.selectedProject?.canSplit == true }
    /// More than one tab: something for tab navigation to move to.
    private static func hasSeveralTabs(_ workspace: Workspace) -> Bool {
        (workspace.selectedProject?.tabs.count ?? 0) > 1
    }

    private static func hasSeveralProjects(_ workspace: Workspace) -> Bool { workspace.projects.count > 1 }

    /// Whether Close Pane would close something: the focused pane — unless
    /// it is unsaved with no prompt to ask — or, with no tabs, the project.
    private static func canCloseFocused(_ workspace: Workspace) -> Bool {
        guard let project = workspace.selectedProject else { return false }
        guard let content = project.focusedContent else { return true }
        return !content.isDirty || workspace.confirmUnsavedClose != nil
    }

    private static func focused(_ workspace: Workspace) -> PaneContent? {
        workspace.selectedProject?.focusedContent
    }

    private static var projectCommands: [Command] {
        [
            Command(.newProject, "New Project", ["<Alt>n", "<Control><Shift>n"], .model(
                isEnabled: always, run: { $0.newProject() }
            )),
            Command(.newSession, "New Session", ["<Alt>t", "<Control><Shift>t"], .model(
                isEnabled: always, run: { $0.newSession() }
            )),
            // macOS's ⇧⌘N. The app opens the window; the model knows none
            // but its own.
            Command(.newWindow, "New Window", ["<Shift><Alt>n", "<Control><Shift><Alt>n"], .hook(isEnabled: always)),
            // No confirmation, running process or not: a product decision
            // kept from macOS. Disabled while the focused content has
            // unsaved edits and nothing is installed to ask about them: it
            // would stay open (`Project.closeBatch`), so the command would
            // do nothing — and closing it unasked would lose the edits.
            Command(.closePane, "Close Pane", ["<Alt>w", "<Control><Shift>w"], .model(
                isEnabled: canCloseFocused, run: { $0.closeSelectedTab() }
            )),
            Command(.quit, "Quit Terminal", ["<Alt>q", "<Control><Shift>q"], .hook(isEnabled: always)),
            Command(.settings, "Settings…", ["<Alt>comma"], .hook(isEnabled: always)),
            Command(.commandPalette, "Command Palette…", ["<Alt>p", "<Control><Shift>p"], .hook(isEnabled: always)),
            Command(.nextProject, "Next Project", [
                "<Control><Alt>bracketright", "<Control><Alt>braceright", "<Control><Shift><Alt>Page_Down",
            ], .model(
                isEnabled: hasSeveralProjects, run: { $0.selectNextProject() }
            )),
            Command(.previousProject, "Previous Project", [
                "<Control><Alt>bracketleft", "<Control><Alt>braceleft", "<Control><Shift><Alt>Page_Up",
            ], .model(
                isEnabled: hasSeveralProjects, run: { $0.selectPreviousProject() }
            )),
        ] + (1...9).map { number in
            // With one project there is nothing to switch to; with several,
            // the selected one's own key stays taken, as GNOME Terminal does
            // for tabs, so the menu does not grey out the current entry.
            Command(
                .selectProject(number), "Project %lld", titleArgument: number,
                ["<Alt>\(number)"],
                .model(
                    isEnabled: { hasSeveralProjects($0) && $0.projects.count >= number },
                    run: { $0.selectProject(index: number - 1) }
                )
            )
        } + [
            Command(
                .nextAgentNeedingAttention, "Next Agent Needing Attention", ["<Shift><Alt>a", "<Control><Shift>a"],
                .hook(isEnabled: always)
            ),
        ]
    }

    private static var terminalCommands: [Command] {
        let terminalFocused: @MainActor (Workspace) -> Bool = { $0.focusedSession != nil }
        return [
            Command(.copy, "Copy", ["<Alt>c", "<Control><Shift>c"], scope: .pane, .hook(isEnabled: terminalFocused)),
            Command(.paste, "Paste", ["<Alt>v", "<Control><Shift>v"], scope: .pane, .hook(isEnabled: terminalFocused)),
            Command(.clearTerminal, "Clear Terminal", ["<Alt>k", "<Control><Shift>k"], .model(
                isEnabled: terminalFocused, run: { $0.focusedSession?.clear() }
            )),
            // Opens the find bar of whatever is focused, seeded with the
            // selection — which also replaces macOS's Use Selection for Find.
            // The editor packages extend the hook to their own find. Enabled
            // only for what can be searched (`canFind`), so the key reaches
            // a diff, or a file before its editor exists. The one ⌘F of the
            // Mac: an editor's find too, so `editorFind` has no key.
            Command(.find, "Find…", ["<Alt>f", "<Control><Shift>f"], .hook(isEnabled: { $0.canFind })),
            // ⌘G of the Mac, from anywhere in the window, as Find… is: the
            // focused terminal's matches, or the focused editor's. So it has
            // the key, and the bars' and editors' own Find Next have none.
            // In a terminal only once something was searched there (rule 4):
            // before that Alt+G is the program's, Emacs's M-g.
            Command(.findNext, "Find Next", ["<Alt>g"], .model(isEnabled: { workspace in
                if let session = workspace.focusedSession { return session.find?.query.isEmpty == false }
                return workspace.canFind
            }, run: { workspace in
                let id: CommandID = workspace.focusedSession != nil ? .findBarNext : .editorFindNext
                Command.named(id)?.run(in: workspace)
            })),
            Command(
                .findBarNext, "Find Next", ["Return", "KP_Enter"], scope: .terminalFindBar,
                .hook(isEnabled: terminalFocused)
            ),
            Command(
                .findBarPrevious, "Find Previous", ["<Shift>Return", "<Shift>KP_Enter"],
                scope: .terminalFindBar, .hook(isEnabled: terminalFocused)
            ),
            Command(
                .findBarClose, "Close find bar", ["Escape"], scope: .terminalFindBar,
                .hook(isEnabled: terminalFocused)
            ),
        ]
    }

    private static var editorCommands: [Command] {
        // Saving applies to the editable column of a comparison too — which
        // fixes the macOS diff pane whose edits ⌘S could not save.
        let editable: @MainActor (Workspace) -> Bool = {
            switch focused($0) {
            case .file, .compare, .diff: true
            case .session, .browser, nil: false
            }
        }
        let comparing: @MainActor (Workspace) -> Bool = {
            switch focused($0) {
            case .compare, .diff: true
            case .file, .session, .browser, nil: false
            }
        }
        return [
            Command(.save, "Save", ["<Alt>s"], scope: .editor, .hook(isEnabled: editable)),
            Command(.editorFind, "Find…", [], scope: .editor, .hook(isEnabled: editable)),
            // ⌥⌘F of the Mac, from anywhere in the window: off while a
            // terminal is focused, whose output cannot be replaced, so the
            // key is its program's there.
            Command(.findAndReplace, "Find and Replace…", ["<Control><Alt>f"], .model(
                isEnabled: { $0.canReplace },
                run: { Command.named(.editorFindAndReplace)?.run(in: $0) }
            )),
            Command(
                .editorFindAndReplace, "Find and Replace…", [], scope: .editor,
                .hook(isEnabled: editable)
            ),
            Command(.editorFindNext, "Find Next", [], scope: .editor, .hook(isEnabled: editable)),
            // No key, as on macOS: ⇧⌘G is the Git panel's.
            Command(
                .editorFindPrevious, "Find Previous", [], scope: .editor,
                .hook(isEnabled: editable)
            ),
            // Plain keys, local to the diff view (rule 2): a terminal keeps
            // F7 everywhere else.
            Command(.nextChange, "Next Change", ["F7"], scope: .editor, .hook(isEnabled: comparing)),
            Command(
                .previousChange, "Previous Change", ["<Shift>F7"], scope: .editor,
                .hook(isEnabled: comparing)
            ),
        ]
    }

    private static var viewCommands: [Command] {
        func panel(_ id: CommandID, _ title: String, _ keys: [String], _ kind: RightPanel) -> Command {
            Command(id, title, keys, .model(
                isEnabled: { hasProject($0) && $0.availablePanels.contains(kind) },
                run: { $0.togglePanel(kind) }
            ))
        }
        return [
            Command(.toggleLeftSidebar, "Toggle Left Sidebar", ["<Alt>b", "<Control><Shift>b"], .model(
                isEnabled: always, run: { $0.isLeftSidebarVisible.toggle() }
            )),
            Command(.toggleRightSidebar, "Toggle Right Sidebar", ["<Shift><Alt>b", "<Control><Shift><Alt>b"], .model(
                isEnabled: { hasProject($0) && !$0.availablePanels.isEmpty },
                run: { $0.isRightPanelVisible.toggle() }
            )),
            panel(.toggleFilesPanel, "Toggle Files Panel", ["<Shift><Alt>e", "<Control><Shift>e"], .files),
            panel(.toggleGitPanel, "Toggle Git Panel", ["<Shift><Alt>g", "<Control><Shift>g"], .git),
            // Ctrl+Shift+C is the terminal's Copy, so Compare's Linux key is M.
            panel(.toggleComparePanel, "Toggle Compare Panel", ["<Shift><Alt>c", "<Control><Shift>m"], .compare),
            // Ctrl+Shift+I overrides GTK's Inspector key, which runs in the
            // bubble phase after application accelerators.
            panel(.toggleInfoPanel, "Toggle Info Panel", ["<Shift><Alt>i", "<Control><Shift>i"], .info),
            // No key and no menu item, as on macOS: a debug aid the palette
            // offers once the window that draws the badge installs the hook.
            // The palette reads "Hide FPS Counter" while it shows.
            Command(.toggleFPSCounter, "Show FPS Counter", [], .hook(isEnabled: always)),
            // Font zoom: the terminal font, or the sidebar font after a
            // click in a sidebar, as on macOS. Settings owns both
            // sizes. Only Settings knows the sizes, so its hooks carry the
            // condition (`setHook(_:isEnabled:for:)`): at a limit, or
            // already at the default size, the key reaches the shell.
            Command(
                .zoomIn, "Zoom In", ["<Alt>plus", "<Alt>equal", "<Alt>KP_Add"],
                .hook(isEnabled: always)
            ),
            Command(
                .zoomOut, "Zoom Out", ["<Alt>minus", "<Alt>KP_Subtract"],
                .hook(isEnabled: always)
            ),
            Command(.zoomReset, "Actual Size", ["<Alt>0", "<Alt>KP_0"], .hook(isEnabled: always)),
        ]
    }

    /// App accelerators that take a key the desktop binds, on purpose: ⌥⌘
    /// and the arrows are Focus Pane on the Mac, and Ctrl+Alt+arrows switch
    /// workspaces in GNOME, which sees them first. They reach the app once
    /// GNOME's are rebound. Everything else in the table must leave the
    /// desktop's keys alone; the table's tests enforce both halves.
    public static let deliberateDesktopAccelerators: Set<String> = [
        "<Control><Alt>Left", "<Control><Alt>Right", "<Control><Alt>Up", "<Control><Alt>Down",
    ]

    private static var paneCommands: [Command] {
        func split(_ id: CommandID, _ title: String, _ keys: [String], _ edge: PaneDropEdge) -> Command {
            Command(id, title, keys, .model(isEnabled: canSplit, run: {
                $0.selectedProject?.split(toward: edge)
            }))
        }
        var commands = [
            split(.splitRight, "Split Right", ["<Alt>d"], .right),
            split(.splitDown, "Split Down", ["<Shift><Alt>d"], .bottom),
            split(.splitLeft, "Split Left", [], .left),
            split(.splitUp, "Split Up", [], .top),
        ]
        // ⌥⌘ and the arrows. Enabled only toward a pane, so with nothing
        // that way the key goes on to the terminal.
        commands += PaneFocusDirection.allCases.map { direction in
            Command(
                .focusPane(direction), "Focus Pane \(direction.titleWord)", ["<Control><Alt>\(direction.arrowKey)"],
                .model(
                    isEnabled: { $0.selectedProject?.selectedTab?.paneID(toward: direction) != nil },
                    run: { $0.selectedProject?.selectedTab?.focus(direction) }
                )
            )
        }
        commands += [
            Command(
                .focusPreviousPane, "Focus Previous Pane",
                ["<Alt>bracketleft", "<Control><Shift>bracketleft", "<Control><Shift>braceleft"],
                .model(isEnabled: hasSplit, run: { $0.selectedProject?.selectedTab?.focusPrevious() })
            ),
            Command(
                .focusNextPane, "Focus Next Pane",
                ["<Alt>bracketright", "<Control><Shift>bracketright", "<Control><Shift>braceright"],
                .model(isEnabled: hasSplit, run: { $0.selectedProject?.selectedTab?.focusNext() })
            ),
            // Shift+Return alone stays the program's: Claude Code's newline.
            Command(
                .togglePaneZoom, "Toggle Pane Zoom", ["<Shift><Alt>Return", "<Control><Shift>Return"],
                .model(isEnabled: hasSplit, run: { $0.selectedProject?.selectedTab?.toggleZoom() })
            ),
            Command(
                .equalizePanes, "Equalize Panes",
                ["<Control><Alt>equal", "<Control><Alt>plus", "<Control><Shift><Alt>equal", "<Control><Shift><Alt>plus"],
                // Only while it would move a divider (rule 4).
                .model(
                    isEnabled: { $0.selectedProject?.selectedTab?.canEqualize == true },
                    run: { $0.selectedProject?.selectedTab?.equalize() }
                )
            ),
        ]
        // ⌃⌘ and the arrows on the Mac, which would be Ctrl+Alt+arrows here
        // — Focus Pane's — so Shift+Alt+arrows (rule 1).
        commands += PaneFocusDirection.allCases.map { direction in
            Command(
                .resizePane(direction), "Resize Pane \(direction.titleWord)",
                ["<Shift><Alt>\(direction.arrowKey)"],
                .model(
                    isEnabled: { $0.selectedProject?.selectedTab?.canResize(direction) == true },
                    run: { $0.selectedProject?.selectedTab?.resize(direction) }
                )
            )
        }
        return commands
    }

    /// macOS's New Browser Tab (File menu), the palette's New Browser Pane,
    /// and the Browser menu. Every one but New Browser Tab acts on the
    /// focused browser and is enabled only while one is focused, so its key
    /// reaches a terminal everywhere else: Alt+L and Alt+R, the Mac's ⌘L
    /// and ⌘R, stay readline's in a terminal.
    private static var browserCommands: [Command] {
        let browserFocused: @MainActor (Workspace) -> Bool = { $0.selectedBrowser != nil }
        return [
            // No key, as on macOS.
            Command(.newBrowserTab, "New Browser Tab", [], .model(
                isEnabled: always, run: { $0.newBrowserTab() }
            )),
            Command(.newBrowserPane, "New Browser Pane", [], .model(
                isEnabled: canSplit, run: { $0.newBrowserPane() }
            )),
            Command(.focusAddressBar, "Focus Address Bar", ["<Alt>l", "<Control><Shift>l"], .model(
                isEnabled: browserFocused, run: { $0.selectedBrowser?.focusAddressBar() }
            )),
            Command(.reloadPage, "Reload Page", ["<Alt>r", "<Control><Shift>r"], .model(
                isEnabled: browserFocused, run: { $0.selectedBrowser?.reload() }
            )),
            Command(.stopLoading, "Stop Loading", [], .model(
                isEnabled: browserFocused, run: { $0.selectedBrowser?.stopLoading() }
            )),
            // The desktop's handler is the app's to call. Only a web page
            // goes: an http or https address (`BrowserTab.shareURL`).
            Command(
                .openInDefaultBrowser, "Open in Default Browser", [],
                .hook(isEnabled: { $0.selectedBrowser?.shareURL != nil })
            ),
        ]
    }

    private static var tabCommands: [Command] {
        [
            Command(.nextTab, "Next Tab", ["<Shift><Alt>bracketright", "<Shift><Alt>braceright"], .model(
                isEnabled: hasSeveralTabs, run: { $0.selectedProject?.selectNext() }
            )),
            Command(.previousTab, "Previous Tab", ["<Shift><Alt>bracketleft", "<Shift><Alt>braceleft"], .model(
                isEnabled: hasSeveralTabs, run: { $0.selectedProject?.selectPrevious() }
            )),
        ] + (1...9).map { number in
            // ⌃1–⌃9, as on the Mac; only with tabs to choose between, so a
            // single tab leaves the key to the terminal.
            Command(
                .selectTab(number), "Tab %lld", titleArgument: number, ["<Control>\(number)"],
                .model(
                    isEnabled: { hasSeveralTabs($0) && ($0.selectedProject?.tabs.count ?? 0) >= number },
                    run: { $0.selectedProject?.select(index: number - 1) }
                )
            )
        } + [
            // The most-recently-used switcher needs the Control key's
            // release, which an accelerator cannot see; the accelerator only
            // opens it, and the switcher's own key controller does the rest.
            // One tab has nowhere to switch to.
            Command(.tabSwitcher, "Tab switcher", ["<Control>Tab"], .hook(isEnabled: hasSeveralTabs)),
            Command(
                .tabSwitcherPrevious, "Previous Tab in Switcher",
                ["<Control><Shift>Tab", "<Control><Shift>ISO_Left_Tab"], .hook(isEnabled: hasSeveralTabs)
            ),
        ]
    }
}
