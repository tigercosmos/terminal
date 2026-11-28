//
//  DesktopEntry+Files.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import WorkspaceModel

/// How `DesktopEntry` reaches and changes its files: as `make install` does
/// (scripts/install-linux.sh), through real directories only from the data
/// directory down, and never over a file it did not check.
///
/// The data directory itself is the user's choice of place, so whatever
/// leads to it is theirs to have. Below it each directory is opened one
/// component at a time with `O_NOFOLLOW` — a symlinked `applications/` or
/// `icons/` is refused, never written through — and everything after is
/// done relative to the open directory, so a symlink swapped in above it
/// later leads nowhere.
///
/// What is left open, by design or because Linux gives no way around it:
///
/// - The names this makes for itself (`.terminal-desktop-entry.*`) are
///   unlinked by name once done with. A process that can write in the
///   user's own `applications/` could swap one in that moment — and could as
///   well have edited the entry itself.
/// - Killed mid-write, such a name stays behind, in no inventory. Nothing
///   reads it: it has neither the `.desktop` nor the `.png` ending.
extension DesktopEntry {
    /// Where a file of the entry goes: its directories below the data
    /// directory, and its name there.
    struct Place {
        let directories: [String]
        let name: String
        let file: URL
    }

    static func entryPlace(paths: AppPaths) -> Place {
        Place(directories: ["applications"], name: "\(AppPaths.applicationID).desktop", file: paths.desktopFile)
    }

    static func iconPlace(size: Int, paths: AppPaths) -> Place {
        Place(
            directories: ["icons", "hicolor", "\(size)x\(size)", "apps"], name: "\(AppPaths.applicationID).png",
            file: iconFile(size: size, paths: paths)
        )
    }

    /// The directory `components` below the data directory, opened through
    /// real directories only. A missing one is made when `create` is set —
    /// the data directory and its missing parents too, as `mkdir -p` would —
    /// and each made is returned as `created <path>`, outermost first;
    /// without `create`, a missing one makes the directory nil: nothing of
    /// the entry's can be there. Throws when one is a symlink or not a
    /// directory, having made nothing below it.
    static func openDirectory(
        _ components: [String], paths: AppPaths, create: Bool
    ) throws -> (directory: OpenedDirectory?, created: [String]) {
        var created: [String] = []
        let home = paths.dataHome.standardizedFileURL.path
        var descriptor = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT {
            guard create else { return (nil, created) }
            var missing: [String] = []
            var candidate = URL(fileURLWithPath: home)
            while access(candidate.path, F_OK) != 0, candidate.path != "/" {
                missing.append(candidate.path)
                candidate.deleteLastPathComponent()
            }
            for directory in missing.reversed() {
                if mkdir(directory, 0o755) == 0 {
                    created.append("created \(directory)")
                } else if errno != EEXIST {
                    throw DesktopEntryDirectoryError(path: directory, code: errno)
                }
            }
            descriptor = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw DesktopEntryDirectoryError(path: home, code: errno) }
        var current = OpenedDirectory(descriptor: descriptor, path: home)
        for component in components {
            let path = current.path + "/" + component
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            var next = openat(current.descriptor, component, flags)
            if next < 0, errno == ENOENT {
                guard create else { return (nil, created) }
                if mkdirat(current.descriptor, component, 0o755) == 0 {
                    created.append("created \(path)")
                } else if errno != EEXIST {
                    throw DesktopEntryDirectoryError(path: path, code: errno)
                }
                next = openat(current.descriptor, component, flags)
            }
            guard next >= 0 else { throw DesktopEntryDirectoryError(path: path, code: errno) }
            current = OpenedDirectory(descriptor: next, path: path)
        }
        return (current, created)
    }

    /// A file's identity, which tells the file that was checked from another
    /// one put at its name since.
    struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    /// What is at a name in an opened directory.
    enum Found {
        case absent
        /// A regular file, reached through no symlink, and what it holds.
        case file(FileIdentity, Data)
        /// Anything else, and why it is not this command's.
        case other(String)
    }
}

