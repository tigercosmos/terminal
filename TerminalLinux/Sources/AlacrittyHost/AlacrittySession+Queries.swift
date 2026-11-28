//
//  AlacrittySession+Queries.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation

// The rest of the bridge's C ABI a pane needs: the viewport, selection,
// links, the input-method anchor, appearance, find, and the buffer as text.
// Same rules as the rest of the session — main actor only, every call a no-op
// (or an empty answer) once closed — and the same lifetime rule for anything
// the bridge lends: borrowed buffers are only read inside a scoped body.

/// The bridge's selection kinds: the raw value is what
/// `terminal_alacritty_selection_start` takes. `SurfacePointer.SelectionKind`
/// has the same raw values, so `AlacrittySelectionKind(rawValue: kind.rawValue)`
/// converts.
public enum AlacrittySelectionKind: UInt32, Sendable {
    /// A cell-by-cell selection: a single click and drag.
    case simple = 0
    /// Alacritty's semantic selection, a word: a double click.
    case semantic = 1
    /// Whole lines: a triple click.
    case line = 2
}

/// A link under a viewport cell: an OSC 8 hyperlink, or a plain-text URL the
/// bridge recognized. Bounds are inclusive viewport cells, and can lie outside
/// the viewport when a soft-wrapped URL runs into the scrollback.
public struct AlacrittyURLHit: Equatable, Sendable {
    public var value: String
    public var startLine: Int
    public var startColumn: Int
    public var endLine: Int
    public var endColumn: Int

    public init(value: String, startLine: Int, startColumn: Int, endLine: Int, endColumn: Int) {
        self.value = value
        self.startLine = startLine
        self.startColumn = startColumn
        self.endLine = endLine
        self.endColumn = endColumn
    }
}

extension AlacrittySession {
    // MARK: - A frame's grid

    /// Runs `body` with the visible grid and a way to fetch the row below it,
    /// which smooth scrolling draws into the strip it opens at the bottom.
    ///
    /// The overscan row is the one bridge call allowed while a snapshot is
    /// live: it fills buffers of its own, so fetching it leaves the snapshot's
    /// cells valid. Fetch it only while the grid is drawn shifted, since it
    /// costs a row's worth of cells. It returns nil when the viewport already
    /// ends on the newest row. Neither value may be kept past `body`, and
    /// `body` must not call anything else on this session.
    public func withFrameSnapshot<T>(
        _ body: (TerminalSnapshot, _ overscanRow: () -> TerminalOverscanRow?) -> T
    ) -> T? {
        guard let handle else { return nil }
        var snapshot = TerminalSnapshot()
        terminal_alacritty_snapshot(handle, &snapshot)
        return body(snapshot) {
            var row = TerminalOverscanRow()
            return terminal_alacritty_overscan_row(handle, &row) ? row : nil
        }
    }

    /// Runs `body` with the visible Kitty image placements. Each placement's
    /// PNG bytes belong to the bridge and are valid only during `body`, which
    /// must copy what it keeps and must not call back into the session.
    public func withKittySnapshot<T>(_ body: (TerminalKittySnapshot) -> T) -> T? {
        guard let handle else { return nil }
        var snapshot = TerminalKittySnapshot()
        terminal_alacritty_kitty_snapshot(handle, &snapshot)
        return body(snapshot)
    }

    // MARK: - Viewport

    /// How many lines the viewport sits above the live bottom. Cheaper than a
    /// snapshot, which rebuilds every visible cell.
    public var displayOffset: Int {
        guard let handle else { return 0 }
        return Int(terminal_alacritty_display_offset(handle))
    }

    /// Puts the viewport `offset` lines above the live bottom. The bridge
    /// clamps it to the scrollback there is.
    public func scroll(toOffset offset: Int) {
        guard let handle else { return }
        terminal_alacritty_scroll_to_offset(handle, max(offset, 0))
    }

    /// Whether the primary screen has rows above the viewport. False on the
    /// alternate screen, which keeps none — what tells a scrolled shell from
    /// a full-screen program.
    public var hasScrollback: Bool {
        guard let handle else { return false }
        return terminal_alacritty_has_scrollback(handle)
    }

    /// Lines of history above the live screen: how far `scroll(toOffset:)`
    /// can go. Takes a snapshot, so ask it for an action (a jump to the top),
    /// not per pointer event.
    public var scrollbackLineCount: Int {
        withSnapshot { snapshot in
            snapshot.total_lines > snapshot.screen_lines
                ? snapshot.total_lines - snapshot.screen_lines : 0
        } ?? 0
    }

    // MARK: - Selection

    /// Starts a selection at a viewport cell; `rightHalf` says which side of
    /// the character it starts on.
    public func startSelection(
        line: Int, column: Int, kind: AlacrittySelectionKind, rightHalf: Bool
    ) {
        guard let handle else { return }
        terminal_alacritty_selection_start(
            handle, Int32(clamping: line), max(column, 0), kind.rawValue, rightHalf
        )
    }

    /// Moves the live end of the selection a drag is making.
    public func updateSelection(line: Int, column: Int, rightHalf: Bool) {
        guard let handle else { return }
        terminal_alacritty_selection_update(handle, Int32(clamping: line), max(column, 0), rightHalf)
    }

    /// Moves the loose end of an existing selection, as a shift-click does.
    /// False means there was none, so the caller starts one instead.
    @discardableResult
    public func extendSelection(line: Int, column: Int, rightHalf: Bool) -> Bool {
        guard let handle else { return false }
        return terminal_alacritty_selection_extend(
            handle, Int32(clamping: line), max(column, 0), rightHalf
        )
    }

    public func clearSelection() {
        guard let handle else { return }
        terminal_alacritty_selection_clear(handle)
    }

