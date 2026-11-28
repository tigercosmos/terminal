//
//  TreeSupport.swift
//  TerminalLinux
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import Foundation
import GtkInterop
import TerminalCore

/// One row of the list: a tree item from `FileTreeModel`, boxed because
/// `ListStore` lists objects. Immutable — what changes about a row without
/// its item changing (expanded, badge, highlight) is re-read from the
/// models when the row refreshes — so two entries with equal items are
/// interchangeable, which is what lets a refresh keep every unchanged row.
final class TreeEntry {
    let item: FileTreeModel.Item

    init(_ item: FileTreeModel.Item) {
        self.item = item
    }

    var path: String { item.path }
}

/// A subscription to one `FileTreeModel` whose renders are coalesced to
/// one per main-loop turn, after the burst of changes, as `observe` does.
///
/// `observe(owner:)` ties a subscription to a widget for that widget's
/// life; the panel switches models as the terminal moves between roots, so
/// it needs one it can end. Ending it removes any pending render.
///
/// Ownership: the panel holds this; the sink and the idle source hold it
/// weakly.
final class ModelSubscription {
    private var cancellable: AnyCancellable?
    // `G_PRIORITY_HIGH_IDLE`, as `observe`: after the model has finished
    // changing, ahead of GTK's layout and paint.
    private let idle = GLibIdle(priority: G_PRIORITY_HIGH_IDLE)
    private let render: @MainActor () -> Void

    init(_ model: FileTreeModel, render: @escaping @MainActor () -> Void) {
        self.render = render
        cancellable = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        }
    }

    deinit {
        MainActor.assumeIsolated { end() }
    }

    func end() {
        cancellable?.cancel()
        cancellable = nil
        idle.cancel()
    }

    private func schedule() {
        guard cancellable != nil else { return }
        idle.schedule(render)
    }
}

/// How often the tree may be re-read without the user asking.
///
/// `FileTreeModel` lists, stats and sorts each expanded directory on a
/// worker here (`FilesPanel.localListingWait`) — about a second for a folder
/// of 50,000 entries, nearly all of it the sort — but each sync still waits
/// up to that much for the listings and rebuilds the flattened rows on the
/// main actor, and the list then diffs them. macOS re-reads every two
/// seconds regardless; doing that here for a large tree would spend the
/// main thread on rows that did not change.
///
/// So the time each sync takes is measured, and re-reads the user did not
/// ask for — the timer, a command finishing, the window coming forward —
/// wait until the main thread has spent at most `dutyCycle` of its time on
/// them since the last one. A small tree (a sync under `freeThreshold`)
/// is never held back. What the user does — a move to another root, a
/// click on a folder, a rename — always reads at once.
struct RefreshBudget {
    /// The share of the main thread unasked-for re-reads may take.
    static let dutyCycle = 0.05
    /// Syncs quicker than this are not budgeted at all.
    static let freeThreshold: TimeInterval = 0.02

    private(set) var lastDuration: TimeInterval = 0
    private(set) var lastEnd: Date?

    /// Records a sync that took `duration` and ended at `end`.
    mutating func record(duration: TimeInterval, end: Date = Date()) {
        lastDuration = duration
        lastEnd = end
    }

    /// How long to wait from `now` before the next unasked-for sync; zero
    /// when it may run now.
    func delay(at now: Date = Date()) -> TimeInterval {
        guard lastDuration >= Self.freeThreshold, let lastEnd else { return 0 }
        let rest = lastDuration * (1 / Self.dutyCycle - 1)
        return max(0, rest - now.timeIntervalSince(lastEnd))
    }

    mutating func reset() {
        lastDuration = 0
        lastEnd = nil
    }
}

/// What the panel keeps per local root: its tree model — expansion state
/// and all — so a terminal going back to a directory finds the tree as it
/// was left, and the cost of its last sync.
final class RootTree {
    let model: FileTreeModel
    var budget = RefreshBudget()

    init(model: FileTreeModel) {
        self.model = model
    }
}
