//
//  AgentFileSystem.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore

/// The few file operations the integration installers make, each on one
/// path: nothing here deletes a tree. A folder goes only with `rmdir`, which
/// refuses one that is not empty, and a file only by `unlink` of the exact
/// path a check just judged to be Terminal's.
nonisolated enum AgentFileSystem {
    enum Kind: Equatable {
        case file, directory, link, other
    }

    /// What is at `url` without following a final link; nil when nothing.
    static func kind(_ url: URL) -> Kind? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .link
        default: return .other
        }
    }

    /// Whether `url` is a directory, following links — an agent's config
    /// folder may be one.
    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// A link's target as written, resolved against the link's folder when
    /// relative.
    static func linkTarget(_ url: URL) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(url.path, &buffer, buffer.count - 1)
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return url.deletingLastPathComponent().appendingPathComponent(path)
    }

    /// The fully resolved path of an existing `url`.
    static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A regular file reached through `url`, following links, when it is at
    /// most `limit` bytes; nil for anything else or anything larger. Read
    /// by `readRegularFilePrefix`, which checks the type on the descriptor
    /// it reads, so a FIFO swapped in after a check cannot block the read;
    /// one byte past the limit says the file is larger.
    static func smallFile(_ url: URL, limit: Int = 256 * 1024) -> Data? {
        guard let data = readRegularFilePrefix(at: url, maxBytes: limit + 1) else { return nil }
        return data.count <= limit ? data : nil
    }

    static func unlink(_ url: URL) throws {
        guard Glibc.unlink(url.path) == 0 else { throw posix("unlink", url) }
    }

    /// Removes `url` if it is an empty folder; anything else stays.
    @discardableResult
    static func removeIfEmpty(_ url: URL) -> Bool {
        guard kind(url) == .directory else { return false }
        return rmdir(url.path) == 0
    }

    /// Opens `directory` for writing in, from the base `staysInside` holds
    /// it to (the home, or a configured location outside it), one folder at
    /// a time, each relative to the descriptor of the one above. A missing
    /// folder is made (`mkdirat`, told to `journal`) when `creating`, and
    /// opened without following a link, so one swapped in for it is never
    /// followed. An existing link on the way — a dotfiles folder — is
    /// followed only as far as the folder it opens, whose real place, read
    /// from that descriptor, must be inside the base: what is checked and
    /// what is written in are the same folder. Nil when a folder is missing
    /// and not `creating`.
    ///
    /// The pathname check alone (`staysInside`) left a gap: a folder missing
    /// at the check and a link out of the home by the write had the rest of
    /// the path made through the link.
    static func openInside(
        home: URL, root: URL, directory: URL, creating: Bool, journal: AgentInstallJournal? = nil,
        refusal: String
    ) throws -> AgentDirectory? {
        let homePath = home.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let base = rootPath == homePath || rootPath.hasPrefix(homePath + "/") ? home : root
        let basePath = base.standardizedFileURL.path
        let target = directory.standardizedFileURL.path
        guard target == basePath || target.hasPrefix(basePath + "/") else {
            throw AgentIntegrationError(AgentText.outsideHome(refusal))
        }
        guard var current = AgentDirectory.open(base) else {
            if !creating, kind(base) == nil { return nil }
            throw posix("open", base)
        }
        // The base as the kernel has it once open: the place every folder
        // below must stay inside.
        guard let resolvedBase = current.realPath else { throw posix("open", base) }
        let inside = { (path: String) in
            resolvedBase == "/" || path == resolvedBase || path.hasPrefix(resolvedBase + "/")
        }

        for component in target.dropFirst(basePath.count).split(separator: "/").map(String.init) {
            if let next = try current.existingDirectory(component, insideBase: inside, refusal: refusal) {
                current = next
                continue
            }
            guard creating else { return nil }
            let parent = current
            journal?.beforeMaking?(parent.path.appendingPathComponent(component))
            switch try parent.makeDirectory(component) {
            case .made(let made):
                journal?.record(.directory(in: parent, name: component))
                current = made
            case .taken:
                // Made meanwhile by someone else: judged like any folder found.
                guard let next = try parent.existingDirectory(component, insideBase: inside, refusal: refusal)
                else { throw AgentIntegrationError(AgentText.outsideHome(refusal)) }
                current = next
            case .replaced:
                // Made, then replaced — by a link, say — before it was opened.
                journal?.record(.directory(in: parent, name: component))
                throw AgentIntegrationError(AgentText.outsideHome(refusal))
            }
        }
        return current
    }

    static func posix(_ operation: String, _ url: URL) -> Error {
        AgentIntegrationError("\(operation) \(url.path): \(String(cString: strerror(errno)))")
    }

    /// Whether writing at `url` stays inside `home`: every folder on the way
    /// down that exists, resolved through any link, must still be inside
    /// the resolved home. A configured location outside the home (an
    /// agent's `…_HOME` variable) is held to staying inside itself instead.
    /// New on Linux: macOS follows links wherever they go, which would let
    /// a link planted in the home folder steer Terminal's writes anywhere
    /// the user can write.
    ///
    /// By path, so only the check before anything is written, which gives
    /// the refusal for every destination at once; the writes themselves
    /// hold to the same rule through descriptors (`openInside`).
    static func staysInside(home: URL, root: URL, writing url: URL) -> Bool {
        let homePath = home.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let base = rootPath == homePath || rootPath.hasPrefix(homePath + "/") ? home : root
        guard let resolvedBase = realPath(base) ?? (kind(base) == nil ? base.standardizedFileURL.path : nil) else {
            return false
        }
        // The folders between the base and the file, never the file itself:
        // that is the link Terminal makes, pointing into the app.
        let basePath = base.standardizedFileURL.path
        let target = url.standardizedFileURL.path
        guard target.hasPrefix(basePath + "/") else { return false }
        var current = base
        let components = target.dropFirst(basePath.count + 1).split(separator: "/").dropLast()
        for component in components {
            current = current.appendingPathComponent(String(component))
            guard kind(current) != nil else { break }
            guard let resolved = realPath(current),
                  resolved == resolvedBase || resolved.hasPrefix(resolvedBase + "/")
            else { return false }
        }
        return true
    }
}

