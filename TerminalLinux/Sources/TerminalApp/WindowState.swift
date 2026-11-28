//
//  WindowState.swift
//  TerminalLinux
//

import Foundation
import WorkspaceModel

/// A window's size, whether it was maximized, and the two sidebars'
/// widths, kept across runs for each window — what macOS keeps in its window
/// frame autosave and the `leftSidebarWidth` and `rightSidebarWidth`
/// defaults. Which right panel shows, and whether, is the session
/// snapshot's. Not the position: GTK 4 has no call to place a window, which
/// is the window manager's to do.
///
/// In the state directory beside the session snapshot, not in the settings
/// file: it is what the app noticed, not what the user configured, and
/// writing it must never rewrite a file the user edits by hand.
package struct WindowState: Codable, Equatable {
    /// macOS's `defaultSize(width: 900, height: 600)`.
    package static let defaultSize = (width: 900, height: 600)
    /// macOS's `SidebarResizeHandle` limits and default.
    static let sidebarWidthRange = 160...400
    static let defaultSidebarWidth = 220
    /// macOS's right `SidebarResizeHandle(range: 180...500, defaultWidth: 240)`,
    /// which `PanelHost` enforces too.
    static let rightPanelWidthRange = 180...500
    package static let defaultRightPanelWidth = 240
    /// The sizes a saved window may have. Smaller than the minimum is a
    /// window nobody could use; larger than the maximum is past X11's 16-bit
    /// window sizes and every monitor made. A file saying either is taken as
    /// damaged.
    static let widthRange = 360...16_384
    static let heightRange = 240...16_384

    package var width = WindowState.defaultSize.width
    package var height = WindowState.defaultSize.height
    package var isMaximized = false
    package var sidebarWidth = WindowState.defaultSidebarWidth
    package var rightPanelWidth = WindowState.defaultRightPanelWidth

    package init() {}

    /// Field by field, each falling back to its default when it is missing,
    /// of the wrong type, or out of range: the file is the app's own, but
    /// anything can have written it, and a damaged size must cost the size,
    /// not the launch — nor the sidebar's width with it.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, in range: ClosedRange<Int>) -> Int? {
            // `Int` refuses a fraction, and a number too large for it, so
            // what passes is a whole number to check against the range.
            guard let value = try? container.decodeIfPresent(Int.self, forKey: key), range.contains(value)
            else { return nil }
            return value
        }
        if let width = value(.width, in: Self.widthRange) { self.width = width }
        if let height = value(.height, in: Self.heightRange) { self.height = height }
        if let sidebarWidth = value(.sidebarWidth, in: Self.sidebarWidthRange) { self.sidebarWidth = sidebarWidth }
        if let width = value(.rightPanelWidth, in: Self.rightPanelWidthRange) { rightPanelWidth = width }
        if let isMaximized = try? container.decodeIfPresent(Bool.self, forKey: .isMaximized) {
            self.isMaximized = isMaximized
        }
    }

    package static func file(in paths: AppPaths) -> URL {
        paths.stateDirectory.appendingPathComponent("window-state.json")
    }

    /// Every window's state, in the order the session snapshot lists the
    /// windows — `{"windows": [state, …]}` — so the n-th restored window
    /// gets the n-th. A file from a build with one window holds that
    /// window's state alone, as an object, and is the first window's.
    private struct Windows: Codable {
        var windows: [Lenient]

        /// One entry, the defaults when it is not an object at all: one
        /// damaged window costs its own size, not the others'.
        struct Lenient: Codable {
            var state: WindowState

            init(_ state: WindowState) {
                self.state = state
            }

            init(from decoder: Decoder) throws {
                state = (try? WindowState(from: decoder)) ?? WindowState()
            }

            func encode(to encoder: Encoder) throws {
                try state.encode(to: encoder)
            }
        }
    }

    /// Every saved window's state, each field within what the window
    /// accepts; none when there is no file or it is neither form.
    package static func loadAll(from paths: AppPaths) -> [WindowState] {
        guard let data = try? Data(contentsOf: file(in: paths)) else { return [] }
        if let windows = try? JSONDecoder().decode(Windows.self, from: data) { return windows.windows.map(\.state) }
        if let single = try? JSONDecoder().decode(WindowState.self, from: data) { return [single] }
        return []
    }

    /// The first window's saved state; the defaults when there is none or
    /// the file is not a JSON object.
    package static func load(from paths: AppPaths) -> WindowState {
        loadAll(from: paths).first ?? WindowState()
    }

    /// Writes every window's state, private like everything in the state
    /// directory and through a symlink rather than over it, as the session
    /// snapshot is (`PrivateFile.write`); false when it could not. A failure
    /// costs only the sizes next time, so it is not reported — but it is
    /// retried (`WindowStateWriter`).
    @discardableResult
    package static func saveAll(_ states: [WindowState], to paths: AppPaths) -> Bool {
        guard let data = try? JSONEncoder().encode(Windows(windows: states.map(Windows.Lenient.init))) else { return false }
        do {
            // Creates the state directory (0700) when it is missing.
            try PrivateFile.write(data, to: file(in: paths))
            return true
        } catch {
            return false
        }
    }

    /// Writes this as the one window's state.
    package func save(to paths: AppPaths) {
        Self.saveAll([self], to: paths)
    }
}

/// Writes the windows' states beside each snapshot a save wrote, skipping a
/// write that would change nothing: what the last write that *succeeded*
/// put there. A failed write is forgotten rather than taken as written, so
/// the next save tries again even with the windows unchanged — otherwise a
/// window closed while the disk was full would leave its size in the file,
/// for the window after it at the next launch.
struct WindowStateWriter {
    /// What the file holds from this run, nil before the first write that
    /// worked and after one that failed.
    private(set) var written: [WindowState]?

    /// Writes `states` with `save` — `WindowState.saveAll`, true when it
    /// wrote them — unless the file holds them already.
    mutating func write(_ states: [WindowState], with save: ([WindowState]) -> Bool) {
        guard states != written else { return }
        written = save(states) ? states : nil
    }
}
