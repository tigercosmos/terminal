//
//  ShellCheck+Themes.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import ShellSessions
import ShellSettings
import TerminalCore
import TerminalPane
import WorkspaceModel

/// The colour themes, end to end: a theme chosen in the settings reaches a
/// running pane's pixels and the window's own colours, in both appearances;
/// a relaunch draws it again; and `terminal +themes` previews across the
/// app and restores the saved theme however it ends.
extension ShellCheck {
    /// The pairs drawn and shot, each in both appearances: four dark and
    /// four light catalog themes, among them the four whose accent is
    /// adjusted to stay legible, then the Defaults.
    static let themePairs: [(dark: String, light: String)] = [
        ("Dracula", "Catppuccin Latte"),
        ("Nord", "Gruvbox Light"),
        ("Material Dark", "Everforest Light Med"),
        ("TokyoNight", "Nord Light"),
        (ThemeNames.defaultDark, ThemeNames.defaultLight),
    ]

    /// What the relaunch must draw, left chosen by `colourThemes`.
    static let relaunchThemes = (dark: "Kanagawa Wave", light: "Dayfox")

    // XK keysyms the picker is driven with.
    private static let keyDown: UInt = 0xff54
    private static let keyEscape: UInt = 0xff1b
    private static let keyReturn: UInt = 0xff0d

    func colourThemes() async throws {
        let shell = try unwrap(shell, "the shell")
        let session = try await themeSession()
        let surface = try unwrap(surface(session), "its surface")
        try await printThemeCells(in: session)
        let original = shell.settings.theme

        for (index, pair) in Self.themePairs.enumerated() {
            shell.settings.themeDark = pair.dark
            shell.settings.themeLight = pair.light
            for dark in [true, false] {
                shell.settings.theme = dark ? .dark : .light
                try await expectThemeDrawn(dark ? pair.dark : pair.light, dark: dark, in: surface)
            }
            // The first pair with the settings window open beside it, its
            // pickers and miniatures showing the pair.
            if index == 0 {
                activate("settings")
                try await until("the settings window") { SettingsWindow.current != nil }
                if let input, let settings = SettingsWindow.current, let xid = xid(of: terminal_gtk_window(settings.window)) {
                    input.moveWindow(xid, toX: Int(gtk_widget_get_width(window.widget)) + 20, y: 0)
                }
            }
            try await shoot("theme-\(Self.slug(pair.dark))-\(Self.slug(pair.light))")
            if index == 0 {
                SettingsWindow.current?.close()
                try await until("the settings window to close") { SettingsWindow.current == nil }
                try await placeAndFocusWindow()
            }
        }

        try await themePicker(session: session, surface: surface)

        // Left chosen for the relaunch, which must draw them again.
        shell.settings.themeDark = Self.relaunchThemes.dark
        shell.settings.themeLight = Self.relaunchThemes.light
        shell.settings.theme = original
        try await until("the theme setting to come back") { shell.settings.theme == original }
    }

    /// After the relaunch: the file's choice, drawn, then the Defaults again
    /// for the steps after.
    func colourThemesAfterRelaunch() async throws {
        let shell = try unwrap(shell, "the relaunched shell")
        expect(
            shell.settings.themeDark == Self.relaunchThemes.dark && shell.settings.themeLight == Self.relaunchThemes.light,
            "the relaunch reads the chosen themes back (\(shell.settings.themeDark), \(shell.settings.themeLight))"
        )
        let session = try await themeSession()
        let surface = try unwrap(surface(session), "its surface")
        try await printThemeCells(in: session)
        let original = shell.settings.theme
        shell.settings.theme = .dark
        try await expectThemeDrawn(Self.relaunchThemes.dark, dark: true, in: surface)
        shell.settings.theme = .light
        try await expectThemeDrawn(Self.relaunchThemes.light, dark: false, in: surface)
        shell.settings.theme = original
        shell.settings.themeDark = ThemeNames.defaultDark
        shell.settings.themeLight = ThemeNames.defaultLight
    }

    // MARK: - terminal +themes

