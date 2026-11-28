//
//  AlacrittySession.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation

/// One shell on a PTY, driven through the Alacritty bridge, with no view.
///
/// This is the part of the macOS `AlacrittyTerminalView` that is not AppKit:
/// the handle's lifetime, input, resize, and the bridge's events decoded into
/// Swift values. A GTK view owns one of these and draws from `withSnapshot`.
///
/// Threading: main actor only. The bridge keeps its snapshot buffers in the
/// handle with no lock of their own, so every call on a handle must come from
/// one thread; the main thread is the one the events are delivered on.
public final class AlacrittySession {
    /// An event from the bridge, decoded. Delivered on the main actor, after
    /// the callback that produced it has returned on the PTY thread.
    public enum Event: Equatable, Sendable {
        /// Output was parsed. Coalesced: however many arrive while one is
        /// pending, the handler sees one, and reads the newest grid.
        case wakeup
        /// An empty title means the program reset it.
        case title(String)
        case bell
        /// The shell is gone. Delivered once, even though the bridge reports
        /// both the child's exit and the emulator's.
        case exit
        /// OSC 52 copy: the program asks for this text on the clipboard.
        case clipboardStore(String)
        /// OSC 52 paste: answer with `resolveClipboard(requestID:...)`.
        case clipboardLoad(requestID: UInt64)
        /// OSC 7. `host\0path` when the shell named a machine, which the host
        /// must compare against its own before treating the path as local.
        case workingDirectory(String)
        /// OSC 9;4. `percent` is nil when the program omitted it.
        case progress(state: UInt8, percent: Int?)
        case notification(String)
        case shellPromptStart
        case shellCommandStart
        case shellCommandExecuting
        /// nil when the shell did not report a code.
        case shellCommandFinished(exitCode: Int32?)
        /// OSC 22 pointer shape, a CSS cursor keyword.
        case mouseShape(String)
    }

    /// Receives every event. Events that arrive before this is set are held
    /// (up to a bound) and replayed when it is, so none is lost between `init`
    /// and the view wiring itself up.
    public var onEvent: ((Event) -> Void)? {
        didSet { flushHeldEvents() }
    }

    /// The grid the bridge was last told to use.
    public private(set) var gridSize: AlacrittyGridSize
    /// The cell size the bridge was last told, in device pixels.
    public private(set) var cellSize: AlacrittyCellSize
    public private(set) var hasExited = false

    /// Module-internal, not private, so the queries in
    /// `AlacrittySession+Queries.swift` can reach it; nil once closed.
    var handle: OpaquePointer?
    private let token: UInt64
    private var heldEvents: [Event] = []

    /// Spawns `launch` on a new PTY. Throws when the bridge could not start
    /// it — a missing program or a failed `openpty`.
    public init(
        launch: AlacrittyLaunch,
        grid: AlacrittyGridSize,
        cell: AlacrittyCellSize,
        palette: AlacrittyPalette = .xtermDefault(),
        scrollbackLines: Int = 10_000,
        cursorShape: UInt8 = 0,
        cursorBlinking: Bool = false
    ) throws {
        // The bridge silently ignores a directory it cannot enter and starts
        // the shell wherever this process happens to be.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: launch.workingDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw AlacrittySessionError.invalidWorkingDirectory(launch.workingDirectory) }
        gridSize = grid
        cellSize = cell
        token = AlacrittySessionDirectory.nextToken()
        var theme = palette
        let token = token
        let started = launch.withCConfig(
            grid: grid,
            cell: cell,
            scrollbackLines: scrollbackLines,
            cursorShape: cursorShape,
            cursorBlinking: cursorBlinking
        ) { config in
            withUnsafePointer(to: &theme) { themePointer in
                Self.withEmptySignalMask {
                    terminal_alacritty_new(
                    config,
                    themePointer,
                    alacrittyEventCallback,
                    // A token, not a pointer to self: the PTY thread can call
                    // back after `terminal_alacritty_free`, and a token that no
                    // longer resolves is harmless where a pointer would dangle.
                    UnsafeMutableRawPointer(bitPattern: UInt(token))
                    )
                }
            }
        }
        guard let started else { throw AlacrittySessionError.spawnFailed(launch.program) }
        handle = started
        // After the spawn, unlike macOS, yet no event can be missed: the PTY
        // thread may call back already, but delivery hops to the main queue,
        // which is the main actor's executor, and this initializer holds the
        // main actor without suspending until it returns.
        AlacrittySessionDirectory.register(self, for: token)
    }

