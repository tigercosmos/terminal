//
//  PanelsTestSupport.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import Testing
import TerminalCore
import TestScratch
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPanels

/// Whether GTK could open a display for this test process, with libadwaita
/// and GLib's warnings watched for the domains these views touch
/// (`GtkTestDisplay`, `LogWatch` in `Tests/GtkTestSupport`, which also has
/// the main-loop drain).
///
/// No test presents a window: the host goes into an unshown `GtkWindow`, is
/// measured and allocated, and is driven through its widgets' signals, its
/// internal entry points and the model.
enum TestDisplay {
    static let isAvailable: Bool = {
        guard GtkTestDisplay.open(adwaita: true) else { return false }
        LogWatch.install(.handlers)
        return true
    }()

    static func check() -> Bool { isAvailable }
}

/// An unshown window holding `child`, laid out at a fixed size. Destroy it at
/// the end of the test.
func unshownWindow(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 900, height: Int32 = 700) -> UnsafeMutablePointer<GtkWidget> {
    let window = gtk_window_new()!
    gtk_window_set_child(terminal_gtk_window(window), child)
    allocate(child, width: width, height: height)
    return window
}

func allocate(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 900, height: Int32 = 700) {
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
    var allocation = GtkAllocation(x: 0, y: 0, width: max(width, minimum), height: height)
    gtk_widget_size_allocate(child, &allocation, -1)
}

/// The widget's minimum and natural width.
func measuredWidth(_ widget: UnsafeMutablePointer<GtkWidget>) -> (minimum: Int32, natural: Int32) {
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    return (minimum, natural)
}

// MARK: - Fake panels

/// A panel that records every call the host makes on it.
final class FakePanel: Panel {
    enum Call: Equatable {
        case follow(PanelLocation?)
        case active(Bool)
        case refresh(PanelRefreshReason)
        case close
    }

    let widget: UnsafeMutablePointer<GtkWidget>
    let kind: RightPanel
    var title: String { PanelKind.title(of: kind) }
    var iconName: String { PanelKind.iconName(of: kind) }
    var followsWhileHidden = false
    var wantsPeriodicRefresh = false
    private(set) var calls: [Call] = []

    init(_ kind: RightPanel) {
        self.kind = kind
        widget = Widgets.label("fake \(kind.rawValue)")
    }

    func follow(_ location: PanelLocation?) { calls.append(.follow(location)) }
    func setActive(_ isActive: Bool) { calls.append(.active(isActive)) }
    func refresh(_ reason: PanelRefreshReason) { calls.append(.refresh(reason)) }
    func workspaceWillClose() { calls.append(.close) }

    /// The calls since the last `take()`.
    func take() -> [Call] {
        defer { calls = [] }
        return calls
    }

    /// The locations followed since the last `take()`, dropping the rest.
    func followed() -> [PanelLocation?] {
        take().compactMap { if case .follow(let location) = $0 { location } else { nil } }
    }

    var lastLocation: PanelLocation?? {
        for call in calls.reversed() { if case .follow(let location) = call { return .some(location) } }
        return nil
    }
}

// The fake terminals, their factory and `makeWorkspace` are the shared ones
// in `Tests/WorkspaceFakes`.

// MARK: - Directories

/// A fresh directory tree in a `ScratchDirectory`, never removed by the
/// tests (they delete nothing): `repo/` with a `.git` directory and
/// `repo/sub/`, `other/` with its own `.git`, and `plain/` with none. Only
/// `.git`'s presence matters to the root rules, so no git runs.
struct Directories {
    let base: String
    var repo: String { base + "/repo" }
    var repoSub: String { base + "/repo/sub" }
    var other: String { base + "/other" }
    var plain: String { base + "/plain" }

    init() throws {
        let fileManager = FileManager.default
        // Resolved, so the paths compare equal to what the model standardizes.
        base = ScratchDirectory.make(prefix: "shell-panels-tests").path
        for directory in ["repo/.git", "repo/sub", "other/.git", "plain"] {
            try fileManager.createDirectory(atPath: base + "/" + directory, withIntermediateDirectories: true)
        }
    }
}
