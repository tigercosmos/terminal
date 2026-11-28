//
//  AppResources.swift
//  TerminalLinux
//

import Foundation
import PaneGlyphs
import TerminalResources

/// The app's side of `AppResources` (in `TerminalResources`, where the
/// `terminal` command can reach it too): what startup does with the files it
/// finds. The catalogs need nothing here — `AppLocalization` reads them on
/// its first lookup — and the desktop entry asks for the icon set itself.
extension AppResources {
    /// Registers the bundled faces with fontconfig, for this process only.
    ///
    /// From the directory `AppResources` found rather than through
    /// `PaneFontLibrary.registerBundledFonts()` alone: that one knows only
    /// the checkout, not where `make install` puts the fonts.
    /// `TERMINAL_FONTS_DIR` still wins, as `PaneFontLibrary` documents.
    /// When `AppResources` found no fonts — or refused a layout someone else
    /// could have written — the system's are used: the app reads one rule.
    @discardableResult
    static func registerBundledFonts() -> Int {
        let override = ProcessInfo.processInfo.environment["TERMINAL_FONTS_DIR"] ?? ""
        guard override.isEmpty else { return PaneFontLibrary.registerBundledFonts() }
        guard let fontsDirectory else { return 0 }
        return PaneFontLibrary.registerFonts(in: fontsDirectory)
    }

    /// `terminal-linux --print-resources`: where the running binary found
    /// its files, one `name: value` line each, `none` for what it did not
    /// find; then a line of text from each catalog, in the language the app
    /// would show. What lets an installed release be checked for its files
    /// with no check in it (scripts/test-installed-linux.sh). Starts
    /// nothing and needs no display. Exits non-zero when neither layout was
    /// found.
    package static func printReport() -> Int32 {
        let found = current
        func line(_ name: String, _ value: String?) { print("\(name): \(value ?? "none")") }
        line("layout", found?.layout.rawValue)
        line("executable", runningExecutable().path)
        line("shared directory", found?.sharedDirectory.path)
        line("linux directory", found?.linuxDirectory.path)
        let catalogs = AppLocalization.catalogs.map(\.url.lastPathComponent)
        line("catalogs", catalogs.isEmpty ? nil : catalogs.joined(separator: " "))
        line("fonts", found?.fontsDirectory?.path)
        registerBundledFonts()
        line("bundled font", PaneFontLibrary.hasFamily("JetBrains Mono") ? "JetBrains Mono" : nil)
        let icons = DesktopEntry.iconSizes.filter {
            FileManager.default.fileExists(atPath: DesktopEntry.iconSource(size: $0).path)
        }
        line("icon set", found?.iconSetDirectory.map { "\($0.path) (\(icons.map(String.init).joined(separator: " ")))" })
        line("file icons", found?.fileIconsDirectory?.path)
        line("agent integrations", found?.agentIntegrationsDirectory?.path)
        line("skill", found?.skillFile?.path)
        // Through the bundle TerminalCore reads the skill from.
        line("bundle skill", found?.bundle?.url(forResource: "SKILL", withExtension: "md", subdirectory: "Skills/terminal-automation")?.path)
        line("text", AppText.resourceSampleShared)
        line("linux text", AppText.resourceSampleLinux)
        return found == nil ? 1 : 0
    }
}
