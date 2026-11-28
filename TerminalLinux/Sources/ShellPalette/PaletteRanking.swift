//
//  PaletteRanking.swift
//  TerminalLinux
//
//  The filtering and ranking of terminal/CommandPaletteView.swift at c8401e4
//  (`filtered`, `matching`, `matchingFiles`, `fileScore`, `insertionIndex`,
//  `ranksBefore`, `filenameMatchRanges`), unchanged in what they decide.
//

import Foundation

/// The palette's three groups, shown in this order under a header each.
public enum PaletteSection: Hashable, Sendable {
    case command
    case file
    case session

    public var title: String {
        switch self {
        case .command: PaletteText.commands
        case .file: PaletteText.files
        case .session: PaletteText.sessions
        }
    }
}

/// One selectable row: a command, a project file or a session.
///
/// Titles and subtitles are shown as plain text — a session title is what a
/// program printed, a file name is whatever is on disk.
public struct PaletteEntry {
    public let id: String
    public let section: PaletteSection
    public let title: String
    /// Secondary text after the title: a file's directory, a session's.
    public let subtitle: String?
    /// The accelerator as a user reads it, `Shift+Ctrl+T`.
    public let shortcut: String?
    public let iconName: String
    /// What the filter matches; the title when nil. Widened for files and
    /// sessions to cover their directories.
    public let searchText: String?
    /// A disabled command is shown greyed out, cannot be selected and does
    /// nothing; see `PaletteCatalog`.
    public let isEnabled: Bool
    /// Where the title's matched characters are, as scalar offsets into the
    /// title; only file rows highlight, as on macOS.
    public var highlight: [Range<Int>] = []
    /// A file result's path, whose file-type icon the row draws in place of
    /// `iconName`, as macOS's palette does.
    public var fileIconPath: String?
    public let action: @MainActor () -> Void

    public init(
        id: String, section: PaletteSection, title: String, subtitle: String? = nil, shortcut: String? = nil,
        iconName: String, searchText: String? = nil, isEnabled: Bool = true,
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
        self.iconName = iconName
        self.searchText = searchText
        self.isEnabled = isEnabled
        self.action = action
    }
}

/// The ranking. Each section is ranked on its own and the sections are
/// concatenated, so the layout stays put while the query changes.
enum PaletteRanking {
    /// Files shown at most; the rest of a broad match is never materialized.
    static let maxFileResults = 50

    /// What the palette lists for `query`: with nothing typed, every command
    /// then every session in table order, and no files; otherwise the
    /// matches of each section, best first. `makeFileEntry` turns a ranked
    /// file into its row; nil leaves files out altogether.
    static func filter(
        query: String, commands: [PaletteEntry], files: [ProjectFile], sessions: [PaletteEntry],
        makeFileEntry: ((ProjectFile, FuzzyQuery) -> PaletteEntry)?
    ) -> [PaletteEntry] {
        filter(
            query: query, commands: commands,
            fileEntries: makeFileEntry.map { fileEntries(query: query, files: files, makeFileEntry: $0) } ?? [],
            sessions: sessions
        )
    }

    /// The same, with the file rows already ranked by `fileEntries`: they
    /// depend only on the query and the index, so the palette keeps them
    /// while the workspace changes the commands and sessions around them.
    static func filter(
        query: String, commands: [PaletteEntry], fileEntries: [PaletteEntry], sessions: [PaletteEntry]
    ) -> [PaletteEntry] {
        guard let fuzzyQuery = fuzzyQuery(query) else { return commands + sessions }
        var buffer = FuzzyBuffer()
        return matching(commands, fuzzyQuery, buffer: &buffer) + fileEntries
            + matching(sessions, fuzzyQuery, buffer: &buffer)
    }

    /// The file rows for `query`, best first; none while nothing is typed.
    static func fileEntries(
        query: String, files: [ProjectFile], makeFileEntry: (ProjectFile, FuzzyQuery) -> PaletteEntry
    ) -> [PaletteEntry] {
        guard let fuzzyQuery = fuzzyQuery(query) else { return [] }
        var buffer = FuzzyBuffer()
        return matchingFiles(files, fuzzyQuery, buffer: &buffer).map { makeFileEntry($0.file, fuzzyQuery) }
    }