    /// Runs `body` with no signals blocked on the calling thread.
    ///
    /// The shell is forked from whichever thread calls `terminal_alacritty_new`
    /// and keeps that thread's signal mask across exec. Alacritty's `pre_exec`
    /// resets signal dispositions but not the mask. On Linux the main actor
    /// is not always the process's main thread: under `swift test`, or after
    /// `dispatchMain()`, it runs on a libdispatch thread that blocks nearly
    /// every signal. A shell spawned there ignores SIGHUP, SIGINT, SIGTERM, and
    /// SIGWINCH, so `close()` cannot end it and it outlives the app. The PTY
    /// thread, started in the same call, gets the same empty mask, which is
    /// what it has when spawned from a GTK main thread anyway.
    private static func withEmptySignalMask<T>(_ body: () -> T) -> T {
        var empty = sigset_t()
        var previous = sigset_t()
        sigemptyset(&empty)
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        return body()
    }

    /// Nonisolated: runs on whichever thread drops the last reference, which
    /// is why the directory is locked. Nothing else can be using the handle
    /// then, and a delivery still queued resolves to no session.
    deinit {
        AlacrittySessionDirectory.unregister(token)
        if let handle { terminal_alacritty_free(handle) }
    }

    /// Releases the emulator. The bridge signals its PTY thread to stop and
    /// returns without joining it; the thread drops the PTY, which sends the
    /// shell SIGHUP and reaps it. Events still in flight are discarded.
    /// Idempotent, and every other method is a no-op afterwards.
    public func close() {
        AlacrittySessionDirectory.unregister(token)
        guard let handle else { return }
        self.handle = nil
        terminal_alacritty_free(handle)
    }

    public var isClosed: Bool { handle == nil }

    // MARK: - Process

    /// PID of the shell, or nil once closed.
    public var childPID: Int32? {
        guard let handle else { return nil }
        return terminal_alacritty_child_pid(handle)
    }

    /// PID of the PTY's foreground process group — the running job — falling
    /// back to the shell's. nil once the shell has exited, and already once
    /// the bridge has closed the PTY, which happens before the exit event
    /// reaches the main queue: the bridge then stops asking the descriptor,
    /// whose number may belong to another pane's PTY by now.
    public var foregroundPID: Int32? {
        guard let handle, !hasExited else { return nil }
        let pid = terminal_alacritty_foreground_pid(handle)
        return pid > 0 ? pid : nil
    }

    // MARK: - Input

    /// Keystrokes and pastes. Moves the viewport to the live bottom, as typing
    /// does in any terminal.
    public func write(_ bytes: [UInt8]) {
        guard let handle, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { pointer in
            terminal_alacritty_write(handle, pointer.baseAddress, pointer.count)
        }
    }

    public func write(_ text: String) {
        write(Array(text.utf8))
    }

    /// Protocol replies — focus reports, mouse reports — that must not move a
    /// user who has scrolled back.
    public func writeControl(_ bytes: [UInt8]) {
        guard let handle, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { pointer in
            terminal_alacritty_write_control(handle, pointer.baseAddress, pointer.count)
        }
    }

    /// Finishes an OSC 52 read once the user has answered. A denied request
    /// still has to be resolved so the bridge drops it.
    public func resolveClipboard(requestID: UInt64, contents: String, approved: Bool) {
        guard let handle else { return }
        let bytes = Array(contents.utf8)
        bytes.withUnsafeBufferPointer { pointer in
            terminal_alacritty_resolve_clipboard(
                handle, requestID, pointer.baseAddress, pointer.count, approved
            )
        }
    }

