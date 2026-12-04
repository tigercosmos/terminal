//
//  ShellCheck+Review.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import PanelCompare
import PanelFiles
import PanelGit
import ShellDiff
import ShellEditor
import ShellPanels
import ShellSessions
import SurfacePointer
import TerminalApp
import TerminalCore
import WorkspaceModel

extension Keysym {
    static let f3: UInt = 0xffc0
    static let f7: UInt = 0xffc4
    static let backSpace: UInt = 0xff08
    static let home: UInt = 0xff50
    static let end: UInt = 0xff57
}

/// What the review steps leave behind for the relaunch to find.
struct ReviewExpectation {
    var projectIndex: Int
    var notesPath: String
    var notesSelection: Int
    var diffPath: String
    var comparePath: String
    var panel: RightPanel
    var panelWidth: Int
}

/// A raw-mode program in a terminal that logs every read's bytes, so what
/// reached the program is known exactly: `ShellCheck.keyProbe`.
@MainActor
final class KeyProbe {
    let log: String

    init(log: String) {
        self.log = log
    }

    var reads: [String] {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}

extension ShellCheck {
    // MARK: - The repository

    /// Runs git with no user or system configuration, in `directory`.
    @discardableResult
    func git(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        process.environment = [
            "HOME": "\(root)/home", "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.runWithDefaultSignals()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw CheckFailure("git \(arguments.joined(separator: " ")): \(text)") }
        return text
    }

    var repository: String { "\(root)/work/repo" }

    /// A throwaway repository with its own identity, no hooks, a `base`
    /// branch one commit behind `main`, and a bare remote it tracks.
    func makeRepository() throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: "\(repository)/src", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: "\(root)/work/plain", withIntermediateDirectories: true)
        try Data("plain\n".utf8).write(to: URL(fileURLWithPath: "\(root)/work/plain/only-here.txt"))
        try manager.createDirectory(atPath: "\(root)/work/no-hooks", withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repository)
        for (key, value) in [
            ("user.name", "Shell Check"), ("user.email", "shell-check@example.invalid"),
            ("commit.gpgsign", "false"), ("core.hooksPath", "\(root)/work/no-hooks"),
        ] {
            try git(["config", key, value], in: repository)
        }
        let lines = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try Data(lines.utf8).write(to: URL(fileURLWithPath: "\(repository)/a.txt"))
        try Data("bee\n".utf8).write(to: URL(fileURLWithPath: "\(repository)/b.txt"))
        try Data("# Notes\n\nfirst draft\nfind me, find me\n".utf8).write(to: URL(fileURLWithPath: "\(repository)/notes.md"))
        try Data("let x = 1\n".utf8).write(to: URL(fileURLWithPath: "\(repository)/src/main.swift"))
        try Data("Read me.\n".utf8).write(to: URL(fileURLWithPath: "\(repository)/readme.txt"))
        try git(["add", "-A"], in: repository)
        try git(["commit", "-q", "-m", "initial"], in: repository)
        try git(["branch", "base"], in: repository)
        try Data("bee, changed on main\n".utf8).write(to: URL(fileURLWithPath: "\(repository)/b.txt"))
        try git(["commit", "-q", "-am", "second"], in: repository)
        try git(["init", "-q", "--bare", "\(root)/work/remote.git"], in: "\(root)/work")
        try git(["remote", "add", "origin", "\(root)/work/remote.git"], in: repository)
        try git(["push", "-q", "-u", "origin", "main"], in: repository)
    }

    // MARK: - Widgets

    var gitPanel: GitPanel? { window.panelHost.panel(for: .git) as? GitPanel }
    var filesPanel: FilesPanel? { window.panelHost.panel(for: .files) as? FilesPanel }
    var comparePanel: ComparePanel? { window.panelHost.panel(for: .compare) as? ComparePanel }

