//
//  FileConfinement.swift
//  TerminalLinux
//
//  New on Linux: macOS opens a file the user chose by its path, and reads
//  and saves through that path from then on.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalResources

/// A local file as it was checked the moment the user chose to open it —
/// from the palette, the Files panel or a terminal's link — and the
/// directory it must stay inside from then on. A file opened any other way
/// is held to a directory too: a comparison's to its repository, a restored
/// tab's to its project, any other to its own directory — checked when the
/// document is made, the nearest thing to a choice those have.
///
/// Choosing a file and reading it are moments apart, and saving it comes
/// later still. A program in the project can swap the file, or a directory
/// above it, for a link out of the project in between: the path would then
/// open — and a save overwrite — whatever the link names, under the chosen
/// file's name. So the check and the use are made one:
/// - The first read opens the path and checks the descriptor it got: the
///   very file that was checked (device and inode), and — by the kernel's
///   own name for that descriptor — inside `root`. Anything else is not
///   shown at all.
/// - Every later read checks its descriptor against `root` the same way,
///   but not the inode: an agent's atomic save gives the file a new one.
/// - A save opens the directory the bytes will land in, checks the
///   kernel's name for that descriptor against `root`, and writes through
///   the descriptor (`/proc/self/fd/<n>/<name>`), so a directory swapped
///   after the check cannot carry the save elsewhere. The name in it must
///   be a regular file, or nothing when a deleted file is made again; the
///   writer checks it is still that file when it opens or replaces it
///   (`FileWriter.Expectation`).
///
/// What remains: the name itself can be swapped in the instant between the
/// writer's last look and its rename — which replaces the name, whatever it
/// is, and so never writes outside — and an in-place overwrite checks the
/// descriptor it opened. A file system mounted over a directory inside the
/// root is inside the root. And a hard link is the same file under another
/// name, which may be outside: no check of this name can see it, so a
/// document asks before the first save of a file with several
/// (`FileDocument.hardLinksMessage`) rather than refusing what is often a
/// deliberate setup.
public nonisolated struct FileConfinement: Equatable, Sendable {
    /// The directory, every link resolved, that the file must stay inside.
    public private(set) var root: String
    /// The file that was checked; nil once it has been read, or when there
    /// was no file to check.
    private(set) var identity: Identity?

    struct Identity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    init(root: String, identity: Identity?) {
        self.root = root
        self.identity = identity
    }

    /// `path` confined to `root`, if it is a regular file there now —
    /// every link on the way resolved, the directories above it included.
    /// What the palette opens: its index lists only such files.
    public static func file(_ path: String, inside root: String) -> FileConfinement? {
        guard let root = resolved(root), let target = resolved(path), contains(target, in: root),
              let identity = regularFile(at: target)
        else { return nil }
        return FileConfinement(root: root, identity: identity)
    }

    /// What a file opened from the Files panel or a terminal's link is
    /// held to: inside `root` when it lies there; a link that leads out of
    /// it — which the user can see, and chose — to the directory it leads
    /// to. With nothing at the path that could be checked, the directory
    /// the path names, so a link put there later cannot lead out either.
    public static func forOpening(_ path: String, under root: String?) -> FileConfinement {
        forOpening(path, underAnyOf: root.map { [$0] } ?? [])
    }

    /// `forOpening(_:under:)` with several folders the file may belong to —
    /// a restored tab's project: its pinned directory and its terminals'
    /// repositories — the first that holds it taken; none, the file's own
    /// directory, or where a link leads.
    public static func forOpening(_ path: String, underAnyOf roots: [String]) -> FileConfinement {
        let resolvedRoots = roots.compactMap(resolved)
        if let target = resolved(path), let identity = regularFile(at: target) {
            if let root = resolvedRoots.first(where: { contains(target, in: $0) }) {
                return FileConfinement(root: root, identity: identity)
            }
            return FileConfinement(root: parent(of: target), identity: identity)
        }
        let directory = parent(of: path)
        let resolvedDirectory = resolved(directory) ?? directory
        if let root = resolvedRoots.first(where: { contains(resolvedDirectory, in: $0) }) {
            return FileConfinement(root: root, identity: nil)
        }
        return FileConfinement(root: resolvedDirectory, identity: nil)
    }

    /// Why a read or a save was refused.
    enum Violation: Error, Equatable {
        /// What the path names now lies outside `root`.
        case outside
        /// The path names another file than the one checked.
        case replaced

        var message: String {
            switch self {
            case .outside: FileConfinement.outsideMessage
            case .replaced: FileConfinement.replacedMessage
            }
        }
    }

    /// Whether the open `descriptor`, whose `fstat` is `status`, may be
    /// read: the file checked, while it has not been read yet, and inside
    /// `root` by the kernel's own name for it.
    func admit(_ descriptor: Int32, _ status: stat) throws {
        if let identity, UInt64(status.st_dev) != identity.device || UInt64(status.st_ino) != identity.inode {
            throw Violation.replaced
        }
        guard let opened = Self.kernelPath(of: descriptor), Self.contains(opened, in: root) else {
            throw Violation.outside
        }
    }

    /// After the first read: what was checked has been shown, and from now
    /// on the file may be replaced the ordinary way.
    mutating func noteRead() {
        identity = nil
    }

    /// A rename Terminal itself made — the Files panel's — moved the file
    /// to `newPath`, which may be outside the old root: the user's own
    /// move, so the file is held to its new place instead.
    mutating func noteMoved(to newPath: String) {
        let directory = Self.parent(of: newPath)
        let resolvedDirectory = Self.resolved(directory) ?? directory
        if !Self.contains(resolvedDirectory, in: root) { root = resolvedDirectory }
    }

    /// Writes `data` to `target` — the file the document's path leads to,
    /// its links resolved — through a descriptor of its directory, once
    /// that directory is proven inside `root`; see the type's comment.
    func write(_ data: Data, toResolved target: String) throws -> DiskFingerprint? {
        let name = (target as NSString).lastPathComponent
        let directory = open(Self.parent(of: target), Self.pathOnly | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw FileWriter.Failure(message: String(cString: strerror(errno))) }
        defer { close(directory) }
        guard let real = Self.kernelPath(of: directory), Self.contains(real, in: root) else { throw Violation.outside }
        var leaf = stat()
        let expectation: FileWriter.Expectation
        if fstatat(directory, name, &leaf, AT_SYMLINK_NOFOLLOW) == 0 {
            guard leaf.st_mode & S_IFMT == S_IFREG else { throw Violation.replaced }
            expectation = .file(device: UInt64(leaf.st_dev), inode: UInt64(leaf.st_ino))
        } else if errno == ENOENT {
            expectation = .nothing
        } else {
            throw FileWriter.Failure(message: String(cString: strerror(errno)))
        }
        let pinned = "/proc/self/fd/\(directory)"
        do {
            return try FileWriter.write(data, toResolved: pinned + "/" + name, expecting: expectation)
        } catch let failure as FileWriter.Failure {
            // A path the user can find: the kept copy an in-place save
            // names is in that directory, not under this process's `/proc`.
            throw FileWriter.Failure(message: failure.message.replacingOccurrences(of: pinned, with: real))
        }
    }

    // MARK: - Paths

    /// `O_PATH`, which Swift's Glibc module leaves out (it needs
    /// `_GNU_SOURCE`): a descriptor that names the directory without
    /// opening it for reading, so one this user can only search works too.
    /// The same value on every Linux architecture Terminal builds for.
    private static let pathOnly: Int32 = 0o10000000

    /// `realpath`: every link resolved, `.` and `..` gone. Nil when some
    /// part of it does not exist.
    static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    /// What the kernel calls the file `descriptor` has open: where it is
    /// now, not where it was looked up. Nil when `/proc` cannot say — then
    /// nothing is admitted.
    static func kernelPath(of descriptor: Int32) -> String? {
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(descriptor)"),
              path.hasPrefix("/"), !path.hasSuffix(" (deleted)")
        else { return nil }
        return path
    }

    static func contains(_ path: String, in root: String) -> Bool {
        root == "/" ? path.hasPrefix("/") : path == root || path.hasPrefix(root + "/")
    }

    private static func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private static func regularFile(at path: String) -> Identity? {
        var status = stat()
        guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        return Identity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
    }

    // MARK: - Messages

    /// Shown in place of a file, and as a save's error, when what its path
    /// names now lies outside the folder it was opened from.
    public static var outsideMessage: String {
        AppLocalization.string(
            "This file now leads outside the folder it was opened from, so Terminal won’t read or save it.",
            comment: "Shown instead of a file, or as a save error, when the file or a folder above it was replaced by a link out of the folder the file was opened from."
        )
    }

    /// Shown in place of a file replaced between being chosen and read.
    public static var replacedMessage: String {
        AppLocalization.string(
            "This file was replaced after you chose it, so Terminal didn’t open it.",
            comment: "Shown instead of a file that another program replaced between the user choosing it and Terminal reading it."
        )
    }
}