/// A folder held open by its descriptor: what is made, renamed or removed
/// in it lands in this folder whatever its path names by then, so a folder
/// on the way replaced by a link meanwhile never redirects a write. Every
/// call here acts on one entry and never follows a link at it.
///
/// The checks that read by path (`AgentIntegrationLink.isManaged`,
/// `AgentSkillLinks.state`) are given `url(_:)`, a path through
/// `/proc/self/fd` that reaches the entry of this very folder.
nonisolated final class AgentDirectory {
    /// The path it was reached by, for messages.
    let path: URL
    private let descriptor: Int32

    private init(descriptor: Int32, path: URL) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit {
        close(descriptor)
    }

    /// Opens `url` following any link: only for the base a walk starts from
    /// (`AgentFileSystem.openInside`), or a folder Terminal owns.
    static func open(_ url: URL) -> AgentDirectory? {
        let descriptor = Glibc.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        return descriptor >= 0 ? AgentDirectory(descriptor: descriptor, path: url.standardizedFileURL) : nil
    }

    /// Where the folder is now, as the kernel has it.
    var realPath: String? {
        AgentFileSystem.linkTarget(URL(fileURLWithPath: "/proc/self/fd/\(descriptor)"))?.path
    }

    /// A path reaching `name` in this folder and no other.
    func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/proc/self/fd/\(descriptor)", isDirectory: true).appendingPathComponent(name)
    }

    func kind(_ name: String) -> AgentFileSystem.Kind? {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .link
        default: return .other
        }
    }

    /// The folder `name`, never through a link: nil when nothing is there;
    /// a link or anything else there throws.
    func directory(_ name: String) throws -> AgentDirectory? {
        let opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if opened >= 0 { return AgentDirectory(descriptor: opened, path: path.appendingPathComponent(name)) }
        if errno == ENOENT { return nil }
        throw failure("open", name)
    }

    /// The folder `name` for a walk from a base: a link is followed only to
    /// a folder whose real place `insideBase` accepts. Nil when nothing is
    /// there.
    fileprivate func existingDirectory(
        _ name: String, insideBase: (String) -> Bool, refusal: String
    ) throws -> AgentDirectory? {
        guard kind(name) == .link else { return try directory(name) }
        let opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard opened >= 0 else {
            if errno == ENOENT { return nil }
            throw failure("open", name)
        }
        let folder = AgentDirectory(descriptor: opened, path: path.appendingPathComponent(name))
        guard let real = folder.realPath, insideBase(real) else {
            throw AgentIntegrationError(AgentText.outsideHome(refusal))
        }
        return folder
    }

    enum Made {
        case made(AgentDirectory)
        /// Something already has the name.
        case taken
        /// Made, then something else took the name before it was opened.
        case replaced
    }

    /// Makes the folder `name` (0755) and opens what it made, never through
    /// a link.
    func makeDirectory(_ name: String) throws -> Made {
        guard mkdirat(descriptor, name, 0o755) == 0 else {
            if errno == EEXIST { return .taken }
            throw failure("mkdir", name)
        }
        let opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { return .replaced }
        // As `FileManager`'s `posixPermissions` did: the umask does not
        // narrow what agents must be able to read.
        fchmod(opened, 0o755)
        return .made(AgentDirectory(descriptor: opened, path: path.appendingPathComponent(name)))
    }

    /// The folder `name`, made when missing; a link or anything else there
    /// is not Terminal's to write through.
    func directoryMaking(_ name: String) throws -> AgentDirectory {
        let refusal = AgentIntegrationError(AgentText.notManaged(path.appendingPathComponent(name).path))
        if let kind = kind(name), kind != .directory { throw refusal }
        if let existing = try directory(name) { return existing }
        guard case .made(let made) = try makeDirectory(name) else { throw refusal }
        return made
    }

    func symlink(_ name: String, to target: URL) throws {
        guard symlinkat(target.path, descriptor, name) == 0 else { throw failure("symlink", name) }
    }

    /// Renames within this folder, never over anything. Every move the
    /// installer makes is into a name it has just vacated or a fresh hidden
    /// one, and a plain `rename` would silently replace whatever another
    /// program created at the name in between — a user's file in place of
    /// Terminal's link moved aside a moment before. Something there by then
    /// is the refusal `notManaged`, and the caller rolls back.
    ///
    /// `renameat2` with `RENAME_NOREPLACE` decides in the one call. On a
    /// filesystem without it, a file or link is linked under `to` — which
    /// fails on an existing name just the same — and then unlinked under
    /// `from`; a folder cannot be linked, so it is refused there.
    func rename(_ from: String, _ to: String) throws {
        if let renameNoReplace = Self.renameNoReplace {
            if renameNoReplace(descriptor, from, descriptor, to, Self.renameNoReplaceFlag) == 0 { return }
            if errno == EEXIST { throw appeared(to) }
            guard errno == EINVAL || errno == ENOSYS else { throw failure("rename", from) }
        }
        try renameByLinking(from, to)
    }

    /// Renames `from` over the file or link at `to`, in one step; fails on a
    /// folder that is not empty. Only for `--force`, whose point is to
    /// replace the entry the user changed (`AgentSkillCommand.repair`);
    /// every other move is `rename`.
    func renameReplacing(_ from: String, over to: String) throws {
        guard renameat(descriptor, from, descriptor, to) == 0 else { throw failure("rename", from) }
    }

    /// `rename` on a filesystem without `RENAME_NOREPLACE`: `from` linked
    /// as `to`, which fails on an existing name, then unlinked. A file or a
    /// link only.
    func renameByLinking(_ from: String, _ to: String) throws {
        guard let kind = kind(from), kind != .directory else {
            errno = kind == nil ? ENOENT : EISDIR
            throw failure("rename", from)
        }
        // No AT_SYMLINK_FOLLOW: a link is linked as the link, not its target.
        guard linkat(descriptor, from, descriptor, to, 0) == 0 else {
            if errno == EEXIST { throw appeared(to) }
            throw failure("link", from)
        }
        // Both names are the one entry now. Should the old one not go, it
        // stays beside the new rather than risk unlinking a `to` something
        // else has taken since.
        guard unlinkat(descriptor, from, 0) == 0 else { throw failure("unlink", from) }
    }

    /// The refusal for a name another program took while it was vacated.
    private func appeared(_ name: String) -> Error {
        AgentIntegrationError(AgentText.notManaged(path.appendingPathComponent(name).path))
    }

    /// `RENAME_NOREPLACE`, from `<linux/fs.h>`.
    private static let renameNoReplaceFlag: UInt32 = 1

    private typealias RenameAt2 = @convention(c) (
        Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32
    ) -> Int32

    /// glibc's `renameat2` (2.28 and later), looked up once: Swift's Glibc
    /// module does not declare it, since `<stdio.h>` shows it only under
    /// `_GNU_SOURCE`. Nil without it, and `rename` links instead.
    private static let renameNoReplace: RenameAt2? = {
        guard let symbol = dlsym(nil, "renameat2") else { return nil }
        return unsafeBitCast(symbol, to: RenameAt2.self)
    }()

    /// Removes the file or link `name`; refuses a folder.
    func unlink(_ name: String) throws {
        guard unlinkat(descriptor, name, 0) == 0 else { throw failure("unlink", name) }
    }

    /// Removes `name` if it is an empty folder; anything else stays.
    @discardableResult
    func removeIfEmpty(_ name: String) -> Bool {
        unlinkat(descriptor, name, AT_REMOVEDIR) == 0
    }

    /// Writes a new file `name` — never over one, never through a link —
    /// with `permissions`. A file that could not be written whole is
    /// removed: it is the one just made.
    func createFile(_ name: String, contents: Data, permissions: mode_t) throws {
        let file = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        guard file >= 0 else { throw failure("create", name) }
        defer { close(file) }
        fchmod(file, permissions)
        let written = contents.withUnsafeBytes { buffer -> Bool in
            guard let start = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = Glibc.write(file, start + offset, buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard written else {
            let error = failure("write", name)
            unlinkat(descriptor, name, 0)
            throw error
        }
    }

    private func failure(_ operation: String, _ name: String) -> Error {
        AgentFileSystem.posix(operation, path.appendingPathComponent(name))
    }
}

/// What one enable wrote, so one that fails part-way takes back exactly
/// that and nothing else (`AgentIntegrations.setEnabled`): what it made
/// where nothing was — folders, skill folders, links — and what it replaced,
/// whose earlier entry (Terminal's, of an older build) waits under a hidden
/// sibling name until the whole enable has gone through. Without that kept
/// copy, an enable that failed after updating an entry left the setting
/// off with the entry silently changed.
///
/// Taking back never deletes a tree: a link goes only if it is still
/// Terminal's, a skill folder only entry by entry while it is still exactly
/// what Terminal wrote, and a folder only with `rmdir`, when empty. Each
/// entry holds the folder it is in open, so taking back acts there.
nonisolated final class AgentInstallJournal {
    enum Entry {
        case directory(in: AgentDirectory, name: String)
        case skill(in: AgentDirectory, name: String, sources: [String: URL])
        case link(in: AgentDirectory, name: String, AgentIntegrationLink)
        /// Terminal's earlier skill folder, `previous` against these
        /// sources, kept as `kept` beside the one written over it.
        case replacedSkill(
            in: AgentDirectory, name: String, kept: String, sources: [String: URL],
            previous: KeroAutomationSkill.InstallationState
        )
        /// Terminal's earlier link or copy, kept as `kept`.
        case replacedLink(in: AgentDirectory, name: String, kept: String, AgentIntegrationLink)
    }

    private(set) var entries: [Entry] = []

    /// Called with each folder about to be made, for a test to stand in for
    /// another program racing the install — planting a link there.
    var beforeMaking: ((URL) -> Void)?

    /// Called with each name an entry has just been moved away from, before
    /// another is moved into it — by an install or by taking one back — for
    /// a test to stand in for another program creating a file there then.
    var vacated: ((URL) -> Void)?

    func record(_ entry: Entry) {
        entries.append(entry)
    }

    /// Takes back every entry, newest first, so a folder is reached after
    /// what was made in it, and puts each kept entry back under its name.
    /// Best effort: what cannot be taken back stays.
    func rollBack() {
        for entry in entries.reversed() {
            switch entry {
            case .directory(let parent, let name):
                parent.removeIfEmpty(name)
            case .skill(let parent, let name, let sources):
                try? AgentSkillLinks.removeInstalled(name, in: parent, sources: sources)
            case .link(let parent, let name, let kind):
                try? AgentIntegrationLinks.remove(name, in: parent, kind: kind)
            case .replacedSkill(let parent, let name, let kept, let sources, _):
                try? AgentSkillLinks.restore(name, from: kept, in: parent, sources: sources, vacated: vacated)
            case .replacedLink(let parent, let name, let kept, let kind):
                try? AgentIntegrationLinks.restore(name, from: kept, in: parent, kind: kind, vacated: vacated)
            }
        }
        entries = []
    }

    /// The enable went through: the kept entries go, each judged again
    /// first. Best effort, like taking back.
    func commit() {
        for entry in entries {
            switch entry {
            case .replacedSkill(let parent, _, let kept, let sources, let previous):
                AgentSkillLinks.discardKept(kept, in: parent, sources: sources, previous: previous)
            case .replacedLink(let parent, _, let kept, let kind):
                AgentIntegrationLinks.discardKept(kept, in: parent, kind: kind)
            case .directory, .skill, .link:
                break
            }
        }
        entries = []
    }
}

/// Why an install or removal did not happen, in words for Settings and for
/// `terminal +agent skill`, which prints it as `terminal: <description>`.
public nonisolated struct AgentIntegrationError: Error, LocalizedError, Equatable, CustomStringConvertible {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
    public var description: String { message }
}
