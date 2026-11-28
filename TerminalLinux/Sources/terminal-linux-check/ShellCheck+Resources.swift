//
//  ShellCheck+Resources.swift
//  TerminalLinux
//

import AutomationService
import Foundation
import PaneGlyphs
import TerminalApp
import TerminalResources
import WorkspaceModel

extension ShellCheck {
    /// What the running app found of its files, as `AppResources` and
    /// `AppLocalization` report them: run from the build directory, the
    /// checkout's catalogs, fonts, icons, agent files and skill; run where
    /// `make install` put it, the installed copies of each — and the text
    /// read through them, plurals included.
    func resourcesAndText() async throws {
        let found = AppResources.current
        let installed = AppResources.runningExecutable().deletingLastPathComponent().path.hasSuffix("/lib/terminal")
        expect(
            found?.layout == (installed ? .installed : .checkout),
            "the binary finds the \(installed ? "installed" : "checkout's") files (\(found?.sharedDirectory.path ?? "none"))"
        )
        expect(
            AppLocalization.catalogs.map(\.url.lastPathComponent) == ["Localizable.xcstrings", "LocalizableLinux.xcstrings"],
            "both String Catalogs are read, the macOS one first"
        )
        expect(PaneFontLibrary.hasFamily("JetBrains Mono"), "the bundled font was registered from \(found?.fontsDirectory?.path ?? "nowhere")")
        expect(
            DesktopEntry.iconSizes.allSatisfy {
                FileManager.default.fileExists(atPath: DesktopEntry.iconSource(size: $0).path)
            },
            "the desktop entry's icon set is there at every size"
        )
        expect(
            found?.skillFile != nil && found?.agentIntegrationsDirectory != nil
                && found?.bundle?.url(forResource: "SKILL", withExtension: "md", subdirectory: "Skills/terminal-automation") != nil,
            "the automation skill and the agent integrations are found, through a bundle TerminalCore can read"
        )

        // The skill where its users look for it: the `terminal` command's
        // own lookup, and the variable a pane's agent is told it by.
        let skill = found?.skillFile?.path
        let (status, output) = try await runOutside(["+agent", "skill", "path"])
        let printed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        expect(status == 0 && printed == skill, "`terminal +agent skill path` finds the skill (\(printed))")
        if let session = shell?.workspace.projects.first?.sessions.first {
            let told = shell?.automation?.terminalEnvironment(for: session)[AutomationEnvironment.agentAutomationSkill]
            expect(told == skill, "a pane is told where the skill is (\(told ?? "nothing"))")
        }

        // The language list is fixed at launch, so the text is checked in
        // the language the environment asks for: English plurals from each
        // catalog, or a translation from the macOS one.
        let environment = ProcessInfo.processInfo.environment
        let locale = ["LC_ALL", "LC_MESSAGES", "LANG"].lazy.compactMap { environment[$0] }.first ?? ""
        let language: String = environment["LANGUAGE"]?.split(separator: ":").first.map(String.init) ?? locale
        if language.hasPrefix("ja") {
            let staged = AppLocalization.string("Commit \(2) Staged Files")
            expect(staged == "ステージ済みファイル2件をコミット", "the macOS catalog's Japanese is read (\(staged))")
            return
        }
        // C and POSIX, with or without an encoding, name no language: the
        // catalogs' English.
        let english = language.isEmpty || language.hasPrefix("en") || language.hasPrefix("C.")
            || language == "C" || language == "POSIX"
        guard english else {
            print("  (text not checked: the environment asks for \(language))")
            return
        }
        let staged = [1, 2].map { AppLocalization.string("Commit \($0) Staged Files") }
        expect(staged == ["Commit 1 Staged File", "Commit 2 Staged Files"], "a macOS plural reads right (\(staged))")
        let lines = [(1, 5), (2, 1)].map { AppLocalization.string("\($0.0) lines added, \($0.1) lines removed") }
        expect(
            lines == ["1 line added, 5 lines removed", "2 lines added, 1 line removed"],
            "and one only the Linux catalog has, a plural for each count (\(lines))"
        )
    }

    /// A directory where the desktop entry has an icon: neither installing
    /// nor uninstalling the entry touches it or what is in it. In a data
    /// directory of its own, so the directory left there is in no other
    /// step's way.
    func desktopEntryLeavesDirectories() async throws {
        let paths = AppPaths(environment: ["XDG_DATA_HOME": "\(root)/data-with-a-directory"], home: "\(root)/home")
        let icon = DesktopEntry.iconFile(size: 256, paths: paths)
        let inside = icon.appendingPathComponent("keep")
        try FileManager.default.createDirectory(at: icon, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: inside)

        let installed = (try? DesktopEntry.install(paths: paths, executable: "/opt/terminal-linux")) != nil
        let uninstalled = (try? DesktopEntry.uninstall(paths: paths)) != nil
        expect(!installed && !uninstalled, "a directory at an icon's path stops both install and uninstall")
        expect(
            (try? String(contentsOf: inside, encoding: .utf8)) == "keep"
                && !FileManager.default.fileExists(atPath: paths.desktopFile.path),
            "leaving the directory and what is in it, and writing nothing beside it"
        )
    }
}
