//
//  TerminalHistory.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalHistory.swift (`TerminalHistorySerializer`,
//  `TerminalHistoryStore`) at c8401e4.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore

/// Turns a pane's exported scrollback into what the history store keeps, and
/// builds the divider replayed beneath it on restore.
///
/// The parsing itself is TerminalCore's `TerminalHistoryText`, shared with
/// macOS. macOS reads the export from a temporary file the backend writes;
/// the Linux pane hands the VT stream over directly
/// (`TerminalPaneSurface.exportScrollback`), so there is no file to vet.
public nonisolated enum TerminalHistorySerializer {
    /// Rows kept per terminal. Enough to see what was going on; small enough
    /// that saving every pane at quit stays quick and the file stays small.
    public static let persistedLineLimit = 500

    /// The divider's label as the macOS catalog keys it. The app passes its
    /// localized label to `restoredBanner(label:)`.
    public static let restoredBannerSourceLabel = "Session Contents Restored"

    /// Every translation the macOS app ships, so a capture written under any
    /// app language never replays an old divider as output. Copied from
    /// terminal/Localizable.xcstrings; add a language there, add it here.
    static let restoredBannerTranslations = [
        restoredBannerSourceLabel,
        "セッション内容を復元しました",
        "会话内容已恢复",
    ]

    private static let restoredBannerRule = String(repeating: "\u{2500}", count: 4)

    /// A single-line divider fed in beneath replayed scrollback, marking
    /// where restored output ends and the live shell begins. Default colours,
    /// so it follows the theme: a dim rule on each side of the label.
    ///
    /// The rule is a fixed width on purpose: the column count is not known
    /// reliably when the banner is built, and a full-width rule sized to the
    /// wrong count would wrap onto a second line.
    public static func restoredBanner(label: String = restoredBannerSourceLabel) -> String {
        let dim = "\u{1b}[2m"
        let normal = "\u{1b}[22m"
        return dim + restoredBannerRule + " " + normal + label + dim + " " + restoredBannerRule
            + TerminalHistoryText.reset
    }

    /// What the launch shim `cat`s before the shell starts: the scrollback,
    /// then the divider on a line of its own.
    public static func replayContents(history: String, label: String = restoredBannerSourceLabel) -> String {
        let separator = history.hasSuffix("\n") ? "" : "\r\n"
        return history + separator + restoredBanner(label: label) + "\r\n"
    }

    /// `capture` made safe to replay, at most `maxLines` rows; nil when
    /// nothing visible is left. Old dividers are dropped, or every relaunch
    /// would stack another one above the prompt.
    public static func normalized(
        _ capture: String, maxLines: Int = persistedLineLimit, bannerLabel: String? = nil
    ) -> String? {
        let labels = Set(restoredBannerTranslations + [bannerLabel].compactMap { $0 })
        let dividers = Set(labels.map { "\(restoredBannerRule) \($0) \(restoredBannerRule)" })
        let history = TerminalHistoryText.normalized(from: capture, maxLines: maxLines) { line in
            dividers.contains(TerminalHistoryText.visibleText(in: line).trimmingCharacters(in: .whitespaces))
        }
        return history.flatMap { replayable($0, maxLines: maxLines) }
    }

    // MARK: - Inert replay

    /// Bytes kept per terminal, on top of `persistedLineLimit`: 500 rows of
    /// true-colour output fit with room to spare, and a file holding one
    /// enormous line cannot stall the shim's `cat` before the shell starts.
    public static let persistedByteLimit = 2 * 1024 * 1024

    /// The longest SGR parameter list kept. A real one — true colour for
    /// both planes and a few attributes — is under 50.
    static let maximumSGRParameterLength = 128

    /// `history` as it may be fed into a new terminal: printable text,
    /// newline, carriage return, tab and SGR colour and style (`CSI … m`)
    /// only, at most `maxLines` rows and `maxBytes` bytes, ending with the
    /// attributes reset; nil when nothing is left.
    ///
    /// The scrollback is `cat`ed onto the PTY before the shell starts, so
    /// anything else in it acts on the new terminal: OSC 52 sets the
    /// clipboard with no prompt, OSC 0/2 the title, OSC 8 plants links,
    /// and a query (DSR, DA, an OSC 52 read) has the terminal type its
    /// answer into the shell about to start. The history file is just a
    /// file in the state directory, so this runs on the way back in as well
    /// as on capture. macOS replays its saved scrollback as captured; this
    /// is stricter on purpose, at the cost of hyperlinks in old output.
    public static func replayable(
        _ history: String, maxLines: Int = persistedLineLimit, maxBytes: Int = persistedByteLimit
    ) -> String? {
        let reset = TerminalHistoryText.reset
        guard maxLines > 0, maxBytes > reset.utf8.count else { return nil }
        // A cheap first cut, so a huge entry is not scanned whole. What the
        // cut leaves of a sequence at its start is text, or dropped below.
        let window = maxBytes * 4
        let source = history.utf8.count > window ? utf8Tail(history.utf8[...], maxBytes: window) : history
        // Room for the reset below.
        var kept = bounded(inert(source), maxLines: maxLines, maxBytes: maxBytes - reset.utf8.count)
        guard !kept.isEmpty else { return nil }
        // An attribute left on — concealed text, a colour on itself — must
        // not reach the divider or the prompt.
        if kept.unicodeScalars.contains("\u{1b}"), !kept.hasSuffix(reset), !kept.hasSuffix("\u{1b}[m") {
            kept += reset
        }
        return kept
    }

    /// The last `maxBytes` bytes of `text`, starting on a whole character.
    private static func utf8Tail(_ text: Substring.UTF8View, maxBytes: Int) -> String {
        var tail = text.suffix(maxBytes)
        while let first = tail.first, first & 0xc0 == 0x80 {
            tail = tail.dropFirst()
        }
        return String(decoding: tail, as: UTF8.self)
    }

    /// `text` with every control character and escape sequence removed,
    /// complete or cut short, except newline, carriage return, tab and
    /// complete SGR sequences. Sequence boundaries follow ECMA-48 and the
    /// DEC parser (https://vt100.net/emu/dec_ansi_parser): a string
    /// sequence (OSC, DCS, SOS, PM, APC) runs to BEL or ST, or to the end
    /// when it has neither.
    static func inert(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            switch value {
            case 0x1b:
                if let end = sgrEnd(in: scalars, at: index) {
                    output.append(contentsOf: scalars[index..<end])
                    index = end
                } else {
                    index = escapeSequenceEnd(in: scalars, at: index)
                }
            // C1 DCS, SOS, OSC, PM and APC: string sequences.
            case 0x90, 0x98, 0x9d, 0x9e, 0x9f:
                index = stringSequenceEnd(in: scalars, from: index + 1)
            // C1 CSI. Dropped even as SGR: a replay needs only the 7-bit form.
            case 0x9b:
                index = controlSequenceEnd(in: scalars, from: index + 1)
            case 0x09, 0x0a, 0x0d:
                output.append(scalars[index])
                index += 1
            case 0x00...0x1f, 0x7f...0x9f:
                index += 1
            default:
                output.append(scalars[index])
                index += 1
            }
        }
        return String(output)
    }

    /// The end of the complete SGR sequence starting at the ESC at `index`,
    /// or nil when there is none: parameters (digits, `;` and `:` for
    /// sub-parameters) and then `m`, nothing else.
    private static func sgrEnd(in scalars: [Unicode.Scalar], at index: Int) -> Int? {
        guard index + 1 < scalars.count, scalars[index + 1] == "[" else { return nil }
        var cursor = index + 2
        while cursor < scalars.count, cursor - index - 2 <= maximumSGRParameterLength {
            switch scalars[cursor] {
            case "0"..."9", ";", ":":
                cursor += 1
            case "m":
                return cursor + 1
            default:
                return nil
            }
        }
        return nil
    }

    /// Where the escape sequence starting at the ESC at `index` ends. A lone
    /// ESC, or one before a character that cannot follow it, is dropped by
    /// itself and that character is left to the caller.
    private static func escapeSequenceEnd(in scalars: [Unicode.Scalar], at index: Int) -> Int {
        let next = index + 1
        guard next < scalars.count else { return next }
        switch scalars[next].value {
        case 0x5b: // [ CSI
            return controlSequenceEnd(in: scalars, from: next + 1)
        case 0x5d, 0x50, 0x58, 0x5e, 0x5f: // ] OSC, P DCS, X SOS, ^ PM, _ APC
            return stringSequenceEnd(in: scalars, from: next + 1)
        case 0x20...0x2f: // Intermediates, then a final: ESC ( B and the like.
            var cursor = next
            while cursor < scalars.count, (0x20...0x2f).contains(scalars[cursor].value) {
                cursor += 1
            }
            if cursor < scalars.count, (0x30...0x7e).contains(scalars[cursor].value) {
                cursor += 1
            }
            return cursor
        case 0x30...0x7e: // A two-character escape: ESC 7, ESC c, ESC =.
            return next + 1
        default:
            return next
        }
    }

    /// Where a control sequence whose parameters start at `start` ends:
    /// after its final byte, or where it was cut short.
    private static func controlSequenceEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int {
        var cursor = start
        while cursor < scalars.count, (0x20...0x3f).contains(scalars[cursor].value) {
            cursor += 1
        }
        if cursor < scalars.count, (0x40...0x7e).contains(scalars[cursor].value) {
            cursor += 1
        }
        return cursor
    }

    /// Where a string sequence whose payload starts at `start` ends: after
    /// BEL, ST (`ESC \` or C1), or at the next ESC, which begins a sequence
    /// of its own; at the end of the text when unterminated.
    private static func stringSequenceEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int {
        var cursor = start
        while cursor < scalars.count {
            switch scalars[cursor].value {
            case 0x07, 0x9c:
                return cursor + 1
            case 0x1b:
                let isST = cursor + 1 < scalars.count && scalars[cursor + 1] == "\\"
                return isST ? cursor + 2 : cursor
            default:
                cursor += 1
            }
        }
        return cursor
    }

    /// The last `maxLines` rows of `history`, then the last whole rows that
    /// fit in `maxBytes`; a single row longer than that keeps its tail.
    /// Rows are split at newlines only. `history` must already be inert:
    /// no SGR sequence spans a newline, so none is cut in two here, and a
    /// row's cut tail can begin only with text or a complete sequence.
    private static func bounded(_ history: String, maxLines: Int, maxBytes: Int) -> String {
        // Split as bytes: `\r\n` is one `Character`, so a `String` split on
        // "\n" would not see the row ends of a capture.
        let lines = history.utf8.split(separator: 0x0a, omittingEmptySubsequences: false).suffix(maxLines)
        var kept: [String] = []
        var bytes = 0
        for line in lines.reversed() {
            let size = line.count + (kept.isEmpty ? 0 : 1)
            guard bytes + size <= maxBytes else {
                if kept.isEmpty {
                    kept.append(utf8Tail(line, maxBytes: maxBytes))
                }
                break
            }
            kept.append(String(decoding: line, as: UTF8.self))
            bytes += size
        }
        return kept.reversed().joined(separator: "\n")
    }
}

