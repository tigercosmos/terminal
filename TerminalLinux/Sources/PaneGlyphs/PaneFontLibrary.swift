//
//  PaneFontLibrary.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// The fonts the pane can draw with: the bundled faces, registered for this
/// process only, and the Pango font map every pane measures and rasterizes
/// through.
///
/// The macOS app registers `terminal/Fonts` with CoreText's process scope so
/// nothing is installed system-wide. The fontconfig equivalent is the current
/// configuration's application font set (`FcConfigAppFontAddFile`), which
/// Pango's fontconfig backend searches alongside the system fonts.
///
/// Threading: main actor only, like the rest of the pane. Pango's font maps
/// and contexts are not safe to share across threads.
public enum PaneFontLibrary {
    /// Where the bundled `.ttf` files are, first match wins:
    ///
    /// 1. `TERMINAL_FONTS_DIR`, for a packager or a test that puts them
    ///    elsewhere.
    /// 2. The checkout the running binary is a build product of: below
    ///    `<root>/TerminalLinux/.build/`, `<root>` holding `terminal/Fonts`
    ///    and `TerminalLinux/Package.swift` — the macOS target's fonts, read
    ///    in place, so there is no second copy. Found from the binary's real
    ///    path rather than from this file's compile-time one, so a checkout
    ///    that has moved still finds itself and a binary copied out of it
    ///    never reaches back into it. `AppResources`' rule, trust included:
    ///    `<root>` precedes the path's first `.build`, and no one but the
    ///    user (or root) can have written the directories it reads.
    ///
    /// The app registers from `AppResources.fontsDirectory` instead, which
    /// also knows where `make install` puts the fonts; this module sits below
    /// `TerminalResources` and repeats only the checkout's rule, for the
    /// pane checks and tests that have no `AppResources` to ask.
    public static func bundledFontDirectory() -> URL? {
        if let override = ProcessInfo.processInfo.environment["TERMINAL_FONTS_DIR"], !override.isEmpty {
            let directory = URL(fileURLWithPath: override, isDirectory: true)
            if containsFonts(directory) { return directory }
        }
        return checkoutFontDirectory(executable: runningExecutable())
    }

