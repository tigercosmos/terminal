//
//  PaneHeaderTitleTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import WorkspaceModel

@testable import ShellLayout

/// A split pane's header and a pane's placeholder show a title as every
/// label does (`ShownTitle`): a program's title as prose, a file's name
/// strictly, a title of megabytes cut to a line.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PaneHeaderTitleTests {
    @Test func aHeaderAndAPlaceholderShowTheTitleNeverRaw() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        // A file pane with no surface in this factory: its placeholder, as
        // well as its header, shows the name.
        let file = project.openFileToSide("/nowhere/👨‍👩‍👧\u{202E}.txt")
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let widget = owned(view.widget)
        defer { g_object_unref(widget) }
        layOut(view.widget, width: 800, height: 600)
        drainMainLoop()

        let terminalPane = try #require(tab.allPanes.first { $0.content.id != file.id })
        let terminalSlot = try #require(view.slots[terminalPane.id])
        let fileSlot = try #require(tab.allPanes.first { $0.content.id == file.id }.flatMap { view.slots[$0.id] })
        let strictName = "👨\u{FFFD}👩\u{FFFD}👧\u{FFFD}.txt"
        #expect(
            labelTexts(in: fileSlot.header).contains(strictName),
            "a file's name keeps nothing invisible, an emoji's joiners neither: \(labelTexts(in: fileSlot.header))"
        )
        let placeholder = try #require(fileSlot.placeholder)
        #expect(labelTexts(in: placeholder).contains(strictName), "\(labelTexts(in: placeholder))")

        let surface = try #require(factory.surface(terminalPane))
        surface.eventHandler?(.titleChanged("ab\u{202E}cd 👨‍👩‍👧"))
        drainMainLoop()
        #expect(labelTexts(in: terminalSlot.header).contains("ab\u{FFFD}cd 👨‍👩‍👧"), "\(labelTexts(in: terminalSlot.header))")

        // One character of a million combining marks.
        surface.eventHandler?(.titleChanged("e" + String(repeating: "\u{0301}", count: 1_000_000)))
        drainMainLoop()
        let long = labelTexts(in: terminalSlot.header).first { $0.hasSuffix("…") }
        #expect(long?.unicodeScalars.count == ShownTitle.maximumScalars)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    private func labelTexts(in widget: UnsafeMutablePointer<GtkWidget>) -> [String] {
        var found: [String] = []
        var stack = [widget]
        while let current = stack.popLast() {
            if terminal_object_is_a(UnsafeMutableRawPointer(current), gtk_label_get_type()) != 0 {
                found.append(gtk_label_get_text(terminal_gtk_label(current)).map { String(cString: $0) } ?? "")
            }
            var child = gtk_widget_get_last_child(current)
            while let next = child {
                stack.append(next)
                child = gtk_widget_get_prev_sibling(next)
            }
        }
        return found
    }
}
