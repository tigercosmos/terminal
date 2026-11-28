//
//  ProjectFileIndex.swift
//  TerminalLinux
//
//  The project file index of terminal/CommandPaletteView.swift at c8401e4
//  (`loadProjectFiles`, `gitProjectFilePaths`, `projectFiles(for:in:)`,
//  `enumeratedProjectFiles`, `fileIndexRoot`, `localIndexRoot`), local only.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// One file the palette can open. Its name and path are whatever is on
/// disk — untrusted text, shown only as plain text.
public nonisolated struct ProjectFile: Sendable {
    public let name: String
    /// Relative to the index root, `/`-separated.
    public let relativePath: String
    public let absolutePath: String
    /// The index root it was found under, as given.
    public let root: String
    /// The relative path prepared for scoring once, at index time, rather
    /// than on every keystroke.
    let text: FuzzyText
    /// Where the basename starts in `text`, in scalars.
    let nameRange: Range<Int>
    /// What breaks a tie in score: where a file manager would list this path
    /// among the index's files once `ProjectFileIndex.ordered` has run, and
    /// its place in the listing until then (`ProjectFileIndex.inListingOrder`).
    var order = 0

    init(relativePath: String, root: String) {
        self.relativePath = relativePath
        self.root = root
        let name = (relativePath as NSString).lastPathComponent
        self.name = name
        absolutePath = root == "/" ? "/" + relativePath : root + "/" + relativePath
        text = FuzzyText(relativePath)
        let nameLength = name.unicodeScalars.count
        nameRange = (text.count - nameLength)..<text.count
    }

    /// The directory part of the relative path, nil at the root.
    public var parentPath: String? {
        let parent = (relativePath as NSString).deletingLastPathComponent
        return parent.isEmpty ? nil : parent
    }
}

/// Lists a project's files off the main thread.
///
/// Git gives a fast, ignore-aware list inside a repository: tracked files
/// (submodules' too, when they are checked out) and untracked ones it does
/// not ignore. Anywhere else the directory is walked, skipping `.git`.
///
/// Bounded, since the root is wherever a terminal happens to be:
/// - at most `maxFiles` files (50,000) — enough for any project the palette
///   is meant for, and the point past which scoring every keystroke stops
///   feeling instant;
/// - Git: its output capped at `maxGitOutputBytes` (32 MiB) and its run at
///   `gitTimeout` (10 s), after which it is killed;
/// - the walk: at most `maxDirectories` directories (20,000), `maxDepth`
///   levels (32) deep.
///
/// Symbolic links are never followed out of the root: the walk does not
/// descend into a linked directory, and a linked file — walked or listed by
/// Git — is kept only when it resolves to a regular file inside the root.
/// What Git lists is checked against the disk as on macOS, so a file
/// deleted since, or a submodule directory, does not become a row.
///
/// Cancellable: every loop checks `Task.isCancelled` and stops early; a Git
/// run in progress is left to finish or time out, and its answer dropped.
public enum ProjectFileIndex {
    public nonisolated struct Limits: Sendable {
        public var maxFiles = 50_000
        public var maxDirectories = 20_000
        public var maxDepth = 32
        public var maxGitOutputBytes = 32 << 20
        public var gitTimeout: TimeInterval = 10

        public init() {}
    }

    /// Every file under `root`, within `limits`. Blocking: call it off the
    /// main actor.
    public nonisolated static func load(root: String, limits: Limits = Limits()) -> [ProjectFile] {
        let root = (root as NSString).standardizingPath
        let directory = GitDirectory(root)
        if let paths = gitPaths(in: directory, limits: limits) {
            return existingFiles(paths, root: root, limits: limits)
        }
        return walk(root, limits: limits)
    }

    /// `files` with each one's `order` set to its place in the listing: how
    /// ties rank until `ordered` has run.
    nonisolated static func inListingOrder(_ files: [ProjectFile]) -> [ProjectFile] {
        var result = files
        for index in result.indices {
            result[index].order = index
        }
        return result
    }

    /// Comparisons between two checks for cancellation in `ordered`: a few
    /// milliseconds of sorting in a Debug build.
    static let comparisonsPerCancellationCheck = 1024

