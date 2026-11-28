//
//  AppShell+Remote.swift
//  TerminalLinux
//
//  The ssh wiring of terminal/RightSidebarView.swift and ContentView.swift
//  (`PanelRoot.remote(session.remoteRoot(on:), …)`) at c8401e4, and the
//  Linux port's own: where Terminal's control sockets live, when they close,
//  and remote panes going disconnected.
//

import AutomationService
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore
import WorkspaceModel

extension AppShell {
    /// Lets the panels follow a terminal onto the host it has ssh'd into,
    /// and keeps Terminal's own connections to that host tidy:
    /// - Control sockets go in `ssh/` of the automation service's private
    ///   runtime directory (`$XDG_RUNTIME_DIR/terminal`, or a checked
    ///   `/tmp/terminal-<uid>`), 0700. When neither can be made private,
    ///   multiplexing is off: every request is its own login, slower but
    ///   never through a socket someone else could have placed.
    /// - The panels' remote root is the session's `remoteRoot(on:)`, which
    ///   each window sets on its own panel host (`AppWindow`).
    /// - Every two seconds `RemoteFollowing` checks which destinations the
    ///   terminals of every window are still on: files and comparisons
    ///   opened through one that is gone show they are disconnected, and its
    ///   master is closed.
    func installRemoteFollowing() {
        let runtime = AutomationRuntimeDirectory.location(paths: paths)
        let sockets = (try? runtime.prepare()) != nil
            && RemoteConnections.useSocketDirectory(runtime.url.appendingPathComponent("ssh", isDirectory: true))
        if !sockets {
            FileHandle.standardError.write(Data(
                "terminal-linux: no private directory for ssh control sockets; each panel request logs in again\n".utf8
            ))
        }
        // The first terminal to ssh is first prepared in a tick or a render.
        RemoteConnections.readClientVersionInBackground()
        remoteFollowing = RemoteFollowing { [weak self] in
            self?.registry.open.map { ($0.workspace, $0.window.panelHost) } ?? []
        }
    }

    /// At quit, after the terminals have ended: stops watching and closes
    /// every master Terminal opened, waiting for each, so no ssh process of
    /// Terminal's outlives it.
    package func endRemoteFollowing() {
        remoteFollowing?.stop()
        RemoteConnections.closeAll()
    }
}

/// Watches which ssh destinations the terminals of every window are on.
///
/// A timer rather than an event: nothing tells the app that a foreground
/// job changed, and the panel host's own poll runs only while a panel is on
/// screen and the window is focused, while a remote file tab needs to know
/// regardless. A tick is two syscalls and a small read per terminal.
///
/// A connection is live while a terminal of any window is on it: the
/// windows share the control sockets, so one window's file tab keeps working
/// over a connection another window's terminal holds.
///
/// It also tells each window's panel host when that window's focused
/// terminal goes into ssh or comes out of it: the host's own two-second poll
/// stops while its window is in the background, and a panel left showing
/// this machine's files beside a terminal that is on another host would be
/// showing the wrong machine.
///
/// Ownership: the shell owns it; the timer captures it weakly, and the
/// windows are asked for at each tick.
final class RemoteFollowing {
    static let interval: UInt32 = 2000

    typealias Window = (workspace: Workspace, panelHost: PanelHost)
    private let windows: @MainActor () -> [Window]
    private var timer: GLibTimeout?
    /// Each window's focused terminal's destination at the last tick, by
    /// workspace.
    private var followed: [ObjectIdentifier: RemoteShellDestination] = [:]

    init(windows: @escaping @MainActor () -> [Window]) {
        self.windows = windows
        timer = GLibTimeout(milliseconds: Self.interval) { [weak self] in
            guard let self else { return false }
            tick()
            return true
        }
    }

    func tick() {
        let windows = windows()
        // Each terminal's process read once a tick: the selected one's
        // destination below comes from the same reads.
        let destinations = windows.map(\.workspace.remoteDestinationsBySession)
        let live = Set(destinations.lazy.flatMap(\.values).compactMap { $0 })
        for window in windows { window.workspace.updateRemoteConnections(live: live) }
        RemoteConnections.closeSockets(keeping: live)
        var following: [ObjectIdentifier: RemoteShellDestination] = [:]
        for ((workspace, panelHost), destinations) in zip(windows, destinations) {
            let key = ObjectIdentifier(workspace)
            // A selected terminal that was not read — exited, or not in a
            // tab — is asked itself, as before.
            let selected = workspace.selectedSession.flatMap { session -> RemoteShellDestination? in
                if let read = destinations[session.id] { return read }
                return session.remoteDestination
            }
            following[key] = selected
            if selected != followed[key], panelHost.location?.remote != selected { panelHost.refresh() }
        }
        // A closed window's entry goes with it.
        followed = following
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}
