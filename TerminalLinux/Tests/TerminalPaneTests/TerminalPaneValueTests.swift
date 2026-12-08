//
//  TerminalPaneValueTests.swift
//  TerminalLinux
//

import AlacrittyHost
import CTerminalAlacritty
import Foundation
import SurfaceKeys
import Testing

@testable import TerminalPane

/// OSC 7's host check, the shortcut table, the layout fallback, the scroll
/// position and the default palettes: the pane's decisions that need no GTK.
struct TerminalPaneValueTests {
    // MARK: - OSC 7

    private let names: Set<String> = ["box.example.com", "localhost"]

    @Test func bareAndLocalhostPathsAreLocal() {
        #expect(TerminalWorkingDirectory.parse("/home/me", localHostNames: names)
            == TerminalWorkingDirectory(path: "/home/me", host: nil, isLocal: true))
        #expect(TerminalWorkingDirectory.parse("localhost\0/tmp", localHostNames: names)?.isLocal == true)
        #expect(TerminalWorkingDirectory.parse("\0/tmp", localHostNames: names)?.isLocal == true)
    }

    @Test func thisMachinesNamesMatchShortOrQualifiedAndIgnoringCase() {
        for host in ["box.example.com", "BOX", "box", "Box.Example.Com"] {
            #expect(TerminalWorkingDirectory.parse("\(host)\0/srv", localHostNames: names)?.isLocal == true, "\(host)")
        }
        #expect(TerminalWorkingDirectory.isLocal(host: "box.example.com", localHostNames: ["box"]))
    }

    /// The case the header warns about: a path from another machine must not
    /// be taken for one here, even when it names a directory that exists.
    @Test func anotherMachinesPathIsNotLocal() {
        let remote = TerminalWorkingDirectory.parse("build-server\0/tmp", localHostNames: names)
        #expect(remote == TerminalWorkingDirectory(path: "/tmp", host: "build-server", isLocal: false))
        // Same short name, different domain: not this machine.
        #expect(TerminalWorkingDirectory.parse("box.other.org\0/tmp", localHostNames: names)?.isLocal == false)
    }

    /// Outside ssh a foreign name is this machine renamed under the shell, as
    /// macOS decides; inside it no name is this machine, as the far end
    /// chooses it.
    @Test func resolveBelievesAnotherHostOnlyInsideSSH() {
        #expect(TerminalWorkingDirectory.resolve("build-server\0/tmp", localHostNames: names, insideSSH: false)
            == TerminalWorkingDirectory(path: "/tmp", host: "build-server", isLocal: true))
        #expect(TerminalWorkingDirectory.resolve("build-server\0/tmp", localHostNames: names, insideSSH: true)
            == TerminalWorkingDirectory(path: "/tmp", host: "build-server", isLocal: false))
        // The far end may share this machine's name, or call itself
        // localhost: no name is evidence it is this machine. A hostile
        // server claiming this machine's full name must not have its path
        // opened here — not even ssh back to this machine is believed.
        for host in ["box", "BOX", "localhost", "box.other.org", "box.example.com", "Box.Example.Com"] {
            #expect(TerminalWorkingDirectory.resolve("\(host)\0/srv", localHostNames: names, insideSSH: true)?.isLocal
                == false, "\(host)")
        }
        #expect(TerminalWorkingDirectory.resolve("box.example.com\0/srv", localHostNames: names, insideSSH: true)
            == TerminalWorkingDirectory(path: "/srv", host: "box.example.com", isLocal: false))
        // No host to check: the shell's own outside ssh; inside it, from the
        // far end and ignored — stricter than macOS, which takes it as local.
        #expect(TerminalWorkingDirectory.resolve("/srv", localHostNames: names, insideSSH: false)?.isLocal == true)
        #expect(TerminalWorkingDirectory.resolve("\0/srv", localHostNames: names, insideSSH: false)?.isLocal == true)
        #expect(TerminalWorkingDirectory.resolve("/srv", localHostNames: names, insideSSH: true) == nil)
        #expect(TerminalWorkingDirectory.resolve("\0/srv", localHostNames: names, insideSSH: true) == nil)
        // Never local without an absolute path.
        #expect(TerminalWorkingDirectory.resolve("elsewhere\0srv", localHostNames: names, insideSSH: false)?.isLocal
            == false)
        #expect(TerminalWorkingDirectory.resolve("", localHostNames: names, insideSSH: false) == nil)
    }

    /// The shell's prompt report read after ssh took the terminal: this
    /// machine's name and the shell's own directory. Anything else is the
    /// far end's.
    @Test func theShellsOwnReportIsThisMachineAndTheShellsDirectory() {
        let late = TerminalWorkingDirectory.resolve("box\0/home/me", localHostNames: names, insideSSH: true)
        #expect(late?.isShellsOwn(shellDirectory: "/home/me", localHostNames: names) == true)
        #expect(late?.isShellsOwn(shellDirectory: "/home/me/src", localHostNames: names) == false)
        #expect(late?.isShellsOwn(shellDirectory: nil, localHostNames: names) == false)
        let far = TerminalWorkingDirectory.resolve("build-server\0/home/me", localHostNames: names, insideSSH: true)
        #expect(far?.isShellsOwn(shellDirectory: "/home/me", localHostNames: names) == false)
        let hostless = TerminalWorkingDirectory.resolve("/home/me", localHostNames: names, insideSSH: false)
        #expect(hostless?.isShellsOwn(shellDirectory: "/home/me", localHostNames: names) == false)
    }

    @Test func emptyAndRelativePathsAreRejectedOrNotLocal() {
        #expect(TerminalWorkingDirectory.parse("", localHostNames: names) == nil)
        #expect(TerminalWorkingDirectory.parse("box\0", localHostNames: names) == nil)
        #expect(TerminalWorkingDirectory.parse("relative/path", localHostNames: names)?.isLocal == false)
    }

    @Test func currentHostNamesIncludeTheKernelsName() {
        var buffer = [CChar](repeating: 0, count: 256)
        gethostname(&buffer, buffer.count - 1)
        let names = TerminalWorkingDirectory.currentHostNames()
        #expect(names.contains("localhost"))
        #expect(names.contains(String(cString: buffer)))
    }

    // MARK: - Shortcuts

    private func press(_ keyval: UInt32, _ state: UInt32) -> TerminalKeyPress {
        // With NumLock, as every key event on X11 carries it.
        GDKKeyTranslation.translate(
            keyval: keyval, state: state | GDKKeyTranslation.ModifierBit.numLock,
            unicode: keyval < 0x100 ? keyval : 0
        )
    }

    private func matchingDefault(_ press: TerminalKeyPress) -> Int? {
        TerminalPaneShortcut.defaults.firstIndex { $0.trigger.matches(press) }
    }

    /// The Mac view's ⌘PageUp, ⌘PageDown, ⌘Home, ⌘End, ⌘C, ⌘V and ⌘A, with
    /// Alt for ⌘, and the Linux terminals' Ctrl+Shift+C and V beside them.
    @Test func defaultShortcutsAreExactlyTheNine() {
        let alt = GDKKeyTranslation.ModifierBit.alt
        typealias Keysym = GDKKeyTranslation.Keysym
        #expect(TerminalPaneShortcut.defaults.count == 9)
        #expect(matchingDefault(press(Keysym.pageUp, alt)) == 0)
        #expect(matchingDefault(press(Keysym.pageDown, alt)) == 1)
        #expect(matchingDefault(press(Keysym.home, alt)) == 2)
        #expect(matchingDefault(press(Keysym.end, alt)) == 3)
        #expect(matchingDefault(press(0x63, alt)) == 4) // c
        #expect(matchingDefault(press(0x43, alt)) == 4) // C, CapsLock
        #expect(matchingDefault(press(0x76, alt)) == 5) // v
        #expect(matchingDefault(press(0x61, alt)) == 6) // a, Select All
        let controlShift = GDKKeyTranslation.ModifierBit.control | GDKKeyTranslation.ModifierBit.shift
        #expect(matchingDefault(press(0x43, controlShift)) == 7) // Ctrl+Shift+C
        #expect(matchingDefault(press(0x63, controlShift)) == 7) // with CapsLock
        #expect(matchingDefault(press(0x56, controlShift)) == 8) // Ctrl+Shift+V
        // Shift+Alt+A is the app's Next Agent, not the pane's Select All.
        #expect(matchingDefault(press(0x41, alt | GDKKeyTranslation.ModifierBit.shift)) == nil)
    }

    @Test func keysTheProgramNeedsAreNotShortcuts() {
        let shift = GDKKeyTranslation.ModifierBit.shift
        let control = GDKKeyTranslation.ModifierBit.control
        typealias Keysym = GDKKeyTranslation.Keysym
        // Plain and Shift+PageUp and Home belong to the program; Ctrl+C is
        // ^C, and Ctrl+Shift+A, no shortcut of the pane's, is not Select All.
        #expect(matchingDefault(press(Keysym.pageUp, 0)) == nil)
        #expect(matchingDefault(press(Keysym.pageUp, shift)) == nil)
        #expect(matchingDefault(press(Keysym.home, 0)) == nil)
        #expect(matchingDefault(press(0x63, control)) == nil)
        #expect(matchingDefault(press(0x76, control)) == nil)
        #expect(matchingDefault(press(0x41, control | shift)) == nil)
        // Alt+Shift+PageUp is not Alt+PageUp: modifiers match exactly.
        #expect(matchingDefault(press(Keysym.pageUp, GDKKeyTranslation.ModifierBit.alt | shift)) == nil)
    }

    // MARK: - Keyboard layout fallback

    @Test func controlOnACyrillicLayoutFallsBackToTheLatinLetter() {
        // The C key on a us+ru layout: group 0 Latin, group 1 Cyrillic.
        let mappings: [KeyboardLayoutFallback.Mapping] = [
            .init(group: 1, level: 0, unicode: 0x0441), // с
            .init(group: 1, level: 1, unicode: 0x0421), // С
            .init(group: 0, level: 0, unicode: 0x63),   // c
            .init(group: 0, level: 1, unicode: 0x43),   // C
        ]
        #expect(KeyboardLayoutFallback.asciiCharacter(in: mappings, shifted: false) == 0x63)
        #expect(KeyboardLayoutFallback.asciiCharacter(in: mappings, shifted: true) == 0x43)
        #expect(KeyboardLayoutFallback.asciiCharacter(in: [.init(group: 0, level: 0, unicode: 0x0441)], shifted: false) == 0)
        // The end-to-end effect: Ctrl+С types ^C.
        let translated = GDKKeyTranslation.translate(
            keyval: 0x6d3, state: GDKKeyTranslation.ModifierBit.control, unicode: 0x0441,
            asciiFallback: KeyboardLayoutFallback.asciiCharacter(in: mappings, shifted: false)
        )
        #expect(TerminalKeyEncoder.bytes(for: translated.key!, modifiers: translated.modifiers, mode: []) == [0x03])
    }

    // MARK: - Scroll position

    @Test func scrollPositionCountsFromTheOldestRow() {
        #expect(TerminalPaneScrollPosition(totalLines: 124, screenLines: 24, displayOffset: 0)
            == TerminalPaneScrollPosition(totalRows: 124, viewportRows: 24, topRow: 100))
        #expect(TerminalPaneScrollPosition(totalLines: 124, screenLines: 24, displayOffset: 100).topRow == 0)
        // Never past the oldest row, and an alternate screen has no history.
        #expect(TerminalPaneScrollPosition(totalLines: 124, screenLines: 24, displayOffset: 500).topRow == 0)
        #expect(TerminalPaneScrollPosition(totalLines: 24, screenLines: 24, displayOffset: 0).topRow == 0)
    }

    // MARK: - Palette

    @Test func defaultPalettesAreTheGitHubThemesOverXterm() {
        let dark = TerminalPalette.dark
        #expect(dark.background == 0x0d1117 && dark.foreground == 0xe6edf3 && dark.cursor == 0x2f81f7)
        #expect(TerminalPalette.color(1, in: dark) == 0xff7b72)
        #expect(TerminalPalette.color(4, in: dark) == 0x58a6ff)
        let light = TerminalPalette.light
        #expect(light.background == 0xffffff && light.foreground == 0x1f2328)
        #expect(TerminalPalette.color(1, in: light) == 0xcf222e)
        // Beyond the sixteen, xterm's cube and ramp, as the macOS theme fills them.
        for palette in [dark, light] {
            #expect(TerminalPalette.color(196, in: palette) == 0xff0000)
            #expect(TerminalPalette.color(46, in: palette) == 0x00ff00)
            #expect(TerminalPalette.color(232, in: palette) == 0x080808)
        }
        #expect(TerminalPalette.palette(dark: true).background == dark.background)
        #expect(TerminalPalette.palette(dark: false).background == light.background)
    }

    // MARK: - OSC 22

    @Test func pointerShapesAreTheCSSKeywordsGTKKnows() {
        #expect(TerminalPane.pointerShapeNames.contains("pointer"))
        #expect(TerminalPane.pointerShapeNames.contains("text"))
        #expect(!TerminalPane.pointerShapeNames.contains("hand"))
        #expect(!TerminalPane.pointerShapeNames.contains(""))
    }
}
