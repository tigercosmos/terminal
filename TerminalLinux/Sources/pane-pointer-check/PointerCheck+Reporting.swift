//
//  PointerCheck+Reporting.swift
//  TerminalLinux
//

import CheckSupport
import Foundation
import SurfacePointer

/// Mouse reports checked against what xterm's "Mouse Tracking" section of
/// ctlseqs specifies (https://invisible-island.net/xterm/ctlseqs/ctlseqs.html),
/// written out by hand here rather than through `MouseReport`, so the check
/// does not grade the encoder against itself.
extension PointerCheck {
    /// `CSI < Cb ; Cx ; Cy M|m`, one-based cell.
    func sgr(_ code: Int, line: Int, column: Int, release: Bool = false) -> [UInt8] {
        Array("\u{1b}[<\(code);\(column + 1);\(line + 1)\(release ? "m" : "M")".utf8)
    }

    /// `CSI M Cb Cx Cy`, each byte the value plus 32; a release is button 3.
    func legacy(_ code: Int, line: Int, column: Int) -> [UInt8] {
        [0x1b, 0x5b, 0x4d, UInt8(32 + code), UInt8(32 + column + 1), UInt8(32 + line + 1)]
    }

    /// Everything `reader.sh` has read since it started, from its hex.
    func received() -> [UInt8] {
        let all = lines
        guard let start = all.firstIndex(where: { $0.hasPrefix("RX<") }) else { return [] }
        var hex = all[start...].joined().dropFirst(3)
        if let end = hex.firstIndex(of: ">") { hex = hex[..<end] }
        let digits = Array(hex.filter(\.isHexDigit))
        return stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
    }

    /// Starts the reader with these modes, on a cleared screen.
    func startReader(_ modes: [Int]) async throws {
        run("clear; bash reader.sh \(modes.map(String.init).joined(separator: " "))")
        try await until("the reader to start") { [self] in
            lines.contains { $0.hasPrefix("RX<") }
                && PointerTerminalMode(rawValue: session.mode).contains(.mouseReporting)
        }
    }

    func stopReader() async throws {
        promptMark = prompts
        pane.commitText("\u{03}")
        try await untilPrompt()
        expect(
            !PointerTerminalMode(rawValue: session.mode).contains(.mouseReporting),
            "the reader turned tracking off again"
        )
    }

    /// Does `action`, then checks the program read exactly `expected` and
    /// nothing more — the quiet spell after is what catches an extra report.
    func expectReport(_ expected: [UInt8], _ label: String, _ action: () -> Void) async throws {
        let before = received().count
        action()
        if !expected.isEmpty {
            try await until("\(label): the program to read \(String.visible(expected))") { [self] in
                received().count >= before + expected.count
            }
        }
        await pause(milliseconds: 250)
        let got = Array(received().dropFirst(before))
        expect(got == expected, "\(label): the program read \(String.visible(got))"
               + (got == expected ? "" : ", expected \(String.visible(expected))"))
    }

    // MARK: - Steps

    func reportingClicks() async throws {
        try await startReader([1000, 1006])
        // A blank stretch below the reader's output, where no link can be.
        let line = geometry.rows - 4
        let column = 10
        move(line: line, column: column)
        let menusBefore = menus.count
        let pastesBefore = primaryPastes

        try await expectReport(
            sgr(0, line: line, column: column) + sgr(0, line: line, column: column, release: true),
            "left press and release"
        ) { input.click(1) }
        await clickGap()
        try await expectReport(
            sgr(1, line: line, column: column) + sgr(1, line: line, column: column, release: true),
            "middle press and release"
        ) { input.click(2) }
        await clickGap()
        try await expectReport(
            sgr(2, line: line, column: column) + sgr(2, line: line, column: column, release: true),
            "right press and release"
        ) { input.click(3) }
        expect(menus.count == menusBefore, "a right click reported to the program opens no menu")
        expect(primaryPastes == pastesBefore, "a middle click reported to the program pastes nothing")

        await clickGap()
        try await expectReport(
            sgr(16, line: line, column: column) + sgr(16, line: line, column: column, release: true),
            "Ctrl+left: Cb + 16"
        ) {
            input.key(Keysym.controlL, down: true)
            input.click(1)
            input.key(Keysym.controlL, down: false)
        }
        await clickGap()
        try await expectReport(
            sgr(8, line: line, column: column) + sgr(8, line: line, column: column, release: true),
            "Alt+left: Cb + 8"
        ) {
            input.key(Keysym.altL, down: true)
            input.click(1)
            input.key(Keysym.altL, down: false)
        }

        // xterm sends one report per detent; the controller sends one per
        // line a detent scrolls, as Alacritty does on Linux.
        let perNotch = Int(attachment.configuration.linesPerWheelNotch)
        try await expectReport(
            Array(repeating: sgr(64, line: line, column: column), count: 2 * perNotch).flatMap { $0 },
            "two wheel notches up: Cb 64, \(perNotch) reports a notch, no release"
        ) { input.click(4, count: 2) }
        try await expectReport(
            Array(repeating: sgr(65, line: line, column: column), count: perNotch).flatMap { $0 },
            "a wheel notch down: Cb 65, \(perNotch) reports"
        ) { input.click(5) }
        expect(session.displayOffset == 0, "a reported wheel leaves the view where it was")

        // Drags are not reported in click mode: press here, release there.
        await clickGap()
        try await expectReport(
            sgr(0, line: line, column: column) + sgr(0, line: line - 1, column: column + 4, release: true),
            "a drag in click mode: the press and the release, no motion"
        ) {
            input.button(1, down: true)
            move(line: line, column: column + 2)
            move(line: line - 1, column: column + 4)
            input.button(1, down: false)
        }

        // GTK 4.6 cancels a click when a second button goes down during it:
        // the second press never arrives, and the first button's release
        // comes as `unpaired-release`. The program must still see it.
        await clickGap()
        move(line: line, column: column)
        try await expectReport(
            sgr(0, line: line, column: column) + sgr(0, line: line, column: column, release: true),
            "left held while right clicks: the left press and its release, the right one lost to GTK"
        ) {
            input.button(1, down: true)
            input.click(3)
            input.button(1, down: false)
        }

        // Shift hands the pointer back to the user.
        await clickGap()
        session.clearSelection()
        try await expectReport([], "a Shift-drag is the user's, not the program's") {
            input.key(Keysym.shiftL, down: true)
            move(line: 0, column: 0, x: 0.25)
            input.button(1, down: true)
            move(line: 0, column: 2, x: 0.75)
            input.button(1, down: false)
            input.key(Keysym.shiftL, down: false)
        }
        expect(selection() == "RX<", "and selects text instead: \(String(reflecting: selection()))")
        session.clearSelection()
        try await stopReader()
    }

