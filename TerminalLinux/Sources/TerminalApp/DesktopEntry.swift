//
//  DesktopEntry.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TerminalResources
import WorkspaceModel

/// `terminal-linux --install-desktop-entry` and `--uninstall-desktop-entry`:
/// the `.desktop` file that puts Terminal in the GNOME launcher, and the
/// app's icon beside it.
///
/// The entry's name is the application ID, which is what GNOME Shell looks
/// up to match the running window to the launcher, and to accept the app's
/// notifications at all — it drops a notification from an app it has no
/// `<id>.desktop` for. `StartupWMClass` names the X11 window class the app
/// sets (`g_set_prgname` in `TerminalApplication`), for docks that match on
/// it instead.
///
/// Never done automatically: installing writes into the user's data
/// directory, so it is the user's to ask for. `Exec` is this binary where it
/// is now; run the install again after moving it. Only files this command
/// wrote, unchanged since, are ever overwritten or removed; anything else at
/// those paths — the user's edit, another package's entry — stops the
/// command with a message naming it.
///
/// It writes the way `make install` does (scripts/install-linux.sh), since
/// that runs it: through real directories only from the data directory down
/// — each opened one component at a time with `O_NOFOLLOW`, so a symlinked
/// `applications/` or `icons/` is refused, and everything after is done
/// relative to the open directory — and each file under a new name made
/// exclusively there, then linked to its own name, which fails when anything
/// at all has appeared there. A file of its own it replaces or removes is
/// first moved aside, never unlinked by name, and checked again once aside:
/// should it no longer be the file checked, unchanged, it is put back. With
/// `--dry-run` it checks all of that and writes nothing, which is how
/// `make install` finds a conflict here before writing anything at all.
package enum DesktopEntry {
    /// The app icon's sizes in the repository's asset catalog, used as they
    /// are: square PNGs, one per hicolor size.
    package static let iconSizes = [16, 32, 128, 256, 512]

    /// The icon set `AppResources` finds: the macOS asset catalog in a
    /// checkout, or the copy `make install` made of it. With neither, a path
    /// nothing can be at — `/dev/null` is not a directory — so the entry
    /// names the stock terminal icon instead.
    static var iconSourceDirectory: URL {
        AppResources.iconSetDirectory ?? URL(fileURLWithPath: "/dev/null/no-icon-set", isDirectory: true)
    }

    /// Runs the command and returns the exit status, printing every path
    /// written or removed — or, with `dryRun`, what installing would write.
    package static func run(install: Bool, dryRun: Bool = false, paths: AppPaths) -> Int32 {
        do {
            let changed = install
                ? try self.install(paths: paths, dryRun: dryRun) : try uninstall(paths: paths)
            for line in changed { print(line) }
            if install, !dryRun {
                print("Terminal now appears in the launcher. Run --uninstall-desktop-entry to remove it.")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("terminal-linux: \(error)\n".utf8))
            return 1
        }
    }

    /// `terminal-linux --print-desktop-entry [--exec path] [--icon name]`:
    /// the entry for an install whose files someone else puts in place —
    /// the Debian package (scripts/build-deb.sh), where dpkg owns
    /// `/usr/share/applications` and the hicolor icons — printed rather
    /// than written, so the package carries the same text this command
    /// writes: the translations, `MimeType`, `StartupWMClass` and the
    /// marker. `Exec` names `executable` (this binary unless given) and
    /// `Icon` names `icon`, the application ID unless given.
    ///
    /// No `X-Terminal-Icon-` keys: those record icons this command wrote
    /// into a data directory, for its own uninstall to recognise, and a
    /// package's icons are its package manager's.
    package static func printed(
        executable: String = currentExecutable(), icon: String = AppPaths.applicationID,
        catalogs: [URL] = AppResources.current?.stringCatalogs ?? []
    ) -> String {
        contents(executable: executable, icon: icon, translations: translations(catalogs: catalogs))
    }

    package static func iconFile(size: Int, paths: AppPaths) -> URL {
        paths.dataHome.appendingPathComponent("icons/hicolor/\(size)x\(size)/apps/\(AppPaths.applicationID).png")
    }

    /// Writes the entry and the icons from `sources`; returns what it wrote,
    /// and each directory it had to create (`created <path>`), which
    /// `make install` records so that `make uninstall` can remove them again
    /// — and, last, the MIME cache it brought up to date, or why it could
    /// not (`refreshMIMECache`), which nothing records.
    /// Throws, having written nothing, when a file already at one of their
    /// paths is not one this command wrote, or a directory on the way to one
    /// is not a real directory (`inspect`). An icon an earlier install wrote
    /// at a size `sources` has none of is removed, as the new entry will not
    /// record it. With `dryRun`, checks the same and returns what it would
    /// write, writing nothing.
    ///
    /// What the check cannot rule out is a file appearing at one of the
    /// paths after it: that stops the command at that file, never written
    /// over, with what was written before it in place and said.
    @discardableResult
    package static func install(
        paths: AppPaths, executable: String = currentExecutable(), sources: URL = iconSourceDirectory,
        dryRun: Bool = false
    ) throws -> [String] {
        let found = inspect(paths: paths, sources: sources)
        guard found.problems.isEmpty else { throw DesktopEntryError(verb: "overwrite", problems: found.problems) }
        var icons: [Int: Data] = [:]
        for size in iconSizes {
            icons[size] = try? Data(contentsOf: iconSource(size: size, in: sources))
        }
        if dryRun {
            let iconLines = iconSizes.compactMap { size -> String? in
                let file = iconFile(size: size, paths: paths).path
                if icons[size] != nil { return "would write \(file)" }
                return found.icons[size] == nil ? nil : "would remove \(file)"
            }
            return iconLines + ["would write \(paths.desktopFile.path)"]
        }

        var written: [String] = []
        var checksums: [Int: String] = [:]
        for size in iconSizes {
            let place = iconPlace(size: size, paths: paths)
            let isOwn = { (data: Data) in iconProblem(data, size: size, recorded: found.recordedIcons, sources: sources) == nil }
            guard let icon = icons[size] else {
                if let existing = found.icons[size],
                   let directory = try openDirectory(place.directories, paths: paths, create: false).directory,
                   try directory.remove(place.name, verified: existing, isOwn: isOwn) {
                    written.append("removed \(place.file.path)")
                }
                continue
            }
            let opened = try openDirectory(place.directories, paths: paths, create: true)
            written += opened.created
            try opened.directory?.put(icon, as: place.name, replacing: found.icons[size], isOwn: isOwn)
            checksums[size] = checksum(icon)
            written.append("wrote \(place.file.path)")
        }
        let iconName = checksums.isEmpty ? "utilities-terminal" : AppPaths.applicationID
        let place = entryPlace(paths: paths)
        let opened = try openDirectory(place.directories, paths: paths, create: true)
        written += opened.created
        let entry = contents(executable: executable, icon: iconName, iconChecksums: checksums, translations: translations())
        try opened.directory?.put(Data(entry.utf8), as: place.name, replacing: found.entry, isOwn: isOwnEntry)
        written.append("wrote \(place.file.path)")
        written.append(refreshMIMECache(in: place.file.deletingLastPathComponent()))
        return written
    }

    /// Removes the entry and the icons this installed; returns what it
    /// removed. Nothing there is not an error; a file there that this
    /// command did not write, or that was changed since, is — and then
    /// nothing is removed. Needs no checkout: the entry records the icons.
    @discardableResult
    package static func uninstall(paths: AppPaths, sources: URL = iconSourceDirectory) throws -> [String] {
        let found = inspect(paths: paths, sources: sources)
        guard found.problems.isEmpty else { throw DesktopEntryError(verb: "remove", problems: found.problems) }
        var files: [(place: Place, identity: FileIdentity, isOwn: (Data) -> Bool)] = []
        if let entry = found.entry { files.append((entryPlace(paths: paths), entry, isOwnEntry)) }
        for size in iconSizes {
            guard let icon = found.icons[size] else { continue }
            files.append((iconPlace(size: size, paths: paths), icon, {
                iconProblem($0, size: size, recorded: found.recordedIcons, sources: sources) == nil
            }))
        }
        var removed: [String] = []
        for (place, identity, isOwn) in files {
            guard let directory = try openDirectory(place.directories, paths: paths, create: false).directory else { continue }
            if try directory.remove(place.name, verified: identity, isOwn: isOwn) {
                removed.append("removed \(place.file.path)")
            }
        }
        if removed.isEmpty { removed.append("nothing to remove: \(paths.desktopFile.path) is not there") }
        // Folders are no longer Terminal's once the entry has gone.
        if removed.contains("removed \(paths.desktopFile.path)") {
            removed.append(refreshMIMECache(in: paths.desktopFile.deletingLastPathComponent()))
        }
        return removed
    }

    /// Brings `mimeinfo.cache` in the entry's directory up to date with the
    /// entries there. GIO — and so every GNOME file manager — finds the apps
    /// for a type through that index, not by reading each entry's
    /// `MimeType` (GLib 2.72 on Ubuntu 22.04: an entry missing from it is
    /// never offered for a folder). `update-desktop-database` regenerates it
    /// from every entry in the directory, as packages and
    /// `xdg-desktop-menu` do; the file is that tool's, so this command never
    /// removes it, and `make uninstall` leaves it. Returns the line to print:
    /// what was updated, or why not — a missing tool is not an error, the
    /// entry still launches the app.
    static func refreshMIMECache(in directory: URL, tool: String? = mimeCacheTool()) -> String {
        let cache = directory.appendingPathComponent("mimeinfo.cache").path
        guard let tool else {
            return "not updated \(cache): update-desktop-database (desktop-file-utils) is not installed, "
                + "so file managers offer Terminal for folders only once it runs"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-q", directory.path]
        process.standardInput = FileHandle.nullDevice
        do {
            try process.runWithDefaultSignals()
            process.waitUntilExit()
        } catch {
            return "not updated \(cache): \(tool) could not run: \(error.localizedDescription)"
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            return "not updated \(cache): \(tool) failed with status \(process.terminationStatus)"
        }
        return "updated \(cache)"
    }

    /// `update-desktop-database` on `PATH`, or nil.
    package static func mimeCacheTool(path: String = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin") -> String? {
        path.split(separator: ":").lazy.map { "\($0)/update-desktop-database" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - Ownership

    /// The key that marks an entry this command wrote. Its value is a
    /// checksum of every line above it, so an entry the user has edited —
    /// to add an environment variable, say — or one another package put at
    /// the same path no longer matches, and is neither overwritten nor
    /// removed. A checksum rather than a comparison with what would be
    /// written now: `Exec` names the binary where it was at install, which
    /// may have moved since.
    package static let generatedKey = "X-Terminal-Generated"

    /// The keys, one per icon size, holding the checksum of the icon the
    /// entry was installed with — above the marker, so covered by it. They
    /// decide an icon's ownership without the checkout, which may have moved
    /// or gone since the install.
    static let iconChecksumKeyPrefix = "X-Terminal-Icon-"

    /// What the check found at the entry's and the icons' paths.
    struct Inspection {
        /// Every file there that is not this command's to replace or
        /// remove, and every directory on the way to one that is not a real
        /// directory, with why.
        var problems: [(file: URL, reason: String)]
        /// The entry and the icons there that are this command's.
        var entry: FileIdentity?
        var icons: [Int: FileIdentity]
        /// The icon checksums the entry there recorded, by size.
        var recordedIcons: [Int: String]
    }

    /// Checks every path the entry and its icons go to, through real
    /// directories only (`openDirectory`) and reading through no symlink.
    /// No problem when each is absent or exactly what the command wrote:
    /// the entry with its checksum intact, an icon matching the checksum
    /// that entry recorded for it — or, with no entry recording one,
    /// identical to the icon in `sources`. A symlink or anything else that is
    /// not a regular file is someone else's, and so is a symlinked directory
    /// on the way, even to the same place.
    static func inspect(paths: AppPaths, sources: URL = iconSourceDirectory) -> Inspection {
        var problems: [(file: URL, reason: String)] = []
        var reported: Set<String> = []
        var recorded: [Int: String] = [:]
        func check(_ place: Place, _ problem: (Data) -> String?) -> FileIdentity? {
            let found: Found
            do {
                found = try openDirectory(place.directories, paths: paths, create: false).directory?.found(place.name) ?? .absent
            } catch let error as DesktopEntryDirectoryError {
                // Once for a directory several of the files are below.
                if reported.insert(error.path).inserted {
                    problems.append((URL(fileURLWithPath: error.path), error.reason))
                }
                return nil
            } catch {
                problems.append((place.file, "\(error)"))
                return nil
            }
            switch found {
            case .absent: return nil
            case .other(let reason):
                problems.append((place.file, reason))
                return nil
            case .file(let identity, let data):
                if let reason = problem(data) {
                    problems.append((place.file, reason))
                    return nil
                }
                return identity
            }
        }
        let entry = check(entryPlace(paths: paths)) { data in
            guard isOwnEntry(data) else { return "it was not written by --install-desktop-entry, or has been edited since" }
            recorded = recordedIconChecksums(String(decoding: data, as: UTF8.self))
            return nil
        }
        var icons: [Int: FileIdentity] = [:]
        for size in iconSizes {
            icons[size] = check(iconPlace(size: size, paths: paths)) {
                iconProblem($0, size: size, recorded: recorded, sources: sources)
            }
        }
        return Inspection(problems: problems, entry: entry, icons: icons, recordedIcons: recorded)
    }

    /// Whether `data` is an entry this command wrote, unchanged since.
    static func isOwnEntry(_ data: Data) -> Bool {
        isGenerated(String(decoding: data, as: UTF8.self))
    }

    /// Why the icon `data`, at `size`, is not this command's, or nil when it
    /// is: matching the checksum the entry `recorded` for it, or with no
    /// such record, identical to the icon in `sources`.
    static func iconProblem(_ data: Data, size: Int, recorded: [Int: String], sources: URL) -> String? {
        if let installed = recorded[size] { return checksum(data) == installed ? nil : "it is not Terminal's icon" }
        let source = iconSource(size: size, in: sources)
        guard let original = try? Data(contentsOf: source) else {
            return "no entry records it, and Terminal's icon to compare it with, \(source.path), is not there"
        }
        return data == original ? nil : "it is not Terminal's icon"
    }

    /// The icon checksums an entry this command wrote recorded, by size.
    static func recordedIconChecksums(_ text: String) -> [Int: String] {
        var checksums: [Int: String] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix(iconChecksumKeyPrefix) {
            let pair = line.dropFirst(iconChecksumKeyPrefix.count).split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let size = Int(pair[0]) else { continue }
            checksums[size] = String(pair[1])
        }
        return checksums
    }

    /// Whether `text` is an entry this command wrote, unchanged since: its
    /// last line is the marker, holding the checksum of everything above it.
    package static func isGenerated(_ text: String) -> Bool {
        guard text.hasSuffix("\n") else { return false }
        let withoutNewline = text.dropLast()
        let bodyEnd = withoutNewline.lastIndex(of: "\n").map { withoutNewline.index(after: $0) }
            ?? withoutNewline.startIndex
        return withoutNewline[bodyEnd...] == "\(generatedKey)=\(checksum(String(withoutNewline[..<bodyEnd])))"
    }

    /// FNV-1a, 64 bits, in hex: enough to notice an edit, which is all it is
    /// for — it guards against accidents, not against someone forging it.
    package static func checksum(_ text: String) -> String {
        checksum(text.utf8)
    }

    package static func checksum(_ bytes: some Sequence<UInt8>) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - The entry

    /// The entry's keys a launcher shows in the user's language, each with
    /// the catalog key of its English text. `Name` is not one: it is the
    /// product's name, which the macOS app never translates either —
    /// `InfoPlist.xcstrings` keeps `CFBundleDisplayName` English, and its
    /// prompts say "Terminal内で". `GenericName` says what kind of app it
    /// is, which is what the catalogs' "Terminal" — macOS's label for a
    /// terminal view — translates.
    static let translatedKeys: [(key: String, catalogKey: String)] = [
        ("GenericName", "Terminal"),
        ("Comment", "Projects, tabs and split panes of terminals"),
    ]

    /// The catalogs' languages, and the locale each is written under in an
    /// entry, as the spec names them (POSIX, not BCP 47): Simplified
    /// Chinese is `zh_CN`, which GLib also falls back to from `zh_CN.UTF-8`.
    static let entryLocales: [(language: String, locale: String)] = [("ja", "ja"), ("zh-Hans", "zh_CN")]

    /// What `catalogs` already translate of `translatedKeys`, by entry key
    /// and then locale: the first catalog holding a key decides it, as the
    /// app's lookups do; a language it has no text for is left out, and the
    /// launcher shows the English. Nothing is translated here.
    static func translations(
        catalogs: [URL] = AppResources.current?.stringCatalogs ?? []
    ) -> [String: [String: String]] {
        let tables = catalogs.compactMap { url -> [String: Any]? in
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object["strings"] as? [String: Any]
        }
        var found: [String: [String: String]] = [:]
        for (key, catalogKey) in translatedKeys {
            guard let entry = tables.lazy.compactMap({ $0[catalogKey] as? [String: Any] }).first,
                  let localizations = entry["localizations"] as? [String: Any]
            else { continue }
            for (language, locale) in entryLocales {
                guard let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any],
                      let value = unit["value"] as? String, !value.isEmpty
                else { continue }
                found[key, default: [:]][locale] = value
            }
        }
        return found
    }

    /// The repository's icon at `size`, in `sources`.
    package static func iconSource(size: Int, in sources: URL = iconSourceDirectory) -> URL {
        sources.appendingPathComponent("icon_\(size)x\(size).png")
    }

    /// The entry, per the Desktop Entry Specification 1.4 — the newest
    /// Ubuntu 22.04's `desktop-file-validate` knows; nothing later is used —
    /// recording the icons installed beside it, and ending with the marker
    /// that says this command wrote it.
    ///
    /// `MimeType=inode/directory` is what makes a file manager offer
    /// Terminal in a folder's Open With, as macOS's Finder service ("New
    /// Terminal Project Here") does. `%F` hands over every selected folder as a
    /// path argument of its own, and each opens as a project
    /// (`TerminalApplication.launchArguments`); a folder the file manager
    /// cannot give a local path for is left out rather than passed as a
    /// URI the app could not open. An entry an earlier install wrote without
    /// the key still carries a valid marker, so installing again replaces it
    /// — and refreshes the MIME cache file managers read (`install`).
    ///
    /// `translations` (`translations(catalogs:)`) adds a `Key[locale]` line
    /// after each key the catalogs translate. `icon` is escaped like any
    /// string value: `--print-desktop-entry --icon` takes it from the
    /// command line, and it must not be able to start a key of its own.
    package static func contents(
        executable: String, icon: String, iconChecksums: [Int: String] = [:],
        translations: [String: [String: String]] = [:]
    ) -> String {
        func translated(_ key: String) -> String {
            (translations[key] ?? [:]).sorted { $0.key < $1.key }
                .map { "\(key)[\($0.key)]=\(escapedString($0.value))\n" }.joined()
        }
        var body = """
        [Desktop Entry]
        Type=Application
        Version=1.4
        Name=Terminal
        GenericName=Terminal
        \(translated("GenericName"))Comment=Projects, tabs and split panes of terminals
        \(translated("Comment"))Exec=\(quotedExec(executable)) %F
        Icon=\(escapedString(icon))
        Terminal=false
        Categories=System;TerminalEmulator;
        Keywords=shell;prompt;command;commandline;
        MimeType=inode/directory;
        StartupNotify=true
        StartupWMClass=\(AppPaths.applicationID)
        DBusActivatable=false

        """
        for (size, checksum) in iconChecksums.sorted(by: { $0.key < $1.key }) {
            body += "\(iconChecksumKeyPrefix)\(size)=\(checksum)\n"
        }
        return body + "\(generatedKey)=\(checksum(body))\n"
    }

    /// The `Exec` key's value for `path`, in the spec's two levels. First
    /// the Exec quoting: a path with a reserved character is put in double
    /// quotes with `"`, `` ` ``, `$` and `\` escaped, and `%` is doubled.
    /// Then, since the value is a string, the string escapes over all of
    /// it: `\` doubled, and a newline, tab or carriage return written as
    /// `\n`, `\t` or `\r` — so no path, whatever it holds, can end the line
    /// and start a key of its own.
    package static func quotedExec(_ path: String) -> String {
        let escapedPercent = path.replacingOccurrences(of: "%", with: "%%")
        let reserved = CharacterSet(charactersIn: " \t\n\"'\\><~|&;$*?#()`")
        var argument = escapedPercent
        if escapedPercent.unicodeScalars.contains(where: reserved.contains) {
            var quoted = ""
            for character in escapedPercent {
                if "\"`$\\".contains(character) { quoted += "\\" }
                quoted.append(character)
            }
            argument = "\"" + quoted + "\""
        }
        return escapedString(argument)
    }

    /// `value` as a string or localestring value: `\` doubled, and a
    /// newline, tab or carriage return written as `\n`, `\t` or `\r`, so no
    /// value can end its line and start a key of its own.
    static func escapedString(_ value: String) -> String {
        // One pass, so the backslashes the escapes add are not doubled.
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\t": escaped += "\\t"
            case "\r": escaped += "\\r"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    /// This process's binary, resolved through `/proc/self/exe`.
    package static func currentExecutable() -> String {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    }
}

/// Files `--install-desktop-entry` or `--uninstall-desktop-entry` would
/// have replaced or removed, but which are not theirs.
struct DesktopEntryError: Error, CustomStringConvertible {
    /// "overwrite" or "remove".
    let verb: String
    let problems: [(file: URL, reason: String)]

    var description: String {
        let lines = problems.map { "refusing to \(verb) \($0.file.path): \($0.reason)" }
        return (lines + ["Nothing was changed. Move the file aside, or delete it yourself, and run again."])
            .joined(separator: "\n")
    }
}
