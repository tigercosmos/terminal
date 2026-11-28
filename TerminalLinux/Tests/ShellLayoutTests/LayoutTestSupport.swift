//
//  LayoutTestSupport.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import TerminalCore
import WorkspaceModel

// Widgets are made, measured and allocated — inside a window that is never
// presented, where a test needs keyboard focus — and nothing is ever shown
// or sent input (`GtkTestDisplay` in `Tests/GtkTestSupport`, which also has
// the main-loop drain, `owned` and `LogWatch`).

/// Whether GTK could open a display for this test process — GTK alone, no
/// libadwaita — with every GLib warning and critical the process logs
/// watched, GTK's `g_return_if_fail` checks among them.
enum TestDisplay {
    static let isAvailable: Bool = {
        LogWatch.install(.writer)
        return GtkTestDisplay.open(adwaita: false)
    }()

    static func check() -> Bool { isAvailable }
}

/// Measures and allocates `widget` at `width` × `height`, as its parent
/// would, after any pending render.
func layOut(_ widget: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32) {
    drainMainLoop()
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    gtk_widget_measure(widget, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
    var allocation = GtkAllocation(x: 0, y: 0, width: width, height: height)
    gtk_widget_size_allocate(widget, &allocation, -1)
}

func allocation(of widget: UnsafeMutablePointer<GtkWidget>) -> [Int32] {
    var allocation = GtkAllocation()
    gtk_widget_get_allocation(widget, &allocation)
    return [allocation.x, allocation.y, allocation.width, allocation.height]
}

// MARK: - Surfaces

/// A terminal surface whose widget is a plain focusable `GtkBox`: what the
/// layout parents, moves and focuses, with no terminal in it. It reports
/// focus the way the real adapter does — when GTK focus actually enters or
/// leaves the widget — so the model's half of the focus loop runs for real.
final class FakeWidgetSurface: TerminalPaneSurface, PaneSurfaceWidget {
    let widget: UnsafeMutablePointer<GtkWidget>
    var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    var childPID: Int32?
    var foregroundPID: Int32?
    var hasSelection = false
    private(set) var focusCount = 0
    private(set) var closeCount = 0
    /// How often the widget was taken out of a parent: zero while its pane
    /// only moves within its tab.
    private(set) var unparentCount = 0

    init() {
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        // The surface's own reference, as the real one holds it.
        g_object_ref_sink(widget)
        gtk_widget_set_focusable(widget, 1)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in self?.eventHandler?(.focusChanged(true)) }
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in self?.eventHandler?(.focusChanged(false)) }
        gtk_widget_add_controller(widget, focus)
        GObjectSignal.onNotify(widget, property: "parent") { [weak self] in
            guard let self, gtk_widget_get_parent(widget) == nil else { return }
            unparentCount += 1
        }
    }

    deinit {
        g_object_unref(widget)
    }

    var hasFocus: Bool { gtk_widget_has_focus(widget) != 0 }

    func focus() {
        focusCount += 1
        gtk_widget_grab_focus(widget)
    }

    func close() { closeCount += 1 }
    func sendText(_ text: String) {}
    func sendPaste(_ text: String) {}
    func selectionText() -> String? { nil }
    func readVisibleText(maxLines: Int, maxColumns: Int) -> String? { nil }
    func exportScrollback(maxLines: Int) -> String? { nil }
    func clear() {}
    func beginFind(_ needle: String) {}
    func endFind() {}
    func stepFind(forward: Bool) {}
    func findSelection() {}
}

/// Makes a `FakeWidgetSurface` per terminal, or none while `refuses`, as an
/// app whose terminal failed to come up would.
final class FakeWidgetFactory: PaneSurfaceFactory {
    var refuses = false
    private(set) var surfaces: [UUID: FakeWidgetSurface] = [:]

    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        guard !refuses else { return nil }
        let surface = FakeWidgetSurface()
        surfaces[session.id] = surface
        return surface
    }

    func surface(_ pane: Pane) -> FakeWidgetSurface? {
        guard case .session(let session) = pane.content else { return nil }
        return surfaces[session.id]
    }
}

/// A workspace with one project holding one terminal, its factory (which the
/// workspace holds weakly, so the test must keep it), and the tab.
func makeWorkspace(refusing: Bool = false) -> (Workspace, FakeWidgetFactory, Project, PaneTab) {
    let factory = FakeWidgetFactory()
    factory.refuses = refusing
    let workspace = Workspace()
    workspace.surfaceFactory = factory
    let project = workspace.newProject()
    return (workspace, factory, project, project.selectedTab!)
}
