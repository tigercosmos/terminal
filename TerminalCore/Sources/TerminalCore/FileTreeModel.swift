//
//  FileTreeModel.swift
//  TerminalCore
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation

/// Flattened, lazily-expanded view of a directory tree, on this machine or on
/// the host a terminal has ssh'd into.
@MainActor
public final class FileTreeModel: nonisolated ObservableObject {
    /// How the tree tells the user an operation failed — a rename onto a name
    /// that is taken, a folder that could not be written.
    ///
    /// Injected rather than put up here, because an alert is the view layer's
    /// business and because a rename against a temp directory has to be
    /// checkable without one. There is no default: a model that silently
    /// swallowed its failures would look like a rename that did nothing.
    public typealias FailureReporter = @MainActor (_ message: String, _ detail: String) -> Void

    private let reportFailure: FailureReporter

    /// How long one rebuild may wait for local listings read on a worker, or
    /// nil to read them on the main actor as the tree is built.
    private let localListingWait: TimeInterval?

    /// - Parameter localListingWait: nil, the default, reads a local
    ///   directory while the rows are built, so `items` is complete the
    ///   moment `sync(root:)` returns. Given a duration, each local directory
    ///   is instead listed, stat'd and sorted on a worker, and a rebuild
    ///   waits at most that long for the answers: a small directory still
    ///   appears in the same turn, while a folder of fifty thousand entries,
    ///   or one on a mount that has stopped answering, fills in behind the
    ///   view — ``status`` is ``Status/loading`` until the root arrives, and
    ///   ``isLoading(_:)`` names an open folder still being read — instead of
    ///   holding the main thread for as long as the read takes.
    public init(reportFailure: @escaping FailureReporter, localListingWait: TimeInterval? = nil) {
        self.reportFailure = reportFailure
        self.localListingWait = localListingWait
    }

    public struct Item: Identifiable, Equatable {
        public var id: String { path }
        public let name: String
        public let path: String
        public let isDirectory: Bool
        public let depth: Int
        /// True for the transient inline "new file/folder" input row, which
        /// has no backing file yet.
        public var isDraft = false
    }

    /// A pending inline "new file/folder": an input row shown inside
    /// `parentDir` until the user names it (Enter) or cancels (Escape/blur).
    public struct Draft: Equatable {
        let parentDir: String
        public let isDirectory: Bool
    }

    /// Which machine the rows describe.
    ///
    /// A local tree is read straight off the file system while the panel is
    /// being laid out: `contentsOfDirectory` on a warm directory is
    /// microseconds, and the panel already re-reads on a two-second timer. A
    /// remote tree cannot work that way — every listing is an ssh round trip —
    /// so its rows come from a cache that fills in behind the view.
    public enum Source: Equatable {
        case local
        case remote(RemoteShellDestination)
    }

    /// What the panel has to say beyond its rows.
    public enum Status: Equatable {
        case ready
        /// A listing is in flight and there is nothing to show yet: a remote
        /// one, or a local one read on a worker (see `localListingWait`).
        case loading
        /// The host could not be reached. The tree stays as it is and the
        /// panel shows this instead, until the user retries or the terminal
        /// moves somewhere else.
        case unreachable(String)
        /// The terminal is sitting in a folder the user has put out of
        /// Terminal's reach — see ``ProtectedDirectories``. Distinct from an
        /// empty listing, which is what an unexplained blank panel would look
        /// like here.
        case restricted
    }

    @Published public private(set) var rootPath = ""
    @Published public private(set) var items: [Item] = []
    @Published public private(set) var source = Source.local
    @Published public private(set) var status = Status.ready
    /// Path of the row currently being renamed inline, if any.
    @Published public private(set) var renamingPath: String?
    /// The pending new-file/folder input row, if any.
    @Published public private(set) var draft: Draft?
    private var expanded: Set<String> = []

    /// Listings fetched from a remote host, with when they arrived. Cleared
    /// whenever the tree changes host.
    private var remoteListings: [String: (entries: [Entry], loadedAt: Date)] = [:]
    private var pendingDirectories: Set<String> = []
    /// Where an ssh login lands, learned from the first listing, so the tree
    /// has somewhere to root when the host could not say where the terminal
    /// is. Cleared with the listings when the tree changes host.
    private var loginDirectory: String?
    /// Bumped whenever the host or root changes, so a listing that arrives
    /// after the terminal moved on is discarded rather than shown.
    private var generation: UInt = 0