    /// What is matched for `query`: nil when it is only spaces.
    private static func fuzzyQuery(_ query: String) -> FuzzyQuery? {
        let pattern = query.trimmingCharacters(in: .whitespaces)
        return pattern.isEmpty ? nil : FuzzyQuery(pattern)
    }

    /// Matches within one section, best score first, table order on a tie.
    static func matching(_ entries: [PaletteEntry], _ query: FuzzyQuery, buffer: inout FuzzyBuffer) -> [PaletteEntry] {
        var matches: [(entry: PaletteEntry, score: Double, order: Int)] = []
        matches.reserveCapacity(entries.count)
        for (order, entry) in entries.enumerated() {
            guard let score = FuzzyScorer.score(
                FuzzyText(entry.searchText ?? entry.title), against: query, buffer: &buffer
            ) else { continue }
            matches.append((entry, score, order))
        }
        matches.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.order < $1.order
        }
        return matches.map(\.entry)
    }

    struct ScoredFile {
        let file: ProjectFile
        let score: Double
    }

    /// Scores every indexed file but keeps only the best `limit`, inserted
    /// in order as they are found, so a broad query in a large project
    /// stays cheap.
    static func matchingFiles(
        _ files: [ProjectFile], _ query: FuzzyQuery, buffer: inout FuzzyBuffer, limit: Int = maxFileResults
    ) -> [ScoredFile] {
        var best: [ScoredFile] = []
        best.reserveCapacity(limit)
        for file in files {
            guard let score = fileScore(file, query, buffer: &buffer) else { continue }
            let match = ScoredFile(file: file, score: score)
            if best.count == limit, let weakest = best.last, !ranksBefore(match, weakest) { continue }
            best.insert(match, at: insertionIndex(for: match, in: best))
            if best.count > limit { best.removeLast() }
        }
        return best
    }

    /// As in editor file pickers, a match in the basename always outranks a
    /// match found only in the directory: scores are at most 1, so `1 +`
    /// puts every basename match above every path match. A query naming a
    /// directory still finds the file through the whole relative path.
    static func fileScore(_ file: ProjectFile, _ query: FuzzyQuery, buffer: inout FuzzyBuffer) -> Double? {
        if let basenameScore = FuzzyScorer.score(file.text, in: file.nameRange, against: query, buffer: &buffer) {
            return 1 + basenameScore
        }
        return FuzzyScorer.score(file.text, against: query, buffer: &buffer)
    }

    static func insertionIndex(for match: ScoredFile, in matches: [ScoredFile]) -> Int {
        var lowerBound = 0
        var upperBound = matches.count
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            if ranksBefore(match, matches[middle]) {
                upperBound = middle
            } else {
                lowerBound = middle + 1
            }
        }
        return lowerBound
    }

    /// Higher score first; on a tie, the path a file manager would list
    /// first — `file2` before `file10` — as the index ordered them
    /// (`ProjectFileIndex.ordered`).
    static func ranksBefore(_ lhs: ScoredFile, _ rhs: ScoredFile) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        return lhs.file.order < rhs.file.order
    }

    /// Where `query` matched in a file's basename, as scalar offsets into
    /// the basename: a direct match on the basename when there is one, else
    /// the path's match clipped to its basename — so a directory-qualified
    /// query still lights up the part of the name it matched.
    static func filenameHighlight(_ file: ProjectFile, _ query: FuzzyQuery) -> [Range<Int>] {
        let start = file.nameRange.lowerBound
        let ranges = FuzzyScorer.highlight(file.text, in: file.nameRange, against: query)
            ?? FuzzyScorer.highlight(file.text, against: query)
            ?? []
        return ranges.compactMap { range in
            guard range.upperBound > start else { return nil }
            return (max(range.lowerBound, start) - start)..<(range.upperBound - start)
        }
    }
}
