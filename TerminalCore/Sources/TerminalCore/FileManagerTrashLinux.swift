//
//  FileManagerTrashLinux.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc

extension FileManager {
    /// Darwin's `trashItem(at:resultingItemURL:)`, which Foundation on Linux
    /// does not have, following the freedesktop.org Trash specification so the
    /// desktop's own Trash shows the item and can put it back.
    ///
    /// The item is renamed, never copied: an item on the home trash's mount
    /// goes to `$XDG_DATA_HOME/Trash`, one on another mount to that mount's
    /// `.Trash/$uid` or `.Trash-$uid`. Crossing file systems would turn one
    /// atomic rename into a copy and a delete that can fail halfway, so an item
    /// with no trash on its own file system is refused, as the Finder refuses
    /// a volume without one.
    nonisolated func trashItem(
        at url: URL, resultingItemURL: UnsafeMutablePointer<NSURL?>?
    ) throws {
        let dataHome = Self.trashDataHome(environment: ProcessInfo.processInfo.environment)
        let destination = try trashItem(at: url, dataHome: dataHome)
        resultingItemURL?.pointee = NSURL(fileURLWithPath: destination)
    }

    /// `$XDG_DATA_HOME`, else `$HOME/.local/share`, each only when absolute,
    /// as the specification and GLib have it; the password database's home
    /// only when `HOME` is not usable (`UserDirectories`). Not
    /// `NSHomeDirectory()` first: on Linux it reads the password database
    /// and ignores `HOME`, so a run under a throwaway `HOME` would trash into
    /// the real home's Trash.
    nonisolated static func trashDataHome(environment: [String: String]) -> String {
        UserDirectories.directory(.data, environment: environment)
    }

    /// Trashes `url` with the home trash under `dataHome`, and returns where
    /// the item went. Separate so tests can keep their own trash, and stand
    /// in for the mounts with `mountID`.
    ///
    /// What moves is the item that was looked at, not whatever the path
    /// names by the time of the move: the parent is resolved and opened once,
    /// and every step is made relative to that descriptor. A parent that is a
    /// symlink — `/work/current`, repointed from one checkout to another by
    /// an agent while this runs — otherwise had the rename move the other
    /// checkout's file under a record naming the first's.
    ///
    /// Capture first, check after: a check of the name followed by a move of
    /// the name leaves a gap in which another program can rename a different
    /// file over it, and the move then takes that file — or, where the move
    /// was a hard link and an unlink by name, deletes it without it ever
    /// reaching the Trash. So the entry is first renamed, atomically, to a
    /// private name in the same directory; what that captured is compared
    /// with what `lstat` saw (device and inode); a mismatch is renamed back
    /// to where it was, never over anything, and the trashing fails; only a
    /// match goes on to the Trash. Nothing is ever unlinked by a name that
    /// was not checked just before. If the process dies between the capture
    /// and the move, the item is left under that private name
    /// (`.terminal-trash-…`) in its own directory, not lost.
    ///
    /// `beforeCapture` runs after the last look at the name and before the
    /// capture, `beforeMove` between claiming a name in the Trash and the
    /// move there, and `noReplaceFlag` false stands for a file system that
    /// refuses `RENAME_NOREPLACE`; all for tests.
    nonisolated func trashItem(
        at url: URL, dataHome: String, mountID: (String) -> UInt64? = kernelMountID(of:),
        beforeCapture: () -> Void = {}, beforeMove: () -> Void = {}, noReplaceFlag: Bool = true
    ) throws -> String {
        let path = url.standardizedFileURL.path
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { throw trashError(EINVAL, path: path) }
        var item = stat()
        guard lstat(path, &item) == 0 else { throw trashError(errno, path: path) }

        // The parent with its symlinks resolved, so the mount the item really
        // lives on is found and its record names where it really was — and
        // held open, so that is also where the item is moved from.
        guard let parent = Self.realPath((path as NSString).deletingLastPathComponent) else {
            throw trashError(errno, path: path)
        }
        let directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw trashError(errno, path: path) }
        defer { close(directory) }
        // The path was repointed between the `lstat` and the `open`: what is
        // in this directory under the name is not what was looked at.
        guard Self.entry(name, in: directory, is: item) else { throw trashError(ENOENT, path: path) }