    /// `terminal/Fonts` of the checkout an executable at `executable` (its
    /// real path) is a build product of, if it has any `.ttf`; nil outside a
    /// checkout, or in one someone else could have written to.
    static func checkoutFontDirectory(executable: URL) -> URL? {
        let binary = executable.standardizedFileURL
        let components = binary.pathComponents
        guard let build = components.firstIndex(of: ".build"), build >= 2, build < components.count - 1,
              components[build - 1] == "TerminalLinux"
        else { return nil }
        let root = URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<(build - 1)])), isDirectory: true)
        let fonts = root.appendingPathComponent("terminal/Fonts", isDirectory: true)
        let package = root.appendingPathComponent("TerminalLinux", isDirectory: true)
        guard FileManager.default.fileExists(atPath: package.appendingPathComponent("Package.swift").path),
              containsFonts(fonts)
        else { return nil }
        var holders = [root, fonts.deletingLastPathComponent(), fonts, package]
        var between = package
        for component in binary.deletingLastPathComponent().pathComponents.dropFirst(package.pathComponents.count) {
            between.appendPathComponent(component, isDirectory: true)
            holders.append(between)
        }
        return isTrusted(holders: holders.map(\.path)) ? fonts : nil
    }

    /// `ResourceDirectoryTrust` of `TerminalResources`, which this module
    /// sits below: each of `holders` a real directory of this user's or
    /// root's that no one else may write to (group write only for the
    /// user's private group), and each directory above the first, whoever
    /// owns it, writable by anyone else only with the sticky bit.
    static func isTrusted(holders: [String]) -> Bool {
        let user = geteuid()
        let privateGroup: gid_t? = {
            guard let account = getpwuid(user), let name = account.pointee.pw_name,
                  let group = getgrgid(account.pointee.pw_gid), let groupName = group.pointee.gr_name,
                  strcmp(name, groupName) == 0
            else { return nil }
            var member = group.pointee.gr_mem
            while let entry = member?.pointee {
                guard strcmp(entry, name) == 0 else { return nil }
                member = member?.advanced(by: 1)
            }
            return account.pointee.pw_gid
        }()
        func status(_ path: String, ancestor: Bool) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  ancestor || info.st_uid == user || info.st_uid == 0
            else { return false }
            let writable = info.st_mode & S_IWOTH != 0 || (info.st_mode & S_IWGRP != 0 && info.st_gid != privateGroup)
            return !writable || (ancestor && info.st_mode & S_ISVTX != 0)
        }
        guard let top = holders.first, holders.allSatisfy({ status($0, ancestor: false) }) else { return false }
        var ancestor = URL(fileURLWithPath: top).deletingLastPathComponent().path
        while true {
            guard status(ancestor, ancestor: true) else { return false }
            let parent = URL(fileURLWithPath: ancestor).deletingLastPathComponent().path
            if parent == ancestor { return true }
            ancestor = parent
        }
    }

    private static func containsFonts(_ directory: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.contains { $0.hasSuffix(".ttf") } ?? false
    }

    /// This process's binary through any symlink, as `AppResources` reads it.
    private static func runningExecutable() -> URL {
        if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    }

    /// Registers every `.ttf` in `directory` with fontconfig for this process.
    /// Returns how many files were newly registered; a file already
    /// registered is skipped, so calling this twice is harmless.
    ///
    /// Call it before the first `PaneFont` is made. A font map snapshots
    /// fontconfig's font list on first use, so registering throws the current
    /// map away and the next lookup builds a fresh one — but a `PaneFont` or
    /// atlas made earlier keeps resolving against what it saw.
    @discardableResult
    public static func registerFonts(in directory: URL) -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return 0 }
        var added = 0
        for name in files.sorted() where name.hasSuffix(".ttf") {
            let path = directory.appendingPathComponent(name).standardizedFileURL.path
            guard !registeredPaths.contains(path), Fontconfig.addApplicationFont(path: path)
            else { continue }
            registeredPaths.insert(path)
            added += 1
        }
        if added > 0 {
            discardFontMap()
        }
        return added
    }

    /// Registers the bundled fonts from `bundledFontDirectory()`, if found.
    @discardableResult
    public static func registerBundledFonts() -> Int {
        guard let directory = bundledFontDirectory() else { return 0 }
        return registerFonts(in: directory)
    }

    /// Whether fontconfig knows a family by this exact name, ignoring case.
    /// Pango never fails a lookup — an unknown family silently matches the
    /// closest installed one — so this is how a missing family is detected.
    public static func hasFamily(_ name: String) -> Bool {
        familyNames.contains(name.lowercased())
    }

    // MARK: - Font map

    private static var registeredPaths: Set<String> = []
    private static var cachedFontMap: OpaquePointer?
    private static var cachedFamilyNames: Set<String>?

    /// A Pango font map of the pane's own rather than
    /// `pango_cairo_font_map_get_default()`, so registering fonts can replace
    /// it without disturbing whatever GTK has already cached in the default.
    static var fontMap: OpaquePointer {
        if let cachedFontMap { return cachedFontMap }
        let map = OpaquePointer(pango_cairo_font_map_new())!
        cachedFontMap = map
        return map
    }

    private static var familyNames: Set<String> {
        if let cachedFamilyNames { return cachedFamilyNames }
        var families: UnsafeMutablePointer<UnsafeMutablePointer<PangoFontFamily>?>?
        var count: Int32 = 0
        pango_font_map_list_families(
            UnsafeMutablePointer(fontMap), &families, &count
        )
        var names: Set<String> = []
        if let families {
            for index in 0..<Int(count) {
                if let family = families[index], let name = pango_font_family_get_name(family) {
                    names.insert(String(cString: name).lowercased())
                }
            }
            g_free(families)
        }
        cachedFamilyNames = names
        return names
    }

    private static func discardFontMap() {
        // Contexts made from the old map hold their own reference to it, so
        // fonts already resolved keep working until their owners let go.
        if let cachedFontMap {
            g_object_unref(UnsafeMutableRawPointer(cachedFontMap))
        }
        cachedFontMap = nil
        cachedFamilyNames = nil
    }

    /// A fresh Pango context on the pane's font map with `options` applied.
    /// The caller owns the returned reference.
    static func makeContext(options: OpaquePointer) -> OpaquePointer {
        let context = pango_font_map_create_context(UnsafeMutablePointer(fontMap))!
        pango_cairo_context_set_font_options(context, options)
        return context
    }
}

/// The fontconfig call the pane needs.
private enum Fontconfig {
    /// Adds one font file to the current configuration's application fonts.
    static func addApplicationFont(path: String) -> Bool {
        // A nil configuration means the current one, which every font map
        // created without an explicit configuration reads.
        path.withCString { pointer in
            pointer.withMemoryRebound(to: FcChar8.self, capacity: path.utf8.count + 1) {
                FcConfigAppFontAddFile(nil, $0) != 0
            }
        }
    }
}