    /// `files` with each one's `order` set to where a file manager lists its
    /// path — `file2` before `file10` — and the array itself left as it is;
    /// nil when the task was cancelled first.
    ///
    /// Done once per index, off the main actor, rather than as a tie-break on
    /// every keystroke: a broad query ties many files on score, and the
    /// locale-aware comparison is slow on Linux (ICU underneath) — about a
    /// second for 50,000 paths in a release build, several in Debug. So the
    /// palette lists the files before this runs (`PaletteFileIndexer`), and an
    /// index abandoned by a `cd` stops sorting within a chunk of comparisons.
    /// Paths the comparison calls equal keep their listing order, as they did
    /// when the ranking compared them itself (`PaletteRanking.matchingFiles`).
    nonisolated static func ordered(_ files: [ProjectFile]) -> [ProjectFile]? {
        var comparisons = 0
        let ranking: [Int]
        do {
            ranking = try files.indices.sorted { lhs, rhs in
                comparisons += 1
                if comparisons % comparisonsPerCancellationCheck == 0, Task.isCancelled {
                    throw CancellationError()
                }
                switch files[lhs].relativePath.localizedStandardCompare(files[rhs].relativePath) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: return lhs < rhs
                }
            }
        } catch {
            return nil
        }
        var result = files
        for (order, index) in ranking.enumerated() {
            result[index].order = order
        }
        return result
    }

    /// Git's tracked and untracked-but-not-ignored files, or nil when `root`
    /// is not in a repository (or Git failed). Paths are NUL-separated and
    /// decoded one by one, so one name that is not UTF-8 costs only itself.
    nonisolated static func gitPaths(in directory: GitDirectory, limits: Limits) -> [String]? {
        func run(_ arguments: [String]) -> (status: Int32, stdout: Data) {
            let result = GitCommand.runData(
                arguments, in: directory, maxBytes: limits.maxGitOutputBytes, timeout: limits.gitTimeout
            )
            return (result.status, result.stdout)
        }
        var tracked = run(["ls-files", "--cached", "--recurse-submodules", "-z"])
        // A missing or broken submodule must not disable search for the rest
        // of the repository.
        if tracked.status != 0, !Task.isCancelled {
            tracked = run(["ls-files", "--cached", "-z"])
        }
        guard !Task.isCancelled, tracked.status == 0 else { return nil }
        let untracked = run(["ls-files", "--others", "--exclude-standard", "-z"])
        guard !Task.isCancelled, untracked.status == 0 else { return nil }

        var seen = Set<String>()
        var paths: [String] = []
        for output in [tracked.stdout, untracked.stdout] {
            // Output cut at the byte cap ends mid-path; that last piece is
            // dropped rather than shown truncated.
            let complete = output.count > limits.maxGitOutputBytes
                ? output.prefix(output.lastIndex(of: 0).map { $0 - output.startIndex } ?? 0)
                : output
            for piece in complete.split(separator: 0, omittingEmptySubsequences: true) {
                guard let path = String(data: Data(piece), encoding: .utf8), seen.insert(path).inserted else { continue }
                paths.append(path)
            }
        }
        return paths
    }

    /// Git's paths that are regular files now — or links resolving to one
    /// inside the root — up to the file limit.
    nonisolated static func existingFiles(_ paths: [String], root: String, limits: Limits) -> [ProjectFile] {
        let resolvedRoot = resolved(root) ?? root
        var files: [ProjectFile] = []
        files.reserveCapacity(min(paths.count, limits.maxFiles))
        for path in paths {
            if files.count >= limits.maxFiles || Task.isCancelled { break }
            // Git never lists `..` or an absolute path, but its output is
            // read as untrusted all the same.
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { continue }
            let file = ProjectFile(relativePath: path, root: root)
            guard isIndexable(file.absolutePath, resolvedRoot: resolvedRoot) else { continue }
            files.append(file)
        }
        return files
    }

    /// The fallback for a directory Git knows nothing about: a depth-first
    /// walk that never follows a link into a directory.
    nonisolated static func walk(_ root: String, limits: Limits) -> [ProjectFile] {
        let resolvedRoot = resolved(root) ?? root
        var files: [ProjectFile] = []
        var pending: [(path: String, relative: String, depth: Int)] = [(root, "", 0)]
        var visited = 0
        while let directory = pending.popLast() {
            if Task.isCancelled || files.count >= limits.maxFiles || visited >= limits.maxDirectories { break }
            visited += 1
            // The root is refused before indexing, but it can sit above a
            // folder the user has put out of reach.
            if directory.depth > 0, ProtectedDirectories.denies(directory.path) { continue }
            guard let stream = opendir(directory.path) else { continue }
            defer { closedir(stream) }
            var subdirectories: [(String, String)] = []
            while let entry = readdir(stream) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                guard name != ".", name != "..", name != ".git" else { continue }
                let path = directory.path == "/" ? "/" + name : directory.path + "/" + name
                let relative = directory.relative.isEmpty ? name : directory.relative + "/" + name
                var kind = entry.pointee.d_type
                if kind == UInt8(DT_UNKNOWN) {
                    var status = stat()
                    guard lstat(path, &status) == 0 else { continue }
                    kind = (status.st_mode & S_IFMT) == S_IFDIR ? UInt8(DT_DIR)
                        : (status.st_mode & S_IFMT) == S_IFLNK ? UInt8(DT_LNK)
                        : (status.st_mode & S_IFMT) == S_IFREG ? UInt8(DT_REG) : UInt8(DT_UNKNOWN)
                }
                switch kind {
                case UInt8(DT_DIR):
                    if directory.depth + 1 < limits.maxDepth { subdirectories.append((path, relative)) }
                case UInt8(DT_REG):
                    files.append(ProjectFile(relativePath: relative, root: root))
                case UInt8(DT_LNK):
                    if isIndexable(path, resolvedRoot: resolvedRoot) {
                        files.append(ProjectFile(relativePath: relative, root: root))
                    }
                default:
                    break
                }
                if files.count >= limits.maxFiles { break }
            }
            // Reversed onto the stack, so directories are visited in the order
            // they were read.
            for (path, relative) in subdirectories.reversed() {
                pending.append((path, relative, directory.depth + 1))
            }
        }
        return files
    }

    /// A regular file, or a link that resolves to a regular file inside the
    /// root. Never follows anything out of the root.
    private nonisolated static func isIndexable(_ path: String, resolvedRoot: String) -> Bool {
        var status = stat()
        guard lstat(path, &status) == 0 else { return false }
        switch status.st_mode & S_IFMT {
        case S_IFREG:
            return true
        case S_IFLNK:
            guard let target = resolved(path), target.hasPrefix(resolvedRoot == "/" ? "/" : resolvedRoot + "/"),
                  stat(target, &status) == 0 else { return false }
            return status.st_mode & S_IFMT == S_IFREG
        default:
            return false
        }
    }

    private nonisolated static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    // MARK: - Where to index

    /// The directory the palette searches: the selected project's panel root
    /// — its pin, else the repository its selected terminal is in — as the
    /// file tree and git panels root themselves. Nil when there is nothing
    /// to search on this machine.
    ///
    /// macOS also searches the far side of an ssh session. This index reads
    /// only this machine, so a terminal inside ssh has no file search here
    /// unless the project is pinned — a pin keeps the search local on macOS
    /// too.
    public static func root(for workspace: Workspace) -> String? {
        guard let project = workspace.selectedProject else { return nil }
        if let session = project.selectedSession {
            let (root, source) = project.panelRoot(
                followingSessionAt: session.currentDirectoryPath,
                foregroundAt: session.foregroundDirectoryPath
            )
            if source != .pinned, session.remoteDestination != nil { return nil }
            return localRoot(root)
        }
        if let pinned = project.customDirectory, FileManager.default.fileExists(atPath: pinned) {
            return localRoot(pinned)
        }
        return nil
    }

    /// A directory on this machine, unless it is home — an account, not a
    /// project, and far too much to index — or one the user has put out of
    /// Terminal's reach.
    static func localRoot(_ root: String) -> String? {
        guard !ProtectedDirectories.denies(root) else { return nil }
        let standardized = URL(fileURLWithPath: root).standardizedFileURL
        let home = AppPaths.homeURL().standardizedFileURL
        return standardized == home ? nil : standardized.path
    }
}