    // MARK: - Geometry

    /// Resizes the grid and the PTY, which sends the shell SIGWINCH. A no-op
    /// when neither the grid nor the cell size changed, so a layout pass
    /// cannot disturb a TUI. A cell size change alone — a move to a monitor
    /// with another scale keeps the grid — still reaches the bridge, which
    /// answers the text-area size queries and sizes Kitty images from it.
    /// Returns whether the grid changed.
    @discardableResult
    public func resize(to grid: AlacrittyGridSize, cell: AlacrittyCellSize) -> Bool {
        guard let handle, grid != gridSize || cell != cellSize else { return false }
        let gridChanged = grid != gridSize
        gridSize = grid
        cellSize = cell
        terminal_alacritty_resize(
            handle,
            UInt16(clamping: grid.columns), UInt16(clamping: grid.rows),
            UInt16(clamping: cell.width), UInt16(clamping: cell.height)
        )
        return gridChanged
    }

    /// Scrolls by `lines`, positive toward older output.
    public func scroll(lines: Int32) {
        guard let handle else { return }
        terminal_alacritty_scroll(handle, lines)
    }

    // MARK: - Reading the grid

    /// `TERMINAL_MODE_*` bits: what the program has switched on.
    public var mode: UInt32 {
        guard let handle else { return 0 }
        return terminal_alacritty_mode(handle)
    }

    /// Which rows changed since the last call, resetting the damage. Ask this
    /// before paying for a snapshot. nil means every row.
    public func takeDamage() -> [Int]? {
        guard let handle else { return [] }
        var damage = TerminalDamage()
        terminal_alacritty_take_damage(handle, &damage)
        switch damage.kind {
        case UInt32(TERMINAL_DAMAGE_NONE):
            return []
        case UInt32(TERMINAL_DAMAGE_PARTIAL):
            guard let rows = damage.rows else { return [] }
            return (0..<damage.rows_len).map { Int(rows[$0]) }
        default:
            return nil
        }
    }

    /// Whether a DEC 2026 synchronized update is still being buffered; a
    /// renderer skips the frame rather than draw its half-built grid.
    public var isInSynchronizedUpdate: Bool {
        guard let handle else { return false }
        return terminal_alacritty_synchronized_update(handle)
    }

    /// Runs `body` with the visible grid. The snapshot's `cells` and `text`
    /// belong to the bridge and are valid only until the next call on this
    /// handle — which is why this is scoped rather than a property: `body`
    /// must copy out what it keeps and must not call back into the session.
    public func withSnapshot<T>(_ body: (TerminalSnapshot) -> T) -> T? {
        guard let handle else { return nil }
        var snapshot = TerminalSnapshot()
        terminal_alacritty_snapshot(handle, &snapshot)
        return body(snapshot)
    }

    /// The visible rows as text, trailing blanks trimmed — the same reading
    /// the macOS view's `readVisibleText` gives automation.
    public func visibleLines() -> [String] {
        withSnapshot { snapshot in
            guard snapshot.columns > 0, snapshot.rows > 0, let cells = snapshot.cells else {
                return []
            }
            let wideSpacer = UInt16(TERMINAL_CELL_WIDE_SPACER)
            let hidden = UInt16(TERMINAL_CELL_HIDDEN)
            var lines: [String] = []
            lines.reserveCapacity(snapshot.rows)
            for row in 0..<snapshot.rows {
                var line = ""
                for column in 0..<snapshot.columns {
                    let cell = cells[row * snapshot.columns + column]
                    if cell.flags & wideSpacer != 0 { continue }
                    if cell.flags & hidden != 0 {
                        line.append(" ")
                        continue
                    }
                    if cell.text_len > 0, let text = snapshot.text {
                        let offset = Int(cell.text_offset)
                        let length = Int(cell.text_len)
                        guard offset + length <= snapshot.text_len else { continue }
                        line += String(
                            decoding: UnsafeBufferPointer(
                                start: text.advanced(by: offset), count: length
                            ),
                            as: UTF8.self
                        )
                    } else if let scalar = UnicodeScalar(cell.ch) {
                        line.unicodeScalars.append(scalar)
                    }
                }
                while line.last == " " { line.removeLast() }
                lines.append(line)
            }
            return lines
        } ?? []
    }

