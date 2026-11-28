//
//  DesktopEntryTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import TestScratch
import Testing
import WorkspaceModel

@testable import TerminalApp

/// `--install-desktop-entry` and `--uninstall-desktop-entry` write the way
/// `make install` does: through real directories only from the data
/// directory down, each file linked into place where nothing is, and a file
/// of their own replaced or removed only once it is moved aside and found to
/// be the one checked. Each test in a data directory of its own, left
/// behind in the temporary directory, as every test's is.
struct DesktopEntryTests {
    /// A new directory, and the paths and icon sources of a data directory
    /// below it.
    struct Setup {
        let root: String
        let paths: AppPaths
        let sources: URL

        init() throws {
            // `root` beside a `ScratchDirectory`'s marker, so a listing of
            // it is only what the install wrote.
            root = ScratchDirectory.make(prefix: "desktop-entry-test").path + "/root"
            #expect(mkdir(root, 0o700) == 0)
            paths = AppPaths(environment: ["XDG_DATA_HOME": "\(root)/data", "PATH": "/nonexistent"], home: "\(root)/home")
            sources = URL(fileURLWithPath: "\(root)/icons", isDirectory: true)
            #expect(mkdir(sources.path, 0o755) == 0)
            for size in DesktopEntry.iconSizes {
                try Data("icon \(size)".utf8).write(to: DesktopEntry.iconSource(size: size, in: sources))
            }
        }

        func install(dryRun: Bool = false) throws -> [String] {
            try DesktopEntry.install(paths: paths, executable: "/opt/terminal/terminal-linux", sources: sources, dryRun: dryRun)
        }

        func uninstall() throws -> [String] {
            try DesktopEntry.uninstall(paths: paths, sources: sources)
        }

        /// Every name below `directory`, recursively, as `find` prints them.
        func listing(_ directory: String) -> [String] {
            (FileManager.default.enumerator(atPath: directory)?.allObjects as? [String] ?? []).sorted()
        }
    }

    /// A symlinked `applications/` or `icons/` is refused, even when it
    /// leads to a real directory, and nothing is written through it: not
    /// by the install, not by its dry run — and no conflict is found only
    /// once something has been written.
    @Test(arguments: ["applications", "icons"])
    func aSymlinkedDirectoryIsNeverWrittenThrough(_ linked: String) throws {
        let setup = try Setup()
        let elsewhere = "\(setup.root)/elsewhere"
        #expect(mkdir(elsewhere, 0o755) == 0)
        #expect(mkdir(setup.paths.dataHome.path, 0o755) == 0)
        #expect(symlink(elsewhere, "\(setup.paths.dataHome.path)/\(linked)") == 0)

        for dryRun in [true, false] {
            let refusal = #expect(throws: DesktopEntryError.self) { try setup.install(dryRun: dryRun) }
            #expect(refusal?.description.contains("\(setup.paths.dataHome.path)/\(linked)") == true, "\(String(describing: refusal))")
        }
        #expect(setup.listing(elsewhere).isEmpty)
        #expect(setup.listing(setup.paths.dataHome.path) == [linked])
    }

    /// The dry run checks and says what it would write, and writes nothing,
    /// not even the data directory.
    @Test func aDryRunWritesNothing() throws {
        let setup = try Setup()
        let planned = try setup.install(dryRun: true)
        #expect(planned.contains("would write \(setup.paths.desktopFile.path)"))
        #expect(planned.contains("would write \(DesktopEntry.iconFile(size: 256, paths: setup.paths).path)"))
        #expect(!FileManager.default.fileExists(atPath: setup.paths.dataHome.path))

        // And refuses what the install would.
        #expect(mkdir(setup.paths.dataHome.path, 0o755) == 0)
        #expect(mkdir("\(setup.paths.dataHome.path)/applications", 0o755) == 0)
        try Data("[Desktop Entry]\nName=Another\n".utf8).write(to: setup.paths.desktopFile)
        #expect(throws: DesktopEntryError.self) { try setup.install(dryRun: true) }
        #expect(setup.listing(setup.paths.dataHome.path) == ["applications", "applications/\(AppPaths.applicationID).desktop"])
    }