/// A directory opened through real directories only (`openDirectory`),
/// closed when the last reference to it goes.
final class OpenedDirectory {
    let descriptor: Int32
    let path: String

    /// Larger than any entry or icon this command writes, so never one.
    static let largestFile = 16 << 20

    init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit { close(descriptor) }

    func url(_ name: String) -> URL {
        URL(fileURLWithPath: path).appendingPathComponent(name)
    }

    /// What is at `name`, read through no symlink. Looked at before it is
    /// opened, so a FIFO or a device there is never opened at all.
    func found(_ name: String) -> DesktopEntry.Found {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .absent : .other("it cannot be read: \(String(cString: strerror(errno)))")
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .other("it is not a regular file") }
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard file >= 0 else {
            return errno == ENOENT ? .absent : .other("it cannot be read: \(String(cString: strerror(errno)))")
        }
        defer { close(file) }
        var opened = stat()
        // Another file put at the name between the look and the open.
        guard fstat(file, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_dev == info.st_dev, opened.st_ino == info.st_ino
        else { return .other("it is not a regular file") }
        guard opened.st_size <= Self.largestFile else { return .other("it is larger than anything this command writes") }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = read(file, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                return .other("it cannot be read: \(String(cString: strerror(errno)))")
            }
            data.append(contentsOf: buffer[..<count])
            guard data.count <= Self.largestFile else { return .other("it is larger than anything this command writes") }
        }
        return .file(DesktopEntry.FileIdentity(device: UInt64(opened.st_dev), inode: UInt64(opened.st_ino)), data)
    }

    /// Puts `data` at `name`: written under a new name of its own, made
    /// exclusively here, then linked to `name`, which fails when anything at
    /// all is there — so nothing is ever written over. `expected` is the file
    /// of this command's that the check found at `name`, if any: it is moved
    /// aside first and checked again there — the same file (`expected`),
    /// still its own (`isOwn`) — and only then is the new one linked in and
    /// it removed. Should it be another, it is put back, and this throws.
    func put(_ data: Data, as name: String, replacing expected: DesktopEntry.FileIdentity?, isOwn: (Data) -> Bool) throws {
        let new = try makeName()
        defer { unlinkFile(new.name) }
        var written = 0
        let wrote = data.withUnsafeBytes { bytes -> Bool in
            while written < bytes.count {
                let count = write(new.descriptor, bytes.baseAddress! + written, bytes.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                written += count
            }
            return true
        }
        let code = errno
        let finished = wrote && fchmod(new.descriptor, 0o644) == 0
        close(new.descriptor)
        guard finished else { throw DesktopEntryFileError(action: "write", file: url(name), code: wrote ? errno : code) }

        if let expected, let aside = try moveAside(name) {
            guard case .file(let identity, let bytes) = found(aside), identity == expected, isOwn(bytes) else {
                throw DesktopEntryFileError(action: "replace", file: url(name), reason: changed(aside, restoredAs: name))
            }
            guard linkat(descriptor, new.name, descriptor, name, 0) == 0 else {
                let code = errno
                throw DesktopEntryFileError(
                    action: "write", file: url(name),
                    reason: code == EEXIST
                        ? "a file appeared there while installing, and nothing was put over it; "
                            + "the one installed before is at \(url(aside).path)"
                        : String(cString: strerror(code))
                )
            }
            unlinkFile(aside)
            return
        }
        guard linkat(descriptor, new.name, descriptor, name, 0) == 0 else {
            let code = errno
            throw DesktopEntryFileError(
                action: "write", file: url(name),
                reason: code == EEXIST ? "a file appeared there while installing; nothing was put over it" : String(cString: strerror(code))
            )
        }
    }

    /// Removes the file at `name` the check found to be this command's
    /// (`expected`): moved aside first, checked again there, and only then
    /// unlinked — or put back when it is another file by now. False when
    /// nothing is there.
    func remove(_ name: String, verified expected: DesktopEntry.FileIdentity, isOwn: (Data) -> Bool) throws -> Bool {
        guard let aside = try moveAside(name) else { return false }
        guard case .file(let identity, let bytes) = found(aside), identity == expected, isOwn(bytes) else {
            throw DesktopEntryFileError(action: "remove", file: url(name), reason: changed(aside, restoredAs: name))
        }
        guard unlinkFile(aside) == 0 else {
            throw DesktopEntryFileError(action: "remove", file: url(aside), code: errno)
        }
        return true
    }

    /// Moves whatever is at `name` to a new name beside it, replacing only
    /// the empty file made for it just now — so nothing at `name` is lost,
    /// whatever it turns out to be. Nil when nothing is there.
    private func moveAside(_ name: String) throws -> String? {
        let placeholder = try makeName()
        close(placeholder.descriptor)
        if renameat(descriptor, name, descriptor, placeholder.name) == 0 { return placeholder.name }
        let code = errno
        unlinkFile(placeholder.name)
        if code == ENOENT { return nil }
        throw DesktopEntryFileError(action: "move aside", file: url(name), code: code)
    }

    /// Puts what was moved to `aside` back at `name`, unless something is
    /// there by now — never replaced — and says which.
    private func changed(_ aside: String, restoredAs name: String) -> String {
        if linkat(descriptor, aside, descriptor, name, 0) == 0 {
            unlinkFile(aside)
            return "it changed after it was checked, and was left as it is"
        }
        return "it changed after it was checked, and is now at \(url(aside).path)"
    }

    /// Unlinks the one file at `name` here, through this directory's
    /// descriptor: `/proc/self/fd/N` is the open directory itself, which the
    /// kernel follows to it rather than by its path, so this is the `*at`
    /// removal relative to it — with `unlink(2)`, which fails on a directory
    /// and so can never take a tree, as the package's tree-removal scan
    /// demands of everything the app and its checks run.
    @discardableResult
    private func unlinkFile(_ name: String) -> Int32 {
        unlink("/proc/self/fd/\(descriptor)/\(name)")
    }

    /// A new, empty file here under a name of this command's own, created
    /// exclusively and open for writing.
    private func makeName() throws -> (name: String, descriptor: Int32) {
        for _ in 0..<16 {
            let name = ".terminal-desktop-entry." + String(UInt64.random(in: 0...UInt64.max), radix: 16)
            let file = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file >= 0 { return (name, file) }
            guard errno == EEXIST else { throw DesktopEntryFileError(action: "write in", file: URL(fileURLWithPath: path), code: errno) }
        }
        throw DesktopEntryFileError(action: "write in", file: URL(fileURLWithPath: path), code: EEXIST)
    }
}

/// A directory on the way to the entry or an icon that is not a real one,
/// or could not be opened or made.
struct DesktopEntryDirectoryError: Error, CustomStringConvertible {
    let path: String
    let reason: String

    init(path: String, code: Int32) {
        self.path = path
        reason = code == ELOOP || code == ENOTDIR
            ? "it is a symlink or not a directory, and the entry and its icons are written only through real directories"
            : String(cString: strerror(code))
    }

    var description: String { "could not open \(path): \(reason)" }
}

/// A file the check passed that could still not be written, replaced or
/// removed — something put at its path since, say. What was done before it
/// stays done, as each line printed so far says.
struct DesktopEntryFileError: Error, CustomStringConvertible {
    let action: String
    let file: URL
    let reason: String

    init(action: String, file: URL, reason: String) {
        self.action = action
        self.file = file
        self.reason = reason
    }

    init(action: String, file: URL, code: Int32) {
        self.init(action: action, file: file, reason: String(cString: strerror(code)))
    }

    var description: String { "could not \(action) \(file.path): \(reason)" }
}
