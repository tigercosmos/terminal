//
//  SurfaceImageCap.swift
//  TerminalLinux
//

import Foundation

/// The one rule for which Kitty placements a frame draws once a program has
/// placed more than it can: the layout applies it to the bridge's placements
/// (`KittyImageLayout`) and the renderer to whatever frame it is handed
/// (`PaneGLRenderer`), so the two never keep different survivors.
///
/// What is kept is the last `maximumPlacements` in draw order — the bridge's
/// order: by z-index, then image, placement and serial — so what goes is
/// what would have been painted over first, and a high z-index overlay
/// stays on top however old it is. Placements that would draw exactly the
/// same pixels count once, by the copy drawn last: that is the copy on top,
/// so dropping the others changes nothing an opaque image shows, and only
/// how opaque a stack of translucent copies looks — a stack no program
/// means to show. Within one placement ID the bridge orders by serial, so
/// that copy is also the newest.
///
/// macOS draws every placement every frame. Here the walk runs backwards
/// from the last drawn and stops at the cap, so a frame's cost is bounded
/// however many placements a program makes: at most the cap's worth of
/// distinct placements is ever held, and a duplicate costs one lookup in a
/// set no larger than that. Duplicates do not count towards the cap, so the
/// walk also stops after `examinedPerKept` times the cap's worth of
/// placements, kept or not: otherwise a million copies of one placement
/// would cost a million lookups each frame on the main thread. What that
/// leaves out lies under more than seven times the cap's worth of
/// duplicates drawn after it, painted over first: the rule above holds
/// exactly whenever no more duplicates than that come after its last kept.
public nonisolated enum SurfaceImageCap {
    /// The most placements a frame draws: 1,024, one draw call each.
    /// Programs place images without limit — one tiny image put at the same
    /// cell a hundred thousand times is a hundred thousand placements.
    public static let maximumPlacements = 1_024

    /// How many placements the walk looks at for each one it may keep: it
    /// asks for at most this times `limit` keys, 8,192 at the default cap.
    public static let examinedPerKept = 8

    /// The indices, ascending, of the placements drawn out of `count` in
    /// draw order: the last `limit` whose `key` differs from that of every
    /// placement drawn after them, found among the last `examinedPerKept`
    /// times `limit`. `key` is asked of each index at most once, from the
    /// last towards the first, and not past the `limit`-th kept nor past
    /// that many.
    public static func drawnIndices<Key: Hashable>(
        count: Int, limit: Int = maximumPlacements, key: (Int) -> Key
    ) -> [Int] {
        guard count > 0, limit > 0 else { return [] }
        let (window, overflow) = limit.multipliedReportingOverflow(by: examinedPerKept)
        let first = overflow ? 0 : max(0, count - window)
        var kept: [Int] = []
        kept.reserveCapacity(min(count, limit))
        var seen = Set<Key>(minimumCapacity: min(count, limit))
        var index = count
        while index > first, kept.count < limit {
            index -= 1
            if seen.insert(key(index)).inserted { kept.append(index) }
        }
        return kept.reversed()
    }
}
