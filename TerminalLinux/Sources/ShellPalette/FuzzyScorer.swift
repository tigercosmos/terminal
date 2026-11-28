//
//  FuzzyScorer.swift
//  TerminalLinux
//
//  Stands in for the `FuzzyMatch` package (ordo-one/FuzzyMatch 1.4.0) that
//  terminal/CommandPaletteView.swift at c8401e4 scores with, configured as
//  `FuzzyMatcher(config: .smithWaterman)`.
//

import Foundation

// Why a port rather than the package: the macOS app links FuzzyMatch through
// the Xcode project, not through TerminalCore, so nothing on Linux has it, and
// this machine cannot fetch it. Its Smith-Waterman mode is documented as
// fzf/nucleo-style local alignment, so this is fzf's `FuzzyMatchV2` — the
// scoring constants, the bonus table, the consecutive-chunk rule and the
// backtrace — with the score normalized to 0…1 the way the palette's
// arithmetic needs (`1 + basenameScore` must outrank any path-only score).
// Ranking only compares scores, so what has to agree with macOS is the order
// the constants produce: prefix and word-boundary matches before scattered
// ones, consecutive runs before gaps. To switch to the package once it is
// available, replace `FuzzyScorer`'s two entry points; `PaletteRanking` is
// written against them alone.

/// fzf's character classes, in its order: everything above `delimiter` is a
/// word character.
nonisolated enum FuzzyCharClass: UInt8, Sendable {
    case whitespace = 0
    case nonWord = 1
    case delimiter = 2
    case lower = 3
    case upper = 4
    case letter = 5
    case number = 6

    init(_ scalar: Unicode.Scalar) {
        switch scalar.value {
        case 0x61...0x7A: self = .lower
        case 0x41...0x5A: self = .upper
        case 0x30...0x39: self = .number
        case 0x20, 0x09, 0x0A, 0x0D: self = .whitespace
        // fzf's delimiters; `-`, `_` and `.` are plain non-word characters.
        case 0x2F, 0x2C, 0x3A, 0x3B, 0x7C: self = .delimiter
        case 0...0x7F: self = .nonWord
        default:
            let properties = scalar.properties
            if properties.isWhitespace {
                self = .whitespace
            } else if properties.isLowercase {
                self = .lower
            } else if properties.isUppercase {
                self = .upper
            } else if properties.numericType != nil {
                self = .number
            } else if properties.isAlphabetic {
                self = .letter
            } else {
                self = .nonWord
            }
        }
    }
}

/// A candidate prepared once: its scalars folded to lower case one for one,
/// so a position in the folded text is a position in the original, and each
/// scalar's class taken from the original, so camel case still counts.
nonisolated struct FuzzyText: Sendable {
    let folded: [UInt32]
    let classes: [FuzzyCharClass]

    init(_ text: String) {
        var folded: [UInt32] = []
        var classes: [FuzzyCharClass] = []
        folded.reserveCapacity(text.unicodeScalars.count)
        classes.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            folded.append(FuzzyText.fold(scalar))
            classes.append(FuzzyCharClass(scalar))
        }
        self.folded = folded
        self.classes = classes
    }

    var count: Int { folded.count }

    /// Lower case when that is a single scalar, the scalar itself otherwise;
    /// never a change of length, which would break the position mapping.
    static func fold(_ scalar: Unicode.Scalar) -> UInt32 {
        let value = scalar.value
        if value < 0x80 {
            return (0x41...0x5A).contains(value) ? value + 0x20 : value
        }
        let lower = scalar.properties.lowercaseMapping.unicodeScalars
        return lower.count == 1 ? lower.first!.value : value
    }
}

/// A query prepared once per keystroke: split on spaces into atoms that must
/// all match, each folded as candidates are.
nonisolated struct FuzzyQuery: Sendable {
    let atoms: [[UInt32]]
    /// The best raw score the atoms could reach together, the denominator of
    /// the normalized score.
    let maxRawScore: Int

    init(_ pattern: String) {
        atoms = pattern.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map { $0.unicodeScalars.map(FuzzyText.fold) }
            .filter { !$0.isEmpty }
        maxRawScore = atoms.reduce(0) { $0 + FuzzyScorer.maxRawScore(length: $1.count) }
    }

    var isEmpty: Bool { atoms.isEmpty }
}

/// Reusable scratch space, so scoring a large project does not allocate per
/// candidate.
nonisolated struct FuzzyBuffer {
    fileprivate var firstPositions: [Int] = []
    fileprivate var bonuses: [Int32] = []
    fileprivate var scores: [Int32] = []
    fileprivate var runs: [Int32] = []

    init() {}
}

