//
//  DiffSurfaceTests.swift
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

/// The two columns on a real GtkSourceView: equal heights, tints on the
/// right lines, one shared adjustment, re-alignment after an edit, save,
/// blame and navigation. The surfaces sit in a window that is never
/// presented; skipped where no display can be opened.
@MainActor
@Suite(.enabled(if: TestDisplay.check()), .failsOnGLibProblems)
struct DiffSurfaceTests {
    /// A comparison of `old` (committed, as the target) with `new` (the
    /// working tree), its surface hosted in an unpresented window, loaded.
    private func makeSurface(old: String, new: String, name: String = "file.swift") async throws
        -> (DiffSurface, ScratchRepository, UnsafeMutablePointer<GtkWidget>) {
        let repo = try ScratchRepository.make()
        try repo.write(name, old)
        let oid = try repo.commit("Add \(name)")
        try repo.write(name, new)
        let compare = CompareTab(repository: repo.directory, path: name, sides: .revision(oid: oid, name: "main"))
        let surface = DiffSurface(compare: compare)
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 1000, 600)
        gtk_window_set_child(terminal_gtk_window(window), surface.widget)
        #expect(await waitUntil { surface.layout != nil }, "the comparison never loaded")
        drainMainLoop()
        return (surface, repo, window)
    }

    private static let cases: [(String, String)] = [
        ("a\nb\nc\n", "a\nb\nc\n"),
        ("a\nremoved 1\nremoved 2\nremoved 3\nb\n", "a\nb\n"),
        ("a\nb\n", "a\nadded 1\nadded 2\nb\nadded at end\n"),
        ("", "only\nnew\nlines\n"),
        ("only\nold\nlines\n", ""),
        ("first\nsame\nlast", "FIRST\nsame\nlast\nmore\nmore"),
        ("x\n" + (0..<200).map { "line \($0)" }.joined(separator: "\n"), (0..<200).map { $0 % 17 == 3 ? "changed \($0)" : "line \($0)" }.joined(separator: "\n") + "\ntail\n"),
    ]

    @Test(arguments: 0..<cases.count)
    func bothColumnsAreEquallyTallAndLevel(index: Int) async throws {
        let (old, new) = Self.cases[index]
        let (surface, _, window) = try await makeSurface(old: old, new: new)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let layout = try #require(surface.layout)
        let rowHeight = surface.newColumn.rowHeight
        #expect(rowHeight > 0)
        #expect(layout.old.rowCount == layout.new.rowCount)

        // Validated lazily by GTK: wait until both columns report the full
        // height the row model predicts.
        let expected = 2 * DiffColumn.margin + Int32(layout.new.rowCount) * rowHeight
        let settled = await waitUntil {
            surface.oldColumn.contentHeight == expected && surface.newColumn.contentHeight == expected
        }
        #expect(settled, "heights old \(surface.oldColumn.contentHeight) new \(surface.newColumn.contentHeight), expected \(expected)")

        // Every line's text row is where the row model puts it, so matching
        // lines are level across the columns.
        for (column, columnLayout) in [(surface.oldColumn, layout.old), (surface.newColumn, layout.new)] {
            for line in 0..<columnLayout.lineCount {
                #expect(
                    column.laidOutRowTop(ofLine: line) == column.rowTop(columnLayout.rowOffsets[line]),
                    "line \(line) of case \(index): laid out \(column.laidOutRowTop(ofLine: line)) model \(column.rowTop(columnLayout.rowOffsets[line]))"
                )
                // A final empty line has no character to carry a tag, so it
                // stays untinted even when it is new: nothing there to see.
                let lines = CompareDiff.lines(column === surface.oldColumn ? old : new)
                let tintable = !(line == lines.count - 1 && lines[line].isEmpty)
                #expect(
                    column.isTinted(line: line) == (columnLayout.changedLines.contains(line) && tintable),
                    "tint on line \(line) of case \(index)"
                )
                #expect(column.hasGap(line: line) == (columnLayout.gapsBefore[line] != nil), "gap on line \(line)")
            }
        }
    }

    @Test func intraLineChangesAreHighlighted() async throws {
        let (surface, _, window) = try await makeSurface(old: "let value = 1\n", new: "let value = 42\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.oldColumn.highlightedRange(line: 0) == 12..<13)
        #expect(surface.newColumn.highlightedRange(line: 0) == 12..<14)
        #expect(surface.oldColumn.highlightedRange(line: 1) == nil)
    }

    @Test func theColumnsScrollAsOne() async throws {
        let old = (0..<300).map { "line \($0)" }.joined(separator: "\n")
        let new = (0..<300).map { $0 % 40 == 5 ? "edit \($0)\nextra" : "line \($0)" }.joined(separator: "\n")
        let (surface, _, window) = try await makeSurface(old: old, new: new)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let left = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(surface.oldColumn.scrolled))
        let right = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(surface.newColumn.scrolled))
        // One each: a view reconfiguring its own while it is drawn must not
        // make the other column re-allocate mid-paint.
        #expect(left != right)
        gtk_adjustment_configure(left, 0, 0, 10_000, 1, 10, 500)
        gtk_adjustment_configure(right, 0, 0, 10_000, 1, 10, 500)
        gtk_adjustment_set_value(right, 1234)
        #expect(gtk_adjustment_get_value(left) == 1234)
        gtk_adjustment_set_value(left, 77)
        #expect(gtk_adjustment_get_value(right) == 77)

        // Neither column's scrollbars come and go with the text: an
        // automatic one flipping while GTK allocates the view queues a
        // resize the layout loses (`DiffColumn.init`). The frame itself is
        // the shell check's to see, which logged the warning on every
        // comparison opened until this.
        for column in [surface.oldColumn, surface.newColumn] {
            var horizontal = GTK_POLICY_AUTOMATIC
            var vertical = GTK_POLICY_AUTOMATIC
            gtk_scrolled_window_get_policy(terminal_gtk_scrolled_window(column.scrolled), &horizontal, &vertical)
            #expect(horizontal == GTK_POLICY_ALWAYS && vertical == GTK_POLICY_ALWAYS)
        }
    }

    @Test func anEditReAlignsTheColumns() async throws {
        let (surface, repo, window) = try await makeSurface(old: "a\nb\nc\n", new: "a\nb\nc\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(surface.layout?.hunks.isEmpty == true)
        #expect(!surface.compare.isDirty)

        // Type three new lines after "a", as the keyboard would.
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(surface.newColumn.buffer, &iter, 1)
        gtk_text_buffer_insert(surface.newColumn.buffer, &iter, "one\ntwo\nthree\n", -1)
        #expect(surface.compare.isDirty, "dirty at once, before the re-align")
        #expect(await waitUntil { surface.layout?.hunks.count == 1 }, "re-aligned after the debounce")
        let layout = try #require(surface.layout)
        #expect(layout.new.changedLines == [1, 2, 3])
        #expect(layout.old.gapsBefore == [1: 3])
        #expect(surface.oldColumn.hasGap(line: 1))
        #expect(surface.newColumn.isTinted(line: 2))
        let expected = 2 * DiffColumn.margin + Int32(layout.new.rowCount) * surface.newColumn.rowHeight
        #expect(await waitUntil {
            surface.oldColumn.contentHeight == expected && surface.newColumn.contentHeight == expected
        })

        // Saving writes the buffer, through the surface's own Ctrl+S action.
        #expect(Widgets.activateAction(surface.widget, "diff.save-file"))
        #expect(try repo.read("file.swift") == "a\none\ntwo\nthree\nb\nc\n")
        #expect(!surface.compare.isDirty)
    }

    @Test func theCaretLineIsBlamedAtTheEndOfTheLine() async throws {
        let (surface, _, window) = try await makeSurface(old: "kept\n", new: "kept\nnew line\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        surface.newColumn.placeCaret(atLine: 0)
        #expect(await waitUntil { surface.annotationText?.hasSuffix("• Add file.swift") == true })
        let position = try #require(surface.newColumn.annotationPosition)
        #expect(position.y == surface.newColumn.rowTop(0))
        #expect(position.x > 0)

        surface.newColumn.placeCaret(atLine: 1)
        #expect(await waitUntil { surface.annotationText == "Not committed yet" })

        surface.showsLineBlame = false
        #expect(surface.annotationText == nil)
    }

    /// A blame's author and subject are a person's writing: the annotation
    /// and the hover draw their emoji whole and still show an override.
    @Test func blameShowsASubjectsEmojiWhole() async throws {
        let (surface, _, window) = try await makeSurface(old: "kept\n", new: "kept\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        surface.newColumn.placeCaret(atLine: 0)
        #expect(await waitUntil { surface.annotationText != nil }, "laid out, so an annotation can show")
        surface.showsLineBlame = false

        let author = "Ana \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}"
        let subject = "Ship \u{2714}\u{FE0F} \u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        surface.newColumn.showAnnotation("\(author), 2026-11-27 • \(subject) \u{202E}gol", line: 0)
        #expect(surface.annotationText == "\(author), 2026-11-27 • \(subject) \u{FFFD}gol")
        #expect(DiffSurface.shownHover("\(subject)\u{200B}\n\(author) — 27 Nov\n0123abcd")
            == "\(subject)\u{FFFD}\n\(author) — 27 Nov\n0123abcd")
    }

    @Test func nextAndPreviousChangeMoveTheCaret() async throws {
        let old = (0..<60).map { "line \($0)" }.joined(separator: "\n")
        let new = (0..<60).map { [10, 30, 50].contains($0) ? "edit \($0)" : "line \($0)" }.joined(separator: "\n")
        let (surface, _, window) = try await makeSurface(old: old, new: new)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        surface.goToNextChange()
        #expect(surface.newColumn.caretLine == 10)
        surface.goToNextChange()
        #expect(surface.newColumn.caretLine == 30)
        #expect(surface.oldColumn.caretLine == 30)
        surface.goToNextChange()
        surface.goToNextChange()
        #expect(surface.newColumn.caretLine == 50, "stays on the last change")
        surface.goToPreviousChange()
        #expect(surface.newColumn.caretLine == 30)
    }

    @Test func aDeletedFileShowsTheTargetAgainstNothing() async throws {
        let repo = try ScratchRepository.make()
        try repo.write("gone.txt", "was\nhere\n")
        try repo.commit("first")
        #expect(unlink(repo.file("gone.txt")) == 0)
        let compare = CompareTab(repository: repo.directory, path: "gone.txt", sides: .unstaged)
        let surface = DiffSurface(compare: compare)
        #expect(await waitUntil { surface.layout != nil })
        #expect(surface.newColumn.noticeText == "Deleted from your working tree")
        #expect(!surface.newColumn.isEditable)
        surface.close()
    }

    @Test func aBinaryTargetShowsWhyInsteadOfColumns() async throws {
        let repo = try ScratchRepository.make()
        try Data([0x41, 0x00, 0x42]).write(to: URL(fileURLWithPath: repo.file("blob.bin")))
        try repo.commit("first")
        let compare = CompareTab(repository: repo.directory, path: "blob.bin", sides: .unstaged)
        let surface = DiffSurface(compare: compare)
        #expect(await waitUntil { compare.hasLoaded })
        drainMainLoop()
        #expect(surface.layout == nil, "nothing to align")
        surface.close()
    }

    @Test func closingHandsTheDocumentItsText() async throws {
        let (surface, _, window) = try await makeSurface(old: "a\n", new: "a\n")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        var end = GtkTextIter()
        gtk_text_buffer_get_end_iter(surface.newColumn.buffer, &end)
        gtk_text_buffer_insert(surface.newColumn.buffer, &end, "typed\n", -1)
        surface.close()
        #expect(surface.compare.document.liveText == nil)
        #expect(surface.compare.document.text == "a\ntyped\n")
        #expect(surface.compare.isDirty)
    }

    /// A rename in the Files panel re-points the comparison
    /// (`CompareTab.updatePath`): the working tree's column is highlighted
    /// by the new name; the target's column reads the commit under its old
    /// one and keeps it.
    @Test func aRenamedFilesColumnIsHighlightedByItsNewName() async throws {
        let (surface, _, window) = try await makeSurface(old: "let a = 1\n", new: "let a = 2\n", name: "notes.txt")
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        func languageID(_ column: DiffColumn) -> String? {
            guard let language = gtk_source_buffer_get_language(terminal_gtk_source_buffer(column.buffer)),
                  let id = gtk_source_language_get_id(language)
            else { return nil }
            return String(cString: id)
        }
        #expect(languageID(surface.newColumn) == nil)

        let old = surface.compare.absolutePath
        let moved = (old as NSString).deletingLastPathComponent + "/notes.swift"
        try FileManager.default.moveItem(atPath: old, toPath: moved)
        surface.compare.updatePath(moved)
        #expect(await waitUntil { languageID(surface.newColumn) == "swift" }, "the column kept the old name's language")
        #expect(languageID(surface.oldColumn) == nil)
        surface.close()
    }

    @Test func theFactoryMakesSurfacesOnlyForComparisons() {
        let factory = DiffSurfaceFactory()
        let compare = CompareTab(repositoryPath: "/nonexistent", path: "a", sides: .unstaged, remoteHost: "devbox")
        let surface = factory.makeSurface(for: .diff(compare)) as? DiffSurface
        #expect(surface != nil)
        #expect(factory.makeSurface(for: .file(FileTab(path: "/x"))) == nil)
        factory.showsLineBlame = false
        #expect(surface?.showsLineBlame == false)
        var appearance = DiffAppearance.fallback
        appearance.fontSize = 18
        factory.appearance = appearance
        #expect(surface?.appearance.fontSize == 18)
        surface?.close()
    }
}