    /// Local listings read on a worker, by directory, and the reads in flight.
    private var localListings: [String: LocalListing] = [:]
    private var localRequests: [String: LocalListingRequest] = [:]
    /// Bumped by whatever may have changed the disk under the tree — a sync,
    /// a file operation — so each directory shown is read again. Expanding a
    /// folder is not one: the listings already held still describe the disk.
    private var localEpoch: UInt = 0
    /// The epoch of the last change the tree made itself. A listing older
    /// than that is read again however long it takes: the user is looking for
    /// the file they just renamed.
    private var localChangeEpoch: UInt = 0
    /// Until when the rebuild under way may wait for worker listings.
    private var localListingDeadline = Date.distantPast

    /// How long a remote listing is trusted before the panel's next tick
    /// re-fetches it. Long enough that sitting on an expanded tree is not a
    /// steady stream of commands, short enough that a build dropping files
    /// into a folder shows up while the user is still looking at it.
    private static let remoteRefreshInterval: TimeInterval = 10

    /// A directory's contents, from either machine — the remote service's shape
    /// is exactly what the local read produces, so there is nothing to convert.
    private typealias Entry = RemoteFileService.Entry

    public var rootName: String {
        (rootPath as NSString).lastPathComponent
    }

    /// The connection the rows come from, when they do not come from this
    /// machine. Passed along when a row is opened so the tab reads the file
    /// over the same connection.
    public var remoteDestination: RemoteShellDestination? {
        guard case .remote(let destination) = source else { return nil }
        return destination
    }

    /// The host whose files are shown, when they are not this machine's.
    public var remoteHost: String? { remoteDestination?.host }

    /// Whether the tree can be edited. Terminal only creates, renames, and
    /// trashes files it can reach through the file system.
    public var isEditable: Bool { source == .local }

    public func isExpanded(_ item: Item) -> Bool {
        expanded.contains(item.path)
    }

    /// Points the tree at `root` on this machine (collapsing everything if it
    /// moved) and re-reads visible directories. Cheap when nothing changed.
    public func sync(root: String) {
        leaveHost(unless: .local)
        move(to: root, source: .local)
        // Set on every sync rather than only on a move: the setting can be
        // turned off while the tree is already pointed at a guarded folder,
        // and the next tick is what has to notice.
        status = ProtectedDirectories.denies(root) ? .restricted : .ready
        localEpoch &+= 1
        rebuild()
    }

    /// Points the tree at a directory on the host a terminal has ssh'd into.
    ///
    /// `directory` is where the terminal has got to on that host, once the
    /// session has established it — see ``TerminalSession/remoteRoot(on:)``.
    /// When it could not be established the tree roots at the directory an ssh
    /// login lands in: the far side of the connection is still browsable, it
    /// just does not follow the remote `cd`.
    public func sync(remote destination: RemoteShellDestination, directory: String?) {
        leaveHost(unless: .remote(destination))
        guard let root = directory ?? loginDirectory else {
            move(to: "", source: .remote(destination))
            if status == .ready { status = .loading }
            // The listing reports the directory it ran in, so asking for the
            // login directory by name first would be a round trip spent
            // learning something the next one says anyway.
            requestRemoteListing(of: Self.loginDirectoryRequest, from: destination)
            rebuild()
            return
        }
        move(to: root, source: .remote(destination))
        rebuild()
    }

    /// Hangs up on the host the tree is leaving, if it is leaving one.
    ///
    /// Closing the master here rather than letting it lapse keeps a connection
    /// from outliving the reason it existed by the whole `ControlPersist`
    /// window — the user exited ssh, or the panel followed another session.
    private func leaveHost(unless next: Source) {
        guard source != next, case .remote(let previous) = source else { return }
        Task.detached(priority: .utility) { RemoteFileService.disconnect(from: previous) }
        remoteListings = [:]
        loginDirectory = nil
        status = .ready
    }