    /// A label under `root` reading exactly `text`, mapped.
    func label(_ text: String, in root: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: root, type: gtk_label_get_type()).first {
            Self.labelText($0) == text && gtk_widget_get_mapped($0) != 0
        }
    }

    /// Where `widget`'s centre is on the nested server's root window.
    func rootCenter(of widget: UnsafeMutablePointer<GtkWidget>) -> (x: Int, y: Int)? {
        guard let native = gtk_widget_get_native(widget), let input else { return nil }
        let nativeWidget = terminal_gtk_widget(UnsafeMutableRawPointer(native))!
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(
            widget, nativeWidget, Double(gtk_widget_get_width(widget)) / 2, Double(gtk_widget_get_height(widget)) / 2,
            &x, &y
        ) != 0 else { return nil }
        var dx = 0.0
        var dy = 0.0
        gtk_native_get_surface_transform(native, &dx, &dy)
        guard let surface = gtk_native_get_surface(native), terminal_gdk_surface_is_x11(surface) != 0 else { return nil }
        let origin = input.rootPosition(of: gdk_x11_surface_get_xid(surface))
        return (origin.x + Int(x + dx), origin.y + Int(y + dy))
    }

    /// A real click on `widget`'s centre.
    func click(_ widget: UnsafeMutablePointer<GtkWidget>, count: Int = 1) async throws {
        let input = try unwrap(input, "the injector")
        let point = try unwrap(rootCenter(of: widget), "a point for the widget")
        input.move(toRootX: point.x, y: point.y)
        await settle(0.08)
        for _ in 0..<count {
            input.button(1, down: true)
            input.button(1, down: false)
            await settle(0.05)
        }
        await settle(0.25)
    }

    /// Clicks the row labelled `text` until `condition` holds: a list
    /// still settling — line counts arriving, a refresh's splice — can move
    /// a row from under a click, as it can from under a person's.
    func clickRow(
        _ text: String, in root: UnsafeMutablePointer<GtkWidget>, until what: String, _ condition: @escaping () -> Bool
    ) async throws {
        for _ in 0..<3 {
            try await until("\(text)'s row") { [self] in label(text, in: root) != nil }
            try await click(try unwrap(label(text, in: root), "\(text)'s row"))
            if (try? await until(what, timeout: 2, condition)) != nil { return }
        }
        try await until(what, condition)
    }

    /// Whether `widget` or one of its ancestors carries `cssClass`.
    func hasClassUp(_ widget: UnsafeMutablePointer<GtkWidget>, _ cssClass: String) -> Bool {
        var current: UnsafeMutablePointer<GtkWidget>? = widget
        while let node = current {
            if gtk_widget_has_css_class(node, cssClass) != 0 { return true }
            current = gtk_widget_get_parent(node)
        }
        return false
    }

    func focusedWidget() -> UnsafeMutablePointer<GtkWidget>? {
        gtk_window_get_focus(window.window)
    }

    func isFocus(inside root: UnsafeMutablePointer<GtkWidget>) -> Bool {
        guard let focus = focusedWidget() else { return false }
        return focus == root || gtk_widget_is_ancestor(focus, root) != 0
    }

    /// The tab strip's unsaved dot on `tab`.
    func tabNeedsAttention(_ tab: PaneTab) -> Bool {
        window.tabs.stripTab(tab.id)?.isDirty ?? false
    }

    func fileSurface(_ file: FileTab?) -> FileSurface? { file?.surface as? FileSurface }

    /// The caret's offset in characters in a text view's buffer.
    func caretOffset(_ view: UnsafeMutablePointer<GtkWidget>) -> Int {
        let buffer = gtk_text_view_get_buffer(terminal_gtk_text_view(UnsafeMutableRawPointer(view)))
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_mark(buffer, &iter, gtk_text_buffer_get_insert(buffer))
        return Int(gtk_text_iter_get_offset(&iter))
    }

    func caretLine(_ view: UnsafeMutablePointer<GtkWidget>) -> Int {
        let buffer = gtk_text_view_get_buffer(terminal_gtk_text_view(UnsafeMutableRawPointer(view)))
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_mark(buffer, &iter, gtk_text_buffer_get_insert(buffer))
        return Int(gtk_text_iter_get_line(&iter))
    }

    /// A key probe running in `session`, ready.
    func startProbe(in session: TerminalSession, named name: String) async throws -> KeyProbe {
        let script = "\(root)/keyprobe.py"
        if !FileManager.default.fileExists(atPath: script) {
            FileManager.default.createFile(atPath: script, contents: Data(Self.keyProbe.utf8))
        }
        let log = "\(root)/\(name).log"
        FileManager.default.createFile(atPath: log, contents: Data())
        try await run("python3 \(script) \(log)", in: session, expecting: "PROBE-READY")
        return KeyProbe(log: log)
    }

    /// The probe has read nothing since `count`: a sentinel key, sent once
    /// the terminal has the keyboard again, must be the next read.
    func expectProbeSawNothing(_ probe: KeyProbe, since count: Int, on tab: PaneTab, _ what: String) async throws {
        let input = try unwrap(input, "the injector")
        try await untilGTKFocus(on: tab)
        input.tap(UInt(Character("x").asciiValue!))
        try await until("the sentinel to arrive") { probe.reads.count > count }
        let got = Array(probe.reads.dropFirst(count))
        expect(got == ["78"], "\(what), and the program saw none of it (read \(got))")
    }

    /// The toplevel windows that are visible, other than the main window.
    func otherWindows() -> [UnsafeMutablePointer<GtkWindow>] {
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var found: [UnsafeMutablePointer<GtkWindow>] = []
        var node = toplevels
        while let current = node {
            if let data = current.pointee.data, let candidate = terminal_gtk_window(data),
               candidate != window.window, gtk_widget_get_visible(terminal_gtk_widget(data)) != 0 {
                found.append(candidate)
            }
            node = current.pointee.next
        }
        return found
    }

    /// The command palette's window, while it is shown: an undecorated
    /// transient of the main window holding a search entry.
    func paletteWindow() -> UnsafeMutablePointer<GtkWindow>? {
        otherWindows().first { candidate in
            gtk_window_get_transient_for(candidate) == window.window
                && !descendants(of: terminal_gtk_widget(UnsafeMutableRawPointer(candidate)), type: gtk_search_entry_get_type()).isEmpty
                && terminal_object_is_a(UnsafeMutableRawPointer(candidate), gtk_dialog_get_type()) == 0
        }
    }

    // MARK: - The step

    /// The review features through the real window, in a project of their
    /// own so the steps after find the first project as they left it.
    func reviewFeatures() async throws {
        let home = try unwrap(workspace.selectedProject, "the first project")
        do {
            try await reviewFeatures(returningTo: home)
        } catch {
            // The steps after start from the first project, whatever failed.
            workspace.select(projectID: home.id)
            throw error
        }
    }

    private func reviewFeatures(returningTo home: Project) async throws {
        try makeRepository()
        let input = try unwrap(input, "the injector")
        let project = workspace.newProject()
        let tab = try unwrap(project.selectedTab, "the review project's tab")
        let session = try unwrap(project.selectedSession, "its terminal")
        try await untilGTKFocus(on: tab)
        try await untilPrompt(session)
        let host = window.panelHost

        // The right panel follows the terminal's directory.
        try await run("cd \(root)/work/plain && echo IN-PLAIN", in: session, expecting: "IN-PLAIN")
        let plain = "\(root)/work/plain"
        try await until("the shell to report plain") { session.workingDirectory == plain }
        // The Mac's ⇧⌘E, G, C and B, with Alt for ⌘.
        let shiftAlt = [Keysym.shiftL, Keysym.altL]
        input.tap(UInt(Character("e").asciiValue!), holding: shiftAlt)
        try await until("the Files panel to open") { [self] in
            workspace.isRightPanelVisible && workspace.rightPanel == .files && gtk_widget_get_mapped(host.widget) != 0
        }
        expect(host.width == WindowState.defaultRightPanelWidth, "Shift+Alt+E opens the Files panel, \(host.width) px wide")
        let files = try unwrap(filesPanel, "the Files panel")
        try await until("the panel to follow the terminal") { host.location?.localPath == plain }
        try await until("the plain directory's tree") { [self] in label("only-here.txt", in: files.widget) != nil }
        expect(true, "the Files panel shows the terminal's directory")
        try await run("cd \(repository) && echo IN-REPO", in: session, expecting: "IN-REPO")
        try await until("the panel to follow cd", timeout: 6) { host.location?.localPath == self.repository }
        try await until("the repository's tree", timeout: 6) { [self] in
            label("notes.md", in: files.widget) != nil && label("only-here.txt", in: files.widget) == nil
        }
        expect(true, "and follows a cd into the repository, showing its tree")
        try await run("echo made > created-by-shell.txt && echo MADE", in: session, expecting: "MADE")
        try await until("the new file in the tree", timeout: 6) { [self] in
            label("created-by-shell.txt", in: files.widget) != nil
        }
        expect(true, "a file a command created appears once the command finishes")
        try removeCheckFile("\(repository)/created-by-shell.txt")

        // A click selects a file's row, Return opens it in an editor tab,
        // and the row stays marked while that tab is focused.
        try await placeAndFocusWindow()
        try await clickRow("readme.txt", in: files.widget, until: "the row to take the keyboard") { [self] in
            label("readme.txt", in: files.widget).map { isFocus(inside: files.widget) && gtk_widget_get_mapped($0) != 0 } ?? false
        }
        input.tap(Keysym.returnKey)
        try await until("readme.txt's editor tab") { [self] in
            if case .file(let file)? = workspace.selectedProject?.focusedContent { return file.path == "\(repository)/readme.txt" }
            return false
        }
        expect(true, "Return on a file row in the Files panel opens it in an editor tab")
        try await until("its row marked") { [self] in
            label("readme.txt", in: files.widget).map { hasClassUp($0, "terminal-files-current") } ?? false
        }
        expect(true, "and the row is marked while that tab is focused")
        project.select(tabID: tab.id)
        try await until("the mark to go with the tab") { [self] in
            label("readme.txt", in: files.widget).map { !hasClassUp($0, "terminal-files-current") } ?? false
        }
        expect(true, "and unmarked once the terminal's tab is")
        try await untilGTKFocus(on: tab)

        // The panel keys switch panels and never reach the shell.
        let probe = try await startProbe(in: session, named: "panel-keys")
        var count = probe.reads.count
        input.tap(UInt(Character("g").asciiValue!), holding: shiftAlt)
        try await until("the Git panel") { [self] in workspace.rightPanel == .git && workspace.isRightPanelVisible }
        input.tap(UInt(Character("c").asciiValue!), holding: shiftAlt)
        try await until("the Compare panel") { [self] in workspace.rightPanel == .compare }
        input.tap(UInt(Character("e").asciiValue!), holding: shiftAlt)
        try await until("the Files panel again") { [self] in workspace.rightPanel == .files }
        input.tap(UInt(Character("e").asciiValue!), holding: shiftAlt)
        try await until("the panel to close") { [self] in !workspace.isRightPanelVisible }
        try await until("the host to hide") { gtk_widget_get_visible(host.widget) == 0 }
        input.tap(UInt(Character("b").asciiValue!), holding: shiftAlt)
        try await until("the right sidebar back") { [self] in workspace.isRightPanelVisible }
        try await expectProbeSawNothing(
            probe, since: count, on: tab,
            "Shift+Alt+G, C and E switch panels, E again closes it, Shift+Alt+B opens it"
        )
        input.tap(UInt(Character("q").asciiValue!))
        try await untilPrompt(session, "the prompt after the probe")

        try await gitPanelFlows(project: project, session: session)
        try await comparisonFlows(project: project, session: session)
        let notes = try await editorFlows(project: project, tab: tab, session: session)
        try await paletteFlows(project: project, tab: tab, session: session)
        try await commandLineFlows(project: project, tab: tab, session: session)
        try await unsavedQuitAsks(project: project, notes: notes)

        // What the relaunch must bring back.
        host.width = 320
        workspace.rightPanel = .git
        let diffTab = try unwrap(project.tabs.first { $0.allContents.contains(where: \.isDiff) }, "a diff tab")
        let compareTab = try unwrap(
            project.tabs.first { $0.allContents.contains { if case .compare = $0 { true } else { false } } },
            "a compare tab"
        )
        let diffPath: String = if case .diff(let diff)? = diffTab.allContents.first(where: \.isDiff) { diff.path } else { "" }
        let comparePath: String = compareTab.allContents.compactMap { content -> String? in
            if case .compare(let compare) = content { return compare.path }
            return nil
        }.first ?? ""
        let selection = try unwrap(notes.editorState?.selectionLocation, "the notes file's saved caret")
        reviewExpectation = ReviewExpectation(
            projectIndex: try unwrap(workspace.projects.firstIndex { $0 === project }, "the project's index"),
            notesPath: notes.path, notesSelection: selection, diffPath: diffPath, comparePath: comparePath,
            panel: .git, panelWidth: 320
        )

        // Back where the steps after expect to start.
        workspace.select(projectID: home.id)
        try await until("project one") { [self] in workspace.selectedProject === home }
        try await untilGTKFocus(on: try unwrap(home.selectedTab, "project one's tab"))
    }

    // MARK: - Git

    func gitPanelFlows(project: Project, session: TerminalSession) async throws {
        let input = try unwrap(input, "the injector")
        let git = try unwrap(gitPanel, "the Git panel")
        let files = try unwrap(filesPanel, "the Files panel")
        activate("toggle-git")
        try await until("the Git panel") { [self] in workspace.rightPanel == .git && workspace.isRightPanelVisible }
        try await run(
            "echo 'line 31' >> a.txt && echo fresh > untracked.txt && echo CHANGED", in: session, expecting: "CHANGED"
        )
        try await until("the Git panel to list both", timeout: 8) {
            Set(git.model.changedEntries.map(\.path)) == ["a.txt", "untracked.txt"]
                && self.label("untracked.txt", in: git.widget) != nil && self.label("a.txt", in: git.widget) != nil
        }
        expect(true, "the Git panel lists a modified and an untracked file after a command changes them")

        // A changed file's row opens its diff: one click, as macOS's row
        // buttons act on one.
        try await clickRow("a.txt", in: git.widget, until: "the diff tab") { [self] in
            if case .diff(let diff)? = workspace.selectedProject?.focusedContent { return diff.path == "a.txt" && diff.sides == .unstaged }
            return false
        }
        expect(true, "activating a changed file's row opens its diff tab")
        let diffTab = try unwrap(project.selectedTab, "the diff tab")
        let diff = try unwrap(diffTab.allContents.first.flatMap { content -> CompareTab? in
            if case .diff(let compare) = content { return compare }
            return nil
        }, "the diff")
        try await until("the diff to load") { diff.hasLoaded && diff.surface is DiffSurface }
        try await shoot("diff-tab")

        // Staging through the panel moves the rows to Staged.
        gtk_widget_activate_action_variant(git.widget, "git.stage-all", nil)
        try await until("the rows to move to Staged", timeout: 8) {
            git.model.changedEntries.isEmpty && Set(git.model.stagedEntries.map(\.path)) == ["a.txt", "untracked.txt"]
        }
        expect(true, "staging through the panel moves the rows to Staged")

        // The commit box: a message, then Alt+Return, as real keys.
        try await placeAndFocusWindow()
        let textView = try unwrap(
            descendants(of: git.widget, type: gtk_text_view_get_type()).first { gtk_widget_get_mapped($0) != 0 },
            "the commit box"
        )
        try await click(textView)
        try await until("the commit box to take the keyboard") { [self] in focusedWidget() == textView }
        input.type("Check commit")
        input.tap(Keysym.returnKey, holding: [Keysym.altL])
        try await until("the commit", timeout: 10) {
            git.model.stagedEntries.isEmpty && git.model.changedEntries.isEmpty
                && git.model.recentCommits.first?.subject == "Check commit"
        }
        expect(
            (try? self.git(["log", "-1", "--format=%s"], in: repository))?.trimmingCharacters(in: .whitespacesAndNewlines)
                == "Check commit",
            "Alt+Return in the commit box commits, the lists clear, and the commit is the most recent"
        )
        if label("Check commit", in: git.widget) == nil, let header = label("RECENT COMMITS", in: git.widget) {
            try await click(header)
        }
        try await until("the commit in the recent list") { [self] in label("Check commit", in: git.widget) != nil }
        expect(true, "and shows among the recent commits")
        try await emojiCommitShowsWhole(git)

        // The Files panel's badges agree with the Git panel's lists.
        try await run("echo again >> b.txt && echo AGAIN", in: session, expecting: "AGAIN")
        try await until("Git to see b.txt", timeout: 8) { git.model.changedEntries.map(\.path) == ["b.txt"] }
        activate("toggle-files")
        try await until("the Files panel") { [self] in workspace.rightPanel == .files }
        try await until("the badges", timeout: 8) {
            Set(files.gitStatus.fileDecorations.keys) == Set(git.model.fileDecorations.keys)
                && !files.gitStatus.fileDecorations.isEmpty
        }
        expect(
            true,
            "the Files panel's badges agree with the Git panel (\(files.gitStatus.fileDecorations.keys.sorted()))"
        )
        expect(
            files.gitStatus === git.model && !files.drivesGitStatus,
            "they are the Git panel's own model, which the window reads once per command, not a second one"
        )
        try await shoot("files-panel-diff")
    }

    /// A commit whose subject and author carry emoji — a variation
    /// selector, ZWJ sequences, a keycap, a tag flag, a skin tone — and
    /// script joiners lists with each drawn whole, while an override in the
    /// same subject still shows as U+FFFD. An empty commit: the working
    /// tree the steps after this read is unchanged.
    func emojiCommitShowsWhole(_ git: GitPanel) async throws {
        let written = "Ship \u{2714}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 1\u{FE0F}\u{20E3} "
            + "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} \u{0915}\u{094D}\u{200D}\u{0937} "
            + "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}"
        let author = "Ana \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}"
        try self.git(
            ["-c", "user.name=\(author)", "commit", "-q", "--allow-empty", "-m", "\(written) \u{202E}gol"], in: repository
        )
        // A commit from outside the app changes no file the panel hears
        // about; its refresh button asks again, as this does.
        git.model.refresh()
        try await until("the emoji commit", timeout: 10) { git.model.recentCommits.first?.subject == "\(written) \u{202E}gol" }
        try await until("the emoji commit's row") { [self] in label("\(written) \u{FFFD}gol", in: git.widget) != nil }
        let meta = descendants(of: git.widget, type: gtk_label_get_type()).contains {
            Self.labelText($0).hasPrefix("· \(author) ·") && gtk_widget_get_mapped($0) != 0
        }
        expect(meta, "a commit's emoji subject and author show whole in the history, its override as U+FFFD")
        try await shoot("git-history-emoji")
    }

    // MARK: - Comparisons

    func comparisonFlows(project: Project, session: TerminalSession) async throws {
        let input = try unwrap(input, "the injector")
        let host = window.panelHost

        // A Git panel request, as a row's "Open Changes" makes it: b.txt's
        // unstaged change, edited on the right and saved.
        let opened = host.services.openComparison(PanelComparison(
            repository: GitDirectory(repository), path: "b.txt", sides: .unstaged
        ))
        expect(opened, "the app opens comparisons for the panels")
        try await until("b.txt's diff") { [self] in
            if case .diff(let diff)? = workspace.selectedProject?.focusedContent { return diff.path == "b.txt" }
            return false
        }
        let diffTab = try unwrap(project.selectedTab, "the diff's tab")
        guard case .diff(let diff)? = diffTab.focusedContent else { throw CheckFailure("no diff") }
        let surface = try unwrap(diff.surface as? DiffSurface, "the diff surface")
        try await until("its columns") { diff.hasLoaded && surface.layout != nil }
        try await placeAndFocusWindow()
        surface.focus()
        try await until("the right column to take the keyboard") { surface.hasFocus }
        let column = try unwrap(focusedWidget(), "the right column")
        // b.txt's change is the line appended after its first: the caret,
        // at the top once the text is in, lands there. (Line 0 used to pass
        // with F7 never arriving — the text view's own F7 binding took it.)
        try await until("the caret at the top") { [self] in caretLine(column) == 0 }
        input.tap(Keysym.f7)
        try await until("F7 to reach the change") { [self] in caretLine(column) == 1 }
        expect(true, "F7 moves to the next change")
        input.tap(Keysym.end, holding: [Keysym.controlL])
        input.type("edited in the diff")
        try await until("the edit") { diff.isDirty }
        try await until("the tab's dirty mark") { [self] in tabNeedsAttention(diffTab) }
        expect(true, "typing in a diff's right column makes it dirty, and its tab shows it")
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.altL])
        try await until("the save") { !diff.isDirty }
        let saved = (try? String(contentsOfFile: "\(repository)/b.txt", encoding: .utf8)) ?? ""
        expect(saved.contains("edited in the diff"), "Alt+S saves a Git panel diff's edits to the file")
        try await until("the dirty mark to go") { [self] in !tabNeedsAttention(diffTab) }

        // The same request again reuses the tab.
        let tabs = project.tabs.count
        host.services.openComparison(PanelComparison(repository: GitDirectory(repository), path: "b.txt", sides: .unstaged))
        expect(project.tabs.count == tabs && project.selectedTab === diffTab, "the same comparison reuses its tab")

        // The Compare panel: a branch as the target, its files, one opened.
        activate("toggle-compare")
        try await until("the Compare panel") { [self] in workspace.rightPanel == .compare && workspace.isRightPanelVisible }
        let compare = try unwrap(comparePanel, "the Compare panel")
        try await until("the panel to find the repository", timeout: 8) { [self] in
            compare.model.isRepo && (label("Choose Target…", in: compare.widget) != nil || compare.model.target != nil)
        }
        try await placeAndFocusWindow()
        // "Choose Target…" before a target is chosen, else the header's
        // title, which names the target and opens the same picker. The
        // model remembers a repository's target, so either may show.
        let buttons = descendants(of: compare.widget, type: gtk_button_get_type()).filter { gtk_widget_get_mapped($0) != 0 }
        let chooser = try unwrap(
            buttons.first { widgetLabels(in: $0).contains("Choose Target…") }
                ?? buttons.first { gtk_widget_has_css_class($0, "terminal-compare-title-button") != 0 },
            "the Choose Target button (\(widgetLabels(in: compare.widget).filter { !$0.isEmpty }))"
        )
        gtk_widget_activate(chooser)
        try await until("the picker's field") { [self] in
            focusedWidget().map { descendants(of: compare.widget, type: gtk_search_entry_get_type()).contains($0) || isFocus(inside: compare.widget) } ?? false
        }
        input.type("base")
        await settle(0.3)
        input.tap(Keysym.returnKey)
        try await until("the target", timeout: 8) { compare.model.target?.displayName.contains("base") == true }
        try await until("the files that differ", timeout: 8) { [self] in
            compare.model.entries.map(\.path).contains("b.txt") && label("b.txt", in: compare.widget) != nil
        }
        expect(
            Set(compare.model.entries.map(\.path)).isSuperset(of: ["a.txt", "b.txt", "untracked.txt"]),
            "choosing a branch as the target lists the files that differ from it (\(compare.model.entries.map(\.path)))"
        )
        try await clickRow("a.txt", in: compare.widget, until: "the compare tab") { [self] in
            if case .compare(let tab)? = workspace.selectedProject?.focusedContent { return tab.path == "a.txt" }
            return false
        }
        guard case .compare(let comparison)? = project.focusedContent else { throw CheckFailure("no comparison") }
        try await until("the comparison to load") { comparison.hasLoaded }
        expect(
            comparison.targetName == "base" && comparison.showsWorkingTree && comparison.isEditable
                && comparison.document.path == "\(repository)/a.txt",
            "it opens a compare tab: the target on the left (\(comparison.targetName)), the working file on the right"
        )
    }

    // MARK: - The editor

    func editorFlows(project: Project, tab: PaneTab, session: TerminalSession) async throws -> FileTab {
        let input = try unwrap(input, "the injector")
        let notesPath = "\(repository)/notes.md"
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)

        // A path the terminal printed, opened from its context menu.
        // Relative, as a program prints it: resolved in the terminal's
        // directory, as a Ctrl-click resolves it.
        try await run("echo PRINTED-$((1+1)) notes.md", in: session, expecting: "PRINTED-2 notes.md")
        let terminal = try unwrap(surface(session), "the terminal surface")
        let link = PointerLink(value: "notes.md", startLine: 0, startColumn: 0, endLine: 0, endColumn: 8)
        g_object_unref(UnsafeMutableRawPointer(terminal.clipboard.contextMenuModel(link: link)))
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-tab", nil)
        try await until("the file tab") { [self] in
            if case .file(let file)? = workspace.selectedProject?.focusedContent { return file.path == notesPath }
            return false
        }
        let fileTab = try unwrap(project.selectedTab, "the file's tab")
        guard case .file(let notes)? = fileTab.focusedContent else { throw CheckFailure("no file") }
        let editor = try unwrap(fileSurface(notes), "the editor")
        try await until("the text") { editor.page == .text && editor.buffer.text.hasPrefix("# Notes") }
        expect(true, "New File Tab on a path printed in the terminal opens it in an editor tab")

        // Typing, the dirty mark, Alt+S.
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor to take the keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.tap(Keysym.home, holding: [Keysym.controlL])
        input.type("hello ")
        try await until("the edit") { notes.isDirty && editor.buffer.text.hasPrefix("hello # Notes") }
        try await until("the tab's dirty mark") { [self] in tabNeedsAttention(fileTab) }
        expect(true, "typing edits the file, and its tab shows the dirty mark")
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.altL])
        try await until("the save") { !notes.isDirty }
        expect(
            ((try? String(contentsOfFile: notesPath, encoding: .utf8)) ?? "").hasPrefix("hello # Notes"),
            "Alt+S writes it to disk"
        )
        try await until("the caret to be saved in the tab") { notes.editorState?.selectionLocation == 6 }
        expect(true, "and the caret's place is kept for the session (\(notes.editorState?.selectionLocation ?? -1))")

        // An outside change under unsaved edits: the bar.
        input.type("x")
        try await until("dirty again") { notes.isDirty }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: notesPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("changed outside\n".utf8))
        try handle.close()
        try await until("the changed-on-disk bar", timeout: 8) { editor.barMessage != nil && notes.document.changedOnDisk }
        expect(true, "an outside change under unsaved edits shows the bar (\(editor.barMessage ?? ""))")
        // Overwrite, as the bar offers: the file becomes the buffer again.
        let overwrite = try unwrap(
            descendants(of: editor.widget, type: gtk_button_get_type()).first { button in
                gtk_widget_get_mapped(button) != 0 && widgetLabels(in: button).contains { $0.hasPrefix("Overwrite") || $0 == "Save Anyway" }
            },
            "the bar's overwrite button (\(widgetLabels(in: editor.widget).filter { !$0.isEmpty }))"
        )
        gtk_widget_activate(overwrite)
        try await until("the overwrite") { !notes.isDirty && editor.barMessage == nil }
        expect(true, "and Overwrite saves the editor's text over it")

        // Find and replace with the editor's keys.
        input.tap(UInt(Character("f").asciiValue!), holding: [Keysym.altL])
        try await until("the editor's find field") { [self] in
            focusedWidget().map { gtk_widget_is_ancestor($0, editor.widget) != 0 && $0 != editor.sourceView } ?? false
        }
        input.type("find me")
        input.tap(Keysym.returnKey)
        try await until("a match selected") { [self] in
            let buffer = editor.buffer.textBuffer
            var start = GtkTextIter()
            var end = GtkTextIter()
            guard gtk_text_buffer_get_selection_bounds(buffer, &start, &end) != 0,
                  let text = gtk_text_buffer_get_text(buffer, &start, &end, 0) else { return false }
            defer { g_free(text) }
            _ = self
            return String(cString: text) == "find me"
        }
        // Alt+G, the app's Find Next, steps to the line's second match.
        func selectionStart() -> Int32 {
            var start = GtkTextIter()
            var end = GtkTextIter()
            gtk_text_buffer_get_selection_bounds(editor.buffer.textBuffer, &start, &end)
            return gtk_text_iter_get_offset(&start)
        }
        let firstMatch = selectionStart()
        input.tap(UInt(Character("g").asciiValue!), holding: [Keysym.altL])
        try await until("Alt+G to select the next match") { selectionStart() != firstMatch }
        expect(true, "Alt+F finds in the editor, Return selects the match, Alt+G goes on to the next")
        input.tap(UInt(Character("f").asciiValue!), holding: [Keysym.controlL, Keysym.altL])
        try await until("the replace row") { [self] in
            descendants(of: editor.widget, type: gtk_button_get_type()).contains { button in
                gtk_widget_get_mapped(button) != 0 && widgetLabels(in: button).contains("Replace All")
            }
        }
        try await shoot("editor-find-bar")
        let replaceEntry = try unwrap(
            descendants(of: editor.widget, type: gtk_text_get_type()).filter { gtk_widget_get_mapped($0) != 0 }.last,
            "the replace field"
        )
        gtk_widget_grab_focus(replaceEntry)
        input.type("found")
        let replaceAll = try unwrap(
            descendants(of: editor.widget, type: gtk_button_get_type()).first { button in
                gtk_widget_get_mapped(button) != 0 && widgetLabels(in: button).contains("Replace All")
            },
            "Replace All (\(widgetLabels(in: editor.widget).filter { !$0.isEmpty }))"
        )
        gtk_widget_activate(replaceAll)
        try await until("the replacement") { editor.buffer.text.contains("found, found") && notes.isDirty }
        expect(true, "Ctrl+Alt+F replaces, Replace All every match")
        input.tap(Keysym.escape)
        try await until("the find bar to close") { [self] in
            !descendants(of: editor.widget, type: gtk_button_get_type()).contains { button in
                gtk_widget_get_mapped(button) != 0 && widgetLabels(in: button).contains("Replace All")
            }
        }
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.altL])
        await settle(0.2)
        try await until("saved (the bar: \(editor.barMessage ?? "none"))") { !notes.isDirty }

        // A file and a terminal side by side: New File Pane on the terminal.
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        g_object_unref(UnsafeMutableRawPointer(terminal.clipboard.contextMenuModel(link: PointerLink(
            value: "src/main.swift", startLine: 0, startColumn: 0, endLine: 0, endColumn: 14
        ))))
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-file-pane", nil)
        try await until("the file beside the terminal") { tab.allPanes.count == 2 && tab.focusedPane?.content.isFile == true }
        guard case .file(let mainFile)? = tab.focusedPane?.content else { throw CheckFailure("no side file") }
        let side = try unwrap(fileSurface(mainFile), "the side editor")
        try await until("its text") { side.page == .text }
        try await until("the side editor to take the keyboard") { [self] in focusedWidget() == side.sourceView }
        expect(true, "New File Pane opens the file beside that terminal, with the keyboard")
        activate("toggle-files")
        try await until("the Files panel") { [self] in workspace.rightPanel == .files }
        // Off the panel, so no row's tooltip is in the picture.
        input.move(toRootX: 600, y: 400)
        try await shoot("split-editor-terminal")

        let probe = try await startProbeBeside(tab: tab, session: session, editor: side)
        var count = probe.reads.count
        // Typing goes to the editor only.
        input.type("typed ")
        try await until("the editor to take it") { side.buffer.text.hasPrefix("typed ") }
        await settle(0.3)
        expect(probe.reads.count == count, "typing in the editor reaches only the editor")
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.altL])
        try await until("the side file saved") { !mainFile.isDirty }
        await settle(0.3)
        expect(probe.reads.count == count, "Alt+S in the editor saves and never reaches the shell")
        // Ctrl+Alt+Left to the terminal: its keys are the program's again.
        input.tap(Keysym.left, holding: [Keysym.controlL, Keysym.altL])
        try await until("focus on the terminal") { tab.focusedPane?.content.id == session.id }
        try await untilGTKFocus(on: tab)
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.controlL])
        try await until("Ctrl+S to reach the program") { probe.reads.count > count }
        expect(Array(probe.reads.dropFirst(count)) == ["13"], "in the terminal Ctrl+S is the program's (XOFF)")
        count = probe.reads.count
        input.tap(Keysym.right, holding: [Keysym.controlL, Keysym.altL])
        try await until("focus on the editor") { [self] in tab.focusedPane?.content.id == mainFile.id && focusedWidget() == side.sourceView }
        expect(true, "Ctrl+Alt+Left and Right move the keyboard between the terminal and the editor")
        // Alt+D splits from an editor pane, as the table says.
        input.tap(UInt(Character("d").asciiValue!), holding: [Keysym.altL])
        try await until("a split from the editor") { tab.allPanes.count == 3 }
        try await untilPrompt(workspace.focusedSession, "the new pane's prompt")
        expect(probe.reads.count == count, "Alt+D in an editor splits it with a terminal")
        input.tap(UInt(Character("w").asciiValue!), holding: [Keysym.altL])
        try await until("the new pane to close") { tab.allPanes.count == 2 }
        // Terminal Find still works in the terminal pane.
        tab.focus(paneID: try unwrap(tab.allPanes.first { $0.content.id == session.id }?.id, "the terminal's pane"))
        try await untilGTKFocus(on: tab)
        input.tap(UInt(Character("q").asciiValue!))
        try await untilPrompt(session, "the prompt after the probe")
        input.tap(UInt(Character("f").asciiValue!), holding: [Keysym.altL])
        try await until("the terminal's find bar") { session.find?.isPresented == true }
        expect(true, "Alt+F in the terminal beside an editor opens the terminal's find bar")
        input.tap(Keysym.escape)
        try await until("the bar to close") { session.find?.isPresented != true }
        try await untilGTKFocus(on: tab)
        return notes
    }

    /// The key probe in the terminal beside the side editor, then the
    /// keyboard back in the editor.
    private func startProbeBeside(tab: PaneTab, session: TerminalSession, editor: FileSurface) async throws -> KeyProbe {
        let probe = try await startProbe(in: session, named: "editor-keys")
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        return probe
    }

    /// Whether GDK's X user time is ahead of the server's clock, which no
    /// genuine event time can be.
    func userTimeIsAhead() -> Bool {
        guard let surface = gtk_native_get_surface(OpaquePointer(window.window)), terminal_gdk_surface_is_x11(surface) != 0,
              let display = gdk_surface_get_display(surface) else { return false }
        let user = gdk_x11_display_get_user_time(display)
        let server = gdk_x11_get_server_time(surface)
        return user != 0 && user != server && user &- server < UInt32.max / 2
    }

    /// Sets GDK's X user time ahead of the server's, as GTK 4.6's stray drop
    /// time does when it lands ahead (`FocusRepairs.repairUserTime`): from
    /// then on X ignores every `gtk_window_present` unless the app repairs
    /// the time.
    func setUserTimeAhead() {
        guard let surface = gtk_native_get_surface(OpaquePointer(window.window)), terminal_gdk_surface_is_x11(surface) != 0
        else { return }
        gdk_x11_surface_set_user_time(surface, gdk_x11_get_server_time(surface) &+ 0x2000_0000)
    }

    // MARK: - The palette

    func paletteFlows(project: Project, tab: PaneTab, session: TerminalSession) async throws {
        let input = try unwrap(input, "the injector")
        project.select(tabID: tab.id)
        tab.focus(paneID: try unwrap(tab.allPanes.first { $0.content.id == session.id }?.id, "the terminal's pane"))
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)
        // The tab drags of the steps before ended in drops, each of which
        // GTK 4.6 stamps with a stray time.
        expect(!userTimeIsAhead(), "after the tab drags' drops, GDK's user time is not ahead of the X server's")

        func openPalette() async throws -> UnsafeMutablePointer<GtkWindow> {
            input.tap(UInt(Character("p").asciiValue!), holding: [Keysym.altL])
            try await until("the palette") { [self] in paletteWindow() != nil }
            let palette = try unwrap(paletteWindow(), "the palette's window")
            let xid = try unwrap(xid(of: palette), "the palette's X window")
            input.moveWindow(xid, toX: max(0, Int(gtk_widget_get_width(window.widget)) / 2 - 300), y: 60)
            input.focus(xid)
            try await until("the palette to be active") { gtk_window_is_active(palette) != 0 }
            return palette
        }

        // A command.
        var palette = try await openPalette()
        expect(true, "Alt+P over a terminal opens the palette")
        try await shoot("palette", focus: false)
        if options.shotsDirectory != nil {
            expect(gtk_window_is_active(palette) != 0, "the palette stays open across a theme change")
        }
        let sidebar = workspace.isLeftSidebarVisible
        input.type("toggle left sidebar")
        await settle(0.3)
        input.tap(Keysym.returnKey)
        try await until("the command to run") { [self] in workspace.isLeftSidebarVisible != sidebar && paletteWindow() == nil }
        expect(true, "typing a command's name and Return runs it and closes the palette")
        workspace.isLeftSidebarVisible = sidebar
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)
        try await run("echo BACK-$((5*5))", in: session, expecting: "BACK-25")
        expect(true, "and the keyboard is the terminal's again")

        // A listed file that a program in the project swaps for a link out
        // of it before Return is not opened, and the user is told why.
        try await paletteRefusesASwappedFile(openPalette: openPalette)
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)

        // A file — with the user time ahead of the clock, as a drop can
        // leave it, so that only the palette's own repair brings the window
        // back.
        palette = try await openPalette()
        setUserTimeAhead()
        input.type("main.swift")
        try await until("the file indexed", timeout: 8) { [self] in
            widgetLabels(in: terminal_gtk_widget(UnsafeMutableRawPointer(palette))).contains("main.swift")
        }
        await settle(0.3)
        let shown = widgetLabels(in: terminal_gtk_widget(UnsafeMutableRawPointer(palette))).filter { !$0.isEmpty }
        input.tap(Keysym.returnKey)
        try await until("the file to open (the palette showed \(shown.prefix(12)))") { [self] in
            if case .file(let file)? = workspace.selectedProject?.focusedContent { return file.path.hasSuffix("src/main.swift") }
            return false
        }
        expect(true, "the palette opens a project file")
        // A command that moved the keyboard still brings the window back:
        // with no window manager on the nested display, nothing else would.
        try await until("the window active again") { [self] in gtk_window_is_active(window.window) != 0 }
        expect(true, "and the window is active again, without a click")
        try await placeAndFocusWindow()

        // Escape gives the keyboard back.
        project.select(tabID: tab.id)
        tab.focus(paneID: try unwrap(tab.allPanes.first { $0.content.id == session.id }?.id, "the terminal's pane"))
        try await untilGTKFocus(on: tab)
        palette = try await openPalette()
        input.tap(Keysym.escape)
        try await until("the palette to close") { [self] in paletteWindow() == nil }
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)
        expect(true, "Escape closes it, and the terminal has the keyboard back")
    }

    /// Lists an untracked file of the repository in the palette, replaces it
    /// with a link to a file outside the project — by a rename over it, as a
    /// program would — and presses Return. The link is moved out of the
    /// repository afterwards, so the steps after this see the tree as it was.
    func paletteRefusesASwappedFile(
        openPalette: () async throws -> UnsafeMutablePointer<GtkWindow>
    ) async throws {
        let input = try unwrap(input, "the injector")
        let decoy = "\(repository)/src/swap-me.swift"
        let outside = "\(root)/work/outside-secret.txt"
        try Data("secret\n".utf8).write(to: URL(fileURLWithPath: outside))
        try Data("let swapped = 1\n".utf8).write(to: URL(fileURLWithPath: decoy))
        let focusedBefore = workspace.selectedProject?.focusedContent?.id

        let palette = try await openPalette()
        input.type("swap-me")
        try await until("the decoy indexed", timeout: 8) { [self] in
            widgetLabels(in: terminal_gtk_widget(UnsafeMutableRawPointer(palette))).contains("swap-me.swift")
        }
        await settle(0.3)
        expect(symlink(outside, "\(decoy).link") == 0 && rename("\(decoy).link", decoy) == 0,
               "the decoy is swapped for a link out of the project")
        let toasts = recorder.toasts(in: window).count
        input.tap(Keysym.returnKey)
        // The toast names the file by its path in the project.
        try await until("the refusal toast") { [self] in
            recorder.toasts(in: window).dropFirst(toasts).contains { $0.contains("src/swap-me.swift") } && paletteWindow() == nil
        }
        let opened: Bool = if case .file(let file)? = workspace.selectedProject?.focusedContent {
            file.path.hasSuffix("swap-me.swift") || file.path == outside
        } else { false }
        expect(!opened && workspace.selectedProject?.focusedContent?.id == focusedBefore,
               "a listed file swapped for a link out of the project is not opened, and a toast says why")
        if let directory = options.shotsDirectory, let screen {
            let path = "\(directory)/palette-refused.png"
            let written = screen.capture(
                x: 0, y: 0, width: Int(gtk_widget_get_width(window.widget)), height: Int(gtk_widget_get_height(window.widget)),
                to: path
            )
            print(written ? "[shot] \(path)" : "[shot] could not write \(path)")
        }
        // Out of the repository, by moving the link — nothing is deleted.
        expect(rename(decoy, "\(root)/work/swap-me.link") == 0, "the decoy link is moved out of the repository")
    }

    // MARK: - The command line

    func commandLineFlows(project: Project, tab: PaneTab, session: TerminalSession) async throws {
        project.select(tabID: tab.id)
        try await untilGTKFocus(on: tab)
        let panes = tab.allPanes.count

        // From inside a pane: the shell found `terminal` on its PATH.
        try await run("terminal +pane list > \(root)/pane-list.txt; echo LISTED-$?", in: session, expecting: "LISTED-")
        let list = (try? String(contentsOfFile: "\(root)/pane-list.txt", encoding: .utf8)) ?? ""
        expect(
            text(session).contains("LISTED-0") && list.lowercased().contains(session.id.uuidString.lowercased()),
            "`terminal +pane list` in a pane lists the project's panes (\(list.prefix(160)))"
        )
        try await run("terminal +pane split --right > \(root)/split.txt; echo SPLIT-$?", in: session, expecting: "SPLIT-")
        try await until("the split", timeout: 6) { tab.allPanes.count == panes + 1 }
        expect(
            text(session).contains("SPLIT-0") && tab.focusedPane?.content.id == session.id,
            "`terminal +pane split` splits beside the pane, leaving the keyboard where it was"
        )
        let created = try unwrap(tab.allPanes.compactMap { pane -> TerminalSession? in
            guard case .session(let candidate) = pane.content, candidate.id != session.id else { return nil }
            return candidate
        }.first, "the new terminal")
        let paneID = try unwrap(tab.allPanes.first { $0.content.id == created.id }?.id, "its pane")
        try await untilPrompt(created, "the new pane's prompt")

        // From outside any pane, through the armed driver bridge.
        // Short: the pane is a third of a split, and a longer line would
        // wrap. The command line holds "CLI OUT"; only the output "CLI-OUT".
        let (status, output) = try await runOutside(
            ["+pane", "run", "--pane", paneID.uuidString, "--", "printf", "%s-%s\\n", "CLI", "OUT"]
        )
        expect(status == 0, "`terminal +pane run` from outside the app is accepted (\(status): \(output.prefix(160)))")
        try await until("the command in the pane") { [self] in text(created).contains("CLI-OUT") }
        expect(true, "and runs the command in the pane")
        let (readStatus, read) = try await runOutside(["+pane", "read", "--pane", paneID.uuidString, "--lines", "20"])
        expect(readStatus == 0 && read.contains("CLI-OUT"), "and `terminal +pane read` reads it back (\(read.prefix(160)))")
        let (listStatus, outsideList) = try await runOutside(["+pane", "list"])
        expect(
            listStatus == 0 && outsideList.lowercased().contains(paneID.uuidString.lowercased()),
            "`terminal +pane list` from outside lists the panes"
        )
        surface(created)?.sendText("exit\n")
        try await until("the CLI's pane to close", timeout: 6) { tab.allPanes.count == panes }
    }

    /// `terminal-cli` as a process outside the app: the check's runtime
    /// directory, the app's PID, and nothing of a pane's environment.
    /// Waited on with the main loop running, which answers the socket.
    func runOutside(_ arguments: [String]) async throws -> (Int32, String) {
        let executable = try unwrap(
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("terminal-cli"),
            "the terminal command"
        )
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = [
            "HOME": "\(root)/home", "PATH": "/usr/bin:/bin", "XDG_RUNTIME_DIR": "\(root)/runtime",
            "XDG_CONFIG_HOME": "\(root)/config", "XDG_STATE_HOME": "\(root)/state", "XDG_CACHE_HOME": "\(root)/cache",
            "XDG_DATA_HOME": "\(root)/data", "TERMINAL_AUTOMATION_PID": "\(getpid())",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        // Read as it comes, so a long answer cannot fill the pipe and stall.
        let collected = OutputCollector()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            collected.append(data)
        }
        try process.runWithDefaultSignals()
        try await until("terminal-cli to finish", timeout: 10) { !process.isRunning }
        output.fileHandleForReading.readabilityHandler = nil
        collected.append(output.fileHandleForReading.readDataToEndOfFile())
        return (process.terminationStatus, collected.text)
    }

    // MARK: - Quitting with unsaved edits

    func unsavedQuitAsks(project: Project, notes: FileTab) async throws {
        let shell = try unwrap(shell, "the shell")
        let input = try unwrap(input, "the injector")
        let editor = try unwrap(fileSurface(notes), "the notes editor")
        _ = project.reveal(contentID: notes.id)
        try await until("the notes tab on screen") { gtk_widget_get_mapped(editor.sourceView) != 0 }
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.type("unsaved ")
        try await until("unsaved (focus on \(focusedWidget().map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) } ?? "nothing"))") {
            notes.isDirty
        }
        let shells = workspace.projects.flatMap(\.sessions).compactMap { surface($0)?.childPID }

        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        let asks: [(String, () -> Void)] = [
            ("Quit", { [self] in activate("quit") }),
            ("closing the window", { [self] in gtk_window_close(window.window) }),
            // What the sidebar's and the palette's Close Project do.
            ("closing the project", { [self] in workspace.close(project) }),
        ]
        for (what, ask) in asks {
            ask()
            let dialog = try await untilDialog()
            let labels = NestedDisplay.labels(in: dialog)
            expect(
                labels.contains(EditorText.saveChangesTitle(notes.name)),
                "\(what) with an unsaved file asks about it first (\(labels.filter { !$0.isEmpty }))"
            )
            expect(!quitHappened && shells.allSatisfy(ProcessProbe.exists), "and nothing has ended while it asks")
            gtk_dialog_response(terminal_gtk_dialog(dialog), 0)
            try await until("the prompt to go") { [self] in NestedDisplay.dialog(over: window.window) == nil }
            await settle(0.2)
            expect(
                !quitHappened && !shell.isQuitting && notes.isDirty && shells.allSatisfy(ProcessProbe.exists)
                    && workspace.projects.contains { $0 === project },
                "Cancel keeps the window, the project, the edits and every terminal"
            )
        }
        shell.onQuit = nil
        // Saved, so the quit step after finds nothing to ask about.
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        for _ in 0..<"unsaved ".count { input.tap(Keysym.backSpace) }
        input.tap(UInt(Character("s").asciiValue!), holding: [Keysym.altL])
        try await until("saved") { !notes.isDirty }
        try await until("the caret kept", timeout: 3) { [self] in
            notes.editorState?.selectionLocation == caretOffset(editor.sourceView)
        }
    }

    // MARK: - After the relaunch

    /// The review project's file, diff and compare tabs, the caret in the
    /// file, and the right panel as it was left.
    func reviewRestored() async throws {
        let expected = try unwrap(reviewExpectation, "what the review steps left")
        let project = try unwrap(
            workspace.projects.indices.contains(expected.projectIndex) ? workspace.projects[expected.projectIndex] : nil,
            "the review project"
        )
        let contents = project.tabs.flatMap(\.allContents)
        let notes = contents.compactMap { content -> FileTab? in
            if case .file(let file) = content, file.path == expected.notesPath { return file }
            return nil
        }.first
        let diffs = contents.compactMap { content -> CompareTab? in
            if case .diff(let diff) = content { return diff }
            return nil
        }
        let compares = contents.compactMap { content -> CompareTab? in
            if case .compare(let compare) = content { return compare }
            return nil
        }
        expect(notes?.editorState?.selectionLocation == expected.notesSelection, "the file tab comes back with its caret")
        expect(diffs.contains { $0.path == expected.diffPath }, "the diff tabs come back (\(diffs.map(\.path)))")
        expect(compares.contains { $0.path == expected.comparePath }, "and the compare tab")
        expect(
            workspace.isRightPanelVisible && workspace.rightPanel == expected.panel
                && window.panelHost.width == expected.panelWidth,
            "the right panel comes back open, on \(workspace.rightPanel.rawValue), \(window.panelHost.width) px wide"
        )
        if let notes {
            workspace.select(projectID: project.id)
            _ = project.reveal(contentID: notes.id)
            let editor = try unwrap(fileSurface(notes), "the restored editor")
            try await until("the restored text") { editor.page == .text }
            try await until("the restored caret") { [self] in caretOffset(editor.sourceView) == expected.notesSelection }
            expect(true, "and the editor puts the caret back where it was")
        }
    }
}

/// Bytes from a pipe's reader thread, read on the main actor.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    nonisolated func append(_ more: Data) {
        lock.lock()
        data.append(more)
        lock.unlock()
    }

    nonisolated var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
