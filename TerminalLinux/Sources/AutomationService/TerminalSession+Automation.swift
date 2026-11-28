//
//  TerminalSession+Automation.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`isShellAvailableForAutomation`,
//  `waitForAutomationShellLaunch`, `automationVisibleText`,
//  `automationRecentText`, `automationReadText`) at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

extension TerminalSession {
    /// Whether the shell sits at its prompt with nothing running: what
    /// `pane.run` needs before typing a command line into it.
    var isShellAvailableForAutomation: Bool {
        guard !hasExited, let shellPID, shellPID > 0 else { return false }
        return surface?.foregroundPID == shellPID && commandLifecycle.phase != .executing
    }

    /// A pane split a moment ago has no shell yet: the pane starts it on its
    /// first size allocation, a turn of the main loop or more later. Waits
    /// for that launch — and only that: a shell that is up but running a job
    /// is busy, and the caller says so at once.
    ///
    /// Bounded well inside the command's five-second socket timeout, so a
    /// pane that never starts still gets an answer.
    func waitForAutomationShellLaunch() async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !hasExited, shellPID == nil || surface?.foregroundPID == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The viewport as plain text, bounded. Reading never marks anything
    /// seen.
    func automationVisibleText(maxLines: Int, maxColumns: Int) -> String {
        let boundedLines = min(max(maxLines, 1), 500)
        let boundedColumns = min(max(maxColumns, 1), 2_000)
        guard let text = surface?.readVisibleText(maxLines: boundedLines, maxColumns: boundedColumns) else {
            return ""
        }
        var lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0.prefix(boundedColumns)) }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        return lines.suffix(boundedLines).joined(separator: "\n")
    }

    /// The newest lines of screen and scrollback as plain text — what
    /// `pane.read` answers. macOS reads the tail of the backend's screen
    /// export file; the Linux surface hands the same VT stream back as a
    /// string (`exportScrollback`), so the tail is cut here instead, at the
    /// same 128 KiB, before TerminalCore's preview turns it into text.
    ///
    /// The export is asked for its newest lines only (`exportRecentLines`),
    /// more of them than wanted — the screen's empty rows below the prompt
    /// are lines too, and the preview drops them only after the cut — and
    /// for more again, as long as fewer would not decide the answer: the
    /// text is the one the whole export's last 128 KiB give, byte for byte.
    func automationRecentText(maxLines: Int, maxColumns: Int) -> String {
        let boundedLines = min(max(maxLines, 1), 500)
        let boundedColumns = min(max(maxColumns, 1), 2_000)
        let byteLimit = 128 * 1024
        if let capture = recentCapture(lines: boundedLines, byteLimit: byteLimit) {
            let utf8 = capture.utf8
            let startedMidStream = utf8.count > byteLimit
            let tail = startedMidStream
                ? String(decoding: utf8.suffix(byteLimit), as: UTF8.self) : capture
            if let text = TerminalHistoryText.preview(
                from: tail, maxLines: boundedLines, maxColumns: boundedColumns,
                startedMidStream: startedMidStream
            ) {
                return text
            }
        }
        return automationVisibleText(maxLines: boundedLines, maxColumns: boundedColumns)
    }

    /// The end of the export that decides `pane.read`'s preview as the
    /// whole export would. A tail of whole rows is enough when it is longer
    /// than the 128 KiB the preview reads (that read is then its last
    /// 128 KiB), when it is the whole export (fewer pieces than asked for,
    /// or no longer than the last ask), or when, its first line aside — the
    /// whole export's cut may start inside or just before it — it still has
    /// `lines` lines above the trailing blank ones the preview drops. Each
    /// further ask is four times the last; nil without a terminal.
    private func recentCapture(lines: Int, byteLimit: Int) -> String? {
        var count = lines + 1_000
        var previousBytes = -1
        while let tail = surface?.exportRecentLines(count) {
            let bytes = tail.utf8.count
            let pieces = tail.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
            if bytes > byteLimit || pieces < count || bytes <= previousBytes
                || Self.decidesPreview(tail, lines: lines) {
                return tail
            }
            previousBytes = bytes
            count = count > Int.max / 4 ? Int.max : count * 4
        }
        return nil
    }

    /// Whether `tail`'s lines after its first, trailing blank ones dropped
    /// as `TerminalHistoryText.preview` drops them, number `lines` or more.
    private static func decidesPreview(_ tail: String, lines: Int) -> Bool {
        var rows = tail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .dropFirst()
        while let last = rows.last,
              TerminalHistoryText.visibleText(in: String(last)).trimmingCharacters(in: .whitespaces).isEmpty {
            rows.removeLast()
        }
        return rows.count >= lines
    }

    /// What `pane.read` returns. macOS pages back through an idle agent's
    /// alternate screen with wheel events when it has no host scrollback;
    /// the Linux surface cannot send those, so every read is the passive
    /// recent text — what macOS also returns for a pane with no agent, and
    /// for an agent whose screen does not scroll.
    func automationReadText(maxLines: Int, maxColumns: Int) -> String {
        automationRecentText(maxLines: maxLines, maxColumns: maxColumns)
    }
}