    /// Tries the host again after a failure. The tree is otherwise left alone
    /// once a connection fails, so a host that is down does not become an ssh
    /// attempt every two seconds for as long as the panel is open.
    public func retry() {
        guard case .unreachable = status else { return }
        status = .ready
        remoteListings = [:]
        // The first connection to a host fails before the tree has a root, and
        // `rebuild` has no tree to walk in that state — so nothing would be
        // asked for again. That is also the likeliest failure there is: a host
        // that is down, or one that wanted a password.
        guard case .remote(let destination) = source, rootPath.isEmpty else {
            rebuild()
            return
        }
        status = .loading
        requestRemoteListing(of: Self.loginDirectoryRequest, from: destination)
    }

    private func move(to root: String, source newSource: Source) {
        guard root != rootPath || newSource != source else { return }
        rootPath = root
        source = newSource
        expanded = []
        // Any in-progress inline edit belonged to the old tree.
        renamingPath = nil
        draft = nil
        // Requests already in flight will be discarded on arrival, so their
        // directories have to stop counting as pending or nothing would ever
        // ask for them again.
        pendingDirectories = []
        localListings = [:]
        localRequests = [:]
        generation &+= 1
    }

    /// Whether this row is a folder Terminal has been told to stay out of.
    /// The panel draws it locked rather than hiding it: the folder is really
    /// there, and a row that vanished would read as a folder that is gone.
    public func isRestricted(_ item: Item) -> Bool {
        source == .local && ProtectedDirectories.denies(item.path)
    }

    public func toggle(_ item: Item) {
        guard item.isDirectory, !isRestricted(item) else { return }
        if !expanded.insert(item.path).inserted {
            expanded.remove(item.path)
        }
        rebuild()
    }

    /// Opens every folder between the root and `path`, so its row is shown
    /// once the listings on the way have arrived. With listings read on a
    /// worker the folders on the way are not rows yet, which is why this
    /// takes a path rather than an item per level. A folder Terminal stays
    /// out of stops the walk; a name that turns out not to be a folder opens
    /// nothing, since only listed folders are ever descended into.
    public func expandAncestors(of path: String) {
        guard !rootPath.isEmpty, path.hasPrefix(rootPath + "/") else { return }
        var directory = rootPath
        var opened = false
        for component in path.dropFirst(rootPath.count + 1).split(separator: "/").dropLast() {
            directory += "/" + component
            if source == .local, ProtectedDirectories.denies(directory) { break }
            opened = expanded.insert(directory).inserted || opened
        }
        if opened { rebuild() }
    }

    /// Whether `item` is an open folder whose contents have not arrived yet —
    /// the first read of it is still on a worker.
    public func isLoading(_ item: Item) -> Bool {
        guard item.isDirectory, expanded.contains(item.path) else { return false }
        switch source {
        case .local:
            return localListings[item.path] == nil && localRequests[item.path] != nil
        case .remote:
            return remoteListings[item.path] == nil && pendingDirectories.contains(item.path)
        }
    }

    /// Moves `item` to the Trash, then rebuilds so it drops out of the tree.
    ///
    /// The editing operations all guard on ``isEditable`` rather than trusting
    /// the panel to have hidden them: a remote row's path is an absolute path
    /// on the *other* machine, and running one of these against it would
    /// quietly rename or trash whatever happens to sit at the same path here.
    public func moveToTrash(_ item: Item) {
        guard isEditable else { return }
        do {
            try FileManager.default.trashItem(
                at: URL(fileURLWithPath: item.path), resultingItemURL: nil
            )
            expanded.remove(item.path)
            localEpoch &+= 1
            localChangeEpoch = localEpoch
        } catch {
            presentError(
                String(
                    localized: "Couldn’t move “\(item.name)” to the Trash.", bundle: .module,
                    comment: "File operation error. The placeholder is a file or folder name."
                ),
                error.localizedDescription
            )
        }
        rebuild()
    }

    // MARK: - Rename

    public func beginRename(_ item: Item) {
        guard isEditable else { return }
        renamingPath = item.path
    }

    public func cancelRename() {
        renamingPath = nil
    }