        let resolved = parent == "/" ? "/" + name : parent + "/" + name
        let volume = TrashDirectory.Volume(device: item.st_dev, mount: mountID(parent))
        guard let trash = TrashDirectory.forItem(
            on: volume, at: resolved, dataHome: dataHome, mountID: mountID
        ) else {
            throw trashError(EXDEV, path: path)
        }

        let isDirectory = item.st_mode & S_IFMT == S_IFDIR
        let captured = ".terminal-trash-\(UUID().uuidString)"
        beforeCapture()
        guard moveWithoutReplacing(
            from: directory, name, to: directory, captured,
            isDirectory: isDirectory, noReplaceFlag: noReplaceFlag
        ) == 0 else {
            throw trashError(errno, path: path)
        }
        // Replaced in its own directory since it was looked at: what was
        // captured is something nobody confirmed, so it goes back.
        guard Self.entry(captured, in: directory, is: item) else {
            try putBack(captured, as: name, in: directory, path: path, noReplaceFlag: noReplaceFlag)
            throw trashError(ENOENT, path: path)
        }

        while true {
            let destination: (file: String, info: String)
            do {
                destination = try trash.claimName(for: resolved)
            } catch {
                try putBack(captured, as: name, in: directory, path: path, noReplaceFlag: noReplaceFlag)
                throw error
            }
            beforeMove()
            if moveWithoutReplacing(
                from: directory, captured, to: AT_FDCWD, destination.file,
                isDirectory: isDirectory, noReplaceFlag: noReplaceFlag
            ) == 0 { return destination.file }
            let failure = errno
            unlink(destination.info)
            // Something took the name after it was found free; take the next.
            guard failure == EEXIST else {
                try putBack(captured, as: name, in: directory, path: path, noReplaceFlag: noReplaceFlag)
                throw trashError(failure, path: path)
            }
        }
    }

    /// Returns a captured entry to its own name, never over anything that
    /// took the name meanwhile. Where it cannot go back, it stays under the
    /// private name, and the error names that, so it can be found.
    private nonisolated func putBack(
        _ captured: String, as name: String, in directory: Int32, path: String, noReplaceFlag: Bool
    ) throws {
        var current = stat()
        guard fstatat(directory, captured, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        guard moveWithoutReplacing(
            from: directory, captured, to: directory, name,
            isDirectory: current.st_mode & S_IFMT == S_IFDIR, noReplaceFlag: noReplaceFlag
        ) == 0 else {
            let held = ((path as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent(captured)
            throw trashError(errno, path: held)
        }
    }

    /// `realpath(3)`, as a `String`.
    private nonisolated static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether `name` in `directory` is still the entry `expected` describes.
    private nonisolated static func entry(_ name: String, in directory: Int32, is expected: stat) -> Bool {
        var current = stat()
        return fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && current.st_dev == expected.st_dev && current.st_ino == expected.st_ino
    }

    /// Renames `name` in `source` to `destination` in `target` without ever
    /// replacing what is already there, failing with `EEXIST` instead:
    /// `renameat2` with `RENAME_NOREPLACE`, looked up at run time because
    /// Swift's Glibc module does not declare it. Either way the rename is
    /// one step, so what it moves is whatever the name held at that instant
    /// — the caller checks what that was.
    ///
    /// Where the flag is missing, or the file system refuses it, the name is
    /// still taken only if it is free, and never by a hard link and an
    /// unlink of the source by name, which deletes whatever was renamed over
    /// the source in between: a placeholder is made at the destination —
    /// an empty file, or an empty directory for a directory, each made
    /// exclusively, so failing on a name that exists — and the item renamed
    /// onto it, the one thing `rename` then replaces being that placeholder,
    /// just made. What remains is the instant between making it and the
    /// rename, on a name in the Trash or a private one nobody else has had a
    /// chance to learn.
    private nonisolated func moveWithoutReplacing(
        from source: Int32, _ name: String, to target: Int32, _ destination: String,
        isDirectory: Bool, noReplaceFlag: Bool
    ) -> Int32 {
        typealias RenameAt2 = @convention(c) (
            Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32
        ) -> Int32
        let noReplace: UInt32 = 1 // RENAME_NOREPLACE in <linux/fs.h>
        if noReplaceFlag, let symbol = dlsym(nil, "renameat2") {
            let renameAt2 = unsafeBitCast(symbol, to: RenameAt2.self)
            let result = renameAt2(source, name, target, destination, noReplace)
            if result == 0 || (errno != EINVAL && errno != ENOSYS) { return result }
        }

        if isDirectory {
            guard mkdirat(target, destination, 0o700) == 0 else { return -1 }
        } else {
            let placeholder = openat(
                target, destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600
            )
            guard placeholder >= 0 else { return -1 }
            close(placeholder)
        }
        var made = stat()
        guard fstatat(target, destination, &made, AT_SYMLINK_NOFOLLOW) == 0 else { return -1 }
        guard renameat(source, name, target, destination) == 0 else {
            let failure = errno
            // Only the placeholder this call made is taken back — and a
            // directory only with `rmdir`'s semantics, which refuse one with
            // anything in it.
            if Self.entry(destination, in: target, is: made) {
                unlinkat(target, destination, isDirectory ? AT_REMOVEDIR : 0)
            }
            errno = failure
            return -1
        }
        return 0
    }

    private nonisolated func trashError(_ code: Int32, path: String) -> CocoaError {
        let kind: CocoaError.Code = switch code {
        case ENOENT: .fileNoSuchFile
        case EACCES, EPERM, EROFS: .fileWriteNoPermission
        default: .fileWriteUnknown
        }
        return CocoaError(kind, userInfo: [
            NSFilePathErrorKey: path,
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
        ])
    }
}

/// The kernel's number for the mount `path` is on, which tells bind mounts of
/// one file system apart where `st_dev` cannot, though `rename` between them
/// fails with `EXDEV` all the same. `statx` with `STATX_MNT_ID` (Linux 5.8),
/// looked up at run time and read at its fixed offset because Swift's Glibc
/// module does not declare it; `nil` where the kernel does not report it.
nonisolated func kernelMountID(of path: String) -> UInt64? {
    typealias Statx = @convention(c) (
        Int32, UnsafePointer<CChar>, Int32, UInt32, UnsafeMutableRawPointer
    ) -> Int32
    let mountIDMask: UInt32 = 0x1000 // STATX_MNT_ID in <linux/stat.h>
    guard let symbol = dlsym(nil, "statx") else { return nil }
    let statx = unsafeBitCast(symbol, to: Statx.self)
    // `struct statx` is 256 bytes: `stx_mask` leads it, `stx_mnt_id` is at 144.
    return withUnsafeTemporaryAllocation(byteCount: 256, alignment: 8) { buffer in
        guard let base = buffer.baseAddress,
              statx(AT_FDCWD, path, 0, mountIDMask, base) == 0,
              base.load(as: UInt32.self) & mountIDMask != 0
        else { return nil }
        return base.load(fromByteOffset: 144, as: UInt64.self)
    }
}

/// One trash directory: `files/` holds the trashed items and `info/` a
/// `.trashinfo` per item recording where it came from and when.
private nonisolated struct TrashDirectory {
    let root: String
    /// What `Path=` is relative to: nothing for the home trash, which records
    /// absolute paths, and the mount point for a per-mount trash.
    let topDirectory: String?

    /// Where a path lives, as far as `rename` is concerned: the file system,
    /// and the mount, since a bind mount shares its file system's `st_dev`.
    struct Volume: Equatable {
        let device: dev_t
        let mount: UInt64?
    }

    /// The trash an item on `volume` belongs in, created if it is the user's
    /// own and missing.
    static func forItem(
        on volume: Volume, at path: String, dataHome: String, mountID: (String) -> UInt64?
    ) -> TrashDirectory? {
        // The data directory itself may not exist yet on a fresh account.
        try? FileManager.default.createDirectory(
            atPath: dataHome, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let home = TrashDirectory(root: dataHome + "/Trash", topDirectory: nil)
        if home.prepare(), volumeOf(home.root, mountID: mountID) == volume { return home }

        let top = mountPoint(
            of: (path as NSString).deletingLastPathComponent, volume: volume, mountID: mountID
        )
        let uid = getuid()
        // An administrator-made `.Trash` counts only when it is a real
        // directory with the sticky bit set, so other users cannot remove
        // what is in it; a symlink there could point the rename anywhere.
        var shared = stat()
        if lstat(top + "/.Trash", &shared) == 0,
           shared.st_mode & S_IFMT == S_IFDIR, shared.st_mode & S_ISVTX != 0 {
            let candidate = TrashDirectory(root: "\(top)/.Trash/\(uid)", topDirectory: top)
            if candidate.prepare() { return candidate }
        }
        let own = TrashDirectory(root: "\(top)/.Trash-\(uid)", topDirectory: top)
        return own.prepare() ? own : nil
    }

    /// Creates `files/` and `info/` as needed, private to the user, and
    /// confirms the result is a directory this user owns rather than
    /// something planted in its place.
    private func prepare() -> Bool {
        for directory in [root, root + "/files", root + "/info"] {
            if mkdir(directory, 0o700) != 0, errno != EEXIST { return false }
            var status = stat()
            guard lstat(directory, &status) == 0,
                  status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid()
            else { return false }
        }
        return true
    }

    /// Reserves a name for `path` by creating its `.trashinfo` exclusively —
    /// the specification's lock, so two trashings of same-named items never
    /// pick the same slot — and returns where the item and its record go. A
    /// name whose `files/` entry exists is passed over even when its record
    /// is missing: an item left without one, by a crash or another program,
    /// is still someone's, and the rename would replace it.
    func claimName(for path: String) throws -> (file: String, info: String) {
        let name = (path as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        let record = Array(trashInfo(for: path).utf8)
        for attempt in 0..<10_000 {
            let candidate = attempt == 0
                ? name
                : suffix.isEmpty ? "\(base) \(attempt)" : "\(base) \(attempt).\(suffix)"
            let info = "\(root)/info/\(candidate).trashinfo"
            let descriptor = open(info, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: info])
            }
            let file = "\(root)/files/\(candidate)"
            var existing = stat()
            if lstat(file, &existing) == 0 || errno != ENOENT {
                close(descriptor)
                unlink(info)
                continue
            }
            let written = record.withUnsafeBytes { bytes in
                Glibc.write(descriptor, bytes.baseAddress, bytes.count)
            }
            close(descriptor)
            guard written == record.count else {
                unlink(info)
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: info])
            }
            return (file, info)
        }
        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: path])
    }

    private func trashInfo(for path: String) -> String {
        var recorded = path
        if let topDirectory, path.hasPrefix(topDirectory + "/") {
            recorded = String(path.dropFirst(topDirectory.count + 1))
        }
        // URL escaping with `/` kept, as the specification asks.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "%;?#")
        let escaped = recorded.addingPercentEncoding(withAllowedCharacters: allowed) ?? recorded
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return "[Trash Info]\nPath=\(escaped)\nDeletionDate=\(formatter.string(from: Date()))\n"
    }

    private static func volumeOf(_ path: String, mountID: (String) -> UInt64?) -> Volume? {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        return Volume(device: status.st_dev, mount: mountID(path))
    }

    /// The highest directory above `directory` still on `volume`.
    private static func mountPoint(
        of directory: String, volume: Volume, mountID: (String) -> UInt64?
    ) -> String {
        var current = (directory as NSString).standardizingPath
        while current != "/" {
            let parent = (current as NSString).deletingLastPathComponent
            guard volumeOf(parent, mountID: mountID) == volume else { break }
            current = parent
        }
        return current
    }
}
#endif