    func reportingDrag() async throws {
        try await startReader([1002, 1006])
        let line = geometry.rows - 4
        move(line: line, column: 10)
        await clickGap()
        let press = sgr(0, line: line, column: 10)
        let firstMotion = sgr(32, line: line, column: 13)
        let secondMotion = sgr(32, line: line - 2, column: 13)
        let release = sgr(0, line: line - 2, column: 13, release: true)
        let before = received().count
        // One step at a time: GDK merges motion events that arrive within one
        // frame, so two moves sent together would be reported as one.
        input.button(1, down: true)
        try await until("the press report") { [self] in received().count >= before + press.count }
        move(line: line, column: 13)
        try await until("the first motion report") { [self] in
            received().count >= before + press.count + firstMotion.count
        }
        move(line: line, column: 13, x: 0.8)
        await pause(milliseconds: 200)
        expect(
            received().count == before + press.count + firstMotion.count,
            "motion within the same cell is not reported again"
        )
        move(line: line - 2, column: 13)
        try await until("the second motion report") { [self] in
            received().count >= before + press.count + firstMotion.count + secondMotion.count
        }
        input.button(1, down: false)
        try await until("the release report") { [self] in received().last == UInt8(ascii: "m") }
        await pause(milliseconds: 250)
        let expected = press + firstMotion + secondMotion + release
        let got = Array(received().dropFirst(before))
        expect(got == expected, "press, motion with the button held (Cb 32) per cell crossed, release: "
               + String.visible(got) + (got == expected ? "" : ", expected \(String.visible(expected))"))

        let start = received().count
        // Motion with no button held is not reported in drag mode.
        move(line: line - 3, column: 20)
        await pause(milliseconds: 250)
        expect(received().count == start, "motion with no button held is not reported in drag mode")
        try await stopReader()
    }

    func reportingMotion() async throws {
        try await startReader([1003, 1006])
        let line = geometry.rows - 5
        move(line: line, column: 30)
        try await until("a hover report") { [self] in !received().isEmpty }
        let before = received().count
        try await expectReport(sgr(35, line: line, column: 34), "motion with no button: Cb 35") {
            move(line: line, column: 34)
        }
        try await expectReport([], "motion within the same cell is not reported again") {
            move(line: line, column: 34, x: 0.9)
        }
        expect(received().count == before + sgr(35, line: line, column: 34).count, "nothing else was sent")
        try await stopReader()
    }

    func reportingLegacy() async throws {
        try await startReader([1000])
        let line = geometry.rows - 4
        move(line: line, column: 10)
        await clickGap()
        try await expectReport(
            legacy(0, line: line, column: 10) + legacy(3, line: line, column: 10),
            "legacy encoding: press Cb 0, release as button 3, each byte + 32"
        ) { input.click(1) }
        await clickGap()
        try await expectReport(
            legacy(2 + 16, line: line, column: 10) + legacy(3 + 16, line: line, column: 10),
            "legacy Ctrl+right"
        ) {
            input.key(Keysym.controlL, down: true)
            input.click(3)
            input.key(Keysym.controlL, down: false)
        }
        try await stopReader()
    }
}
