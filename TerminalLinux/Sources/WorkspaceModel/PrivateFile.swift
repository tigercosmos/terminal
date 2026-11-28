//
//  PrivateFile.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// Writes a file only its owner can read, replacing it atomically.
///
/// macOS writes with `.atomic` and then sets 0600, which leaves the new file
/// readable under the umask for a moment. What goes through here — the
/// session snapshot, saved scrollback, a restored session's replay — holds
/// paths, keys and tokens that were on screen, so the temporary file is made
/// by `mkstemp` and set to 0600 on its descriptor before any byte is
/// written, then renamed over the target once its bytes are on disk.
///
/// A symlinked target — a state file kept in a dotfiles checkout — is
/// written through the link, as STYLE.md asks and the settings file does:
/// the rename lands on the file the link points to, in that file's
/// directory, so the link stays and the real file is the one that is
/// replaced atomically and left 0600. macOS's atomic write replaces the link
/// with a regular file instead.
///
/// Package-visible for the app's window-state file, which is written the
/// same way.
package nonisolated enum PrivateFile {
    /// Links followed before giving up, as the kernel's own limit for path
    /// resolution (`ELOOP`).
    private static let maximumLinkDepth = 40

    /// Writes `data` to `url`, creating its directory (0700) when missing.
    /// The directory of a symlink's target must already exist.
    package static func write(_ data: Data, to url: URL) throws {
        try AppPaths.createDirectory(at: url.deletingLastPathComponent())
        let destination = try resolvedDestination(of: url)
        let (descriptor, temporaryPath) = try makeTemporaryFile(beside: destination)
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            // On disk before the rename, so a crash leaves the old file or
            // the new one, never an empty one under the real name.
            try handle.synchronize()
            try handle.close()
            guard rename(temporaryPath, destination.path) == 0 else { throw currentError() }
        } catch {
            unlink(temporaryPath)
            throw error
        }
    }

    /// A new, empty file in `destination`'s directory, mode 0600, open for
    /// writing: its descriptor and path. `mkstemp` asks for 0600 but the
    /// umask still filters it, so the mode is set again on the descriptor:
    /// under a mask that clears the owner's bits the file would be 000 —
    /// written now through the open descriptor, unreadable at the next
    /// launch.
    static func makeTemporaryFile(beside destination: URL) throws -> (descriptor: Int32, path: String) {
        let directory = destination.deletingLastPathComponent()
        var template = Array(directory.appendingPathComponent(".\(destination.lastPathComponent).XXXXXX").path.utf8CString)
        let descriptor = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.map { mkstemp($0) } ?? -1
        }
        guard descriptor >= 0 else { throw currentError() }
        let path = template.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { String(cString: $0) } ?? ""
        }
        guard fchmod(descriptor, 0o600) == 0 else {
            let error = currentError()
            close(descriptor)
            unlink(path)
            throw error
        }
        return (descriptor, path)
    }

    /// The bytes of the file at `url`, following links, for a state or
    /// settings file read back at launch. Refused unless what is there is a
    /// regular file of at most `maximumSize` bytes: a multi-gigabyte file,
    /// a link to `/dev/zero` or a FIFO left at the path would otherwise
    /// exhaust memory or hang startup for good, since `Data(contentsOf:)`
    /// reads whatever it is handed until it ends.
    ///
    /// Opened non-blocking, so a FIFO with no writer is refused by `fstat`
    /// instead of holding the open; the flag does nothing to a regular file.
    /// Throws `ENOENT` when nothing is there (a dangling link included),
    /// `EISDIR` for a directory, `EINVAL` for anything else that is not a
    /// regular file, and `EFBIG` past the bound — checked on the size the
    /// file has and again on what is read, should it grow meanwhile.
    ///
    /// `verify`, when given, sees the open descriptor and its `fstat` before
    /// a byte is read, and throws to refuse it — a check on the file that
    /// was opened rather than on whatever the path names a moment later.
    static func readRegularFile(
        at url: URL, maximumSize: Int, verify: ((Int32, stat) throws -> Void)? = nil
    ) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw currentError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Read-only: a failed close loses nothing.
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw currentError() }
        switch status.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFDIR: throw POSIXError(.EISDIR)
        default: throw POSIXError(.EINVAL)
        }
        try verify?(descriptor, status)
        guard status.st_size <= maximumSize else { throw POSIXError(.EFBIG) }
        // One byte past the bound, so a file that grew is refused without
        // being read whole.
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else { throw POSIXError(.EFBIG) }
        return data
    }

    /// Puts what is at `source` at `aside`, replacing what was there: a
    /// state file kept apart so the next save cannot destroy it. Anything
    /// but a link is renamed — a FIFO or a directory too, which renaming
    /// never reads. A symlinked file is copied instead, at most
    /// `maximumSize` bytes, so the link stays and the next save writes
    /// through it. Throws when neither works, leaving `source` in place.
    static func moveAside(_ source: URL, to aside: URL, maximumSize: Int) throws {
        // `unlink`, not `removeItem`: a directory at `aside` is refused,
        // never deleted with its contents.
        guard unlink(aside.path) == 0 || errno == ENOENT else { throw currentError() }
        if isSymbolicLink(source) {
            try write(readRegularFile(at: source, maximumSize: maximumSize), to: aside)
        } else {
            guard rename(source.path, aside.path) == 0 else { throw currentError() }
        }
    }

    /// Whether `url` itself is a symbolic link, dangling or not.
    static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// The file a write to `url` should replace: `url` itself, or the end of
    /// the chain of links it starts — which need not exist yet, as writing
    /// through a dangling link creates its target. Only the last component
    /// is followed; a linked directory needs nothing, since the rename goes
    /// through it anyway.
    static func resolvedDestination(of url: URL) throws -> URL {
        var path = url.path
        // One look more than links followed: a chain of exactly
        // `maximumLinkDepth` links ends at a file the kernel would open.
        for _ in 0...maximumLinkDepth {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                return URL(fileURLWithPath: path)
            }
            // Not standardized: the kernel resolves `..` and the rest when
            // the path is used, and lexical cleanup could disagree with it.
            path = target.hasPrefix("/")
                ? target
                : ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
        }
        throw POSIXError(.ELOOP)
    }

    private static func currentError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
