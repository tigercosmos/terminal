//
//  AppShell+Windows.swift
//  TerminalLinux
//
//  The window bookkeeping of terminal/TerminalManager.swift (`registry`,
//  `keyWindowManager`, `windowClosed`) at c8401e4.
//

import CGtk
import Foundation
import WorkspaceModel

/// The app's open windows: which there are, the order they opened in, which
/// was last in front, and which window a workspace or a session is in.
///
/// Kept in one place. The order and the recency are the store's
/// `WindowOrder` — the list the snapshot is saved from — and this adds only
/// the lookup from a workspace to its window, so no second list can drift
/// from it; the saved geometry is written from the list each save wrote
/// (`AppShell.writeWindowStates`). A window joins through `opened`, or
/// through the store when a launch restores it, and leaves through
/// `closed`, which is the store's `remove` and its save.
///
/// The window something is *for* — a prompt's parent, a command's target —
/// is never looked up here after the fact: it is captured when the command
/// is dispatched or the prompt opened, and carried (see `AppWindow`). What
/// this answers is what names no window: the front one, for a key, a
/// second launch or an automation request without a pane.
///
/// Ownership: the shell owns this; it holds the store unowned and the
/// windows strongly until they close.
///
/// Threading: main actor.
package final class WindowRegistry {
    private unowned let store: WorkspaceStore
    private var byWorkspace: [ObjectIdentifier: AppWindow] = [:]

    init(store: WorkspaceStore) {
        self.store = store
    }

    /// Every window not yet closed alone, in the order they opened — the
    /// order they are saved and come back in. At quit they stay listed,
    /// going (`AppWindow.isClosed`), until the process ends.
    var windows: [AppWindow] { store.windows.workspaces.compactMap(window(for:)) }

    /// The windows still open: neither closed alone nor going at quit.
    var open: [AppWindow] { windows.filter { !$0.isClosed } }

    /// The windows, the one last in front first.
    package var recency: [AppWindow] { store.windows.recency.compactMap(window(for:)) }

    /// The window the commands act on: the active one — where the keys
    /// come from — and while none is, the one last active or brought
    /// forward; the first window until one has been. Asked of GTK first
    /// because a window brought forward may not get the keyboard — the
    /// desktop can refuse it — and the keys then still come from the other.
    /// During a quit, still the one it was.
    ///
    /// Except just after New Window: the window the app opened and
    /// presented is the front one from that moment, before the server has
    /// moved the keyboard and GTK has said so — a command issued right
    /// after New Window acts on the new window. The next window to become
    /// active (`becameActive`), to be brought forward, or to take a key or a
    /// click (`receivedInput`) ends that — the desktop may refuse the new
    /// window the keyboard, and then the keys still come from the other —
    /// and so does `openingLimit` passing with none of those.
    var front: AppWindow? {
        if let opening = opening.window, !opening.isClosed { return opening }
        return open.first { gtk_window_is_active($0.window.window) != 0 } ?? recency.first ?? windows.first
    }

    /// The window New Window opened, until any window becomes active, takes
    /// input, or `openingLimit` passes.
    private var opening = OpeningWindow<AppWindow>()

    /// How long a new window is the front one without becoming active: far
    /// longer than a desktop takes to move the keyboard to it, and short
    /// enough that a command a moment later, in a window that kept the
    /// keyboard, acts there.
    package static let openingLimit: UInt32 = 2_000

    /// A window became active: GTK's word on the front window from now on.
    /// True when the front window changed.
    @discardableResult
    func becameActive(_ window: AppWindow) -> Bool {
        // GTK's word from now on, whichever window it is about.
        let wasOpening = opening.end(for: window)
        opening = OpeningWindow()
        return bringToFront(window) || wasOpening
    }

    func window(for workspace: Workspace) -> AppWindow? {
        byWorkspace[ObjectIdentifier(workspace)]
    }

    /// The open window session `id` is in.
    func window(holding id: UUID) -> AppWindow? {
        open.first { $0.holds(sessionID: id) }
    }

    /// Knows `window` by its workspace. The workspace itself is the store's
    /// to list — the first window's from the start, a restored one's once
    /// the store adds it — so a window registered here alone is not listed.
    func register(_ window: AppWindow) {
        byWorkspace[ObjectIdentifier(window.workspace)] = window
    }

    /// A window this run opened, in front from now on — before GTK says it
    /// is active (`front`) — and saved after the others.
    func opened(_ window: AppWindow) {
        register(window)
        store.add(window.workspace, inFront: true)
        opening.opened(window)
    }

    /// A key or a click reached `window` — before GTK handles it, so a key
    /// that is a command acts on this window. True when the front window
    /// changed: input anywhere but the window New Window opened means the
    /// keyboard stayed, or went back, elsewhere.
    @discardableResult
    func receivedInput(in window: AppWindow) -> Bool {
        opening.end(for: window)
    }

    /// `openingLimit` has passed since New Window opened `window`. True
    /// when that changed the front window: it is still the opening one.
    @discardableResult
    func openingTimedOut(_ window: AppWindow) -> Bool {
        opening.timedOut(window)
    }

    /// A window closed while others stay: no longer listed or saved, and the
    /// snapshot written without it — or why that write failed.
    func closed(_ window: AppWindow) -> WorkspaceStore.Removal {
        let removal = store.remove(window.workspace)
        if case .kept = removal { return removal }
        byWorkspace[ObjectIdentifier(window.workspace)] = nil
        return removal
    }

    /// Makes `window` the front one. False when it already was, or is not
    /// listed.
    @discardableResult
    func bringToFront(_ window: AppWindow) -> Bool {
        // Another window brought forward on purpose — a prompt, a reveal —
        // is the front one rather than the window New Window opened.
        opening.end(for: window)
        return store.windows.bringToFront(window.workspace)
    }

    /// The open window `toplevel` is, or sits over — a prompt, the palette,
    /// Settings, through their transient parents.
    func window(for toplevel: UnsafeMutablePointer<GtkWindow>) -> AppWindow? {
        var current: UnsafeMutablePointer<GtkWindow>? = toplevel
        // A short chain: Settings' alert over Settings over a window.
        for _ in 0..<8 {
            guard let candidate = current else { return nil }
            if let found = open.first(where: { $0.window.window == candidate }) { return found }
            current = gtk_window_get_transient_for(candidate)
        }
        return nil
    }
}