    /// Installed, installed again over its own entry and icons, and
    /// uninstalled: each time through names of its own, none left behind.
    @Test func itsOwnFilesAreReplacedAndRemoved() throws {
        let setup = try Setup()
        let written = try setup.install()
        #expect(written.contains("wrote \(setup.paths.desktopFile.path)"))
        #expect(written.contains("created \(setup.paths.dataHome.path)/icons/hicolor/16x16/apps"))
        let icon = DesktopEntry.iconFile(size: 32, paths: setup.paths)
        #expect(try Data(contentsOf: icon) == Data("icon 32".utf8))
        try Data("icon 32, redrawn".utf8).write(to: DesktopEntry.iconSource(size: 32, in: setup.sources))
        _ = try setup.install()
        #expect(try Data(contentsOf: icon) == Data("icon 32, redrawn".utf8))
        let entry = try String(contentsOf: setup.paths.desktopFile, encoding: .utf8)
        #expect(DesktopEntry.isGenerated(entry) && entry.contains("Exec=/opt/terminal/terminal-linux %F"))
        #expect(!setup.listing(setup.paths.dataHome.path).contains { $0.contains(".terminal-desktop-entry.") })

        let removed = try setup.uninstall()
        #expect(removed.contains("removed \(setup.paths.desktopFile.path)") && removed.contains("removed \(icon.path)"))
        #expect(setup.listing(setup.paths.dataHome.path).allSatisfy { !$0.hasSuffix(".png") && !$0.hasSuffix(".desktop") })
        #expect(!setup.listing(setup.paths.dataHome.path).contains { $0.contains(".terminal-desktop-entry.") })
    }

