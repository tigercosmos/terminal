//
//  PaneContent.swift
//  TerminalLinux
//
//  Ported from terminal/Panes.swift (`PaneContent`, `Pane`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// What sits at one leaf of a tab's split layout: a terminal session, an open
/// file, a browser, a git diff, or a file compared against a branch or commit.
///
/// The cases hold long-lived objects, so a pane can move between splits and
/// tabs without its terminal, editor or page noticing.
public enum PaneContent: nonisolated Identifiable {
    case session(TerminalSession)
    case file(FileTab)
    case browser(BrowserTab)
    /// A change from the Git panel. Backed by `CompareTab` like `.compare`,
    /// but kept a separate case so "Close Diffs", tab identity and the
    /// snapshot can tell the two apart.
    case diff(CompareTab)
    case compare(CompareTab)

    /// The content object's own ID — not the pane's. Stable for the
    /// object's life, whichever pane holds it.
    public nonisolated var id: UUID {
        switch self {
        case .session(let session): session.id
        case .file(let file): file.id
        case .browser(let browser): browser.id
        case .diff(let diff): diff.id
        case .compare(let compare): compare.id
        }
    }

    public var isFile: Bool {
        if case .file = self { return true }
        return false
    }

    public var isDiff: Bool {
        if case .diff = self { return true }
        return false
    }

    /// Diffs and comparisons fill their pane by design; a split beside one is
    /// refused rather than squeezing the side-by-side view.
    public var canSplit: Bool {
        switch self {
        case .diff, .compare: false
        case .session, .file, .browser: true
        }
    }

    /// Label for the tab strip and pane header.
    public var title: String {
        switch self {
        case .session(let session): session.title
        case .file(let file): file.name
        case .browser(let browser): browser.title
        case .diff(let diff): diff.title
        case .compare(let compare): compare.title
        }
    }

    /// The path whose file-type icon stands for this content in a tab, a
    /// pane's header and the switcher, as macOS's: a file's and a Git
    /// panel diff's. A comparison spans a whole tree rather than one file,
    /// and a terminal and a browser are no file, so they keep their symbols.
    public var fileIconPath: String? {
        switch self {
        case .file(let file): file.path
        case .diff(let diff): diff.path
        case .session, .browser, .compare: nil
        }
    }

    /// Whether closing this content would lose edits. A Git panel diff
    /// counts as a comparison does: its right column is the working-tree
    /// file, editable and saved the same way.
    public var isDirty: Bool {
        switch self {
        case .file(let file): file.isDirty
        case .diff(let compare), .compare(let compare): compare.isDirty
        case .session, .browser: false
        }
    }

    /// The surface drawing this content, when the app made one.
    public var surface: (any PaneSurface)? {
        switch self {
        case .session(let session): session.surface
        case .file(let file): file.surface
        case .browser(let browser): browser.surface
        case .diff(let diff): diff.surface
        case .compare(let compare): compare.surface
        }
    }

    /// The content object's `objectWillChange`, for forwarding its changes.
    var changes: AnyPublisher<Void, Never> {
        switch self {
        case .session(let session): session.objectWillChange.eraseToAnyPublisher()
        case .file(let file): file.objectWillChange.eraseToAnyPublisher()
        case .browser(let browser): browser.objectWillChange.eraseToAnyPublisher()
        case .diff(let diff): diff.objectWillChange.eraseToAnyPublisher()
        case .compare(let compare): compare.objectWillChange.eraseToAnyPublisher()
        }
    }
}

/// One tile in a tab's layout. The content object is long-lived; the pane is
/// a value inside the split tree, and its ID is what focus and the layout use.
public struct Pane: nonisolated Identifiable {
    public let id: UUID
    public var content: PaneContent

    public init(id: UUID = UUID(), content: PaneContent) {
        self.id = id
        self.content = content
    }
}

// The split tree and its geometry are TerminalCore's and know nothing of
// what a pane holds. These keep the macOS spelling, since a layout here is
// always a tree of `Pane`.
public typealias PaneNode = PaneTree<Pane>
public typealias PaneSplit = PaneTreeSplit<Pane>
public typealias PanePlacement = PaneTreePlacement<Pane>
public typealias PaneLayoutGeometry = PaneTreeGeometry<Pane>

// MARK: - File and comparison content

// `FileTab`, an open file, is in FileTab.swift.

// `CompareTab`, a file compared side by side, is in CompareTab.swift.
