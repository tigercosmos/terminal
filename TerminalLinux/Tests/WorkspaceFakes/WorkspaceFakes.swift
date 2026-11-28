//
//  WorkspaceFakes.swift
//  TerminalLinux
//

import Foundation
import TestScratch
import WorkspaceModel

/// A terminal surface with no terminal: records what the model asks of it
/// and lets a test report events as a pane would.
public final class FakeTerminalSurface: TerminalPaneSurface {
    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    public var hasFocus = false
    public var childPID: Int32?
    public var foregroundPID: Int32?
    public var hasSelection = false
    /// What `exportScrollback` hands back, and whether the primary screen
    /// has scrollback, as a pane would report them.
    public var scrollback: String?
    public var hasPrimaryScrollback = false

    public private(set) var focusCount = 0
    public private(set) var closeCount = 0
    public private(set) var clearCount = 0
    /// What was typed (`sendText`) and what was pasted (`sendPaste`), each
    /// in order.
    public private(set) var sentText: [String] = []
    public private(set) var pastes: [String] = []
    public private(set) var foundNeedles: [String] = []

    public init() {}

    public func focus() { focusCount += 1 }
    public func close() { closeCount += 1 }
    public func clear() { clearCount += 1 }
    public func sendText(_ text: String) { sentText.append(text) }
    public func sendPaste(_ text: String) { pastes.append(text) }
    public func selectionText() -> String? { nil }
    public func readVisibleText(maxLines: Int, maxColumns: Int) -> String? { "" }
    public func exportScrollback(maxLines: Int) -> String? { scrollback }
    public func beginFind(_ needle: String) { foundNeedles.append(needle) }
    public func endFind() {}
    public func stepFind(forward: Bool) {}
    public func findSelection() {}

    /// Reports `event` the way the app's adapter would.
    public func report(_ event: PaneSurfaceEvent) {
        eventHandler?(event)
    }
}

/// A factory that makes a fake surface for every terminal and remembers it
/// by session, and a fake browser surface for every browser.
public final class FakeSurfaceFactory: PaneSurfaceFactory {
    public private(set) var surfaces: [UUID: FakeTerminalSurface] = [:]
    /// Each new terminal's shell PID — child and foreground both, a shell
    /// at its prompt — counting up by 100 from here; nil leaves them nil.
    public var nextShellPID: Int32?

    public init(firstShellPID: Int32? = nil) {
        nextShellPID = firstShellPID
    }

    public func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        let surface = FakeTerminalSurface()
        if let pid = nextShellPID {
            surface.childPID = pid
            surface.foregroundPID = pid
            nextShellPID = pid + 100
        }
        surfaces[session.id] = surface
        return surface
    }

    /// A browser's surface; nil for any other content, as on a factory
    /// with no editor or diff view.
    public func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
        guard case .browser = content else { return nil }
        return FakeBrowserSurface()
    }

    public func surface(for session: TerminalSession?) -> FakeTerminalSurface? {
        session.flatMap { surfaces[$0.id] }
    }

    /// The shell reports `path` as its directory (OSC 7).
    public func cd(_ session: TerminalSession?, to path: String) {
        surface(for: session)?.report(.workingDirectoryChanged(PaneWorkingDirectory(path: path)))
    }

    /// A command finished in `session` (OSC 133;D).
    public func finishCommand(in session: TerminalSession?) {
        surface(for: session)?.report(.shellIntegration(.commandExecuting))
        surface(for: session)?.report(.shellIntegration(.commandFinished(exitCode: 0)))
    }

    /// Sets `session`'s title, as the shell's OSC 2 would.
    public func setTitle(_ title: String, of session: TerminalSession?) {
        surface(for: session)?.report(.titleChanged(title))
    }
}

/// A browser surface with no web view: records what the model asks of it
/// and lets a test report the page's events.
public final class FakeBrowserSurface: BrowserPaneSurface {
    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    public var hasFocus = false
    public var zoomLevel = 1.0
    public private(set) var focusCount = 0
    public private(set) var closeCount = 0
    public private(set) var addressFocusCount = 0
    public private(set) var reloadCount = 0
    public private(set) var stopCount = 0

    public init() {}

    public func focus() { focusCount += 1 }
    public func close() { closeCount += 1 }
    public func focusAddressBar() { addressFocusCount += 1 }
    public func reload() { reloadCount += 1 }
    public func stopLoading() { stopCount += 1 }

    public func report(_ event: PaneSurfaceEvent) {
        eventHandler?(event)
    }
}

/// A workspace with a fake surface factory — which the workspace holds
/// weakly, so the caller keeps it — and `projects` projects of one terminal
/// each, the last selected. A project runs Git, which inherits the process
/// environment, so Git is kept off the user's configuration first.
public func makeWorkspace(projects: Int = 1) -> (Workspace, FakeSurfaceFactory) {
    TestIsolation.isolateGit()
    let factory = FakeSurfaceFactory()
    let workspace = Workspace()
    workspace.surfaceFactory = factory
    for _ in 0..<projects { workspace.newProject() }
    return (workspace, factory)
}