/// The scrollback saved beside the session snapshot,
/// `AppPaths.terminalHistoryFile`: a JSON object from each pane snapshot's
/// `historyKey` to its text — the macOS file's format and name. Kept out of
/// the snapshot so the snapshot stays small.
///
/// Each save rewrites the whole file, so keys no snapshot names any more are
/// pruned; `WorkspaceStore` decides which keys that is. Each entry is bounded
/// to `TerminalHistorySerializer.persistedLineLimit` rows and
/// `persistedByteLimit` bytes when it is captured and again when it is
/// loaded — macOS bounds only the capture — and loading makes it inert
/// (`TerminalHistorySerializer.replayable`).
public nonisolated struct TerminalHistoryStore: Sendable {
    /// Larger files are not read at all: 30 terminals at the full entry
    /// size, which no real session comes near.
    public static let maximumFileSize = 64 * 1024 * 1024

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public init(paths: AppPaths) {
        self.init(fileURL: paths.terminalHistoryFile)
    }

    /// Writes `histories` with mode 0600 — saved scrollback is whatever was
    /// on screen, keys and tokens included. With nothing to keep the file is
    /// removed, so a later restore finds nothing rather than stale output;
    /// a symlinked file is emptied through the link instead, which keeps the
    /// link.
    public func save(_ histories: [String: String]) throws {
        if histories.isEmpty, !PrivateFile.isSymbolicLink(fileURL) {
            // `unlink`, not `removeItem`: something that is not a file here
            // — a directory — is refused, never deleted with its contents.
            guard unlink(fileURL.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try PrivateFile.write(try encoder.encode(histories), to: fileURL)
    }

    /// The saved histories, each made inert and bounded; empty when there
    /// is no file or it cannot be used. See `read()`, which tells the two
    /// apart.
    public func load() -> [String: String] {
        guard case .histories(let histories) = read() else { return [:] }
        return histories
    }

    /// What is at `fileURL`: nothing, the histories, or a file that exists
    /// but could not be used — larger than `maximumFileSize`, not a regular
    /// file, or not a JSON object of strings — which `WorkspaceStore` moves
    /// aside before anything saves over it.
    public enum ReadResult {
        case missing
        case histories([String: String])
        case unreadable(any Error)
    }

    /// Reads the file, each history made inert and bounded. macOS reads an
    /// unusable file as empty and the next save replaces it; this keeps it
    /// apart instead, as a partly damaged file may still hold scrollback
    /// worth recovering by hand.
    public func read() -> ReadResult {
        let data: Data
        do {
            data = try PrivateFile.readRegularFile(at: fileURL, maximumSize: Self.maximumFileSize)
        } catch let error as POSIXError where error.code == .ENOENT {
            return .missing
        } catch {
            return .unreadable(error)
        }
        do {
            let histories = try JSONDecoder().decode([String: String].self, from: data)
            return .histories(histories.compactMapValues { TerminalHistorySerializer.replayable($0) })
        } catch {
            return .unreadable(error)
        }
    }
}
