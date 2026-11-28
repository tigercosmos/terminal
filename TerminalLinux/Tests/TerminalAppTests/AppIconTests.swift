//
//  AppIconTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import GtkTestSupport
import TestScratch
import Testing
import WorkspaceModel

@testable import TerminalApp

/// A build run from the checkout has no desktop entry, so its windows must
/// carry the icon themselves: once they named none and the desktop drew a
/// generic one.
struct AppIconTests {
    /// The repository's own icon set, which a checkout build reads.
    private static let repositoryIconSet = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("terminal/Assets.xcassets/AppIcon.appiconset", isDirectory: true)

    private static func link(_ size: Int, in theme: URL) -> String {
        theme.appendingPathComponent("hicolor/\(size)x\(size)/apps/\(AppIcon.name).png").path
    }

    @Test func theThemeDirectoryLinksEachSizeTheIconSetHas() throws {
        let scratch = ScratchDirectory.make(prefix: "app-icon")
        let iconSet = scratch.appendingPathComponent("set", isDirectory: true)
        try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)
        // Every size but one: a size the set lacks gets no link.
        let present = DesktopEntry.iconSizes.filter { $0 != 32 }
        for size in present {
            try Data("png \(size)".utf8).write(to: DesktopEntry.iconSource(size: size, in: iconSet))
        }
        let cache = scratch.appendingPathComponent("cache", isDirectory: true)

        let theme = try #require(AppIcon.themeDirectory(in: cache, iconSet: iconSet))
        #expect(theme.path.hasPrefix(cache.path + "/"), "nothing is written outside the cache directory")
        for size in present {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: Self.link(size, in: theme))
            #expect(destination == DesktopEntry.iconSource(size: size, in: iconSet).path)
            #expect(try String(contentsOfFile: Self.link(size, in: theme), encoding: .utf8) == "png \(size)")
        }
        #expect(!FileManager.default.fileExists(atPath: Self.link(32, in: theme)))

        // Again, with nothing changed: the same links, not new ones.
        var before = stat()
        #expect(lstat(Self.link(16, in: theme), &before) == 0)
        _ = AppIcon.themeDirectory(in: cache, iconSet: iconSet)
        var after = stat()
        #expect(lstat(Self.link(16, in: theme), &after) == 0)
        #expect(before.st_ino == after.st_ino)

        // The icon set somewhere else — the checkout moved, or a new install
        // — and the links follow it.
        let moved = scratch.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try Data("png moved".utf8).write(to: DesktopEntry.iconSource(size: 16, in: moved))
        let again = try #require(AppIcon.themeDirectory(in: cache, iconSet: moved))
        #expect(try String(contentsOfFile: Self.link(16, in: again), encoding: .utf8) == "png moved")
    }

    @Test func noIconSetMakesNoThemeDirectory() {
        let scratch = ScratchDirectory.make(prefix: "app-icon")
        let empty = scratch.appendingPathComponent("no-set", isDirectory: true)
        #expect(AppIcon.themeDirectory(in: scratch.appendingPathComponent("cache"), iconSet: empty) == nil)
    }

    @Test func theRepositorysIconSetHasEverySizeTheAppLinks() {
        for size in DesktopEntry.iconSizes {
            let source = DesktopEntry.iconSource(size: size, in: Self.repositoryIconSet).path
            #expect(FileManager.default.fileExists(atPath: source), "\(source)")
        }
    }

    /// On a display: with nothing installed, the icon's name resolves in
    /// GTK's theme once the app has set it up, which is what gives a window
    /// its icon.
    @Test(.enabled(if: GtkTestDisplay.namesPrivateDisplay && GtkTestDisplay.open(adwaita: false), "needs a display"))
    func withoutAnInstallTheIconsNameResolvesInTheTheme() throws {
        let display = try #require(gdk_display_get_default())
        let theme = try #require(gtk_icon_theme_get_for_display(display))
        let cache = ScratchDirectory.make(prefix: "app-icon").appendingPathComponent("cache", isDirectory: true)

        AppIcon.install(cacheDirectory: cache, iconSet: Self.repositoryIconSet)

        #expect(gtk_icon_theme_has_icon(theme, AppIcon.name) != 0)
        #expect(String(cString: gtk_window_get_default_icon_name()) == AppIcon.name)
        // Every size the set has, so a window list asking for a small icon
        // and a dock asking for a large one each get a sharp one. The
        // `hicolor` theme files its 256 and 512 directories as scalable,
        // which GTK reports as -1 rather than by size.
        let sizes = try #require(gtk_icon_theme_get_icon_sizes(theme, AppIcon.name))
        defer { g_free(sizes) }
        var found: Set<Int> = []
        var index = 0
        while sizes[index] != 0 {
            found.insert(Int(sizes[index]))
            index += 1
        }
        #expect(found.isSuperset(of: [16, 32, 128, -1]), "\(found.sorted())")
    }
}