    public func selectAll() {
        guard let handle else { return }
        terminal_alacritty_select_all(handle)
    }

    public var hasSelection: Bool {
        guard let handle else { return false }
        return terminal_alacritty_has_selection(handle)
    }

    /// The selected text, or nil when nothing is selected. Selections cover
    /// the scrollback as well as the screen, so this can be long.
    public func selectionText() -> String? {
        guard let handle else { return nil }
        let bytes = Self.readLengthProtocol { buffer, capacity in
            terminal_alacritty_selection_text(handle, buffer, capacity)
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Links

    /// The OSC 8 hyperlink or plain-text URL under a viewport cell, with the
    /// cells it spans. Runs the URL regex over the line, so ask only while
    /// the link modifier is held, as the macOS view does.
    public func url(atLine line: Int, column: Int) -> AlacrittyURLHit? {
        guard let handle, line >= 0, column >= 0 else { return nil }
        var range = TerminalURLRange()
        let bytes = Self.readLengthProtocol { buffer, capacity in
            terminal_alacritty_url_at(handle, Int32(clamping: line), column, &range, buffer, capacity)
        }
        guard !bytes.isEmpty else { return nil }
        return AlacrittyURLHit(
            value: String(decoding: bytes, as: UTF8.self),
            startLine: Int(range.start_line), startColumn: range.start_column,
            endLine: Int(range.end_line), endColumn: range.end_column
        )
    }

    // MARK: - Input method

    /// The viewport cell an input method's composition belongs at. Not the
    /// snapshot's cursor: it answers whether or not the cursor is shown, and
    /// stays inside the viewport when the user has scrolled back.
    public func compositionAnchor() -> (line: Int, column: Int)? {
        guard let handle else { return nil }
        var line = 0
        var column = 0
        terminal_alacritty_composition_anchor(handle, &line, &column)
        return (line, column)
    }

    // MARK: - Appearance

    /// Replaces the palette cells resolve their colours through. Every row
    /// looks different afterwards, which the emulator does not report as
    /// damage: the host redraws in full.
    public func setTheme(_ palette: AlacrittyPalette) {
        guard let handle else { return }
        var palette = palette
        withUnsafePointer(to: &palette) { terminal_alacritty_set_theme(handle, $0) }
    }

    /// Replaces the default cursor (0 block, 1 underline, 2 beam) unless the
    /// program chose its own with DECSCUSR, which it keeps.
    public func setCursorStyle(shape: UInt8, blinking: Bool) {
        guard let handle else { return }
        terminal_alacritty_set_cursor_style(handle, shape, blinking)
    }

    /// Clears the screen and the scrollback. The shell does not know, so the
    /// macOS view follows this with a form feed to make it redraw its prompt.
    public func clear() {
        guard let handle else { return }
        terminal_alacritty_clear(handle)
    }

    // MARK: - Find

    /// Counts every literal match of `needle` in the screen and scrollback.
    /// Regex metacharacters are escaped by the bridge, not interpreted.
    @discardableResult
    public func find(_ needle: String) -> Int {
        guard let handle else { return 0 }
        return needle.withCString { Int(terminal_alacritty_find(handle, $0)) }
    }

    /// Selects and reveals the next or previous match. Returns its zero-based
    /// index, or nil when there are none.
    @discardableResult
    public func findStep(forward: Bool) -> Int? {
        guard let handle else { return nil }
        let index = terminal_alacritty_find_step(handle, forward)
        return index < 0 ? nil : Int(index)
    }

    public func endFind() {
        guard let handle else { return }
        terminal_alacritty_find_end(handle)
    }

    // MARK: - The buffer as text

    /// The whole buffer — or the scrollback alone — as a styled VT stream:
    /// attributes, truecolour, hyperlinks and combining marks kept, so history
    /// can be replayed without being flattened. Nil when empty.
    public func bufferText(scrollbackOnly: Bool) -> [UInt8]? {
        guard let handle else { return nil }
        let bytes = Self.readLengthProtocol { buffer, capacity in
            terminal_alacritty_buffer_text(handle, scrollbackOnly, buffer, capacity)
        }
        return bytes.isEmpty ? nil : bytes
    }

    /// The last `maxLines` lines of `bufferText(scrollbackOnly: false)` —
    /// the same bytes as splitting it on `\n` and keeping that many pieces —
    /// built by the bridge from those rows alone, so its cost is the lines
    /// asked for rather than the whole scrollback. Empty when the tail is
    /// (one line asked for after a final newline); nil only without a
    /// terminal.
    public func bufferTailText(maxLines: Int) -> [UInt8]? {
        guard let handle else { return nil }
        guard maxLines > 0 else { return [] }
        return Self.readLengthProtocol { buffer, capacity in
            terminal_alacritty_buffer_tail_text(handle, maxLines, buffer, capacity)
        }
    }

    /// The bridge's variable-length protocol: called with no buffer it returns
    /// the length it needs; called with one it copies and returns the length
    /// written, or — when the buffer is too small — the length it needs.
    ///
    /// The PTY thread keeps parsing between the two calls, so the text can
    /// grow in between; a short buffer is grown and the call repeated a few
    /// times rather than handing back a truncated or unwritten buffer.
    nonisolated static func readLengthProtocol(
        _ read: (UnsafeMutablePointer<UInt8>?, Int) -> Int
    ) -> [UInt8] {
        var needed = read(nil, 0)
        for _ in 0..<4 {
            guard needed > 0 else { return [] }
            var buffer = [UInt8](repeating: 0, count: needed)
            let capacity = needed
            let written = buffer.withUnsafeMutableBufferPointer { read($0.baseAddress, capacity) }
            if written <= capacity { return Array(buffer[..<written]) }
            needed = written
        }
        return []
    }
}