    private func themePicker(session: TerminalSession, surface: TerminalSurface) async throws {
        let shell = try unwrap(shell, "the shell")
        let project = try unwrap(workspace.selectedProject, "the project")
        let tab = try unwrap(project.selectedTab, "the tab")
        shell.settings.theme = .dark
        shell.settings.themeDark = "Nord"
        shell.settings.themeLight = "GitHub"
        try await expectThemeDrawn("Nord", dark: true, in: surface)
        let file = try String(contentsOf: paths.settingsFile, encoding: .utf8)
        try await untilGTKFocus(on: tab)

        // Arrows preview; Tab switches to the light list, forcing the light
        // appearance; Esc restores.
        surface.sendText("terminal +themes --dark; echo PICKER-$?\n")
        try await until("the picker's first preview", timeout: 8) {
            shell.appearance.preview == ThemePreview(name: "Nord", dark: true)
        }
        try await until("the list") { [self] in text(session).contains("Terminal +themes") }
        input?.tap(Self.keyDown)
        try await expectThemeDrawn("Nvim Dark", dark: true, in: surface, previewed: true)
        expect(shell.settings.themeDark == "Nord", "a preview leaves the setting alone")
        try await shoot("themes-picker-nvim-dark", focus: false, bothThemes: false)
        surface.sendText("\t")
        try await expectThemeDrawn("GitHub", dark: false, in: surface, previewed: true)
        try await shoot("themes-picker-github-light", focus: false, bothThemes: false)
        expect(shell.settings.theme == .dark, "previewing a light theme forces light without changing Theme")
        input?.tap(Self.keyEscape)
        try await until("the cancel") { [self] in shell.appearance.preview == nil && text(session).contains("PICKER-0") }
        try await expectThemeDrawn("Nord", dark: true, in: surface)
        expect(
            (try? String(contentsOf: paths.settingsFile, encoding: .utf8)) == file,
            "Esc restores the saved theme and appearance, and the settings file was never written"
        )

        // Killed mid-preview: the app restores on its own.
        surface.sendText("terminal +themes --dark\n")
        try await until("the second picker", timeout: 8) { shell.appearance.preview != nil }
        input?.tap(Self.keyDown)
        try await until("its preview") { shell.appearance.preview?.name == "Nvim Dark" }
        let owner = try unwrap(shell.automation?.router.themePreviews.ownerPID, "the preview's process")
        // The `terminal` this step typed into its own pane: a child of that
        // pane's shell, signalled while it still is that process.
        let ownersParent = processParentPID(pid: owner)
        expect(ownersParent == session.shellPID, "the preview's process is the pane's `terminal`")
        if ownersParent == session.shellPID { StartedProcess(pid: owner).send(SIGKILL) }
        try await until("the restore after SIGKILL", timeout: 3) { shell.appearance.preview == nil }
        expect(true, "a picker killed mid-preview leaves the saved theme showing")
        // The killed picker left raw mode and the alternate screen behind.
        surface.sendText("stty sane; printf '\\033[?1049l\\033[?25h'\n")
        try await printThemeCells(in: session)
        try await expectThemeDrawn("Nord", dark: true, in: surface)

        // Its pane closed mid-preview: the same.
        activate("split-right")
        try await until("the split") { tab.allPanes.count == 2 }
        let pickerSession = try unwrap(tab.focusedPane.flatMap { pane -> TerminalSession? in
            guard case .session(let candidate) = pane.content, candidate.id != session.id else { return nil }
            return candidate
        }, "the new pane's terminal")
        let pickerSurface = try unwrap(self.surface(pickerSession), "its surface")
        try await untilPrompt(pickerSession)
        pickerSurface.sendText("terminal +themes --light\n")
        try await until("the picker in the new pane", timeout: 8) {
            shell.appearance.preview == ThemePreview(name: "GitHub", dark: false)
        }
        activate("close-pane")
        try await until("the pane to close") { tab.allPanes.count == 1 }
        try await until("the restore after the pane closed", timeout: 3) { shell.appearance.preview == nil }
        try await expectThemeDrawn("Nord", dark: true, in: surface)
        expect(true, "a picker whose pane closes mid-preview leaves the saved theme showing")

        // Return saves.
        try await untilGTKFocus(on: tab)
        surface.sendText("terminal +themes --dark; echo SAVED-$?\n")
        try await until("the third picker", timeout: 8) { shell.appearance.preview != nil }
        input?.tap(Self.keyDown)
        try await until("its preview") { shell.appearance.preview?.name == "Nvim Dark" }
        input?.tap(Self.keyReturn)
        try await until("the save") { [self] in shell.appearance.preview == nil && text(session).contains("SAVED-0") }
        expect(
            shell.settings.themeDark == "Nvim Dark"
                && ((try? String(contentsOf: paths.settingsFile, encoding: .utf8)) ?? "").contains("theme-dark = \"Nvim Dark\""),
            "Return saves the previewed theme to the settings file"
        )
        // Joined: the pane is narrow, and the line wraps.
        let shown = text(session).replacingOccurrences(of: "\n", with: "")
        expect(shown.contains("Saved Nvim Dark as Terminal's Dark theme."), "and says so")
        try await expectThemeDrawn("Nvim Dark", dark: true, in: surface)
    }