/// The window New Window opened, the front one on the app's word alone
/// until something says the keys come from elsewhere (`WindowRegistry.front`):
/// any other window becoming active, brought forward or taking input, or
/// the limit passing with the window never having become active. Generic,
/// so a test can follow it over stand-ins for the windows.
struct OpeningWindow<Window: AnyObject> {
    private(set) weak var window: Window?

    mutating func opened(_ window: Window) {
        self.window = window
    }

    /// `other` became active, was brought forward or took input: the
    /// opening window is no longer the front one on the app's word, unless
    /// `other` is that window. True when that ended it.
    @discardableResult
    mutating func end(for other: Window) -> Bool {
        guard let window, window !== other else { return false }
        self.window = nil
        return true
    }

    /// The limit has passed for `opened`: true when it was still the
    /// opening window, which it no longer is.
    mutating func timedOut(_ opened: Window) -> Bool {
        guard window === opened else { return false }
        window = nil
        return true
    }
}

/// Tells the shell of each key press and click a window of the app gets,
/// before GTK handles it: an emission hook on `GdkSurface::event`, which
/// runs ahead of every handler of the signal — GTK's own, which delivers the
/// event and runs the application's shortcuts, among them. A window's own
/// event controller could run after a shortcut had already acted on the
/// window thought to be in front.
///
/// One hook for the process, installed with the first shell and kept; it
/// tells whichever shell is current, held weakly — a check rebuilds the
/// shell many times in one process.
///
/// Threading: main actor.
enum WindowInput {
    static func watch(for shell: AppShell) {
        current = shell
        guard !isInstalled else { return }
        isInstalled = true
        _ = g_type_class_ref(gdk_surface_get_type())
        let id = g_signal_lookup("event", gdk_surface_get_type())
        guard id > 0 else { return }
        g_signal_add_emission_hook(id, 0, windowInputHook, nil, nil)
    }

    fileprivate static weak var current: AppShell?
    private static var isInstalled = false

    /// A press reached `surface`: the app window it belongs to, if any,
    /// took input.
    fileprivate static func received(on surface: OpaquePointer) {
        guard let shell = current, let native = gtk_native_get_for_surface(surface),
              let root = gtk_widget_get_root(terminal_gtk_widget(UnsafeMutableRawPointer(native))),
              terminal_object_is_a(UnsafeMutableRawPointer(root), gtk_window_get_type()) != 0,
              let toplevel = terminal_gtk_window(UnsafeMutableRawPointer(root))
        else { return }
        shell.windowReceivedInput(toplevel)
    }
}

private nonisolated func windowInputHook(
    _: UnsafeMutablePointer<GSignalInvocationHint>?, _ count: guint, _ values: UnsafePointer<GValue>?, _: gpointer?
) -> gboolean {
    // The event is a fundamental GdkEvent, which a GValue holds by pointer;
    // `g_value_get_pointer` refuses that type, so it is read from the value.
    guard count >= 2, let values, let surface = g_value_get_object(values),
          let event = g_value_peek_pointer(values.advanced(by: 1)) else { return 1 }
    switch gdk_event_get_event_type(OpaquePointer(event)) {
    case GDK_KEY_PRESS, GDK_BUTTON_PRESS, GDK_TOUCH_BEGIN:
        MainActor.assumeIsolated { WindowInput.received(on: OpaquePointer(surface)) }
    default:
        break
    }
    return 1
}
