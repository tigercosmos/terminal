//
//  DiffEditingTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import GtkTestSupport
@testable import ShellDiff
import TerminalCore
import TestScratch
import Testing
import WorkspaceModel

/// The right column's edits against everything that could replace them: a
/// new read of the left side, Reload, a stale alignment, the changed-on-disk
/// bar's three choices; and the column mirroring the editor's shared buffer,
/// its undo, its long-line safeguard and its find bars. Surfaces sit in a
/// window that is never presented; skipped where no display can be opened.
@MainActor
@Suite(.enabled(if: TestDisplay.check()), .failsOnGLibProblems)
struct DiffEditingTests {
    /// A Git panel diff of `name` — the index against the working tree —
    /// with `old` committed and staged and `new` on disk, loaded.
    private func makeDiff(old: String, new: String, name: String = "file.swift", link: DiffEditorLink? = nil)
        async throws -> (DiffSurface, ScratchRepository, UnsafeMutablePointer<GtkWidget>) {
        let repo = try ScratchRepository.make()
        try repo.write(name, old)
        try repo.commit("Add \(name)")
        try repo.write(name, new)
        let compare = CompareTab(repository: repo.directory, path: name, sides: .unstaged)
        let surface = DiffSurface(compare: compare, link: link)
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 1000, 600)
        gtk_window_set_child(terminal_gtk_window(window), surface.widget)
        #expect(await waitUntil { surface.layout != nil }, "the comparison never loaded")
        return (surface, repo, window)
    }

    private func type(_ text: String, atLine line: Int, into column: DiffColumn) {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(column.buffer, &iter, Int32(line))
        gtk_text_buffer_begin_user_action(column.buffer)
        gtk_text_buffer_insert(column.buffer, &iter, text, -1)
        gtk_text_buffer_end_user_action(column.buffer)
    }

    // MARK: - Nothing replaces an edit

    @Test func aNewReadOfTheLeftSideKeepsTheEditedRightColumn() async throws {
        let (surface, repo, window) = try await makeDiff(old: "a\nb\n", new: "a\nb\nc\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        type("typed\n", atLine: 0, into: surface.newColumn)
        #expect(surface.compare.isDirty)
        // Another process stages a different version; the row is reopened.
        try repo.write("file.swift", "a\nstaged\n")
        try repo.git("add", "file.swift")
        try repo.write("file.swift", "a\nb\nc\n")
        let revision = surface.compare.baseRevision
        await surface.compare.reload()?.value
        #expect(surface.compare.baseRevision != revision, "the left side was read again")
        #expect(await waitUntil { surface.oldColumn.text == "a\nstaged\n" })
        #expect(surface.newColumn.text == "typed\na\nb\nc\n", "the edits are still there")
        #expect(surface.compare.isDirty)
    }

    @Test func reloadReplacesTheColumnAtOnceSoASaveInBetweenWritesNothingStale() async throws {
        let (surface, repo, window) = try await makeDiff(old: "a\n", new: "a\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        type("mine\n", atLine: 0, into: surface.newColumn)
        try repo.write("file.swift", "theirs\n")
        surface.compare.reloadFromDiskIfClean()
        #expect(surface.compare.document.changedOnDisk)
        surface.compare.document.discardChangesAndReload()
        // No turn of the loop: the column already shows the saved text.
        #expect(surface.newColumn.text == "a\nb\n")
        #expect(!surface.compare.isDirty)
        #expect(surface.save(), "clean: nothing to write")
        #expect(try repo.read("file.swift") == "theirs\n")
        #expect(await waitUntil { surface.newColumn.text == "theirs\n" }, "then the disk's version")
    }

    @Test func theChangedOnDiskBarOffersTheEditorsThreeChoices() async throws {
        let (surface, repo, window) = try await makeDiff(old: "a\n", new: "a\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        type("mine\n", atLine: 0, into: surface.newColumn)
        try repo.write("file.swift", "theirs\n")
        surface.compare.reloadFromDiskIfClean()
        #expect(await waitUntil { surface.saveBarButtons == [DiffText.keepMine, DiffText.reload, DiffText.overwrite] })
        surface.pressSaveBarButton(DiffText.keepMine)
        #expect(await waitUntil { surface.saveBarButtons.isEmpty })
        #expect(surface.save(), "a change kept over saves without asking again")
        #expect(try repo.read("file.swift") == "mine\na\nb\n")

        // A refused save has Reload and Overwrite only, as in the editor.
        type("more\n", atLine: 0, into: surface.newColumn)
        try repo.write("file.swift", "again\n")
        #expect(!surface.save())
        #expect(await waitUntil { surface.saveBarButtons == [DiffText.reload, DiffText.overwrite] })
    }

    @Test func aDeletedFileIsSaidSo() async throws {
        let (surface, repo, window) = try await makeDiff(old: "a\n", new: "a\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        type("mine\n", atLine: 0, into: surface.newColumn)
        #expect(unlink(repo.file("file.swift")) == 0)
        surface.compare.reloadFromDiskIfClean()
        #expect(await waitUntil { surface.saveBarMessage == FileDocument.deletedOnDiskMessage })
    }

    // MARK: - Alignment

    @Test func anAlignmentForTextSinceChangedIsDropped() async throws {
        let (surface, _, window) = try await makeDiff(old: "a\nb\n", new: "a\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.layout?.hunks.isEmpty == true)
        type("first\n", atLine: 1, into: surface.newColumn)
        surface.realignNow()
        #expect(surface.layout?.hunks.isEmpty == true, "aligned off the main thread, not in the call")
        // Typed again before that alignment lands.
        type("second\n", atLine: 0, into: surface.newColumn)
        // Long enough for the first alignment, short of the 200 ms debounce.
        for _ in 0..<8 {
            drainMainLoop()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(surface.layout?.hunks.isEmpty == true, "the layout for the first edit is not painted on the second")
        #expect(await waitUntil { surface.layout?.new.changedLines == [0, 2] }, "then the right one lands")
    }

    @Test func aChangeKeyRightAfterAnEditWaitsForTheFreshAlignment() async throws {
        let (surface, _, window) = try await makeDiff(old: "a\nb\nc\nd\n", new: "a\nB\nc\nd\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.layout?.hunks.map(\.newLines.lowerBound) == [1])
        // Two lines typed above the change move it to line 3; the key comes
        // within the debounce, while the alignment on screen still says 1.
        type("new\nnew\n", atLine: 0, into: surface.newColumn)
        surface.newColumn.placeCaret(atLine: 0)
        surface.goToNextChange()
        #expect(surface.newColumn.caretLine == 0, "no move by the old hunks")
        #expect(await waitUntil { surface.pendingNavigation == nil && surface.layout?.new.changedLines.contains(3) == true })
        #expect(surface.newColumn.caretLine == 3, "the change where it is now")
    }

    @Test func anEditMarksItsLinesAtOnceAndSplitsNoGap() async throws {
        // The right column has a gap above its first line: the target has a
        // line more at the top.
        let (surface, _, window) = try await makeDiff(old: "x\nalpha\nb\n", new: "alpha\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let column = surface.newColumn
        #expect(column.hasGap(line: 0) && !column.isTinted(line: 0))
        // A line break typed inside the line under the gap.
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line_offset(column.buffer, &iter, 0, 2)
        gtk_text_buffer_begin_user_action(column.buffer)
        gtk_text_buffer_insert(column.buffer, &iter, "\n", -1)
        gtk_text_buffer_end_user_action(column.buffer)
        // Before the fresh alignment: one gap, above the first half, and
        // both halves read as changed.
        #expect(column.hasGap(line: 0))
        #expect(!column.hasGap(line: 1), "the line broken off keeps no gap of its own")
        #expect(column.isTinted(line: 0) && column.isTinted(line: 1))
        #expect(!column.isTinted(line: 2), "a line the edit did not touch is left as it was")
        #expect(await waitUntil { surface.layout?.new.changedLines == [0, 1] })
    }

    @Test func longLinesAreNotHighlighted() async throws {
        let long = String(repeating: "a+b;", count: 5_000)
        let (surface, _, window) = try await makeDiff(old: "let a = 1\n", new: long + "\n", name: "min.js")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.newColumn.hasLongLines)
        #expect(gtk_source_buffer_get_language(surface.newColumn.sourceBuffer) == nil)
        #expect(!surface.oldColumn.hasLongLines)
        #expect(gtk_source_buffer_get_language(surface.oldColumn.sourceBuffer) != nil)
    }

    // MARK: - The shared buffer

    @Test func theRightColumnMirrorsTheSharedBufferBothWaysWithOneUndo() async throws {
        let shared = gtk_source_buffer_new(nil)!
        defer { g_object_unref(UnsafeMutableRawPointer(shared)) }
        let sharedText = UnsafeMutableRawPointer(shared).assumingMemoryBound(to: GtkTextBuffer.self)
        gtk_text_buffer_set_text(sharedText, "a\nb\n", -1)
        var bars: [FakeFindBar] = []
        let link = DiffEditorLink(
            sharedBuffer: { _ in shared },
            makeFindBar: { _ in
                let bar = FakeFindBar()
                bars.append(bar)
                return bar
            }
        )
        let (surface, _, window) = try await makeDiff(old: "a\n", new: "a\nb\n", link: link)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.mirror != nil)
        #expect(surface.newColumn.text == "a\nb\n")

        // Typed in the column: the shared buffer has it.
        type("col\n", atLine: 0, into: surface.newColumn)
        #expect(BufferMirror.text(of: sharedText) == "col\na\nb\n")
        // Typed in an editor on the shared buffer: the column has it.
        var end = GtkTextIter()
        gtk_text_buffer_get_end_iter(sharedText, &end)
        gtk_text_buffer_insert(sharedText, &end, "ed\n", -1)
        #expect(surface.newColumn.text == "col\na\nb\ned\n")
        var start = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(sharedText, &start, 0)
        var stop = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(sharedText, &stop, 4)
        gtk_text_buffer_delete(sharedText, &start, &stop)
        #expect(surface.newColumn.text == "a\nb\ned\n")
        // One history: the column's undo is the shared buffer's.
        #expect(gtk_text_buffer_get_can_undo(surface.newColumn.buffer) == 0)
        surface.mirror?.undo()
        #expect(BufferMirror.text(of: sharedText) == "col\na\nb\ned\n")
        #expect(surface.newColumn.text == "col\na\nb\ned\n")
        #expect(await waitUntil { surface.layout?.new.changedLines.contains(0) == true }, "edits re-align")

        // Find: the right column's bar by default, find only on the left.
        #expect(bars.count == 2)
        #expect(surface.perform(.replace))
        #expect(surface.newFindBar === bars[1] && bars[1].actions == [.replace])
        #expect(bars[0].isEditable == false)

        surface.close()
        // A fresh iterator: the edits and the undo above moved the text
        // under the old one, and GTK drops an insert at a stale iterator —
        // which once made this check pass with nothing inserted at all.
        gtk_text_buffer_get_end_iter(sharedText, &end)
        gtk_text_buffer_insert(sharedText, &end, "after close\n", -1)
        #expect(BufferMirror.text(of: sharedText).hasSuffix("after close\n"))
        #expect(!surface.newColumn.text.contains("after close"), "a closed surface follows no more")
    }

    @Test func findWithoutTheEditorsBarDoesNothing() async throws {
        let (surface, _, window) = try await makeDiff(old: "a\n", new: "a\nb\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(!surface.perform(.show))
    }
}

/// Records what the diff asks of a find bar.
final class FakeFindBar: DiffFindBar {
    let widget: UnsafeMutablePointer<GtkWidget> = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
    var isShown = false
    var isEditable = true
    var onRevealSelection: (@MainActor () -> Void)?
    var onReturnFocus: (@MainActor () -> Void)?
    var actions: [FindAction] = []

    func perform(_ action: FindAction) {
        actions.append(action)
        isShown = true
    }

    func dismiss() { isShown = false }
}