    /// The focused terminal at a prompt. A step before may have failed with
    /// a program still running in it: interrupted, and if that is not
    /// enough, a project of this step's own instead.
    private func themeSession() async throws -> TerminalSession {
        let session = try unwrap(workspace.focusedSession, "a focused terminal")
        do {
            try await untilPrompt(session, "a prompt", timeout: 3)
            return session
        } catch {
            surface(session)?.sendText("\u{03}")
        }
        do {
            try await untilPrompt(session, "a prompt after Ctrl+C", timeout: 3)
            return session
        } catch {
            activate("new-project")
            try await until("a project of its own") { [self] in workspace.focusedSession.map { $0 !== session } ?? false }
            let fresh = try unwrap(workspace.focusedSession, "the new project's terminal")
            try await untilPrompt(fresh)
            return fresh
        }
    }

    // MARK: - Pixels

    /// Two cells in ANSI red and green, which every theme defines, on a
    /// cleared screen.
    private func printThemeCells(in session: TerminalSession) async throws {
        try await untilPrompt(session)
        try await run(
            "clear; printf '\\033[41m    \\033[42m    \\033[0m THEME-CELLS\\n'", in: session, expecting: "THEME-CELLS"
        )
    }

    /// Waits for `name` to be what the pane and the window draw, then checks
    /// a frame of the pane — its background, the red and the green cell —
    /// and the sidebar on screen against the theme's own values.
    private func expectThemeDrawn(
        _ name: String, dark: Bool, in surface: TerminalSurface, previewed: Bool = false
    ) async throws {
        let shell = try unwrap(shell, "the shell")
        let expected = ThemeCatalog.palette(named: name, dark: dark)
        try await until("\(name) to reach the pane") {
            shell.appearance.isDark == dark && surface.pane.palette.background == expected.background
                && surface.pane.palette.foreground == expected.foreground
        }
        // A frame drawn after the change, not one already on its way.
        await settle(0.2)
        let capture = await withCheckedContinuation { continuation in
            surface.pane.captureNextFrame { continuation.resume(returning: $0) }
        }
        let grid = try unwrap(capture.grid, "the frame's grid")
        let red = TerminalPalette.color(1, in: expected)
        let green = TerminalPalette.color(2, in: expected)
        func centre(line: Int, column: Int) -> UInt32? {
            let rect = capture.pixelRect(line: line, column: column)
            return capture.pixel(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
        }
        func cell(_ color: UInt32) -> (line: Int, column: Int)? {
            for line in 0..<grid.rows {
                for column in 0..<grid.columns where grid[line, column].background == color {
                    return (line, column)
                }
            }
            return nil
        }
        let background = centre(line: grid.rows - 1, column: grid.columns - 1)
        let redPixel = cell(red).flatMap { centre(line: $0.line, column: $0.column) }
        let greenPixel = cell(green).flatMap { centre(line: $0.line, column: $0.column) }
        let what = previewed ? "previewing \(name)" : name
        expect(
            background.map { Self.close($0, expected.background) } == true,
            "\(what): the pane's background pixel is the theme's \(Self.hex(expected.background)) (\(background.map(Self.hex) ?? "none"))"
        )
        // The picker has the screen while it previews: no ANSI cells on it.
        if !previewed {
            expect(
                redPixel.map { Self.close($0, red) } == true && greenPixel.map { Self.close($0, green) } == true,
                "\(what): its red and green cells draw the theme's \(Self.hex(red)) and \(Self.hex(green)) (\(redPixel.map(Self.hex) ?? "none"), \(greenPixel.map(Self.hex) ?? "none"))"
            )
        }

        // The window's colours follow: the sidebar, on screen.
        let sidebar = shell.appearance.themeColors.sidebarBackground
        guard let screen, let point = rootPoint(window.sidebarBox, 4, Double(gtk_widget_get_height(window.sidebarBox)) - 4)
        else { return }
        let wanted = UInt32(sidebar.dropFirst(), radix: 16) ?? 0
        await settle(0.3)
        let shown = screen.pixel(x: point.x, y: point.y).map { UInt32($0.red) << 16 | UInt32($0.green) << 8 | UInt32($0.blue) }
        expect(
            shown.map { Self.close($0, wanted) } == true,
            "\(what): the sidebar is the theme's \(sidebar) (\(shown.map(Self.hex) ?? "none"))"
        )
    }

    private static func close(_ lhs: UInt32, _ rhs: UInt32) -> Bool {
        [16, 8, 0].allSatisfy { abs(Int((lhs >> $0) & 0xff) - Int((rhs >> $0) & 0xff)) <= 3 }
    }

    private static func hex(_ value: UInt32) -> String {
        String(format: "#%06x", value)
    }

    private static func slug(_ name: String) -> String {
        name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
    }
}