    /// The grid the emulator itself reports, as opposed to `gridSize`, which
    /// is what this session last asked for.
    public var reportedGridSize: AlacrittyGridSize? {
        withSnapshot { AlacrittyGridSize(columns: $0.columns, rows: $0.rows) }
    }

    // MARK: - Events

    /// Main actor; called by `AlacrittySessionDirectory` after the hop.
    func receive(kind: UInt32, payload: [UInt8]) {
        guard let event = Self.decode(kind: kind, payload: payload) else { return }
        if event == .exit {
            // Reported twice by the bridge (the child's exit, then the
            // emulator's), and a host must close a pane only once.
            guard !hasExited else { return }
            hasExited = true
            if let handle { terminal_alacritty_mark_exited(handle) }
        }
        guard let onEvent else {
            // Wakeups are not worth holding: the first frame reads the grid
            // whenever it comes.
            if event != .wakeup, heldEvents.count < 64 { heldEvents.append(event) }
            return
        }
        onEvent(event)
    }

    private func flushHeldEvents() {
        guard let onEvent, !heldEvents.isEmpty else { return }
        let held = heldEvents
        heldEvents.removeAll()
        held.forEach(onEvent)
    }

    /// Payload layouts are documented beside each kind in
    /// `terminal_alacritty.h`. Unknown kinds and malformed payloads are
    /// dropped: they come from terminal output, which is untrusted.
    nonisolated static func decode(kind: UInt32, payload: [UInt8]) -> Event? {
        let text = { String(decoding: payload, as: UTF8.self) }
        switch kind {
        case UInt32(TERMINAL_EVENT_WAKEUP): return .wakeup
        case UInt32(TERMINAL_EVENT_TITLE): return .title(text())
        case UInt32(TERMINAL_EVENT_BELL): return .bell
        case UInt32(TERMINAL_EVENT_EXIT): return .exit
        case UInt32(TERMINAL_EVENT_CLIPBOARD_STORE):
            return payload.isEmpty ? nil : .clipboardStore(text())
        case UInt32(TERMINAL_EVENT_CLIPBOARD_LOAD):
            guard payload.count == 8 else { return nil }
            let id = payload.reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            return .clipboardLoad(requestID: id)
        case UInt32(TERMINAL_EVENT_WORKING_DIRECTORY):
            return payload.isEmpty ? nil : .workingDirectory(text())
        case UInt32(TERMINAL_EVENT_PROGRESS):
            guard payload.count == 3, payload[0] <= 4 else { return nil }
            return .progress(state: payload[0], percent: payload[2] == 0 ? nil : Int(payload[1]))
        case UInt32(TERMINAL_EVENT_NOTIFICATION):
            return payload.isEmpty ? nil : .notification(text())
        case UInt32(TERMINAL_EVENT_SHELL_PROMPT_START): return .shellPromptStart
        case UInt32(TERMINAL_EVENT_SHELL_COMMAND_START): return .shellCommandStart
        case UInt32(TERMINAL_EVENT_SHELL_COMMAND_EXECUTING): return .shellCommandExecuting
        case UInt32(TERMINAL_EVENT_SHELL_COMMAND_FINISHED):
            guard payload.count == 4 else { return nil }
            let raw = payload.reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let code = Int32(bitPattern: raw)
            return .shellCommandFinished(exitCode: code < 0 ? nil : code)
        case UInt32(TERMINAL_EVENT_MOUSE_SHAPE): return .mouseShape(text())
        default: return nil
        }
    }
}

public enum AlacrittySessionError: Error, Equatable {
    /// The bridge returned no handle for this program.
    case spawnFailed(String)
    /// Not an existing directory, checked before spawning.
    case invalidWorkingDirectory(String)
}
