//
//  ComparePanelTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelCompare

/// What the app asked of the services, for the panel to be checked against.
final class ServiceLog {
    var comparisons: [PanelComparison] = []
    var files: [(path: String, placement: PanelFilePlacement)] = []
    var confirmations: [PanelConfirmation] = []
    var answer = false
    /// Runs while the question is up, before it is answered — for the
    /// tests that change things meanwhile.
    var whileAsking: (@MainActor () -> Void)?
}

/// The panel over throwaway repositories, in an unshown window, driven
/// through its own entry points and the model. No dialog is shown: the
/// confirmation is answered by `ServiceLog.answer`.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ComparePanelTests {
    private func makePanel() -> (ComparePanel, ServiceLog, UnsafeMutablePointer<GtkWidget>) {
        let log = ServiceLog()
        let services = PanelServices(workspace: Workspace())
        services.confirmHandler = { confirmation in
            log.confirmations.append(confirmation)
            log.whileAsking?()
            return log.answer
        }
        services.openComparisonHandler = { log.comparisons.append($0) }
        services.openFileHandler = { file, placement in log.files.append((file.path, placement)) }
        let panel = ComparePanel(services: services)
        panel.globSeconds = 0.3
        panel.searchSeconds = 0.5
        let window = unshownWindow(panel.widget)
        drainMainLoop()
        return (panel, log, window)
    }

    /// Follows `path` and waits for the model to have looked.
    private func follow(_ panel: ComparePanel, _ path: String) async {
        panel.follow(localLocation(path))
        panel.setActive(true)
        let settled = await waitUntil { !panel.model.isRefreshing && !panel.model.rootPath.isEmpty && (panel.model.isRepo || panel.model.hasResolvedList) }
        #expect(settled, "the comparison never settled")
    }

    /// Chooses `choice` and waits for the comparison it starts.
    private func choose(_ panel: ComparePanel, _ choice: CompareTargetChoice) async {
        panel.choose(choice)
        let settled = await waitUntil { panel.model.target != nil && panel.model.hasResolvedList && !panel.model.isRefreshing }
        #expect(settled, "the comparison never resolved")
    }

    private func entry(_ panel: ComparePanel, _ path: String) throws -> GitCompareModel.Entry {
        try #require(panel.model.entries.first { $0.path == path })
    }

    private func statusDescription(_ panel: ComparePanel) -> String {
        adw_status_page_get_description(terminal_gtk_adw_status_page(panel.statusPage)).map { String(cString: $0) } ?? ""
    }

    // MARK: - Where it looks

    @Test func aDirectoryThatIsNotARepositoryAsksForOne() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let plain = try Sandbox.directory("plain")
        await follow(panel, plain)
        #expect(!panel.model.isRepo)
        #expect(panel.page == .status)
        #expect(statusDescription(panel) == CompareText.openRepository)
        #expect(labelText(panel.titleLabel) == CompareText.compare)
        #expect(!isVisible(panel.filterButton))
        // Nothing to follow at all: the same state.
        panel.follow(nil)
        drainMainLoop()
        #expect(panel.page == .status)
        // And the prompt in a repository with no target yet.
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        #expect(panel.model.isRepo)
        #expect(panel.page == .prompt)
        panel.workspaceWillClose()
    }

    // MARK: - The list against a branch, a commit and a revision

    @Test func theListAgainstABranchShowsEveryKindOfChange() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))

        let statuses = Dictionary(uniqueKeysWithValues: panel.model.entries.map { ($0.path, $0.status) })
        #expect(statuses == [
            "Sources/App.swift": "M", "Sources/Added.swift": "A", "Sources/New.swift": "R",
            "docs/remove.txt": "D", "notes.txt": "?",
        ])
        #expect(try entry(panel, "Sources/New.swift").origPath == "Sources/Old.swift")
        #expect(panel.page == .list)
        #expect(panel.fileStore.count == 5)
        #expect(labelText(panel.sectionCount) == "5")
        #expect(labelText(panel.titleLabel) == "main")
        #expect(labelText(panel.subtitleLabel) == CompareText.followsTip)
        #expect(isVisible(panel.filterButton) && isVisible(panel.refreshButton) && isVisible(panel.clearButton))

        // The counts arrive after the list, from the same comparison.
        #expect(await waitUntil { panel.counts["Sources/App.swift"] != nil && panel.counts["notes.txt"] != nil })
        #expect(panel.counts["Sources/App.swift"] == .lines(CompareLineCounts(added: 2, removed: 1)))
        #expect(panel.counts["notes.txt"] == .lines(CompareLineCounts(added: 2, removed: 0)))
        let item = try #require(panel.fileStore.elements.first { $0.path == "Sources/App.swift" })
        #expect(item.counts == .lines(CompareLineCounts(added: 2, removed: 1)))

        // Opening a rename asks for the comparison against the target, with
        // the path it had there.
        let main = try repo.git("rev-parse", "main").trimmingCharacters(in: .whitespacesAndNewlines)
        panel.activate(try entry(panel, "Sources/New.swift"))
        #expect(log.comparisons == [PanelComparison(
            repository: GitDirectory(panel.model.repoRoot), path: "Sources/New.swift", origPath: "Sources/Old.swift",
            sides: .revision(oid: main, name: "main")
        )])
        #expect(log.comparisons.first?.isRevisionCompare == true)

        // A deleted file has nothing on disk to open.
        #expect(!panel.openFile(try entry(panel, "docs/remove.txt"), placement: .tab))
        #expect(panel.openFile(try entry(panel, "Sources/App.swift"), placement: .side))
        #expect(log.files.last?.path == panel.model.repoRoot + "/Sources/App.swift")
        #expect(log.files.last?.placement == .side)
        panel.workspaceWillClose()
    }

    @Test func theListAgainstACommitIsPinned() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        // The picker reads the commits as it opens, newest first: the last
        // is the base.
        panel.openPicker()
        #expect(await waitUntil { panel.recentCommits.count == 2 })
        #expect(panel.choiceStore.elements.map(\.choice).filter { if case .commit = $0 { true } else { false } }.count == 2)
        let base = try #require(panel.recentCommits.last)
        #expect(base.subject == "base")
        await choose(panel, .commit(base))
        #expect(panel.model.target?.tracksTip == false)
        #expect(panel.model.target?.oid == base.hash)
        #expect(labelText(panel.subtitleLabel) == CompareText.pinned)
        #expect(Set(panel.model.entries.map(\.path)) == [
            "Sources/App.swift", "Sources/Added.swift", "Sources/New.swift", "docs/remove.txt", "notes.txt",
        ])
        // The picker marks it as current.
        panel.openPicker()
        #expect(panel.page == .picker)
        let current = panel.choiceStore.elements.filter(\.isCurrent).map(\.choice)
        #expect(current == [.commit(base)])
        panel.closePicker()
        panel.workspaceWillClose()
    }

    @Test func aTypedRevisionIsResolvedAndPinned() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        panel.openPicker()
        panel.setPickerQuery("HEAD~1")
        #expect(panel.pickerChoices == [.revision("HEAD~1")])
        #expect(panel.choiceStore.count == 1)
        await choose(panel, try #require(panel.pickerChoices.first))
        let base = try repo.git("rev-parse", "main").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(panel.model.target?.oid == base)
        #expect(panel.model.target?.displayName == "HEAD~1 (\(base.prefix(7)))")
        #expect(labelText(panel.titleLabel) == "HEAD~1 (\(base.prefix(7)))")
        #expect(!panel.isPicking)
        #expect(panel.model.entries.count == 5)

        // One that does not resolve says so and keeps the comparison.
        panel.choose(.revision("no-such-revision"))
        #expect(await waitUntil { panel.model.lastError != nil })
        #expect(panel.bannerText?.contains("no-such-revision") == true)
        #expect(panel.model.target?.oid == base)
        panel.workspaceWillClose()
    }

    /// Nothing typed reaches Git as an option or runs anything.
    @Test func hostileRevisionsAreRefused() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        let marker = try Sandbox.directory("marker") + "/owned"

        for text in ["--output=\(marker)", "-p", "  --exec-path=\(marker)"] {
            panel.model.lastError = nil
            panel.choose(.revision(text))
            drainMainLoop()
            #expect(panel.model.lastError == CompareText.leadingDash, "\(text)")
        }
        panel.model.lastError = nil
        panel.choose(.revision("HEAD\n--output=\(marker)"))
        #expect(panel.model.lastError == CompareText.controlCharacter)

        for text in ["$(touch \(marker))", "`touch \(marker)`", "main; touch \(marker)", "HEAD:README.md"] {
            panel.model.lastError = nil
            panel.choose(.revision(text))
            #expect(await waitUntil { panel.model.lastError != nil }, "\(text)")
        }
        #expect(panel.model.target == nil)
        #expect(!FileManager.default.fileExists(atPath: marker))
        panel.workspaceWillClose()
    }

    @Test func theTargetIsRememberedPerRepository() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let first = try TestRepo.withChanges()
        let second = try TestRepo.withChanges()
        await follow(panel, first.path)
        await choose(panel, .branch("main"))
        await follow(panel, second.path)
        #expect(await waitUntil { panel.model.repoRoot == second.path })
        #expect(panel.model.target == nil)
        #expect(panel.page == .prompt)
        await follow(panel, first.path)
        #expect(await waitUntil { panel.model.target?.name == "main" && panel.model.entries.count == 5 })
        // The remembered target is compared again, and no error is shown
        // on the way.
        #expect(panel.bannerText == nil)
        #expect(panel.fileStore.count == 5)
        panel.workspaceWillClose()
    }

    // MARK: - Filters

    @Test func eachFilterNarrowsTheList() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        panel.setShowFilter(true)
        #expect(isVisible(panel.filterBar))

        func apply(_ configure: (inout CompareFilter) -> Void) async -> [String] {
            var filter = CompareFilter()
            configure(&filter)
            panel.setFilter(filter)
            #expect(await waitUntil { !panel.isSearching })
            _ = await waitUntil(seconds: 0.2) { false } // let a glob run finish
            return panel.fileStore.elements.map(\.path)
        }

        #expect(await apply { $0.query = "needle" } == ["Sources/Added.swift", "Sources/App.swift"])
        #expect(await apply { $0.query = "Needle"; $0.matchCase = true } == ["Sources/App.swift"])
        #expect(await apply { $0.query = "need"; $0.wholeWord = true } == [])
        #expect(labelText(panel.inlineLabel) == CompareText.noFilterMatches)
        #expect(isVisible(panel.inlinePlaceholder))
        #expect(await apply { $0.query = "answer = 4."; $0.useRegex = true } == ["Sources/App.swift"])
        // A deleted file still matches by name.
        #expect(await apply { $0.query = "remove" } == ["docs/remove.txt"])

        // The globs, as macOS reads them.
        #expect(await apply { $0.include = "*.swift" } == ["Sources/Added.swift", "Sources/App.swift", "Sources/New.swift"])
        #expect(await apply { $0.include = "Sources/"; $0.exclude = "Added*" } == ["Sources/App.swift", "Sources/New.swift"])
        #expect(await apply { $0.include = "*.{txt,md}" } == ["docs/remove.txt", "notes.txt"])
        #expect(await apply { $0.exclude = "docs, notes.txt" } == ["Sources/Added.swift", "Sources/App.swift", "Sources/New.swift"])
        // Search and globs together intersect.
        #expect(await apply { $0.query = "needle"; $0.include = "*Added*" } == ["Sources/Added.swift"])

        // A half-typed expression keeps the last answer and says why.
        _ = await apply { $0.query = "needle"; $0.useRegex = true }
        #expect(await apply { $0.query = "needle("; $0.useRegex = true } == ["Sources/Added.swift", "Sources/App.swift"])
        #expect(panel.searchError != nil)
        #expect(isVisible(panel.fieldErrorLabel))

        // Hiding the fields drops the filter.
        panel.setShowFilter(false)
        #expect(panel.filter == CompareFilter())
        #expect(!isVisible(panel.filterBar))
        #expect(await waitUntil { panel.fileStore.count == 5 })
        panel.workspaceWillClose()
    }

    @Test func hostilePatternsStopAndSaySo() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        try repo.write("notes.txt", String(repeating: "a", count: 64) + "b\n")
        try repo.write(String(repeating: "a", count: 200) + ".txt", "x\n")
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        let all = panel.fileStore.count
        #expect(all == 6)

        let started = Date()
        var filter = CompareFilter()
        filter.query = "(a+)+$"
        filter.useRegex = true
        panel.setFilter(filter)
        #expect(await waitUntil(seconds: 10) { panel.searchError != nil })
        #expect(panel.searchError == CompareText.searchTooSlow)
        // Not narrowed on a partial answer.
        #expect(panel.fileStore.count == all)
        #expect(labelText(panel.fieldErrorLabel) == CompareText.searchTooSlow)

        filter = CompareFilter()
        filter.include = String(repeating: "*a", count: 24) + "*b"
        panel.setFilter(filter)
        #expect(await waitUntil(seconds: 10) { panel.globError != nil })
        #expect(panel.globError == CompareText.globTooSlow)
        #expect(panel.globPassing == nil)
        #expect(panel.fileStore.count == all)
        #expect(Date().timeIntervalSince(started) < 10)

        // The app is still answering: an ordinary filter works at once.
        filter = CompareFilter()
        filter.include = "*.swift"
        panel.setFilter(filter)
        #expect(await waitUntil { panel.globPassing != nil })
        #expect(panel.fileStore.count == 3)
        panel.workspaceWillClose()
    }

    // MARK: - Revert

    @Test func revertRestoresAModifiedFileAfterAsking() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))

        // Declined: nothing changes.
        log.answer = false
        panel.requestRevert(try entry(panel, "Sources/App.swift"))
        #expect(await waitUntil { !panel.isConfirmingRevert })
        #expect(log.confirmations.count == 1)
        #expect(log.confirmations.first?.title == "Discard your changes to “App.swift” and restore it from main?")
        #expect(log.confirmations.first?.confirmLabel == "Restore from Target")
        #expect(log.confirmations.first?.body == "Sources/App.swift")
        #expect(repo.read("Sources/App.swift")?.contains("42") == true)

        log.answer = true
        panel.requestRevert(try entry(panel, "Sources/App.swift"))
        #expect(await waitUntil { repo.read("Sources/App.swift") == "let answer = 41\nprint(answer)\n" })
        #expect(await waitUntil { !panel.model.isBusy && !panel.model.entries.contains { $0.path == "Sources/App.swift" } })
        #expect(panel.model.lastError == nil)

        // A deletion comes back, and a rename goes back to its old name.
        panel.requestRevert(try entry(panel, "docs/remove.txt"))
        #expect(await waitUntil { repo.read("docs/remove.txt") == "remove me\n" })
        #expect(await waitUntil { !panel.model.isBusy && panel.model.entries.contains { $0.path == "Sources/New.swift" } })
        panel.requestRevert(try entry(panel, "Sources/New.swift"))
        #expect(await waitUntil { repo.exists("Sources/Old.swift") && !repo.exists("Sources/New.swift") })
        panel.workspaceWillClose()
    }

    @Test func revertingAnAdditionMovesItToTheTrash() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        let name = "untracked-\(UUID().uuidString.prefix(6)).txt"
        try repo.write(name, "new\n")
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        log.answer = true
        panel.requestRevert(try entry(panel, name))
        #expect(await waitUntil { !log.confirmations.isEmpty })
        #expect(log.confirmations.last?.title == "Move “\(name)” to the Trash? It does not exist at main.")
        #expect(log.confirmations.last?.confirmLabel == "Move to Trash")
        // Into this test's own Trash, never the user's. Waited for as one
        // state: the trash moves the file under a private name in its own
        // folder first, then into the Trash, so it leaves its name a moment
        // before it arrives.
        #expect(await waitUntil {
            !repo.exists(name) && FileManager.default.fileExists(atPath: Sandbox.trash + "/" + name)
        })
        panel.workspaceWillClose()
    }

    /// A file that changes while the question is up is not reverted: the
    /// model compares it with the fingerprint taken when the question was
    /// asked.
    @Test func revertRefusesAFileThatChangedWhileAsking() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        log.answer = true
        let agentWrote = "let answer = 43 // an agent was here, and the file grew\n"
        log.whileAsking = { try? repo.write("Sources/App.swift", agentWrote) }
        panel.requestRevert(try entry(panel, "Sources/App.swift"))
        #expect(await waitUntil { panel.model.lastError != nil && !panel.model.isBusy })
        #expect(panel.model.lastError?.contains("changed while the confirmation was open") == true)
        #expect(repo.read("Sources/App.swift") == agentWrote)
        #expect(panel.bannerText == panel.model.lastError)

        // Nor when the target moved meanwhile.
        log.whileAsking = { panel.model.clearTarget() }
        await choose(panel, .branch("main"))
        panel.requestRevert(try entry(panel, "Sources/App.swift"))
        #expect(await waitUntil { panel.model.lastError == CompareText.targetChangedDuringConfirmation })
        #expect(repo.read("Sources/App.swift") == agentWrote)
        panel.workspaceWillClose()
    }

    /// A branch target follows its tip, but the answer to a revert is bound
    /// to the commit the panel showed when it asked. A fetch moving the
    /// branch while the question was up passed the check, and the revert
    /// restored from a commit the user never saw — or trashed the file, had
    /// that commit removed it.
    @Test func revertRefusesWhenTheBranchMovedWhileAsking() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        let shown = try #require(panel.model.target?.oid)
        let edited = repo.read("Sources/App.swift")

        panel.services.confirmHandler = { confirmation in
            log.confirmations.append(confirmation)
            // `main` moves on — a commit made without touching the working
            // tree, as a fetch would — and the panel follows it.
            guard let tree = try? repo.git("rev-parse", "main^{tree}").trimmingCharacters(in: .whitespacesAndNewlines),
                  let moved = try? repo.git("commit-tree", tree, "-p", "main", "-m", "moved").trimmingCharacters(in: .whitespacesAndNewlines),
                  (try? repo.git("update-ref", "refs/heads/main", moved)) != nil
            else { return false }
            panel.model.refresh()
            _ = await waitUntil { panel.model.target?.oid == moved && !panel.model.isRefreshing }
            return true
        }
        panel.requestRevert(try entry(panel, "Sources/App.swift"))
        #expect(await waitUntil { !panel.isConfirmingRevert && panel.model.lastError != nil })
        #expect(panel.model.target?.oid != shown)
        #expect(panel.model.lastError == CompareText.targetMovedDuringConfirmation("main"))
        #expect(repo.read("Sources/App.swift") == edited)
        panel.workspaceWillClose()
    }

    /// Reverting `Old → New` checks the old name out before it removes the
    /// new one, so the question names both and both are fingerprinted: a
    /// file an agent writes at the old name while it is up was overwritten.
    @Test func renameRevertRefusesWhenItsOldNameIsWrittenWhileAsking() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        log.answer = true
        let agentWrote = "// an agent's new file at the old name\n"
        log.whileAsking = { try? repo.write("Sources/Old.swift", agentWrote) }
        panel.requestRevert(try entry(panel, "Sources/New.swift"))
        #expect(await waitUntil { panel.model.lastError != nil && !panel.model.isBusy })
        #expect(log.confirmations.last?.body == "Sources/Old.swift \u{2192} Sources/New.swift")
        #expect(panel.model.lastError?.contains("Sources/Old.swift changed while the confirmation was open") == true)
        #expect(repo.read("Sources/Old.swift") == agentWrote)
        #expect(repo.exists("Sources/New.swift"))
        panel.workspaceWillClose()
    }

    /// Names, the target and the revert question show what a name really
    /// is: a newline is a visible ␊, a bidirectional override is U+FFFD, as
    /// in Files and Git — one could otherwise make a row, or the question
    /// asking to overwrite it, name another file.
    @Test func hostileNamesAreShownAsTheyReallyRead() async throws {
        let (panel, log, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        let spoofed = "invoice\u{202E}fdp.exe"
        let broken = "line\nOK to overwrite: README.md"
        try repo.write(spoofed, "a\n")
        try repo.write(broken, "b\n")
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        #expect(await waitUntil { panel.boundRows.values.contains { $0.item?.path == spoofed } })
        let row = try #require(panel.boundRows.values.first { $0.item?.path == spoofed })
        #expect(labelText(row.nameLabel) == "invoice\u{FFFD}fdp.exe")
        #expect(gtk_widget_get_tooltip_text(row.root).map { String(cString: $0) } == "invoice\u{FFFD}fdp.exe")
        let brokenRow = try #require(panel.boundRows.values.first { $0.item?.path == broken })
        #expect(labelText(brokenRow.nameLabel) == "line\u{240A}OK to overwrite: README.md")

        log.answer = false
        panel.requestRevert(try entry(panel, broken))
        #expect(await waitUntil { !panel.isConfirmingRevert && !log.confirmations.isEmpty })
        #expect(log.confirmations.last?.body == "line\u{240A}OK to overwrite: README.md")
        #expect(log.confirmations.last?.title.contains("\n") == false)
        #expect(repo.exists(broken))
        panel.workspaceWillClose()
    }

    /// The subtitle under a target is a sentence, cut at its end; under no
    /// target it is a path, cut at its start.
    @Test func theSubtitleIsCutWhereItReads() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        #expect(gtk_label_get_ellipsize(terminal_gtk_label(panel.subtitleLabel)) == PANGO_ELLIPSIZE_START)
        await choose(panel, .branch("main"))
        #expect(labelText(panel.subtitleLabel) == CompareText.followsTip)
        #expect(gtk_label_get_ellipsize(terminal_gtk_label(panel.subtitleLabel)) == PANGO_ELLIPSIZE_END)
        panel.workspaceWillClose()
    }

    // MARK: - Refreshing

    @Test func aRefreshKeepsTheSelectedRow() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        allocate(panel.widget)
        let position = try #require(panel.fileStore.elements.firstIndex { $0.path == "Sources/App.swift" })
        ListView.select(panel.fileList, position: UInt32(position))
        #expect(panel.selectedPath == "Sources/App.swift")

        // A file sorting first moves every row down one.
        try repo.write("Aardvark.txt", "first\n")
        panel.refresh(.commandFinished)
        #expect(await waitUntil { panel.fileStore.count == 6 })
        let selected = ListView.selectedPositions(of: panel.fileList).first.map { panel.fileStore[$0].path }
        #expect(selected == "Sources/App.swift")

        // A refresh that changes nothing splices nothing.
        let before = panel.fileStore.elements.map(ObjectIdentifier.init)
        panel.refresh(.windowActivated)
        _ = await waitUntil(seconds: 1) { false }
        #expect(await waitUntil { !panel.model.isRefreshing })
        #expect(panel.fileStore.elements.map(ObjectIdentifier.init) == before)
        panel.workspaceWillClose()
    }

    /// 5,000 changed files: the list holds them all but makes rows only for
    /// what is on screen, and rebuilding it stays quick. Opt-in with
    /// `PANEL_COMPARE_LARGE=1`: the tests delete nothing, so each run would
    /// leave a 5,000-file repository behind.
    @Test(.enabled("PANEL_COMPARE_LARGE=1 asks for the 5,000-file change set") {
        ProcessInfo.processInfo.environment["PANEL_COMPARE_LARGE"] == "1"
    })
    func aLargeChangeSetStaysResponsive() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo("large")
        try repo.write("README.md", "base\n")
        try repo.commitAll("base")
        for index in 0..<5_000 {
            try repo.write("gen/file-\(index).txt", "line \(index)\n")
        }
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        #expect(await waitUntil(seconds: 60) { panel.model.entries.count == 5_000 })
        #expect(panel.fileStore.count == 5_000)
        allocate(panel.widget)
        drainMainLoop()
        // GTK 4.6 keeps about 200 rows around the visible ones, however
        // long the list: bounded, and far from 5,000.
        #expect(panel.boundRows.count < 400)

        let started = Date()
        panel.setListCollapsed(true)
        panel.setListCollapsed(false)
        var filter = CompareFilter()
        filter.include = "*-4???.txt"
        panel.setFilter(filter)
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(await waitUntil { panel.fileStore.count == 1_000 })
        panel.workspaceWillClose()
    }

    // MARK: - Menus and accessibility

    @Test func theRowMenuOffersMacOSActions() async throws {
        let (panel, _, window) = makePanel()
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let repo = try TestRepo.withChanges()
        await follow(panel, repo.path)
        await choose(panel, .branch("main"))
        let app = try entry(panel, "Sources/App.swift")
        let names = panel.menuItems(for: app).flatMap { item -> [String] in
            guard case .section(let items, _) = item else { return [] }
            return items.compactMap { if case .action(_, let action, _) = $0 { action } else { nil } }
        }
        #expect(names == [
            "compare.open-comparison", "compare.open-file", "compare.open-side", "compare.revert",
            "compare.reveal", "compare.copy-path", "compare.copy-relative-path",
        ])
        // Pointed at the selection, the actions follow what the row allows.
        let position = try #require(panel.fileStore.elements.firstIndex { $0.path == "docs/remove.txt" })
        ListView.select(panel.fileList, position: UInt32(position))
        panel.actions.refresh()
        #expect(panel.actions.isEnabled("open-comparison"))
        #expect(!panel.actions.isEnabled("open-file"))
        #expect(panel.actions.isEnabled("revert"))
        #expect(!panel.actions.isEnabled("reveal"))
        #expect(!panel.actions.isEnabled("copy-path-host"))

        // Every icon-only button has a name.
        for button in [panel.filterButton, panel.refreshButton, panel.clearButton, panel.cancelPickerButton] {
            #expect(gtk_widget_get_tooltip_text(button) != nil)
        }
        panel.workspaceWillClose()
    }
}