    /// Renames `item` in place. No-ops on an empty or unchanged name; shows an
    /// alert if the name collides or the filesystem move fails. Returns the new
    /// absolute path when the file actually moved, so callers can follow it
    /// (e.g. re-point open tabs).
    @discardableResult
    public func rename(_ item: Item, to newName: String) -> String? {
        renamingPath = nil
        guard isEditable else { return nil }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return nil }
        guard !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            presentError(
                String(localized: "Couldn’t rename to “\(trimmed)”.", bundle: .module),
                String(localized: "A name can’t contain “/” or be “.” or “..”.", bundle: .module)
            )
            return nil
        }
        let dir = (item.path as NSString).deletingLastPathComponent
        let dest = (dir as NSString).appendingPathComponent(trimmed)
        let fm = FileManager.default
        // A case-only rename ("foo"→"Foo") maps to the same file on a
        // case-insensitive volume, so don't treat that as a collision.
        let caseOnlyChange = trimmed.lowercased() == item.name.lowercased()
        guard caseOnlyChange || !fm.fileExists(atPath: dest) else {
            presentError(
                String(localized: "Couldn’t rename to “\(trimmed)”.", bundle: .module),
                String(localized: "An item named “\(trimmed)” already exists here.", bundle: .module)
            )
            return nil
        }
        do {
            try fm.moveItem(atPath: item.path, toPath: dest)
            remapExpanded(from: item.path, to: dest)
            localEpoch &+= 1
            localChangeEpoch = localEpoch
        } catch {
            presentError(String(localized: "Couldn’t rename to “\(trimmed)”.", bundle: .module), error.localizedDescription)
            return nil
        }
        rebuild()
        return dest
    }

    /// Keeps expansion state after a directory rename by rewriting the old
    /// path prefix (for the folder itself and any expanded descendants).
    private func remapExpanded(from oldPath: String, to newPath: String) {
        guard expanded.contains(where: { $0 == oldPath || $0.hasPrefix(oldPath + "/") })
        else { return }
        expanded = Set(expanded.map { path in
            if path == oldPath { return newPath }
            if path.hasPrefix(oldPath + "/") {
                return newPath + String(path.dropFirst(oldPath.count))
            }
            return path
        })
    }

    // MARK: - Create (inline draft)

    /// Opens an inline input row for a new file inside `directory`.
    public func beginNewFile(in directory: String) {
        startDraft(in: directory, isDirectory: false)
    }

    /// Opens an inline input row for a new folder inside `directory`.
    public func beginNewFolder(in directory: String) {
        startDraft(in: directory, isDirectory: true)
    }

    private func startDraft(in directory: String, isDirectory: Bool) {
        guard isEditable else { return }
        renamingPath = nil
        draft = Draft(parentDir: directory, isDirectory: isDirectory)
        // Reveal the folder's contents so the input row is visible.
        expanded.insert(directory)
        rebuild()
    }

    public func cancelDraft() {
        guard draft != nil else { return }
        draft = nil
        rebuild()
    }

    /// Commits the pending draft, creating the file or folder. An empty name
    /// cancels (matching VS Code). Returns the new file's path — for files
    /// only — so the caller can open it.
    @discardableResult
    public func commitDraft(name: String) -> String? {
        guard let draft else { return nil }
        self.draft = nil
        guard isEditable else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { rebuild(); return nil }
        guard !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            presentError(
                String(localized: "Couldn’t create “\(trimmed)”.", bundle: .module),
                String(localized: "A name can’t contain “/” or be “.” or “..”.", bundle: .module)
            )
            rebuild()
            return nil
        }
        let dest = (draft.parentDir as NSString).appendingPathComponent(trimmed)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dest) else {
            presentError(
                String(localized: "Couldn’t create “\(trimmed)”.", bundle: .module),
                String(localized: "An item named “\(trimmed)” already exists here.", bundle: .module)
            )
            rebuild()
            return nil
        }
        var createdFile: String?
        localEpoch &+= 1
        localChangeEpoch = localEpoch
        if draft.isDirectory {
            do {
                try fm.createDirectory(atPath: dest, withIntermediateDirectories: false)
            } catch {
                presentError(String(localized: "Couldn’t create the folder.", bundle: .module), error.localizedDescription)
            }
        } else if fm.createFile(atPath: dest, contents: nil) {
            createdFile = dest
        } else {
            presentError(
                String(localized: "Couldn’t create the file.", bundle: .module),
                String(localized: "It could not be written to disk.", bundle: .module)
            )
        }
        rebuild()
        return createdFile
    }

    private func presentError(_ messageText: String, _ informativeText: String) {
        reportFailure(messageText, informativeText)
    }

    private func rebuild() {
        // No root yet — a remote tree waiting to learn where it starts. The
        // rows from wherever the tree was pointed before are not this host's.
        guard !rootPath.isEmpty else {
            items = []
            return
        }
        var out: [Item] = []
        localListingDeadline = Date().addingTimeInterval(localListingWait ?? 0)
        let readsBefore = Set(localRequests.keys)
        appendChildren(of: rootPath, depth: 0, into: &out)
        if out != items {
            items = out
        } else if Set(localRequests.keys) != readsBefore {
            // A folder started or stopped loading without a row changing —
            // `isLoading(_:)` changed, which a view draws.
            objectWillChange.send()
        }
        if readsLocalListingsOnWorker {
            // Nothing to show for the root until its first listing lands.
            if status == .ready, localListings[rootPath] == nil, localRequests[rootPath] != nil {
                status = .loading
            } else if status == .loading, localListings[rootPath] != nil {
                status = .ready
            }
        }
    }

    private var readsLocalListingsOnWorker: Bool {
        localListingWait != nil && source == .local
    }

    private func appendChildren(of dir: String, depth: Int, into out: inout [Item]) {
        // Guard against runaway recursion through symlink cycles.
        guard depth < 32 else { return }
        // Show the inline new-file/folder input at the top of its folder.
        if let draft, draft.parentDir == dir {
            out.append(
                Item(
                    name: "", path: dir + "/\u{1}draft",
                    isDirectory: draft.isDirectory, depth: depth, isDraft: true
                )
            )
        }
        let children: [Item]
        if readsLocalListingsOnWorker {
            // Listed, filtered and sorted on the worker already: the sort is
            // most of the cost of a large folder.
            guard let listed = workerEntries(in: dir) else { return }
            children = listed.map {
                Item(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, depth: depth)
            }
        } else {
            guard let entries = entries(in: dir) else { return }
            children = Self.ordered(entries).map { entry in
                Item(
                    name: entry.name,
                    path: (dir as NSString).appendingPathComponent(entry.name),
                    isDirectory: entry.isDirectory,
                    depth: depth
                )
            }
        }

        for child in children {
            out.append(child)
            if child.isDirectory, expanded.contains(child.path) {
                appendChildren(of: child.path, depth: depth + 1, into: &out)
            }
        }
    }

    /// The rows' order: folders first, then names as Finder sorts them, with
    /// `.git` left out.
    private nonisolated static func ordered(_ entries: [Entry]) -> [Entry] {
        entries
            .filter { $0.name != ".git" }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    /// The contents of `dir`, or nil when there are none to show yet — an
    /// unreadable directory locally, a listing still in flight remotely.
    private func entries(in dir: String) -> [Entry]? {
        switch source {
        case .local:
            return Self.localEntries(in: dir)
        case .remote(let destination):
            guard let listing = remoteListings[dir] else {
                requestRemoteListing(of: dir, from: destination)
                return nil
            }
            if Date().timeIntervalSince(listing.loadedAt) > Self.remoteRefreshInterval {
                requestRemoteListing(of: dir, from: destination)
            }
            return listing.entries
        }
    }

    /// A local directory's contents, read straight off the file system.
    private nonisolated static func localEntries(in dir: String) -> [Entry]? {
        // Before the listing, not after: reading a guarded folder is what
        // raises the privacy prompt, so the refusal has to come first.
        guard !ProtectedDirectories.denies(dir) else { return nil }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
        return names.map { name in
            let path = (dir as NSString).appendingPathComponent(name)
            // A guarded child is one of the folders macOS names, all of
            // which are directories — reported as one without asking, so
            // that drawing the row of a folder we won't open doesn't
            // become the one call that touches it.
            guard !ProtectedDirectories.denies(path) else {
                return Entry(name: name, isDirectory: true)
            }
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: path, isDirectory: &isDirectory)
            return Entry(name: name, isDirectory: isDirectory.boolValue)
        }
    }

    // MARK: - Local listings on a worker

    /// One row of a worker listing, its path already joined.
    private nonisolated struct ListedEntry: Sendable {
        let name: String
        let path: String
        let isDirectory: Bool
    }

    private struct LocalListing {
        /// Nil for a directory that could not be read.
        let entries: [ListedEntry]?
        let epoch: UInt
        let loadedAt: Date
        /// How long the read took, which bounds how often it is repeated.
        let duration: TimeInterval
    }

    /// A read in flight. The rebuild that started it may wait on it for a
    /// moment; whoever takes the answer first — that wait, or the hop back to
    /// the main actor when it lands — consumes it.
    private nonisolated final class LocalListingRequest: @unchecked Sendable {
        let directory: String
        let epoch: UInt
        let generation: UInt
        private let lock = NSLock()
        private let finished = DispatchSemaphore(value: 0)
        private var answer: (entries: [ListedEntry]?, duration: TimeInterval)?

        init(directory: String, epoch: UInt, generation: UInt) {
            self.directory = directory
            self.epoch = epoch
            self.generation = generation
        }

        func finish(_ entries: [ListedEntry]?, duration: TimeInterval) {
            lock.lock()
            answer = (entries, duration)
            lock.unlock()
            finished.signal()
        }

        /// The answer, once there is one, waiting no later than `deadline`.
        func answer(waitingUntil deadline: Date) -> (entries: [ListedEntry]?, duration: TimeInterval)? {
            if let answer = current() { return answer }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            _ = finished.wait(timeout: .now() + remaining)
            return current()
        }

        private func current() -> (entries: [ListedEntry]?, duration: TimeInterval)? {
            lock.lock()
            defer { lock.unlock() }
            return answer
        }
    }

    /// A slow read is repeated at most this share of the time, so a huge
    /// folder left open does not keep a core busy re-reading it on every sync.
    /// A read quicker than `slowLocalListing` is always repeated.
    private static let localListingDutyCycle = 0.05
    private static let slowLocalListing: TimeInterval = 0.02

    /// What a rebuild shows for `dir`: its listing when one is current, or
    /// arrives within the rebuild's wait; otherwise the last one there was,
    /// with a fresh read on its way, or nothing yet.
    private func workerEntries(in dir: String) -> [ListedEntry]? {
        guard !ProtectedDirectories.denies(dir) else { return nil }
        let held = localListings[dir]
        if let held {
            if held.epoch == localEpoch { return held.entries }
            let age = Date().timeIntervalSince(held.loadedAt)
            if held.epoch >= localChangeEpoch, let window = repeatWindow(held.duration), age < window {
                // Older than the sync that asked, and kept anyway so a huge
                // folder is not re-read on every one. Kept for the window
                // alone: without a read booked for its end, the rows stayed
                // a pre-sync snapshot until some later sync came along.
                scheduleReread(of: dir, after: window - age)
                return held.entries
            }
        }
        // A read begun before the tree's own last change may not have seen it.
        let inFlight = localRequests[dir].flatMap { $0.epoch >= localChangeEpoch ? $0 : nil }
        let request = inFlight ?? startLocalListing(of: dir)
        if let answer = request.answer(waitingUntil: localListingDeadline) {
            store(answer, for: request)
            // A read already under way when the sync came is shared rather
            // than doubled, but it may have listed the folder before whatever
            // the sync is about; one more pass reads it again (or books the
            // read, for a folder too slow to repeat at once).
            if request.epoch != localEpoch { scheduleReread(of: dir, after: 0) }
            return answer.entries
        }
        return held?.entries
    }

    /// How long a listing that took `duration` is shown before a sync reads
    /// it again, or nil to read it again on every sync. Settable so a test
    /// can make a small folder count as slow.
    var repeatWindow: (_ duration: TimeInterval) -> TimeInterval? = { duration in
        duration >= FileTreeModel.slowLocalListing ? duration / FileTreeModel.localListingDutyCycle : nil
    }

    /// Directories with a rebuild booked to read them again.
    private var rereads: Set<String> = []

    /// Rebuilds after `delay`, which reads `dir` again if it is still shown
    /// and its listing is still older than the last sync. One booking per
    /// directory at a time; a move to another root cancels it.
    private func scheduleReread(of dir: String, after delay: TimeInterval) {
        guard rereads.insert(dir).inserted else { return }
        let generation = generation
        Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self else { return }
            self.rereads.remove(dir)
            guard self.generation == generation, self.readsLocalListingsOnWorker else { return }
            self.rebuild()
        }
    }

    private func startLocalListing(of dir: String) -> LocalListingRequest {
        let request = LocalListingRequest(directory: dir, epoch: localEpoch, generation: generation)
        localRequests[dir] = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = Date()
            let entries = Self.localEntries(in: dir).map { entries in
                Self.ordered(entries).map { entry in
                    ListedEntry(
                        name: entry.name,
                        path: (dir as NSString).appendingPathComponent(entry.name),
                        isDirectory: entry.isDirectory
                    )
                }
            }
            request.finish(entries, duration: Date().timeIntervalSince(start))
            // Whether or not the rebuild already took it: the hop is what
            // shows an answer that came too late for the wait.
            Task { @MainActor [weak self] in self?.deliver(request) }
        }
        return request
    }

    private func store(
        _ answer: (entries: [ListedEntry]?, duration: TimeInterval), for request: LocalListingRequest
    ) {
        guard localRequests[request.directory] === request else { return }
        localRequests[request.directory] = nil
        localListings[request.directory] = LocalListing(
            entries: answer.entries, epoch: request.epoch, loadedAt: Date(), duration: answer.duration
        )
    }

    /// A read that landed after its rebuild stopped waiting.
    private func deliver(_ request: LocalListingRequest) {
        guard request.generation == generation, localRequests[request.directory] === request,
              let answer = request.answer(waitingUntil: .distantPast) else { return }
        let before = items
        store(answer, for: request)
        rebuild()
        // An empty folder's listing changes no row, but it is no longer loading.
        if items == before { objectWillChange.send() }
    }

    // MARK: - Remote listings

    /// The directory an ssh login lands in, asked for by the only name that
    /// works before its real one is known.
    private static let loginDirectoryRequest = "."

    private func requestRemoteListing(
        of dir: String, from destination: RemoteShellDestination
    ) {
        // A host that just refused a connection would otherwise be asked again
        // on the panel's next tick, and on every tick after that.
        guard !isUnreachable, pendingDirectories.insert(dir).inserted else { return }
        // An empty panel with no rows and no explanation reads as "this host
        // has no files"; say the connection is still being made instead.
        if items.isEmpty, status == .ready { status = .loading }
        let generation = generation

        Task { [weak self] in
            let listing = await Task.detached(priority: .utility) {
                // Nothing is watching for this any more; do not pay for the
                // connection. Only what the caller can already cancel reaches
                // here early enough for this to fire.
                guard !Task.isCancelled else { return nil as Result<RemoteFileService.Listing, RemoteFileService.Failure>? }
                return RemoteFileService.attempt { try RemoteFileService.entries(in: dir, on: destination) }
            }.value
            guard let self, let listing, self.generation == generation else { return }
            self.pendingDirectories.remove(dir)
            switch listing {
            case .success(let contents):
                self.remoteListings[contents.directory] = (contents.entries, Date())
                if self.status == .loading { self.status = .ready }
                // The listing names the directory it actually ran in, which is
                // how the tree learns where an ssh login lands without having
                // spent a round trip asking.
                if dir == Self.loginDirectoryRequest {
                    self.loginDirectory = contents.directory
                    self.sync(remote: destination, directory: nil)
                    return
                }
            case .failure(let failure):
                self.recordRemoteFailure(failure, atPath: dir)
            }
            self.rebuild()
        }
    }

    /// A directory that is merely gone is remembered as empty, so the tree
    /// stops asking for it. A host that cannot be reached stops the tree.
    private func recordRemoteFailure(
        _ failure: RemoteFileService.Failure, atPath dir: String
    ) {
        switch failure {
        case .pathUnavailable(let message):
            // The root itself being unreadable is not one folder failing —
            // there is no tree left to show.
            guard dir != Self.loginDirectoryRequest, dir != rootPath else {
                status = .unreachable(message)
                return
            }
            remoteListings[dir] = ([], Date())
        case .unreachable(let message):
            status = .unreachable(message)
        }
    }

    private var isUnreachable: Bool {
        if case .unreachable = status { return true }
        return false
    }
}
