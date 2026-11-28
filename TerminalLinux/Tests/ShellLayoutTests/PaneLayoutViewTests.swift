//
//  PaneLayoutViewTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import TerminalCore
import Testing
import WorkspaceModel

@testable import ShellLayout

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PaneLayoutViewTests {
    /// The macOS gap, restated rather than read from the module: the frames
    /// below are what macOS draws, whatever the layout's constant says.
    static let gap: CGFloat = 10

    /// The pixel frames `PaneTree.geometry` gives every pane and divider of
    /// `layout` in a `width` × `height` grid: inset by the gap when split,
    /// each edge rounded.
    static func expectedFrames(
        _ layout: PaneNode, width: Int32, height: Int32
    ) -> (panes: [UUID: [Int32]], dividers: [UUID: [Int32]]) {
        let inset: CGFloat = layout.allPanes.count > 1 ? gap : 0
        let bounds = CGRect(
            x: inset, y: inset, width: CGFloat(width) - 2 * inset, height: CGFloat(height) - 2 * inset
        )
        let geometry = layout.geometry(in: bounds, gap: gap)
        func pixels(_ frame: CGRect) -> [Int32] {
            let minX = Int32(frame.minX.rounded())
            let minY = Int32(frame.minY.rounded())
            return [minX, minY, Int32(frame.maxX.rounded()) - minX, Int32(frame.maxY.rounded()) - minY]
        }
        return (
            Dictionary(uniqueKeysWithValues: geometry.panes.map { ($0.pane.id, pixels($0.frame)) }),
            Dictionary(uniqueKeysWithValues: geometry.dividers.map { ($0.id, pixels($0.frame)) })
        )
    }

    /// Lays the view out at each size and checks every pane, divider and
    /// surface against the tree's geometry.
    func expectGeometry(
        _ view: PaneLayoutView, _ factory: FakeWidgetFactory, sizes: [(Int32, Int32)],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for (width, height) in sizes {
            layOut(view.widget, width: width, height: height)
            let expected = Self.expectedFrames(view.tab.layout, width: width, height: height)
            #expect(view.slots.count == expected.panes.count, sourceLocation: sourceLocation)
            for (paneID, frame) in expected.panes {
                guard let slot = view.slots[paneID] else {
                    Issue.record("no tile for a pane", sourceLocation: sourceLocation)
                    continue
                }
                #expect(allocation(of: slot.root) == frame, "\(width)×\(height)", sourceLocation: sourceLocation)
                // The surface fills its tile below the header.
                let pane = view.tab.allPanes.first { $0.id == paneID }!
                if let surface = factory.surface(pane) {
                    let header = view.tab.hasMultiplePanes ? gtk_widget_get_height(slot.header) : 0
                    #expect(gtk_widget_get_width(surface.widget) == frame[2], sourceLocation: sourceLocation)
                    #expect(gtk_widget_get_height(surface.widget) == frame[3] - header, sourceLocation: sourceLocation)
                }
            }
            #expect(view.dividers.count == expected.dividers.count, sourceLocation: sourceLocation)
            for (splitID, frame) in expected.dividers {
                guard let divider = view.dividers[splitID] else {
                    Issue.record("no divider for a split", sourceLocation: sourceLocation)
                    continue
                }
                #expect(allocation(of: divider) == frame, sourceLocation: sourceLocation)
            }
        }
    }

    static let sizes: [(Int32, Int32)] = [(1200, 800), (643, 471)]

    // MARK: - Geometry

    @Test func onePaneFillsTheTabWithNoHeader() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }

        expectGeometry(view, factory, sizes: Self.sizes)
        let slot = try #require(view.slots[tab.focusedPaneID])
        #expect(allocation(of: slot.root) == [0, 0, 643, 471], "full-bleed: no inset around a single pane")
        #expect(gtk_widget_get_visible(slot.header) == 0)
        #expect(gtk_widget_has_css_class(slot.root, "terminal-pane-focused") == 0, "no ring on a single pane")
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    @Test func twoThreeAndNestedPanesSitAtTheTreesFrames() {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }

        // Two: side by side.
        project.split(toward: .right)
        expectGeometry(view, factory, sizes: Self.sizes)
        for slot in view.slots.values {
            #expect(gtk_widget_get_visible(slot.header) != 0, "a split pane has a header")
        }

        // Three: the right pane split downward.
        project.split(toward: .bottom)
        expectGeometry(view, factory, sizes: Self.sizes)

        // Nested both ways, with an uneven divider: (A | D) over (B | C).
        let (workspace2, factory2, project2, tab2) = makeWorkspace()
        let nested = PaneLayoutView(tab: tab2, project: project2, workspace: workspace2)
        let nestedGrid = owned(nested.widget)
        defer { g_object_unref(nestedGrid) }
        let first = tab2.focusedPaneID
        project2.split(toward: .bottom)
        project2.split(toward: .right)
        tab2.focus(paneID: first)
        project2.split(toward: .right)
        if case .split(let root) = tab2.layout { tab2.setFraction(of: root.id, to: 0.37) }
        #expect(tab2.allPanes.count == 4)
        expectGeometry(nested, factory2, sizes: Self.sizes)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    // MARK: - Surfaces survive

    @Test func theSameSurfaceWidgetSurvivesSplitCloseMoveAndZoom() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        weak var weakView: PaneLayoutView?
        let grid: UnsafeMutablePointer<GtkWidget>
        do {
            let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
            weakView = view
            grid = owned(view.widget)
        }
        let first = tab.allPanes[0]
        let firstSurface = try #require(factory.surface(first))
        // Scoped, so the test's own reference to the view ends before the
        // widget does.
        do {
            let view = try #require(weakView, "the widget keeps its view")
            let firstHolder = try #require(view.slots[first.id]?.holder)
            #expect(gtk_widget_get_parent(firstSurface.widget) == firstHolder)

            project.split(toward: .right)
            let second = tab.allPanes[1]
            project.split(toward: .bottom)
            let third = tab.allPanes[2]
            let thirdSurface = try #require(factory.surface(third))
            drainMainLoop()
            let thirdHolder = try #require(view.slots[third.id]?.holder)

            // A sibling closes: its surface is let go, the others stay put.
            let secondSurface = try #require(factory.surface(second))
            project.closeContent(second.content)
            drainMainLoop()
            #expect(view.slots[second.id] == nil)
            #expect(gtk_widget_get_parent(secondSurface.widget) == nil, "a closed pane's widget is taken out")
            #expect(secondSurface.closeCount == 1, "the model ends it; the layout only lets go")

            // A move.
            tab.movePane(third.id, .left, of: first.id)
            drainMainLoop()
            layOut(view.widget, width: 900, height: 600)

            // Zoom and back: the hidden pane stays parented, only unmapped.
            tab.focus(paneID: first.id)
            tab.toggleZoom()
            layOut(view.widget, width: 900, height: 600)
            #expect(allocation(of: try #require(view.slots[first.id]).root) == [10, 10, 880, 580])
            #expect(gtk_widget_get_child_visible(try #require(view.slots[third.id]).root) == 0)
            #expect(gtk_widget_get_parent(thirdSurface.widget) == thirdHolder)
            #expect(view.dividers.values.allSatisfy { gtk_widget_get_child_visible($0) == 0 })
            tab.toggleZoom()
            layOut(view.widget, width: 900, height: 600)
            #expect(gtk_widget_get_child_visible(try #require(view.slots[third.id]).root) != 0)
            expectGeometry(view, factory, sizes: [(900, 600)])

            // Through all of it: the same widgets, in the same holders, never
            // unparented once.
            #expect(view.slots[first.id]?.holder == firstHolder)
            #expect(gtk_widget_get_parent(firstSurface.widget) == firstHolder)
            #expect(gtk_widget_get_parent(thirdSurface.widget) == thirdHolder)
            #expect(firstSurface.unparentCount == 0)
            #expect(thirdSurface.unparentCount == 0)
        }

        // The view goes with its widget; the surfaces' widgets do not.
        g_object_unref(grid)
        #expect(weakView == nil)
        #expect(gtk_widget_get_parent(firstSurface.widget) == nil)
        #expect(terminal_object_is_a(firstSurface.widget, terminal_type_object()) != 0, "still alive")
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    @Test func aPaneFromAMergedTabMovesItsWidgetAcross() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        project.newSession()
        let otherTab = try #require(project.selectedTab)
        let other = PaneLayoutView(tab: otherTab, project: project, workspace: workspace)
        let otherGrid = owned(other.widget)
        let moving = otherTab.allPanes[0]
        let surface = try #require(factory.surface(moving))
        #expect(gtk_widget_get_parent(surface.widget) == other.slots[moving.id]?.holder)

        // Dragging the tab onto the first tab's pane: the pane, and its
        // widget, change tabs; the emptied tab's page goes away after.
        project.moveTab(otherTab.id, into: tab.id, toward: .right, beside: tab.allPanes[0].id)
        drainMainLoop()
        let holder = try #require(view.slots[moving.id]?.holder)
        #expect(gtk_widget_get_parent(surface.widget) == holder)
        #expect(surface.unparentCount == 1, "moved once, and only then")
        g_object_unref(otherGrid)
        #expect(gtk_widget_get_parent(surface.widget) == holder, "the old tab's teardown leaves it alone")
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    // MARK: - Focus

    @Test func focusFollowsTheModelAndTheModelFollowsFocus() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        // A window that is never shown: focus needs a root, not a screen.
        let window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), view.widget)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let root = try #require(gtk_widget_get_root(view.widget))

        let first = tab.allPanes[0]
        let firstSurface = try #require(factory.surface(first))
        project.split(toward: .right)
        drainMainLoop()
        let second = tab.allPanes[1]
        let secondSurface = try #require(factory.surface(second))

        // Model → GTK: the split's new pane takes the keyboard, once.
        #expect(tab.focusedPaneID == second.id)
        #expect(gtk_root_get_focus(root) == secondSurface.widget)
        #expect(secondSurface.focusCount == 1)
        #expect(gtk_widget_has_css_class(try #require(view.slots[second.id]).root, "terminal-pane-focused") != 0)
        drainMainLoop()
        #expect(secondSurface.focusCount == 1, "the surface's focus report does not bounce back")

        tab.focusPrevious()
        drainMainLoop()
        #expect(gtk_root_get_focus(root) == firstSurface.widget)
        #expect(firstSurface.focusCount == 1)
        #expect(gtk_widget_has_css_class(try #require(view.slots[first.id]).root, "terminal-pane-focused") != 0)
        #expect(gtk_widget_has_css_class(try #require(view.slots[second.id]).root, "terminal-pane-focused") == 0)

        // GTK → model: focus entering a terminal focuses its pane, and the
        // layout does not focus it a second time.
        gtk_widget_grab_focus(secondSurface.widget)
        #expect(tab.focusedPaneID == second.id)
        drainMainLoop()
        #expect(secondSurface.focusCount == 1)
        #expect(gtk_root_get_focus(root) == secondSurface.widget)

        // A click anywhere in a pane.
        view.paneActivated(first.id)
        #expect(tab.focusedPaneID == first.id)
        drainMainLoop()
        #expect(gtk_root_get_focus(root) == firstSurface.widget)

        // Tab onto a header button: the pane is focused and the button keeps
        // the keyboard.
        let button = try #require(view.slots[second.id]?.splitRightButton)
        gtk_widget_grab_focus(button)
        #expect(tab.focusedPaneID == second.id)
        drainMainLoop()
        #expect(gtk_root_get_focus(root) == button)

        // A tab that is not on screen never takes the keyboard.
        let shownFocus = gtk_root_get_focus(root)
        project.newSession()
        let counts = (firstSurface.focusCount, secondSurface.focusCount)
        tab.focusNext()
        drainMainLoop()
        #expect(gtk_root_get_focus(root) == shownFocus)
        #expect(firstSurface.focusCount == counts.0 && secondSurface.focusCount == counts.1)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// A surface's tile is its whole pane — the header's buttons with it,
    /// not the other pane's — which is how the app tells that the keyboard
    /// was in a pane that just closed, Tab onto its Split Right included.
    @Test func aSurfacesTileHoldsItsHeaderButtons() throws {
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let window = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(window), view.widget)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        project.split(toward: .right)
        drainMainLoop()
        let (first, second) = (tab.allPanes[0], tab.allPanes[1])
        let firstSlot = try #require(view.slots[first.id])
        let secondSlot = try #require(view.slots[second.id])

        let firstSurface = try #require(factory.surface(first))
        let secondSurface = try #require(factory.surface(second))
        let tile = try #require(PaneLayoutView.tile(holding: secondSurface.widget))
        #expect(tile == secondSlot.root)
        #expect(gtk_widget_is_ancestor(secondSlot.splitRightButton, tile) != 0)
        #expect(gtk_widget_is_ancestor(firstSlot.splitRightButton, tile) == 0)
        #expect(PaneLayoutView.tile(holding: firstSurface.widget) == firstSlot.root)
        // Out of any tile, there is none.
        let loose = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        g_object_ref_sink(loose)
        defer { g_object_unref(loose) }
        #expect(PaneLayoutView.tile(holding: loose) == nil)
    }

    // MARK: - Dividers

    @Test func dividerDragsFollowThePointerAndCommitOnRelease() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let first = tab.allPanes[0]
        project.split(toward: .right)
        layOut(view.widget, width: 1000, height: 600)
        guard case .split(let split) = tab.layout else { throw TestFailure() }

        // 980 wide inside the inset, 970 to share: the divider is at
        // 10 + 485 = 495, ten wide.
        #expect(view.beginDividerDrag(at: CGPoint(x: 300, y: 300)) == false, "a pane is not a divider")
        #expect(view.beginDividerDrag(at: CGPoint(x: 5, y: 300)) == false, "nor is the inset")
        #expect(view.beginDividerDrag(at: CGPoint(x: 500, y: 300)))
        view.updateDividerDrag(offset: CGPoint(x: 97, y: 40))
        layOut(view.widget, width: 1000, height: 600)
        #expect(abs((view.dividerDrag?.fraction ?? 0) - 0.6) < 1e-9, "0.5 + 97 / 970; the vertical travel is ignored")
        #expect(allocation(of: try #require(view.slots[first.id]).root) == [10, 10, 582, 580])
        #expect(tab.layout.fraction(of: split.id) == 0.5, "nothing is committed mid-drag")
        view.endDividerDrag()
        #expect(abs((tab.layout.fraction(of: split.id) ?? 0) - 0.6) < 1e-9)
        expectGeometry(view, factory, sizes: [(1000, 600)])

        // Clamped to the minimum share either way.
        #expect(view.beginDividerDrag(at: CGPoint(x: 597, y: 100)))
        view.updateDividerDrag(offset: CGPoint(x: -2000, y: 0))
        view.endDividerDrag()
        #expect(tab.layout.fraction(of: split.id) == PaneTab.minimumShare)

        // A cancelled drag leaves the tab alone.
        layOut(view.widget, width: 1000, height: 600)
        let divider = try #require(view.geometry.dividers.first)
        #expect(view.beginDividerDrag(at: CGPoint(x: divider.frame.midX, y: divider.frame.midY)))
        view.updateDividerDrag(offset: CGPoint(x: 300, y: 0))
        view.cancelDividerDrag()
        #expect(tab.layout.fraction(of: split.id) == PaneTab.minimumShare)

        // A vertical divider moves with the vertical travel.
        project.split(toward: .bottom)
        layOut(view.widget, width: 1000, height: 600)
        let vertical = try #require(view.geometry.dividers.first { $0.axis == .vertical })
        #expect(view.beginDividerDrag(at: CGPoint(x: vertical.frame.midX, y: vertical.frame.midY)))
        view.updateDividerDrag(offset: CGPoint(x: 400, y: -57))
        view.endDividerDrag()
        let expected = 0.5 - 57 / vertical.availableLength
        #expect(abs((tab.layout.fraction(of: vertical.id) ?? 0) - expected) < 1e-9)

        // A double-click evens the split clicked.
        layOut(view.widget, width: 1000, height: 600)
        let outer = try #require(view.geometry.dividers.first { $0.id == split.id })
        view.resetDivider(at: CGPoint(x: outer.frame.midX, y: outer.frame.midY))
        #expect(tab.layout.fraction(of: split.id) == 0.5)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    @Test func doubleClickEvensARowTheWayEqualizeDoes() throws {
        let (workspace, _, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        project.split(toward: .right)
        project.split(toward: .right)
        guard case .split(let outer) = tab.layout else { throw TestFailure() }
        tab.setFraction(of: outer.id, to: 0.8)
        layOut(view.widget, width: 1000, height: 600)
        let divider = try #require(view.geometry.dividers.first { $0.id == outer.id })
        view.resetDivider(at: CGPoint(x: divider.frame.midX, y: divider.frame.midY))
        #expect(abs((tab.layout.fraction(of: outer.id) ?? 0) - 1.0 / 3) < 1e-9, "one pane of three")
    }

    // MARK: - Placeholders

    @Test func contentWithoutASurfaceShowsItsTitle() throws {
        let problems = LogWatch.problems.count
        let (workspace, _, project, tab) = makeWorkspace(refusing: true)
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let slot = try #require(view.slots[tab.focusedPaneID])
        #expect(slot.surfaceWidget == nil)
        let placeholder = try #require(slot.placeholder)
        #expect(Self.text(inLastChildOf: placeholder) == project.sessions[0].title)
        layOut(view.widget, width: 400, height: 300)
        #expect(allocation(of: slot.root) == [0, 0, 400, 300])
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// A restored split whose file pane has no surface — this factory makes
    /// only terminals: the file's name stands in, and follows a rename.
    @Test func aRestoredFilePaneShowsAPlaceholderThatFollowsItsName() throws {
        let problems = LogWatch.problems.count
        let snapshot = #"""
            {"windows":[{"projects":[{"tabs":[{"layout":{"split":{"axis":"horizontal","fraction":0.5,
              "first":{"pane":{"_0":{"content":{"session":{"workingDirectory":"/tmp"}},"weight":1}}},
              "second":{"pane":{"_0":{"content":{"file":{"path":"/tmp/README.md","editorState":null}},"weight":1}}}}},
              "focusedPaneIndex":0}],"selectedTabIndex":0}],
              "selectedProjectIndex":0,"isLeftSidebarVisible":true,"isRightPanelVisible":false,"rightPanelTab":"files"}]}
            """#
        let window = try #require(SessionSnapshotFile.decode(Data(snapshot.utf8)).first)
        let factory = FakeWidgetFactory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        #expect(workspace.restore(from: window))
        let project = try #require(workspace.selectedProject)
        let tab = try #require(project.selectedTab)
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }

        let filePane = try #require(tab.allPanes.first { $0.content.isFile })
        guard case .file(let file) = filePane.content else { throw TestFailure() }
        let slot = try #require(view.slots[filePane.id])
        let placeholder = try #require(slot.placeholder)
        #expect(Self.text(inLastChildOf: placeholder) == "README.md")
        #expect(Self.accessibleLabelMismatch(placeholder, "README.md") == nil)
        file.updatePath("/tmp/NOTES.md")
        drainMainLoop()
        #expect(Self.text(inLastChildOf: placeholder) == "NOTES.md")
        // What a screen reader announces follows too.
        #expect(Self.accessibleLabelMismatch(placeholder, "NOTES.md") == nil)
        expectGeometry(view, factory, sizes: Self.sizes)

        // Focusing it takes the keyboard from the terminal beside it.
        let gtkWindow = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(gtkWindow), grid)
        defer { gtk_window_destroy(terminal_gtk_window(gtkWindow)) }
        tab.focus(paneID: filePane.id)
        drainMainLoop()
        #expect(gtk_root_get_focus(try #require(gtk_widget_get_root(grid))) == placeholder)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// Emits `GtkButton::clicked`, which `gtk_widget_activate` does only on
    /// a realized button; `g_signal_emitv` because `g_signal_emit` is
    /// variadic.
    static func click(_ button: UnsafeMutablePointer<GtkWidget>) {
        var instance = GValue()
        g_value_init(&instance, gtk_button_get_type())
        g_value_set_object(&instance, button)
        g_signal_emitv(&instance, g_signal_lookup("clicked", gtk_button_get_type()), 0, nil)
        g_value_unset(&instance)
    }

    /// Nil when `widget`'s accessible label is `expected`; otherwise GTK's
    /// description of the label it has, or of why it could not tell.
    ///
    /// GTK 4.6 has no getter for an accessible property, only its own test
    /// check, `gtk_test_accessible_check_property`, which is variadic and so
    /// out of Swift's reach. It is called through its address with the one
    /// argument a string property takes: on the x86-64 and AArch64 Linux
    /// ABIs a variadic callee reads that argument where a fixed-argument
    /// call puts it.
    ///
    /// Under `GTK_A11Y=none`, as the suites usually run, a widget has no
    /// accessible context and GTK keeps no accessible properties at all, so
    /// there is nothing to compare and this answers nil. Run with
    /// `GTK_A11Y=test` — GTK's in-process backend, which talks to no bus —
    /// to check them.
    static func accessibleLabelMismatch(_ widget: UnsafeMutablePointer<GtkWidget>, _ expected: String) -> String? {
        guard ProcessInfo.processInfo.environment["GTK_A11Y"] != "none" else { return nil }
        typealias CheckProperty = @convention(c) (
            UnsafeMutableRawPointer?, UInt32, UnsafePointer<CChar>?
        ) -> UnsafeMutablePointer<CChar>?
        guard let symbol = dlsym(nil, "gtk_test_accessible_check_property") else { return "no check in this GTK" }
        let check = unsafeBitCast(symbol, to: CheckProperty.self)
        guard let mismatch = check(UnsafeMutableRawPointer(widget), GTK_ACCESSIBLE_PROPERTY_LABEL.rawValue, expected)
        else { return nil }
        defer { g_free(mismatch) }
        return String(cString: mismatch)
    }

    static func text(inLastChildOf widget: UnsafeMutablePointer<GtkWidget>) -> String? {
        guard let label = gtk_widget_get_last_child(widget),
              let text = gtk_label_get_text(terminal_gtk_label(label)) else { return nil }
        return String(cString: text)
    }

    // MARK: - Header

    @Test func theHeaderSplitsItsOwnPane() throws {
        let problems = LogWatch.problems.count
        let (workspace, _, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let first = tab.allPanes[0]
        project.split(toward: .right)
        drainMainLoop()
        #expect(tab.focusedPaneID != first.id)

        let slot = try #require(view.slots[first.id])
        let tooltip = try #require(gtk_widget_get_tooltip_text(slot.splitDownButton))
        #expect(String(cString: tooltip).hasPrefix("Split Down ("))
        Self.click(slot.splitDownButton)
        // The first pane, not the focused one, was split downward.
        guard case .split(let root) = tab.layout, case .split(let left) = root.first else {
            throw TestFailure()
        }
        #expect(left.axis == .vertical)
        #expect(left.first.allPanes.map(\.id) == [first.id])
        #expect(tab.focusedPaneID == left.second.allPanes[0].id)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    // MARK: - Moving panes

    @Test func droppingAPaneOnAnotherMovesItThere() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let first = tab.allPanes[0]
        project.split(toward: .right)
        project.split(toward: .bottom)
        let third = tab.allPanes[2]
        let thirdSurface = try #require(factory.surface(third))
        layOut(view.widget, width: 1000, height: 600)
        let firstFrame = try #require(view.geometry.panes.first { $0.pane.id == first.id }).frame

        // The payload names the pane.
        let provider = try #require(view.prepareMove(of: third.id))
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        #expect(gdk_content_provider_get_value(provider, &value, nil) != 0)
        let payload = String(cString: g_value_get_string(&value))
        g_value_unset(&value)
        g_object_unref(UnsafeMutableRawPointer(provider))
        #expect(payload == "terminal-pane:\(third.id.uuidString)")

        view.moveBegan(third.id)
        let thirdSlot = try #require(view.slots[third.id])
        #expect(gtk_widget_get_opacity(thirdSlot.root) < 1, "the carried pane dims")
        let overSelf = try #require(view.geometry.panes.first { $0.pane.id == third.id }).frame
        #expect(view.dragMoved(to: CGPoint(x: overSelf.midX, y: overSelf.midY)) == false, "not onto itself")
        #expect(gtk_widget_get_visible(view.dropHighlight) == 0)
        let point = CGPoint(x: firstFrame.minX + 20, y: firstFrame.midY)
        #expect(view.dragMoved(to: point))
        #expect(view.paneMove?.edge == .left)
        layOut(view.widget, width: 1000, height: 600)
        #expect(gtk_widget_get_visible(view.dropHighlight) != 0)
        #expect(allocation(of: view.dropHighlight) == PaneLayoutViewTests.pixels(
            CGRect(x: firstFrame.minX, y: firstFrame.minY, width: firstFrame.width / 2, height: firstFrame.height)
        ))

        // A drop of anything but the pane being carried is refused, and
        // leaves that drag in flight: other text, or another live pane's
        // payload, as forged text from elsewhere could carry.
        // Dropped on the first pane's left edge, the second would come
        // first in the tree's order.
        let panesBefore = tab.allPanes.map(\.id)
        #expect(view.performDrop("some text", at: point) == false)
        #expect(view.paneMove?.sourceID == third.id)
        let second = tab.allPanes[1]
        #expect(view.performDrop("terminal-pane:\(second.id.uuidString)", at: point) == false)
        #expect(tab.allPanes.map(\.id) == panesBefore, "the other pane did not move")
        #expect(view.paneMove?.sourceID == third.id)
        #expect(gtk_widget_get_opacity(thirdSlot.root) < 1, "still carried")
        #expect(view.performDrop(payload, at: point))
        drainMainLoop()
        guard case .split(let root) = tab.layout, case .split(let left) = root.first else {
            throw TestFailure()
        }
        #expect(left.first.allPanes.map(\.id) == [third.id] && left.second.allPanes.map(\.id) == [first.id])
        #expect(tab.focusedPaneID == third.id)
        #expect(gtk_widget_get_visible(view.dropHighlight) == 0)
        #expect(gtk_widget_get_opacity(thirdSlot.root) == 1)
        #expect(thirdSurface.unparentCount == 0)
        expectGeometry(view, factory, sizes: [(1000, 600)])
        #expect(view.performDrop(payload, at: point) == false, "no drag in flight")

        // While zoomed, no pane can be picked up.
        tab.toggleZoom()
        drainMainLoop()
        #expect(view.prepareMove(of: third.id) == nil)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// A pane that closes mid-drag — its shell exited — is no target, even
    /// before GTK has allocated the grid again: the render has removed it,
    /// and the drop is refused rather than taken and doing nothing.
    @Test func aPaneClosedMidDragIsNoTarget() throws {
        let problems = LogWatch.problems.count
        let (workspace, _, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        project.split(toward: .right)
        project.split(toward: .bottom)
        let (first, second, third) = (tab.allPanes[0], tab.allPanes[1], tab.allPanes[2])
        layOut(view.widget, width: 1000, height: 600)
        let secondFrame = try #require(view.geometry.panes.first { $0.pane.id == second.id }).frame
        let overSecond = CGPoint(x: secondFrame.midX, y: secondFrame.midY)

        view.moveBegan(third.id)
        #expect(view.dragMoved(to: overSecond))
        project.closeContent(second.content)
        drainMainLoop()
        #expect(!view.renderedLayout.contains(second.id), "rendered")
        #expect(view.geometry.panes.contains { $0.pane.id == second.id }, "not yet allocated")
        #expect(view.dragMoved(to: overSecond) == false)
        #expect(view.performDrop("terminal-pane:\(third.id.uuidString)", at: overSecond) == false)
        #expect(tab.allPanes.map(\.id) == [first.id, third.id])
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// The same drop through the grid's `GtkDropTarget`, as GTK emits it.
    @Test func theGridsDropTargetTakesAPaneDrop() throws {
        let (workspace, _, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let first = tab.allPanes[0]
        project.split(toward: .right)
        let second = tab.allPanes[1]
        layOut(view.widget, width: 1000, height: 600)

        let dropTarget = try #require(dropTargets(on: grid)[terminal_type_string()])
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        g_value_set_string(&value, "terminal-pane:\(second.id.uuidString)")
        defer { g_value_unset(&value) }
        view.moveBegan(second.id)
        // A forged drop naming the other pane, while this one is carried.
        var forged = GValue()
        g_value_init(&forged, terminal_type_string())
        g_value_set_string(&forged, "terminal-pane:\(first.id.uuidString)")
        #expect(terminal_drop_target_emit_drop(dropTarget, &forged, 900, 300) == 0)
        g_value_unset(&forged)
        #expect(tab.allPanes.map(\.id) == [first.id, second.id])
        #expect(view.paneMove?.sourceID == second.id)
        #expect(terminal_drop_target_emit_drop(dropTarget, &value, 30, 300) != 0)
        guard case .split(let root) = tab.layout else { throw TestFailure() }
        #expect(root.first.allPanes.map(\.id) == [second.id] && root.second.allPanes.map(\.id) == [first.id])
    }

    // MARK: - Merging a tab dragged off the strip

    /// Another tab of the project, with the grid that shows it.
    private func anotherTab(_ project: Project, _ workspace: Workspace) throws -> (tab: PaneTab, view: PaneLayoutView) {
        project.newSession()
        let tab = try #require(project.selectedTab)
        return (tab, PaneLayoutView(tab: tab, project: project, workspace: workspace))
    }

    @Test func aTabDroppedOnAPaneMergesBesideIt() throws {
        let problems = LogWatch.problems.count
        let (workspace, factory, project, tab) = makeWorkspace()
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let grid = owned(view.widget)
        defer { g_object_unref(grid) }
        let other = try anotherTab(project, workspace)
        let otherGrid = owned(other.view.widget)
        defer { g_object_unref(otherGrid) }
        let moving = other.tab.allPanes[0]
        let surface = try #require(factory.surface(moving))
        project.select(tabID: tab.id)
        let target = tab.allPanes[0]
        layOut(view.widget, width: 1000, height: 600)

        // A single pane is a target too, as on macOS: its left half here.
        let point = CGPoint(x: 100, y: 300)
        #expect(view.tabDragMoved(to: point, from: other.tab.id))
        #expect(view.tabDrop?.targetID == target.id && view.tabDrop?.edge == .left)
        layOut(view.widget, width: 1000, height: 600)
        #expect(gtk_widget_get_visible(view.dropHighlight) != 0)
        #expect(allocation(of: view.dropHighlight) == [0, 0, 500, 600])
        #expect(view.tabDragMoved(to: CGPoint(x: 500, y: 560), from: other.tab.id))
        #expect(view.tabDrop?.edge == .bottom)
        #expect(view.tabDragMoved(to: point, from: nil), "the page not read yet: the drop checks")

        // Not its own tab, nor a tab this project does not have.
        #expect(view.tabDragMoved(to: point, from: tab.id) == false)
        #expect(gtk_widget_get_visible(view.dropHighlight) == 0)
        #expect(view.tabDragMoved(to: point, from: UUID()) == false)
        #expect(view.performTabDrop(tab.id, at: point) == false)
        #expect(view.performTabDrop(UUID(), at: point) == false)
        #expect(project.tabs.count == 2)
        view.clearTabDrop()
        #expect(view.tabDrop == nil)

        // Dropped: the tab's pane joins this tab on the left, focused; the
        // tab leaves the strip; its terminal's widget moves across once.
        #expect(view.tabDragMoved(to: point, from: other.tab.id))
        #expect(view.performTabDrop(other.tab.id, at: point))
        #expect(project.tabs.map(\.id) == [tab.id])
        #expect(project.selectedTabID == tab.id)
        guard case .split(let root) = tab.layout else { throw TestFailure() }
        #expect(root.axis == .horizontal)
        #expect(root.first.allPanes.map(\.id) == [moving.id] && root.second.allPanes.map(\.id) == [target.id])
        #expect(tab.focusedPaneID == moving.id)
        #expect(view.tabDrop == nil)
        drainMainLoop()
        #expect(gtk_widget_get_parent(surface.widget) == view.slots[moving.id]?.holder)
        #expect(surface.unparentCount == 1)
        #expect(surface.closeCount == 0, "the terminal lives on")

        // The emptied tab's grid lives on until the strip lets its page go —
        // after a drag, a turn or more later — and its tile still follows
        // the terminal. A title change there must not take the terminal
        // back into a grid no longer shown.
        surface.eventHandler?(.titleChanged("vim"))
        drainMainLoop()
        #expect(gtk_widget_get_parent(surface.widget) == view.slots[moving.id]?.holder)
        #expect(surface.unparentCount == 1)
        #expect(gtk_widget_get_visible(view.dropHighlight) == 0)
        #expect(LogWatch.problems.count == problems, "\(LogWatch.problems.dropFirst(problems))")
    }

    /// The grid's drop targets, by the one type each takes.
    func dropTargets(on widget: UnsafeMutablePointer<GtkWidget>) -> [GType: OpaquePointer] {
        let controllers = gtk_widget_observe_controllers(widget)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        var targets: [GType: OpaquePointer] = [:]
        for index in 0..<g_list_model_get_n_items(controllers) {
            let item = g_list_model_get_item(controllers, index)
            defer { g_object_unref(item) }
            guard terminal_is_drop_target(item) != 0 else { continue }
            var count: Int = 0
            guard let types = gtk_drop_target_get_gtypes(OpaquePointer(item), &count), count == 1 else { continue }
            targets[types[0]] = OpaquePointer(item)
        }
        return targets
    }

    static func pixels(_ frame: CGRect) -> [Int32] {
        let minX = Int32(frame.minX.rounded())
        let minY = Int32(frame.minY.rounded())
        return [minX, minY, Int32(frame.maxX.rounded()) - minX, Int32(frame.maxY.rounded()) - minY]
    }

    // MARK: - Style and the log

    /// The log check above is only worth something if it sees a critical.
    @Test func theLogWatchSeesACritical() {
        let problems = LogWatch.problems.count
        let box = owned(gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!)
        defer { g_object_unref(box) }
        print("An invalid-cast critical is expected next:")
        _ = terminal_gtk_label(box)
        #expect(LogWatch.problems.count == problems + 1)
    }

    @Test func theStyleSheetParses() throws {
        let sheets = try #require(StyleSheets())
        defer { sheets.remove() }
        #expect(sheets.loadStatic(PaneLayoutStyle.styleSheet) == [])
    }
}

struct TestFailure: Error {}
