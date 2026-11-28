//
//  GitCompareModel.swift
//  TerminalCore
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Foundation

/// Compares the working tree against a branch or commit the user picks, rather
/// than against HEAD and the index the way the Git panel does.
///
/// The question this answers is "how does my tree differ from `origin/main`, or
/// from that commit last Tuesday?" — so every comparison runs target → working
/// tree. Never target → index: the files stay live and editable, and what the
/// user sees on the right of a compare diff is what is on disk right now.
@MainActor
public final class GitCompareModel: nonisolated ObservableObject {
    /// What the working tree is being compared against.
    nonisolated public struct Target: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// A branch, local or remote-tracking. Re-resolved to its tip on
            /// every refresh, so the comparison follows the branch as it moves.
            case branch
            /// Any other revision — a commit, a tag, `HEAD~2`. Pinned to the
            /// commit it resolved to when it was chosen, so the comparison
            /// stays reproducible even as refs move underneath it.
            case revision
        }

        let kind: Kind
        /// What the user picked, and what the UI shows.
        public let name: String
        /// The commit the comparison currently reads from.
        public var oid: String

        public var shortOID: String { String(oid.prefix(7)) }
        public var tracksTip: Bool { kind == .branch }

        /// Header label: a branch stands on its own, while a revision carries
        /// the commit it resolved to — `HEAD~2` means nothing a day later.
        public var displayName: String {
            guard !tracksTip, name != oid, !oid.hasPrefix(name) else { return name }
            return "\(name) (\(shortOID))"
        }
    }

    /// What a file looked like on disk at a moment in time, so a destructive
    /// action can refuse to run against something that has changed since the
    /// user confirmed it. Terminal's premise is that an agent may be writing in
    /// the same tree while a confirmation sheet is open.
    ///
    /// It covers every path the revert can write, not only the row's own: a
    /// rename's revert checks the old name out before it removes the new one,
    /// so a file an agent creates at the old name while the question is up
    /// would otherwise be overwritten unseen. A path that is not there is a
    /// state like any other — one appearing there is a change.
    ///
    /// The Git panel's discard takes the same fingerprint
    /// (``GitStatusModel/PreparedDiscard``): one answer, on both platforms,
    /// to whether a file is still what the user confirmed.
    ///
    /// A revert's fingerprint also names the comparison target it was taken
    /// against — name, kind and the commit it resolved to — so the answer is
    /// bound to what the question showed: a branch moved by a fetch, or a
    /// target picked in another pane, while the question is up does not
    /// get a revert from a commit the user never saw.
    nonisolated public struct FileFingerprint: Equatable, Sendable {
        /// What one path looked like, from `lstat`: a link is fingerprinted
        /// as itself, not as what it points at. The change time is in it
        /// because a rewrite that keeps the size and puts the modification
        /// time back still moves it — nothing but the kernel can set it —
        /// and the device because an inode number means nothing without it.
        ///
        /// A regular file of at most ``contentDigestLimit`` bytes is also
        /// fingerprinted by a SHA-256 of its content: on a file system whose
        /// timestamps are coarse (FAT and exFAT keep two seconds, CIFS what
        /// its server does) a rewrite of the same size within one tick moves
        /// none of the other fields. A larger file is fingerprinted by its
        /// metadata alone, which leaves that rewrite unseen there; reading a
        /// large file in full at every check is what the bound avoids.
        struct PathState: Equatable, Sendable {
            let exists: Bool
            var type: UInt32 = 0
            var size: Int64 = 0
            var modified = Timestamp()
            var changed = Timestamp()
            var fileNumber: UInt64 = 0
            var device: UInt64 = 0
            var symbolicLinkDestination: String?
            /// The content's SHA-256, for a regular file within the bound
            /// that could be read; nil otherwise, or when not read.
            var contentDigest: Data?

            struct Timestamp: Equatable, Sendable {
                var seconds: Int64 = 0
                var nanoseconds: Int64 = 0
            }

            /// The state of `absolutePath`, its content read too unless
            /// `readingContent` is false.
            static func of(_ absolutePath: String, readingContent: Bool = true) -> PathState {
                var info = stat()
                guard lstat(absolutePath, &info) == 0 else { return PathState(exists: false) }
                // Darwin and Glibc spell the two timestamps differently.
                #if canImport(Darwin)
                let (modified, changed) = (info.st_mtimespec, info.st_ctimespec)
                #else
                let (modified, changed) = (info.st_mtim, info.st_ctim)
                #endif
                let type = UInt32(info.st_mode) & UInt32(S_IFMT)
                let digestible = readingContent && type == UInt32(S_IFREG)
                    && Int64(info.st_size) <= Int64(contentDigestLimit)
                return PathState(
                    exists: true,
                    type: type,
                    size: Int64(info.st_size),
                    modified: Timestamp(seconds: Int64(modified.tv_sec), nanoseconds: Int64(modified.tv_nsec)),
                    changed: Timestamp(seconds: Int64(changed.tv_sec), nanoseconds: Int64(changed.tv_nsec)),
                    fileNumber: UInt64(info.st_ino),
                    device: UInt64(truncatingIfNeeded: info.st_dev),
                    symbolicLinkDestination: type == UInt32(S_IFLNK)
                        ? try? FileManager.default.destinationOfSymbolicLink(atPath: absolutePath)
                        : nil,
                    contentDigest: digestible ? digest(of: absolutePath, as: info) : nil
                )
            }

            /// Whether `other` matches in everything but the content.
            func hasSameMetadata(as other: PathState) -> Bool {
                var mine = self
                var theirs = other
                mine.contentDigest = nil
                theirs.contentDigest = nil
                return mine == theirs
            }

            /// The SHA-256 of the file `lstat` described as `info`, read
            /// through a descriptor confirmed to be that same file — opened
            /// without following a link and without blocking, so a FIFO
            /// renamed in meanwhile cannot hang the check.
            private static func digest(of absolutePath: String, as info: stat) -> Data? {
                let file = open(absolutePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { return nil }
                defer { close(file) }
                var opened = stat()
                guard fstat(file, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                      UInt32(opened.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { return nil }
                var hash = SHA256()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                var total = 0
                // A file growing past the bound while it is read has changed
                // size, which the metadata already shows.
                while total <= contentDigestLimit {
                    let count = buffer.withUnsafeMutableBytes { bytes in
                        let count = read(file, bytes.baseAddress, bytes.count)
                        if count > 0 { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[..<count])) }
                        return count
                    }
                    if count == 0 { break }
                    if count < 0 {
                        guard errno == EINTR else { return nil }
                        continue
                    }
                    total += count
                }
                return Data(hash.finalize())
            }
        }

        /// The largest file whose content is part of its fingerprint; see
        /// ``PathState``.
        static let contentDigestLimit = 1 << 20

        /// The repository root the paths are relative to.
        let root: String
        /// Each path the revert can write, repository-relative.
        let paths: [String: PathState]
        /// The comparison target a revert was confirmed against; nil for a
        /// discard, which has none.
        var target: Target?

        static func of(_ relativePaths: [String], in root: String) -> FileFingerprint {
            FileFingerprint(root: root, paths: Dictionary(
                relativePaths.map { ($0, PathState.of((root as NSString).appendingPathComponent($0))) },
                uniquingKeysWith: { first, _ in first }
            ))
        }

        /// Whether `relativePath` still looks as it did. A path the
        /// fingerprint never covered has nothing to compare against, so it
        /// counts as changed: nothing is written there on an old answer.
        /// `readingContent` false compares the metadata alone — for a check
        /// on the main thread over many files, which reads none of them; the
        /// check right before a file is touched always reads it.
        func isUnchanged(_ relativePath: String, readingContent: Bool = true) -> Bool {
            guard let state = paths[relativePath] else { return false }
            let now = PathState.of(
                (root as NSString).appendingPathComponent(relativePath), readingContent: readingContent
            )
            return readingContent ? now == state : now.hasSameMetadata(as: state)
        }

        /// The first covered path, in name order, that no longer looks as it
        /// did; see ``isUnchanged(_:readingContent:)``.
        func changedPath(readingContent: Bool = true) -> String? {
            paths.keys.sorted().first { !isUnchanged($0, readingContent: readingContent) }
        }
    }

    /// One file that differs between the target and the working tree.
    nonisolated public struct Entry: Identifiable, Equatable, Sendable {
        public var id: String { path }
        /// Repo-relative, as `git diff --name-status -z` reports it.
        public let path: String
        /// `A`/`M`/`D`/`R`/`C`/`T` from name-status, or `?` for a file that
        /// exists only in the working tree.
        public let status: Character
        /// The file's path *at the target* when this row is a rename or a copy.
        public var origPath: String?
        /// Canonical repo that produced this snapshot, so a revert can reject a
        /// stale row after the panel moves to another repository.
        public var repositoryRoot = ""

        public var fileName: String { (path as NSString).lastPathComponent }
        public var directory: String {
            let dir = (path as NSString).deletingLastPathComponent
            return dir.isEmpty ? "" : dir
        }

        /// Absent from the target's tree, so reverting means removing it.
        public var isAddition: Bool { status == "A" || status == "?" }
        public var isDeletion: Bool { status == "D" }
        /// Only a true rename carries the old path forward on revert. A copy's
        /// old path is an unrelated file that may hold edits the user never
        /// asked to discard, so it is deliberately excluded.
        var isRename: Bool { status == "R" }
        public var isUntracked: Bool { status == "?" }
    }

    @Published public private(set) var rootPath = ""
    /// Where the panel has been pointed, and on which machine.
    @Published public private(set) var panelRoot = PanelRoot.local("")
    /// Stable canonical repository root, used to key the remembered target.
    @Published public private(set) var repositoryIdentity = ""
    @Published public private(set) var isRepo = false
    @Published public private(set) var branch: String?
    @Published public private(set) var target: Target?
    @Published public private(set) var entries: [Entry] = []
    /// Local branches first, then remote-tracking ones, for the target picker.
    @Published public private(set) var localBranches: [String] = []
    @Published public private(set) var remoteBranches: [String] = []
    @Published public private(set) var recentCommits: [GitStatusModel.RecentCommit] = []

    /// `git log`'s format for `recentCommits`, as `GitStatusModel.parseRecentCommits` reads it.
    nonisolated static let recentCommitFormat = "%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ct%x1f%P%x1f%D"
    @Published public private(set) var isRefreshing = false
    /// True once a comparison has resolved for the current target, so later
    /// event-driven refreshes keep showing the list instead of flashing a
    /// loading placeholder.
    @Published public private(set) var hasResolvedList = false
    @Published public private(set) var statusError: String?
    /// Set when the chosen target no longer resolves — a deleted branch, a
    /// commit that a rewrite dropped. The target is kept so the message can
    /// name it and the user can retry after a fetch.
    @Published public private(set) var targetError: String?
    /// True while a revert runs.
    @Published public private(set) var isBusy = false
    @Published public var lastError: String?

    public init() {}
    /// Paths whose working-tree contents match the active content search, or
    /// nil when no search is running. Only the changed set is read, so the
    /// search stays bounded by the comparison rather than by the repository.
    @Published public private(set) var searchMatches: Set<String>?
    /// Why a regex query would not compile, shown under the search field.
    @Published public private(set) var searchError: String?
    @Published public private(set) var isSearching = false

    /// Absolute repository root; every path in `entries` is relative to it.
    private var topLevel = ""
    /// The chosen target per repository, so switching projects and coming back
    /// resumes the same comparison instead of dropping it.
    private var targetsByRepository: [String: Target] = [:]
    /// Invalidates async work after the panel moves to another directory.
    private var contextGeneration: UInt = 0
    /// Invalidates an in-flight load when a revert begins, so a pre-operation
    /// snapshot cannot overwrite the post-operation state.
    private var loadRequestID: UInt = 0
    /// Coalesces an event that arrives while a load or a revert is running.
    private var refreshPending = false
    /// When the last comparison finished, for the remote polling interval.
    private var lastLoad: Date?
    /// How long a load may run before the panel gives up on it. Longer than
    /// any load's own budget, so a Git that times out reports its own error
    /// rather than being overtaken by this backstop. Tests shorten it.
    var watchdogSeconds: TimeInterval = 45
    /// Replaces ``loadBudget(for:)`` when set, so a test can hold a load
    /// past the watchdog.
    var loadBudgetOverride: TimeInterval?
    private var runningOperationID: UUID?
    /// Invalidates a search whose inputs or file set have moved on.
    private var searchRequestID: UInt = 0
    private var activeSearch: CompareFilter?

    public var repoRoot: String {
        topLevel.isEmpty ? rootPath : topLevel
    }

    /// The ssh connection the repository sits behind, when the terminal has
    /// followed one onto another machine. Nil for a repository on this Mac.
    public var remote: RemoteShellDestination? { panelRoot.remote }

    /// True when the comparison is looking wherever an ssh command lands
    /// because the remote shell has never said where it is.
    public var isSearchingRemoteLoginDirectory: Bool {
        panelRoot.isRemoteLoginFallback && !isRepo
    }

    /// The repository, and the machine it is on.
    public var repoDirectory: GitDirectory {
        GitDirectory(repoRoot, on: remote)
    }

    /// The directory the panel was pointed at, before Git resolved which
    /// repository contains it.
    var rootDirectory: GitDirectory {
        GitDirectory(rootPath, on: remote)
    }

    /// The host whose repository is compared, when it is not this machine's.
    public var remoteHost: String? { remote?.host }

    /// Whether a revert can run. A remote comparison is read-only for the same
    /// reason the remote file tree is: reverting a working-tree addition means
    /// moving it to the Trash, which is a thing on this Mac.
    public var isEditable: Bool { remote == nil }

    /// What the panel calls the directory it is describing, host-qualified when
    /// the repository is on another machine.
    public var displayPath: String {
        GitDirectory(isRepo ? repoRoot : rootPath, on: remote).displayPath
    }

    /// Host-qualified key for the remembered target: the same path names a
    /// different repository on a different machine.
    private var targetKey: String {
        repoDirectory.displayPath
    }

    public var hasTarget: Bool { target != nil }

    /// True while the first comparison for the current target is still in
    /// flight.
    public var isResolvingInitialList: Bool {
        isRefreshing && !hasResolvedList
    }

    public func absolutePath(for entry: Entry) -> String {
        let base = entry.repositoryRoot.isEmpty ? repoRoot : entry.repositoryRoot
        return (base as NSString).appendingPathComponent(entry.path)
    }

    public func isCurrent(_ entry: Entry) -> Bool {
        entry.repositoryRoot.isEmpty || entry.repositoryRoot == repoRoot
    }

    // MARK: - Lifecycle

    /// Points the panel at `root`, on this Mac or on the host a terminal has
    /// ssh'd into. `polling` marks a tick from the panel's timer rather than
    /// something the user did; see ``refreshIfStale()``.
    public func sync(root: PanelRoot, polling: Bool = false) {
        var moved = false
        if root != panelRoot {
            let sameMachine = root.remote == panelRoot.remote
            contextGeneration &+= 1
            panelRoot = root
            rootPath = root.provisionalPath
            hasResolvedList = false
            clearRepositoryState(preserveIdentity: sameMachine)
            moved = true
        }
        if polling && !moved {
            refreshIfStale()
        } else {
            refresh()
        }
    }

    /// How long a remote comparison is trusted before the panel's next tick
    /// re-runs it. Matches the Git panel's interval, since the two answer the
    /// same question about the same connection.
    private static let remoteRefreshInterval: TimeInterval = 5

    /// A tick from the panel's timer. Only a repository on another machine is
    /// polled: a terminal sitting inside `ssh` finishes no commands, so the
    /// completion events a local comparison refreshes on never arrive.
    private func refreshIfStale() {
        guard remote != nil else { return }
        if let lastLoad, Date().timeIntervalSince(lastLoad) < Self.remoteRefreshInterval {
            return
        }
        refresh()
    }

    public func refresh() {
        let root = panelRoot
        let generation = contextGeneration
        guard !root.isUnset else { return }
        guard !isRefreshing, !isBusy else {
            refreshPending = true
            return
        }
        refreshPending = false
        loadRequestID &+= 1
        let requestID = loadRequestID
        isRefreshing = true
        let requested = target

        // Independent of the load's own deadline, as in
        // `GitStatusModel.refresh()`: placing a remote root, or a metadata
        // call on a mount that stopped answering, can hang before any Git
        // with a deadline is reached. Without this the panel stayed on its
        // spinner for good, and every later refresh only queued behind it.
        let watchdog = watchdogSeconds
        let budgetOverride = loadBudgetOverride
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(watchdog))
            guard let self,
                  self.isRefreshing,
                  self.contextGeneration == generation,
                  self.loadRequestID == requestID,
                  self.panelRoot == root else { return }
            self.loadRequestID &+= 1
            self.isRefreshing = false
            self.refreshPending = false
            self.apply(.failed(Self.timeoutMessage))
            self.hasResolvedList = true
        }

        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> (GitDirectory, LoadResult) in
                // See `GitStatusModel.refresh()`: placing a remote root means
                // asking the host, so it happens here rather than on the way in.
                let directory = root.directory()
                let budget = budgetOverride ?? Self.loadBudget(for: directory)
                return (directory, Self.load(root: directory, target: requested, budget: budget))
            }.value
            guard let self, self.contextGeneration == generation,
                  self.loadRequestID == requestID,
                  self.panelRoot == root else { return }
            self.isRefreshing = false
            self.lastLoad = Date()
            self.rootPath = loaded.0.path
            self.apply(loaded.1)
            self.hasResolvedList = true
            if self.refreshPending {
                self.refreshPending = false
                self.refresh()
            }
        }
    }

    // MARK: - Target selection

    /// Points the comparison at `revision`. A branch name keeps tip-tracking
    /// semantics; anything else — a tag, a SHA, `HEAD~2` — is pinned to the
    /// commit it resolves to right now.
    public func setTarget(_ revision: String, kind: Target.Kind) {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard Self.isSafeRef(trimmed) else {
            lastError = String(localized: "A revision cannot begin with “-”.", bundle: .module)
            return
        }
        guard isRepo else {
            lastError = String(localized: "Open a Git repository first", bundle: .module)
            return
        }
        let root = repoDirectory
        let key = targetKey
        let generation = contextGeneration
        loadRequestID &+= 1
        // Choosing A then B must land on B even when A resolves last, and
        // clearing the target while one is in flight must stick.
        let requestID = loadRequestID
        isRefreshing = true

        Task { [weak self] in
            let resolution = await Task.detached(priority: .userInitiated) {
                Self.resolution(of: trimmed, in: root, timeout: Self.loadBudget(for: root))
            }.value
            guard let self, self.contextGeneration == generation,
                  self.loadRequestID == requestID else { return }
            self.isRefreshing = false
            let resolved: String
            switch resolution {
            case .commit(let oid):
                resolved = oid
            case .missing:
                self.lastError = String(
                    localized: "“\(trimmed)” is not a revision in this repository.", bundle: .module,
                    comment: "Error shown when a typed comparison target does not resolve."
                )
                return
            case .timedOut:
                self.lastError = Self.timeoutMessage
                return
            }
            self.lastError = nil
            self.targetError = nil
            self.hasResolvedList = false
            self.entries = []
            let target = Target(kind: kind, name: trimmed, oid: resolved)
            self.target = target
            self.targetsByRepository[key] = target
            self.refresh()
        }
    }

    /// Drops the comparison. The panel goes back to asking for a target.
    public func clearTarget() {
        // Invalidates an in-flight `setTarget`, which would otherwise land
        // after this and quietly bring the comparison back.
        loadRequestID &+= 1
        target = nil
        targetError = nil
        entries = []
        hasResolvedList = false
        if !repoRoot.isEmpty {
            targetsByRepository[targetKey] = nil
        }
    }

    // MARK: - Revert

    /// Restores one file to its state at the target: content is checked out for
    /// a path that exists there, and a path that does not exist there is
    /// dropped from the index and moved to the Trash. The UI confirms first.
    /// The file as it was when the confirmation was raised, and the target
    /// it was being compared against. `revert` refuses to run if either no
    /// longer matches.
    public func fingerprint(for entry: Entry) -> FileFingerprint {
        let base = entry.repositoryRoot.isEmpty ? repoRoot : entry.repositoryRoot
        // Both sides of a rename or a copy. A copy's revert leaves its old
        // path alone today; covering it anyway costs only a refusal when that
        // file changed too, and keeps the rule simple — every path the row
        // names.
        let original = entry.status == "R" || entry.status == "C" ? entry.origPath : nil
        var fingerprint = FileFingerprint.of([entry.path] + (original.map { [$0] } ?? []), in: base)
        fingerprint.target = target
        return fingerprint
    }

    /// Restores `entry` to the target, if every path it can write still
    /// matches `confirmed`, the fingerprint taken when the confirmation was
    /// raised, and the target is still the one — name, kind and commit — it
    /// was taken against. There is no revert without one: the question and
    /// the check are the same product decision on both platforms, and a
    /// revert that could skip the check would let a write landing while the
    /// question was up be overwritten unseen, or restore from a commit the
    /// question never showed.
    public func revert(_ entry: Entry, confirmedAs confirmed: FileFingerprint) {
        guard let target else { return }
        guard confirmed.target == target else {
            failImmediately(
                String(localized: "The comparison target changed while the confirmation was open, so nothing was reverted.", bundle: .module)
            )
            return
        }
        // Checked here rather than trusting the panel to have hidden the
        // action: a revert writes, and the panel can be showing a repository on
        // another machine one refresh after it was showing a local one.
        guard isEditable else {
            failImmediately(
                String(localized: "This repository is on \(remoteHost ?? ""), which Terminal compares but does not change.", bundle: .module)
            )
            return
        }
        guard isCurrent(entry) else {
            failImmediately(
                String(localized: "Repository changed; refresh and try the revert again", bundle: .module)
            )
            return
        }
        guard !isBusy else { return }

        let root = repoDirectory
        let oid = target.oid
        let generation = contextGeneration
        // Only a true rename restores its old path; see `Entry.isRename`.
        let renameFrom = entry.isRename ? entry.origPath : nil
        let path = entry.path
        let label = String(localized: "Revert \(entry.fileName)", bundle: .module)
        let operationID = UUID()
        invalidateLoad()
        runningOperationID = operationID
        isBusy = true
        lastError = nil

        Task { [weak self] in
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                guard Self.resolveRepositoryRoot(in: root) == root.path else {
                    return String(localized: "Repository changed before the revert could run. Review the current changes and try again.", bundle: .module)
                }
                // The pinned commit must still be there: a rewrite or a prune
                // between listing and reverting would otherwise check out
                // nothing and leave the file untouched while reporting success.
                guard Self.resolveCommit(oid, in: root) == oid else {
                    return String(localized: "The comparison target is no longer in this repository. Refresh and try again.", bundle: .module)
                }
                // Checked here rather than at the confirmation, so a write that
                // lands while the sheet is up cannot be discarded unseen —
                // and for every path the revert writes, not only the row's.
                // A fingerprint of another row, or of another checkout,
                // vouches for nothing here.
                guard confirmed.root == root.path, confirmed.paths[path] != nil,
                      renameFrom.map({ confirmed.paths[$0] != nil }) ?? true else {
                    return String(localized: "\(path) changed while the confirmation was open, so nothing was reverted. Review it and try again.", bundle: .module)
                }
                if let changed = confirmed.changedPath() {
                    return String(localized: "\(changed) changed while the confirmation was open, so nothing was reverted. Review it and try again.", bundle: .module)
                }
                return Self.revertToTarget(
                    path: path, renameFrom: renameFrom, oid: oid, in: root, confirmed: confirmed
                )
            }.value

            guard let self, self.runningOperationID == operationID else { return }
            self.runningOperationID = nil
            self.isBusy = false
            guard self.contextGeneration == generation else {
                self.refresh()
                return
            }
            self.lastError = failure
            self.refresh()
        }
    }

    private func failImmediately(_ message: String) {
        guard !isBusy else { return }
        lastError = message
    }

    private func invalidateLoad() {
        loadRequestID &+= 1
        isRefreshing = false
        refreshPending = false
    }

    // MARK: - Applying a load

    private func clearRepositoryState(preserveIdentity: Bool = false) {
        topLevel = ""
        isRepo = false
        branch = nil
        target = nil
        targetError = nil
        entries = []
        localBranches = []
        remoteBranches = []
        recentCommits = []
        isRefreshing = false
        isBusy = runningOperationID != nil
        statusError = nil
        loadRequestID &+= 1
        if !preserveIdentity { repositoryIdentity = "" }
    }

    private func apply(_ result: LoadResult) {
        switch result {
        case .notRepository:
            if isBusy { return }
            clearRepositoryState()
        case .failed(let message):
            if isBusy { return }
            clearRepositoryState(preserveIdentity: true)
            statusError = message
        case .repository(let loaded):
            statusError = nil
            applyRepository(loaded)
        }
    }

    private func applyRepository(_ loaded: Loaded) {
        isRepo = true
        branch = loaded.branch
        topLevel = loaded.topLevel
        repositoryIdentity = GitDirectory(loaded.topLevel, on: remote).displayPath
        localBranches = loaded.localBranches
        remoteBranches = loaded.remoteBranches
        recentCommits = loaded.recentCommits

        // Entering a repository for the first time picks up whatever target was
        // last used there, so the comparison survives switching projects.
        if target == nil, let remembered = targetsByRepository[targetKey] {
            target = remembered
        }
        guard target != nil else {
            entries = []
            targetError = nil
            return
        }
        if let resolved = loaded.resolvedOID {
            targetError = nil
            target?.oid = resolved
            if let target { targetsByRepository[targetKey] = target }
            let refreshed = loaded.entries.map { entry -> Entry in
                var entry = entry
                entry.repositoryRoot = loaded.topLevel
                return entry
            }
            // Compares the entries themselves, not just their paths: a file
            // can keep its path while its contents start or stop matching the
            // query, and a status change (modified → deleted) changes what
            // there is to search at all.
            let changedSet = refreshed != entries
            entries = refreshed
            if changedSet, let activeSearch { runSearch(activeSearch) }
        } else {
            // Keep the target so the message can name it and a fetch can bring
            // it back; drop the list, which no longer describes anything.
            targetError = String(
                localized: "“\(target?.name ?? "")” is no longer in this repository.", bundle: .module,
                comment: "Shown when a chosen comparison target stops resolving."
            )
            entries = []
        }
    }

    // MARK: - Content search

    /// Runs `filter`'s query across the working-tree contents of the changed
    /// files. A filter with no query clears any previous result rather than
    /// leaving a stale one narrowing the list.
    public func applySearch(_ filter: CompareFilter) {
        guard filter.hasQuery else {
            activeSearch = nil
            searchRequestID &+= 1
            isSearching = false
            searchMatches = nil
            searchError = nil
            return
        }
        activeSearch = filter
        runSearch(filter)
    }

    private func runSearch(_ filter: CompareFilter) {
        switch CompareFilterCompiler.search(filter) {
        case .none:
            searchMatches = nil
            searchError = nil
            return
        case .invalid(let message):
            // Leave the previous matches in place: a half-typed regex should
            // not empty the list on its way to a valid one.
            searchError = message
            return
        case .matcher(let expression):
            searchError = nil
            searchRequestID &+= 1
            let requestID = searchRequestID
            let generation = contextGeneration
            let root = repoDirectory
            let paths = entries.map(\.path)
            isSearching = true

            Task { [weak self] in
                let matches = await Task.detached(priority: .userInitiated) {
                    Self.pathsMatching(expression, paths: paths, in: root)
                }.value
                guard let self, self.contextGeneration == generation,
                      self.searchRequestID == requestID else { return }
                self.isSearching = false
                self.searchMatches = matches
            }
        }
    }

    private nonisolated static func pathsMatching(
        _ expression: NSRegularExpression, paths: [String], in root: GitDirectory
    ) -> Set<String> {
        var matches: Set<String> = []
        for path in paths {
            // A path whose name matches counts even when its contents cannot be
            // read — a deleted file has no contents left to search.
            let range = NSRange(path.startIndex..., in: path)
            if expression.firstMatch(in: path, options: [], range: range) != nil {
                matches.insert(path)
                continue
            }
            var failure: String?
            let contents = GitFileContent.worktreeFile(
                root: root, path: path, error: &failure
            )
            guard failure == nil, !contents.isEmpty else { continue }
            let contentRange = NSRange(contents.startIndex..., in: contents)
            if expression.firstMatch(in: contents, options: [], range: contentRange) != nil {
                matches.insert(path)
            }
        }
        return matches
    }

    // MARK: - Loading

    private nonisolated enum LoadFailure: Error {
        case message(String)
    }

    private nonisolated enum LoadResult: Sendable {
        case repository(Loaded)
        case notRepository
        case failed(String)
    }

    private nonisolated struct Loaded: Sendable {
        var topLevel = ""
        public var branch: String?
        public var localBranches: [String] = []
        public var remoteBranches: [String] = []
        public var recentCommits: [GitStatusModel.RecentCommit] = []
        /// Where the target resolved this time round — a branch's current tip,
        /// or the pinned commit re-verified. Nil when it no longer resolves.
        var resolvedOID: String?
        public var entries: [Entry] = []
    }

    /// How long a whole load may take: one deadline for every command in it,
    /// as for the Git panel's snapshot, so a repository that is merely slow
    /// cannot spend it several times over. Generous for a remote, where every
    /// command is a round trip.
    nonisolated static func loadBudget(for root: GitDirectory) -> TimeInterval {
        root.isLocal ? 10 : 30
    }

    nonisolated static var timeoutMessage: String {
        String(localized: "Git did not respond in time.", bundle: .module)
    }

    /// The part of the load's budget left for one more command, or nil once
    /// it is spent.
    private nonisolated static func remaining(until deadline: Date) -> TimeInterval? {
        let remaining = deadline.timeIntervalSinceNow
        return remaining > 0 ? remaining : nil
    }

    private nonisolated static func run(
        _ args: [String], in root: GitDirectory, by deadline: Date
    ) -> (status: Int32, stdout: String, stderr: String) {
        guard let remaining = remaining(until: deadline) else {
            return (GitCommand.timedOutStatus, "", timeoutMessage)
        }
        return GitCommand.run(args, in: root, timeout: remaining)
    }

    private nonisolated static func runData(
        _ args: [String], in root: GitDirectory, by deadline: Date
    ) -> (status: Int32, stdout: Data, stderr: String) {
        guard let remaining = remaining(until: deadline) else {
            return (GitCommand.timedOutStatus, Data(), timeoutMessage)
        }
        return GitCommand.runData(args, in: root, timeout: remaining)
    }

    private nonisolated static func load(
        root: GitDirectory, target: Target?, budget: TimeInterval
    ) -> LoadResult {
        // A hung mount, a Git helper waiting on a prompt, a host that stopped
        // answering: the comparison fails and says so rather than spinning.
        let deadline = Date().addingTimeInterval(budget)
        let top = run(["rev-parse", "--show-toplevel"], in: root, by: deadline)
        guard top.status == 0 else {
            let message = [top.stderr, top.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
                ?? String(localized: "Unable to locate the Git repository.", bundle: .module)
            if top.status == 128, message.localizedCaseInsensitiveContains("not a git repository") {
                return .notRepository
            }
            return .failed(message)
        }
        let resolvedRoot = trimmedLine(top.stdout)
        guard !resolvedRoot.isEmpty else {
            return .failed(String(localized: "Git returned an empty repository path.", bundle: .module))
        }
        let repoRoot = root.directory(resolvedRoot)

        var loaded = Loaded()
        loaded.topLevel = resolvedRoot

        // Fails on a detached HEAD, which simply has no branch to name.
        let head = run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: repoRoot, by: deadline)
        loaded.branch = head.status == 0 ? trimmedLine(head.stdout) : nil

        // Line by line: a branch name that is not UTF-8 is left out of the
        // picker, not every branch with it.
        let locals = runData(
            ["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: repoRoot, by: deadline
        )
        if locals.status == 0 {
            loaded.localBranches = GitCommand.names(locals.stdout).sorted()
        }
        let remotes = runData(
            ["for-each-ref", "--format=%(refname:short)", "refs/remotes"], in: repoRoot, by: deadline
        )
        if remotes.status == 0 {
            // `origin/HEAD` is a symbolic pointer at another entry in this same
            // list, so offering it as a target would just duplicate a branch.
            loaded.remoteBranches = GitCommand.names(remotes.stdout)
                .filter { !$0.hasSuffix("/HEAD") }
                .sorted()
        }

        // The same record shape the Git panel asks for, because the same
        // parser reads it: seven fields, the record separator first. Five
        // fields with the separator last parsed to nothing, so the target
        // picker never had a recent commit to offer.
        let log = runData(
            ["log", "-n", "20", "--pretty=format:\(Self.recentCommitFormat)"],
            in: repoRoot, by: deadline
        )
        if log.status == 0 {
            loaded.recentCommits = GitStatusModel.parseRecentCommits(log.stdout)
        }

        guard let target else { return .repository(loaded) }
        // A branch follows its tip; everything else is re-verified where it was
        // pinned, which also catches a commit dropped by a rewrite.
        guard let remaining = remaining(until: deadline) else { return .failed(timeoutMessage) }
        let resolved: String
        switch resolution(of: target.tracksTip ? target.name : target.oid, in: repoRoot, timeout: remaining) {
        case .commit(let oid): resolved = oid
        case .missing: return .repository(loaded)
        case .timedOut: return .failed(timeoutMessage)
        }
        loaded.resolvedOID = resolved
        do {
            loaded.entries = try changedPaths(against: resolved, in: repoRoot, by: deadline)
        } catch let LoadFailure.message(message) {
            return .failed(message)
        } catch {
            return .failed(error.localizedDescription)
        }
        return .repository(loaded)
    }

    /// Every file that differs between `oid` and the working tree — tracked
    /// differences from `git diff`, plus files that exist only in the tree.
    ///
    /// Throws rather than returning an empty list on failure: "Git could not
    /// answer" and "nothing differs" look identical in a list, and the second
    /// is a claim this must never make on the first's behalf.
    private nonisolated static func changedPaths(
        against oid: String, in root: GitDirectory, by deadline: Date
    ) throws -> [Entry] {
        // `--no-ext-diff --no-textconv`: `--name-status` runs neither today,
        // but listing a comparison must never start a program the repository
        // names, whatever a later Git decides.
        let diff = runData(
            ["diff", "--no-ext-diff", "--no-textconv", "--name-status", "-z", "--end-of-options", oid],
            in: root, by: deadline
        )
        guard diff.status == 0 else {
            throw LoadFailure.message(
                failure(decoded(diff), path: String(localized: "the comparison", bundle: .module))
            )
        }
        var entries = parseNameStatus(diff.stdout)

        let untracked = runData(
            ["ls-files", "--others", "--exclude-standard", "-z"], in: root, by: deadline
        )
        guard untracked.status == 0 else {
            throw LoadFailure.message(
                failure(decoded(untracked), path: String(localized: "the untracked files", bundle: .module))
            )
        }
        if untracked.status == 0 {
            // A path can reach both lists — `git rm --cached` leaves the file on
            // disk while Git still reports it as deleted. The diff row is the
            // one that describes the comparison, so it wins and the duplicate is
            // dropped; two rows sharing a path would also collide as list ids.
            var seen = Set(entries.map(\.path))
            for path in GitCommand.names(untracked.stdout, separatedBy: 0) where !seen.contains(path) {
                seen.insert(path)
                entries.append(Entry(path: path, status: "?"))
            }
        }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Parses NUL-delimited `--name-status`. Unlike Git's default quoted
    /// output this preserves spaces, quotes, tabs, and newlines in file names.
    nonisolated static func parseNameStatus(_ output: String) -> [Entry] {
        parseNameStatus(Data(output.utf8))
    }

    /// Each field is decoded on its own. The status letters are Git's ASCII,
    /// so the framing survives a path that is not UTF-8; that path's row is
    /// dropped rather than shown — or reverted — under a repaired name.
    nonisolated static func parseNameStatus(_ output: Data) -> [Entry] {
        let decoded = GitCommand.records(output)
        let fields = decoded.map(\.text)
        var entries: [Entry] = []
        var index = 0
        while index < fields.count {
            guard let status = fields[index].first else {
                index += 1
                continue
            }
            // Renames and copies carry a similarity score and two paths; every
            // other status is one letter followed by a single path.
            if status == "R" || status == "C" {
                guard index + 2 < fields.count else { break }
                if let path = decoded[index + 2].exact, let original = decoded[index + 1].exact {
                    entries.append(Entry(path: path, status: status, origPath: original))
                }
                index += 3
            } else {
                guard index + 1 < fields.count else { break }
                if let path = decoded[index + 1].exact {
                    entries.append(Entry(path: path, status: status))
                }
                index += 2
            }
        }
        return entries
    }

    // MARK: - Git plumbing

    /// Refs must never reach Git as options. `--end-of-options` covers the
    /// commands that accept it, but `git checkout <ref> -- <path>` misparses it
    /// as a second ref ("only one reference expected, 2 given") — so rejecting
    /// a leading dash up front is what actually protects every call site.
    nonisolated static func isSafeRef(_ ref: String) -> Bool {
        !ref.isEmpty && !ref.hasPrefix("-")
    }

    /// The commit `ref` names, or nil when it is not a revision in this
    /// repository. `^{commit}` also rejects a tag that points at a blob.
    nonisolated static func resolveCommit(_ ref: String, in root: GitDirectory) -> String? {
        guard case .commit(let oid) = resolution(of: ref, in: root, timeout: nil) else { return nil }
        return oid
    }

    /// What resolving a revision found. A Git that ran out of time is kept
    /// apart from a revision that is not there: the one is a slow repository,
    /// the other a target to report as gone.
    nonisolated enum Resolution: Equatable, Sendable {
        case commit(String)
        case missing
        case timedOut
    }

    nonisolated static func resolution(
        of ref: String, in root: GitDirectory, timeout: TimeInterval?
    ) -> Resolution {
        guard isSafeRef(ref) else { return .missing }
        let run = GitCommand.run(
            ["rev-parse", "--verify", "--end-of-options", "\(ref)^{commit}"], in: root,
            timeout: timeout
        )
        if run.status == GitCommand.timedOutStatus { return .timedOut }
        guard run.status == 0 else { return .missing }
        let oid = trimmedLine(run.stdout)
        // SHA-1 is 40 characters and SHA-256 is 64; both are pure hex.
        guard oid.count >= 40, oid.allSatisfy(\.isHexDigit) else { return .missing }
        return .commit(oid)
    }

    private nonisolated static func resolveRepositoryRoot(in root: GitDirectory) -> String? {
        let top = GitCommand.run(["rev-parse", "--show-toplevel"], in: root)
        guard top.status == 0 else { return nil }
        let path = trimmedLine(top.stdout)
        return path.isEmpty ? nil : path
    }

    /// Whether `path` is in the tree at `oid` — or whether Git could not say.
    ///
    /// The three states matter because the answer picks between restoring a
    /// file and deleting it. Collapsing a failed probe into "absent" would let
    /// a transient Git error move a file the target really has to the Trash.
    private nonisolated enum TreeMembership {
        case present
        case absent
        case unknown(String)
    }

    /// The pathspec carries `:(literal)` so a name holding `*`, `?`, or `[…]`
    /// matches verbatim — keeping this check in lock-step with the literal
    /// pathspec the checkout below uses. `git checkout` does glob its pathspec
    /// while `ls-tree` matches more literally, so without this the gate and the
    /// destructive action it guards could disagree about which files are meant.
    private nonisolated static func membership(
        ofPath path: String, atCommit oid: String, in root: GitDirectory
    ) -> TreeMembership {
        let run = GitCommand.runData(
            ["ls-tree", "--name-only", "-z", "--end-of-options", oid, "--", ":(literal)\(path)"],
            in: root
        )
        guard run.status == 0 else {
            return .unknown(failure(decoded(run), path: path))
        }
        return GitCommand.names(run.stdout, separatedBy: 0).contains(path)
            ? .present
            : .absent
    }

    /// Restores one path to its state at `oid`. Returns a message on failure.
    ///
    /// `confirmed` was checked just before this ran, and is checked again for
    /// each path immediately before the step that writes it — the checkout
    /// or the Trash — since every Git command before that step (the `ls-tree`
    /// that decides between them, a rename's checkout and unstage) leaves
    /// time for a write to land. A rename's revert writes two paths in three
    /// steps, so both are checked before the first of them: a refusal there
    /// really has changed nothing, and only the new name's last check, after
    /// the old name is back, can stop it halfway — which its message says.
    ///
    /// What no check closes is the instant between it and the step after
    /// it: Git's command line has no way to write a file only if it still
    /// is what was checked, so a write landing between the last check and
    /// the checkout is overwritten, and one landing before the move to the
    /// Trash goes to the Trash with the file. The checks make that window
    /// one command long, not the length of the question.
    ///
    /// `beforeLastCheck` runs right before that last check; tests land a
    /// write there. `beforeUnstage` runs between a rename's checkout and its
    /// unstage; tests take the index lock there.
    nonisolated static func revertToTarget(
        path: String, renameFrom: String?, oid: String, in root: GitDirectory,
        confirmed: FileFingerprint, beforeLastCheck: (() -> Void)? = nil,
        beforeUnstage: (() -> Void)? = nil
    ) -> String? {
        func changedSinceConfirmed(_ relativePath: String) -> String? {
            guard !confirmed.isUnchanged(relativePath) else { return nil }
            return String(localized: "\(relativePath) changed while the confirmation was open, so nothing was reverted. Review it and try again.", bundle: .module)
        }
        // `--` ends options but does NOT disable glob interpretation, so a path
        // holding `*`, `?`, or `[…]` would otherwise match — and destructively
        // revert — sibling files. `:(literal)` forces the whole string to be
        // read as one path.
        let literal = ":(literal)\(path)"

        if let renameFrom, renameFrom != path {
            // Restore the old name first, so a failure aborts before anything is
            // removed and the tree is left exactly as it was.
            if let changed = changedSinceConfirmed(renameFrom) ?? changedSinceConfirmed(path) {
                return changed
            }
            let restore = GitCommand.run(
                ["checkout", oid, "--", ":(literal)\(renameFrom)"], in: root
            )
            guard restore.status == 0 else { return failure(restore, path: renameFrom) }
            beforeUnstage?()
            // Index-only: drop the stale new-path entry. Never touches disk.
            let unstage = GitCommand.run(
                ["rm", "-f", "--cached", "--ignore-unmatch", "--", literal], in: root
            )
            guard unstage.status == 0 else {
                // Halfway: the old name is already back, so Git's own error
                // alone — an index lock another program took between the two
                // commands — would read as though nothing had happened.
                return String(localized: "\(renameFrom) was restored, but \(path) could not be removed from the index, so it was left as it is: \(failure(unstage, path: path))", bundle: .module)
            }
            // A case-only rename (`Foo.swift` → `foo.swift`) on a
            // case-insensitive volume — the macOS default — leaves both names
            // pointing at one inode, so removing the new path here would wipe
            // the file the checkout just restored.
            guard !isSameFileSystemEntry(
                root.appending(path), root.appending(renameFrom)
            ) else { return nil }
            beforeLastCheck?()
            guard confirmed.isUnchanged(path) else {
                // Halfway, and said so: the old name is back and the new one
                // is out of the index, but its file stays where it is.
                return String(localized: "\(renameFrom) was restored and \(path) was removed from the index, but its file changed while the revert ran, so it was left where it is. Review it.", bundle: .module)
            }
            return trash(path: path, in: root)
        }

        switch membership(ofPath: path, atCommit: oid, in: root) {
        case .present:
            if let changed = changedSinceConfirmed(path) { return changed }
            // No `--end-of-options` here: checkout reads it as a second ref.
            // `isSafeRef` on the way in is what protects the ref itself.
            let run = GitCommand.run(["checkout", oid, "--", literal], in: root)
            return run.status == 0 ? nil : failure(run, path: path)
        case .unknown(let message):
            // Never guess. Guessing "absent" here deletes the file.
            return String(
                localized: "Could not tell whether \(path) exists at the comparison target, so nothing was changed: \(message)", bundle: .module,
                comment: "Revert aborted because Git could not read the target's tree."
            )
        case .absent:
            break
        }

        // Absent at the target, so this is a working-tree addition.
        // `--ignore-unmatch` keeps `rm` at exit 0 when the path was never
        // staged; a real failure (an index lock, a rejected pathspec) still
        // aborts before anything leaves the working tree. Checked before the
        // unstage as well as after, for the same reason as a rename's.
        if let changed = changedSinceConfirmed(path) { return changed }
        let unstage = GitCommand.run(
            ["rm", "-f", "--cached", "--ignore-unmatch", "--", literal], in: root
        )
        guard unstage.status == 0 else { return failure(unstage, path: path) }
        beforeLastCheck?()
        guard confirmed.isUnchanged(path) else {
            // `rm` names what it took out of the index, and says nothing
            // for a path that was never in it.
            let unstaged = !unstage.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return unstaged
                ? String(localized: "\(path) was removed from the index, but its file changed while the revert ran, so it was left where it is. Review it.", bundle: .module)
                : changedSinceConfirmed(path)
        }
        return trash(path: path, in: root)
    }

    /// Removes a path the target does not have. The Trash rather than an
    /// unlink, matching how the Git panel discards untracked files: reverting
    /// to a target is undoable in Git only for content Git already knows about.
    private nonisolated static func trash(path: String, in root: GitDirectory) -> String? {
        let url = URL(fileURLWithPath: root.path, isDirectory: true).appendingPathComponent(path)
        // `lstat`, not `fileExists`, which follows a link: a symlink whose
        // target is missing would be passed over and left behind as an
        // untracked file after a revert that reported success.
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private nonisolated static func isSameFileSystemEntry(_ lhs: String, _ rhs: String) -> Bool {
        let fm = FileManager.default
        guard let left = try? fm.attributesOfItem(atPath: lhs),
              let right = try? fm.attributesOfItem(atPath: rhs),
              let leftNode = left[.systemFileNumber] as? Int,
              let rightNode = right[.systemFileNumber] as? Int,
              let leftDevice = left[.systemNumber] as? Int,
              let rightDevice = right[.systemNumber] as? Int
        else { return false }
        return leftNode == rightNode && leftDevice == rightDevice
    }

    /// Git's own diagnostic, made safe to show; see
    /// ``GitStatusModel.gitFailureMessage(_:fallback:)`` for why the cleaning
    /// happens here rather than on the way out of the command.
    private nonisolated static func failure(
        _ run: (status: Int32, stdout: String, stderr: String), path: String
    ) -> String {
        let text = [run.stderr, run.stdout]
            .lazy
            .map { RemoteFileService.sanitized($0, maxLines: 8) }
            .first { !$0.isEmpty }
        return text ?? String(localized: "Unable to revert \(path)", bundle: .module)
    }

    /// A raw run's output as text, for the failure message alone.
    private nonisolated static func decoded(
        _ run: (status: Int32, stdout: Data, stderr: String)
    ) -> (status: Int32, stdout: String, stderr: String) {
        (run.status, String(decoding: run.stdout, as: UTF8.self), run.stderr)
    }

    private nonisolated static func trimmedLine(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
