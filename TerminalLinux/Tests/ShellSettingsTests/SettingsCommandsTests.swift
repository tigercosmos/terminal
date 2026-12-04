//
//  SettingsCommandsTests.swift
//  TerminalLinux
//

import Foundation
import Testing
import WorkspaceModel

@testable import ShellSettings

/// The zoom and Settings commands, run through the command table as a key
/// or the palette would run them. No display: zoom only changes settings.
@Suite(.serialized)
struct SettingsCommandsTests {
    @Test func zoomStepsTheTerminalFontAndLandsInTheFile() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        let workspace = Workspace()
        for id in [CommandID.zoomIn, .zoomOut, .zoomReset, .settings] {
            #expect(Command.named(id)?.isEnabled(in: workspace) == false)
        }
        SettingsCommands.install(on: workspace, settings: settings, parent: { nil })
        for id in [CommandID.zoomIn, .zoomOut, .settings] {
            #expect(Command.named(id)?.isEnabled(in: workspace) == true)
        }
        // Nothing to reset at the default size: the command is off, and its
        // key goes to the terminal.
        #expect(Command.named(.zoomReset)?.isEnabled(in: workspace) == false)

        Command.named(.zoomIn)?.run(in: workspace)
        Command.named(.zoomIn)?.run(in: workspace)
        #expect(settings.fontSize == 15)
        #expect(Command.named(.zoomReset)?.isEnabled(in: workspace) == true)
        let file1 = try temporary.fileText()
        #expect(file1.contains("font-size = 15\n"))
        Command.named(.zoomOut)?.run(in: workspace)
        #expect(settings.fontSize == 14)
        Command.named(.zoomReset)?.run(in: workspace)
        #expect(settings.fontSize == 13)
        let file2 = try temporary.fileText()
        #expect(file2 == "font-size = 13\n")

        // Clamped at the model's bounds, as on macOS.
        for _ in 0..<40 { Command.named(.zoomIn)?.run(in: workspace) }
        #expect(settings.fontSize == AppSettings.fontSizeRange.upperBound)
        // At a bound the command that would cross it is off, so its key
        // (Alt+minus is readline's negative argument) reaches the terminal
        // instead.
        #expect(Command.named(.zoomIn)?.isEnabled(in: workspace) == false)
        #expect(Command.named(.zoomOut)?.isEnabled(in: workspace) == true)
        for _ in 0..<40 { Command.named(.zoomOut)?.run(in: workspace) }
        #expect(settings.fontSize == AppSettings.fontSizeRange.lowerBound)
        #expect(Command.named(.zoomOut)?.isEnabled(in: workspace) == false)
        #expect(Command.named(.zoomIn)?.isEnabled(in: workspace) == true)
        #expect(settings.sidebarFontSize == AppSettings.defaultSidebarFontSize)
    }

    @Test func zoomAfterAClickInTheInterfaceStepsTheSidebarFont() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        let workspace = Workspace()
        var target = ZoomTarget.interface
        SettingsCommands.install(on: workspace, settings: settings, parent: { nil }, zoomTarget: { target })

        Command.named(.zoomIn)?.run(in: workspace)
        #expect(settings.sidebarFontSize == 14)
        #expect(settings.fontSize == 13)
        let file3 = try temporary.fileText()
        #expect(file3.contains("sidebar.font-size = 14\n"))
        Command.named(.zoomReset)?.run(in: workspace)
        #expect(settings.sidebarFontSize == 13)

        target = .terminalFont
        Command.named(.zoomOut)?.run(in: workspace)
        #expect(settings.fontSize == 12)
        #expect(settings.sidebarFontSize == 13)
    }
}