    /// What a file the check passed has been swapped for by the time it is
    /// written over or removed is never lost: a file of someone else's at
    /// the name is put back, untouched, and nothing is linked over it; a
    /// symlink planted at a name the check found empty is not followed.
    @Test func aFileSwappedInAfterTheCheckIsLeftAsItIs() throws {
        let setup = try Setup()
        _ = try setup.install()
        let place = DesktopEntry.iconPlace(size: 16, paths: setup.paths)
        let directory = try #require(
            try DesktopEntry.openDirectory(place.directories, paths: setup.paths, create: false).directory
        )
        guard case .file(let checked, _) = directory.found(place.name) else {
            Issue.record("the icon is not there")
            return
        }
        // Swapped for another file once checked.
        let icon = place.file.path
        #expect(rename(icon, "\(setup.root)/checked-icon") == 0)
        try Data("someone else's".utf8).write(to: place.file)
        let replaced = #expect(throws: DesktopEntryFileError.self) {
            try directory.put(Data("new icon".utf8), as: place.name, replacing: checked, isOwn: { _ in true })
        }
        #expect(replaced?.reason.contains("left as it is") == true, "\(String(describing: replaced))")
        #expect(try Data(contentsOf: place.file) == Data("someone else's".utf8))
        #expect(throws: DesktopEntryFileError.self) {
            _ = try directory.remove(place.name, verified: checked, isOwn: { _ in true })
        }
        #expect(try Data(contentsOf: place.file) == Data("someone else's".utf8))
        // Changed in place since the check: the same file, no longer its own.
        guard case .file(let current, _) = directory.found(place.name) else {
            Issue.record("the swapped-in icon is not there")
            return
        }
        #expect(throws: DesktopEntryFileError.self) {
            _ = try directory.remove(place.name, verified: current, isOwn: { _ in false })
        }
        #expect(try Data(contentsOf: place.file) == Data("someone else's".utf8))

        // A symlink where the check found nothing.
        #expect(unlink(icon) == 0)
        let victim = "\(setup.root)/victim"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: victim))
        #expect(symlink(victim, icon) == 0)
        #expect(throws: DesktopEntryFileError.self) {
            try directory.put(Data("new icon".utf8), as: place.name, replacing: nil, isOwn: { _ in true })
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim)) == Data("keep".utf8))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: icon)) == victim)
        #expect(!setup.listing(place.file.deletingLastPathComponent().path).contains { $0.contains(".terminal-desktop-entry.") })
    }

    /// The command line: `--dry-run` belongs to `--install-desktop-entry`,
    /// and is unknown anywhere else.
    @Test func theDryRunIsAnInstallsFlag() {
        let dryRun = AppOptions(["terminal-linux", "--install-desktop-entry", "--dry-run"])
        #expect(dryRun.installDesktopEntry && dryRun.dryRun && dryRun.unknownFlags.isEmpty)
        #expect(AppOptions(["terminal-linux", "--dry-run"]).unknownFlags == ["--dry-run"])
        #expect(AppOptions(["terminal-linux", "--uninstall-desktop-entry", "--dry-run"]).unknownFlags == ["--dry-run"])
    }

    /// `--print-desktop-entry`, which the Debian package's entry is made
    /// with, prints what `--install-desktop-entry` writes — the catalogs'
    /// translations, `MimeType`, `StartupWMClass` and a valid marker — for
    /// the `Exec` and `Icon` given, and records no icons: the package's
    /// are dpkg's, not this command's.
    @Test func thePrintedEntryIsTheInstalledOneForThePackagesPaths() {
        // The catalogs the test binary finds in the checkout, as the build's
        // app does when scripts/build-deb.sh runs it.
        let entry = DesktopEntry.printed(executable: "/usr/lib/terminal/terminal-linux", icon: AppPaths.applicationID)
        #expect(entry == DesktopEntry.contents(
            executable: "/usr/lib/terminal/terminal-linux", icon: AppPaths.applicationID,
            translations: DesktopEntry.translations()
        ))
        let lines = entry.split(separator: "\n").map(String.init)
        #expect(lines.contains("Exec=/usr/lib/terminal/terminal-linux %F"), "\(entry)")
        #expect(lines.contains("Icon=\(AppPaths.applicationID)"), "\(entry)")
        #expect(lines.contains("StartupWMClass=\(AppPaths.applicationID)") && lines.contains("MimeType=inode/directory;"))
        #expect(lines.contains("GenericName[ja]=ターミナル"), "the catalogs' translations: \(entry)")
        #expect(!lines.contains { $0.hasPrefix("X-Terminal-Icon-") }, "\(entry)")
        #expect(DesktopEntry.isGenerated(entry))
        // An icon name cannot add a key of its own.
        let hostile = DesktopEntry.printed(executable: "/t", icon: "x\nExec=/bin/evil", catalogs: [])
        #expect(hostile.split(separator: "\n").filter { $0.hasPrefix("Exec=") } == ["Exec=/t %F"], "\(hostile)")
    }

    /// Its `--exec` and `--icon` take a value, and belong to it alone.
    @Test func theExecAndIconArePrintFlags() {
        let options = AppOptions([
            "terminal-linux", "--print-desktop-entry", "--exec", "/usr/lib/terminal/terminal-linux", "--icon", "name",
        ])
        #expect(options.printDesktopEntry && options.refusal == nil && options.directories.isEmpty)
        #expect(options.desktopEntryExecutable == "/usr/lib/terminal/terminal-linux" && options.desktopEntryIcon == "name")
        let plain = AppOptions(["terminal-linux", "--print-desktop-entry"])
        #expect(plain.printDesktopEntry && plain.desktopEntryExecutable == nil && plain.refusal == nil)
        #expect(AppOptions(["terminal-linux", "--exec", "/x", "--icon", "y"]).unknownFlags == ["--exec", "--icon"])
        for missing in [["--exec"], ["--exec", "--icon", "y"], ["--icon", ""]] {
            let refused = AppOptions(["terminal-linux", "--print-desktop-entry"] + missing)
            #expect(refused.refusal == AppText.needsValue(missing[0]), "\(missing)")
        }
    }
}