/// Runs the index for the palette, started lazily for a root and dropped
/// when the root changes or the palette closes.
///
/// At most one index runs at a time, and at most one root waits for it.
/// Cancelling stops a walk at once, but not a Git listing in progress:
/// `GitCommand` has no way to end its process early, and runs every Git
/// the app starts under one set of rules, so the index does not start Git
/// any other way. So a root asked for while a listing is still running —
/// a terminal's `cd` with the palette open, the palette closed and opened
/// again — waits for that listing to end (its answer dropped) and then
/// runs; asked for several times meanwhile, only the latest runs. A
/// program that changes its directory over and over therefore keeps one
/// Git running, never a pile of them.
///
/// The files arrive twice: as soon as they are listed, with ties ranking in
/// listing order, and again once `ProjectFileIndex.ordered` has put them in
/// a file manager's order — seconds later in a large repository, so the
/// palette does not wait for it. The sort runs beside the next listing
/// rather than ahead of it: a new root cancels it, and it stops within a
/// chunk of comparisons.
///
/// Ownership: the palette owns it. The task holds it weakly and delivers on
/// the main actor; a result for a root that is no longer wanted is dropped.
final class PaletteFileIndexer {
    private(set) var root: String?
    private(set) var files: [ProjectFile] = [] {
        didSet { filesRevision &+= 1 }
    }
    /// Moves whenever `files` is replaced, so the palette can tell the
    /// ranking it keeps is still for these files.
    private(set) var filesRevision = 0
    /// A run for `root` is in progress or waiting for its turn.
    private(set) var isIndexing = false
    /// Called on the main actor when `files` changes.
    var onChange: (@MainActor () -> Void)?
    var limits = ProjectFileIndex.Limits()
    /// The index itself, a seam for tests that want to hold it mid-run.
    var load: @Sendable (String, ProjectFileIndex.Limits) -> [ProjectFile] = { ProjectFileIndex.load(root: $0, limits: $1) }
    /// The ordering of what was listed, nil when cancelled — a seam for tests
    /// that want to hold it.
    var order: @Sendable ([ProjectFile]) -> [ProjectFile]? = { ProjectFileIndex.ordered($0) }