/// fzf's V2 algorithm: a Smith-Waterman alignment of each query atom against
/// the candidate, with fzf's bonuses for word boundaries, camel case and
/// consecutive runs, and its gap penalties.
nonisolated enum FuzzyScorer {
    static let scoreMatch: Int32 = 16
    static let gapStart: Int32 = -3
    static let gapExtension: Int32 = -1
    static let bonusBoundary: Int32 = scoreMatch / 2
    static let bonusNonWord: Int32 = scoreMatch / 2
    static let bonusCamel123: Int32 = bonusBoundary + gapExtension
    static let bonusConsecutive: Int32 = -(gapStart + gapExtension)
    static let bonusFirstCharMultiplier: Int32 = 2
    static let bonusBoundaryWhite: Int32 = bonusBoundary + 2
    static let bonusBoundaryDelimiter: Int32 = bonusBoundary + 1

    /// An atom of `length` matched as one run starting the text: the most
    /// any alignment of it can score.
    static func maxRawScore(length: Int) -> Int {
        guard length > 0 else { return 0 }
        return Int(scoreMatch) * length + Int(bonusBoundaryWhite * bonusFirstCharMultiplier)
            + Int(bonusBoundaryWhite) * (length - 1)
    }

    /// The normalized score, 0…1, of `query` against `text[range]`, or nil
    /// when some atom is not a subsequence of it. `range` lets a file's
    /// basename be scored as the tail of its path without a second copy; the
    /// scalar before the range does not count as a boundary.
    static func score(
        _ text: FuzzyText, in range: Range<Int>? = nil, against query: FuzzyQuery, buffer: inout FuzzyBuffer
    ) -> Double? {
        guard !query.isEmpty, query.maxRawScore > 0 else { return nil }
        let range = range ?? 0..<text.count
        var total = 0
        for atom in query.atoms {
            guard let raw = align(atom, text, range, &buffer, positions: nil) else { return nil }
            total += raw
        }
        return min(1, max(0, Double(total) / Double(query.maxRawScore)))
    }

    /// The scalar offsets (into `text`, not the range) every atom matched
    /// at, merged into ranges; nil when the query does not match.
    static func highlight(_ text: FuzzyText, in range: Range<Int>? = nil, against query: FuzzyQuery) -> [Range<Int>]? {
        guard !query.isEmpty else { return nil }
        let range = range ?? 0..<text.count
        var buffer = FuzzyBuffer()
        var matched = Set<Int>()
        for atom in query.atoms {
            var positions: [Int] = []
            guard align(atom, text, range, &buffer, positions: &positions) != nil else { return nil }
            matched.formUnion(positions)
        }
        var ranges: [Range<Int>] = []
        for position in matched.sorted() {
            if let last = ranges.last, last.upperBound == position {
                ranges[ranges.count - 1] = last.lowerBound..<(position + 1)
            } else {
                ranges.append(position..<(position + 1))
            }
        }
        return ranges
    }

    private static func bonus(_ previous: FuzzyCharClass, _ current: FuzzyCharClass) -> Int32 {
        if current.rawValue > FuzzyCharClass.nonWord.rawValue {
            switch previous {
            case .whitespace: return bonusBoundaryWhite
            case .delimiter: return bonusBoundaryDelimiter
            case .nonWord: return bonusBoundary
            default: break
            }
        }
        if previous == .lower && current == .upper || previous != .number && current == .number {
            return bonusCamel123
        }
        switch current {
        case .nonWord, .delimiter: return bonusNonWord
        case .whitespace: return bonusBoundaryWhite
        default: return 0
        }
    }

    /// One atom's best alignment: the raw score, and with `positions` the
    /// matched offsets from fzf's backtrace.
    private static func align(
        _ pattern: [UInt32], _ text: FuzzyText, _ range: Range<Int>, _ buffer: inout FuzzyBuffer,
        positions: UnsafeMutablePointer<[Int]>?
    ) -> Int? {
        let m = pattern.count
        guard m > 0, range.count >= m else { return nil }
        let folded = text.folded

        // The scratch arrays are moved out of the buffer for the duration and
        // back at the end: no copy, and no overlapping access to `buffer`.
        var firstPositions = buffer.firstPositions
        var bonuses = buffer.bonuses
        var scores = buffer.scores
        var runs = buffer.runs
        buffer = FuzzyBuffer()
        defer {
            buffer.firstPositions = firstPositions
            buffer.bonuses = bonuses
            buffer.scores = scores
            buffer.runs = runs
        }

        // Each atom character's first possible column, which also proves the
        // atom is a subsequence before any scoring is paid for.
        if firstPositions.count < m { firstPositions = Array(repeating: 0, count: m) }
        var column = range.lowerBound
        for index in 0..<m {
            while column < range.upperBound, folded[column] != pattern[index] { column += 1 }
            guard column < range.upperBound else { return nil }
            firstPositions[index] = column
            column += 1
        }
        var last = range.upperBound - 1
        while folded[last] != pattern[m - 1] { last -= 1 }

        let first = firstPositions[0]
        let width = last - first + 1
        if bonuses.count < width { bonuses = Array(repeating: 0, count: width) }
        if scores.count < m * width {
            scores = Array(repeating: 0, count: m * width)
            runs = Array(repeating: 0, count: m * width)
        }
        for offset in 0..<width {
            let column = first + offset
            let previous = column == range.lowerBound ? FuzzyCharClass.whitespace : text.classes[column - 1]
            bonuses[offset] = bonus(previous, text.classes[column])
        }

        var best: Int32 = -1
        var bestColumn = first

        // Row 0: every occurrence of the first character starts afresh.
        var inGap = false
        var previousScore: Int32 = 0
        for offset in 0..<width {
            if folded[first + offset] == pattern[0] {
                scores[offset] = scoreMatch + bonuses[offset] * bonusFirstCharMultiplier
                runs[offset] = 1
                inGap = false
            } else {
                scores[offset] = max(previousScore + (inGap ? gapExtension : gapStart), 0)
                runs[offset] = 0
                inGap = true
            }
            previousScore = scores[offset]
            if m == 1, scores[offset] > best {
                best = scores[offset]
                bestColumn = first + offset
            }
        }

        if m > 1 {
            for row in 1..<m {
                let base = row * width
                let start = firstPositions[row] - first
                for offset in 0..<start {
                    scores[base + offset] = 0
                    runs[base + offset] = 0
                }
                inGap = false
                let character = pattern[row]
                for offset in start..<width {
                    let left = offset > 0 ? scores[base + offset - 1] : 0
                    let gapScore = left + (inGap ? gapExtension : gapStart)
                    var matchScore: Int32 = 0
                    var run: Int32 = 0
                    if folded[first + offset] == character {
                        // `start` is past the previous row's first column, so
                        // the diagonal is always inside the matrix.
                        let diagonal = base - width + offset - 1
                        matchScore = scores[diagonal] + scoreMatch
                        var bonus = bonuses[offset]
                        run = runs[diagonal] + 1
                        if run > 1 {
                            let chunkBonus = bonuses[offset - Int(run) + 1]
                            // A boundary inside a run starts a new chunk rather
                            // than inheriting the run's weaker first bonus.
                            if bonus >= bonusBoundary && bonus > chunkBonus {
                                run = 1
                            } else {
                                bonus = max(bonus, max(bonusConsecutive, chunkBonus))
                            }
                        }
                        if matchScore + bonus < gapScore {
                            matchScore += bonuses[offset]
                            run = 0
                        } else {
                            matchScore += bonus
                        }
                    }
                    runs[base + offset] = run
                    inGap = matchScore < gapScore
                    let score = max(max(matchScore, gapScore), 0)
                    scores[base + offset] = score
                    if row == m - 1, score > best {
                        best = score
                        bestColumn = first + offset
                    }
                }
            }
        }
        guard best >= 0 else { return nil }

        if let positions {
            positions.pointee = backtrace(
                m: m, width: width, first: first, bestColumn: bestColumn,
                firstPositions: firstPositions, scores: scores, runs: runs
            )
        }
        return Int(best)
    }

    /// fzf's backtrace: walks back from the best cell, preferring a match
    /// over a gap of equal score while inside a run.
    private static func backtrace(
        m: Int, width: Int, first: Int, bestColumn: Int, firstPositions: [Int], scores: [Int32], runs: [Int32]
    ) -> [Int] {
        var positions: [Int] = []
        var row = m - 1
        var column = bestColumn
        var preferMatch = true
        let cells = m * width
        while column >= first {
            let base = row * width
            let offset = column - first
            let score = scores[base + offset]
            let rowFirst = firstPositions[row]
            var diagonal: Int32 = 0
            var left: Int32 = 0
            if row > 0, column >= rowFirst, offset > 0 { diagonal = scores[base - width + offset - 1] }
            if column > rowFirst, offset > 0 { left = scores[base + offset - 1] }
            if score > diagonal && (score > left || score == left && preferMatch) {
                positions.append(column)
                if row == 0 { break }
                row -= 1
            }
            preferMatch = runs[base + offset] > 1
                || base + width + offset + 1 < cells && runs[base + width + offset + 1] > 0
            column -= 1
        }
        return positions.reversed()
    }
}
