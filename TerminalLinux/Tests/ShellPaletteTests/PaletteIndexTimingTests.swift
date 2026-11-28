//
//  PaletteIndexTimingTests.swift
//  TerminalLinux
//

import Foundation
import Testing

@testable import ShellPalette

/// How long a large repository's files take to reach the palette: to the
/// first files it can rank, and to the files in their final order. Opt-in —
/// `PALETTE_TIMING_FILES=50000` — since it writes that many files and times
/// a build, which no gate should depend on. It prints; it asserts only that
/// both lists arrive and hold every file.
@Suite(.serialized, .enabled("needs PALETTE_TIMING_FILES") { timingFileCount() != nil })
struct PaletteIndexTimingTests {
    @Test func timeToFirstAndToOrderedFiles() async throws {
        let count = try #require(timingFileCount())
        let root = try makeRepository("timing")
        // A hundred-odd directories with numbered names, the shape that ties
        // on score and needs the file-manager order.
        for index in 0..<count {
            try write("dir\(index / 500)/file\(index).swift", in: root)
        }

        let indexer = PaletteFileIndexer()
        let clock = ContinuousClock()
        let start = clock.now
        indexer.request(root)
        await indexer.pendingTask?.value
        let first = clock.now - start
        #expect(indexer.files.count == count)
        await indexer.waitUntilSettled()
        let ordered = clock.now - start
        #expect(indexer.files.count == count)
        print("palette index timing: \(count) files; first files after \(first), in order after \(ordered)")

        // The two steps apart, warm: the listing, and the sort — on Git's
        // byte order, close to a file manager's already, and on a shuffled
        // copy, the most it can cost.
        var mark = clock.now
        let listed = ProjectFileIndex.inListingOrder(ProjectFileIndex.load(root: root))
        let listing = clock.now - mark
        mark = clock.now
        #expect(ProjectFileIndex.ordered(listed)?.count == count)
        let sorting = clock.now - mark
        var generator = SystemRandomNumberGenerator()
        let shuffled = listed.shuffled(using: &generator)
        mark = clock.now
        #expect(ProjectFileIndex.ordered(shuffled)?.count == count)
        let shuffledSorting = clock.now - mark
        print("palette index timing: listing \(listing), ordering \(sorting), ordering shuffled \(shuffledSorting)")
    }
}

/// `PALETTE_TIMING_FILES`, when it is a positive count.
private func timingFileCount() -> Int? {
    ProcessInfo.processInfo.environment["PALETTE_TIMING_FILES"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
}