    /// The run in progress, wanted or not — until its load returns.
    private var running: Task<Void, Never>?
    /// The one whose answer is wanted: `running` while that is `root`'s.
    private var task: Task<Void, Never>?
    /// The ordering of `files`, while it runs.
    private var ordering: Task<Void, Never>?
    private var generation = 0

    /// Indexes `root` unless it is already indexed or being indexed; nil
    /// drops the index.
    func request(_ root: String?) {
        guard root != self.root else { return }
        cancel()
        self.root = root
        if !files.isEmpty {
            files = []
            onChange?()
        }
        guard let root else { return }
        isIndexing = true
        // Behind a run still going: `finished` starts this root's after it.
        if running == nil { start(root) }
    }

    private func start(_ root: String) {
        generation += 1
        let generation = generation
        let limits = limits
        let load = load
        let indexing = Task.detached(priority: .userInitiated) { ProjectFileIndex.inListingOrder(load(root, limits)) }
        let run = Task { [weak self] in
            let files = await withTaskCancellationHandler {
                await indexing.value
            } onCancel: {
                indexing.cancel()
            }
            self?.finished(root: root, generation: generation, files: files)
        }
        running = run
        task = run
    }

    /// A run's load has returned: its files if still wanted, and the root
    /// waiting meanwhile, if any, gets its turn.
    private func finished(root: String, generation: Int, files: [ProjectFile]) {
        running = nil
        if generation == self.generation, root == self.root {
            task = nil
            isIndexing = false
            self.files = files
            onChange?()
            startOrdering(files, root: root, generation: generation)
        } else if isIndexing, let wanted = self.root {
            start(wanted)
        }
    }

    /// Puts the listed files in a file manager's order off the main actor,
    /// and replaces them with that when it ends, unless the root changed
    /// meanwhile or the listing already was that order.
    private func startOrdering(_ files: [ProjectFile], root: String, generation: Int) {
        guard files.count > 1 else { return }
        let order = order
        let sorting = Task.detached(priority: .userInitiated) { order(files) }
        ordering = Task { [weak self] in
            let ordered = await withTaskCancellationHandler {
                await sorting.value
            } onCancel: {
                sorting.cancel()
            }
            guard let self, generation == self.generation, root == self.root else { return }
            ordering = nil
            guard let ordered, !ordered.elementsEqual(files, by: { $0.order == $1.order }) else { return }
            self.files = ordered
            onChange?()
        }
    }

    /// Stops a run in progress and forgets the root, so the next request
    /// indexes afresh — the palette's files are refreshed each time it opens.
    /// A walk stops at once, and so does ordering, within a chunk of
    /// comparisons; a Git listing runs out, its answer dropped.
    func cancel() {
        running?.cancel()
        task = nil
        ordering?.cancel()
        ordering = nil
        generation += 1
        isIndexing = false
        root = nil
    }

    /// The task whose answer is wanted, for tests to await; nil while the
    /// wanted root waits behind an older run. Once it ends the listed files
    /// are in `files`; their ordering may still be running.
    var pendingTask: Task<Void, Never>? { task }

    /// Whether the listed files are still being ordered, for tests.
    var isOrdering: Bool { ordering != nil }

    /// Waits until the wanted root is indexed and ordered, or dropped, for
    /// tests.
    func waitUntilSettled() async {
        while isIndexing || ordering != nil {
            if isIndexing {
                if let task { await task.value } else { await running?.value }
            } else {
                await ordering?.value
            }
            await Task.yield()
        }
    }

    deinit {
        running?.cancel()
        ordering?.cancel()
    }
}
