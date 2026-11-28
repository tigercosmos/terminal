//
//  CompareTab.swift
//  TerminalLinux
//
//  Ported from terminal/CompareDiffView.swift (`CompareTab`, and the blame
//  lookups of `CompareColumnsCoordinator`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import TerminalResources

/// One file with two versions of it side by side, opened as a pane: a Git
/// panel diff (`PaneContent.diff`) or a comparison against a revision
/// (`PaneContent.compare`).
///
/// Both entry points are the same question asked of different revisions:
/// "a Git rev spec on the left, and on the right either the live file or
/// another rev spec" — see `CompareSides`. The left column is always
/// read-only. The right is the file on disk, live and editable, wherever
/// there is a local file to edit: read the comparison and fix the code in
/// the same view, then save.
///
/// The right column is a `FileDocument`, the editor's own document type, so
/// saving, the dirty mark, the changed-on-disk and save-conflict prompts and
/// the prompt on closing with unsaved edits behave exactly as in an editor
/// pane. A staged or commit diff puts a read-only Git snapshot there.
///
/// Nothing is read until `reload()`: the view calls it when it is made, so a
/// restored workspace runs Git only for the comparisons it shows.
///
/// Threading: main actor; Git runs detached and lands back here.
public final class CompareTab: nonisolated ObservableObject, nonisolated Identifiable {
    public nonisolated let id = UUID()

    /// The repository the comparison runs in, and the machine it is on.
    public let repository: GitDirectory
    /// Repository-relative path of the right column's file.
    @Published public private(set) var path: String
    /// The file's path *at the target* when it was renamed, so the left
    /// column reads the file's own history instead of showing it all as new.
    public let origPath: String?
    public let sides: CompareSides
    /// Set for a comparison restored from a saved session whose repository
    /// was on another host. Terminal does not open an ssh connection at
    /// launch to read it, so the pane says where the comparison is instead of
    /// running Git against whatever sits at the same path here.
    public let disconnectedHost: String?
    /// The right column.
    public let document: FileDocument

    /// Unsaved edits in the right column; follows `document.isDirty`.
    @Published public var isDirty = false
    /// The diff surface; nil until the app's factory makes one.
    public internal(set) var surface: (any PaneSurface)?

    /// The left column's text, once read.
    @Published public private(set) var baseText = ""
    /// Bumped whenever `baseText` is replaced, so the view knows to reload
    /// its left buffer — the counterpart of `FileDocument.reloadRevision`.
    @Published public private(set) var baseRevision: UInt = 0
    @Published public private(set) var isLoading = false
    /// True once the first `reload()` finished, successfully or not.
    @Published public private(set) var hasLoaded = false
    /// Why the comparison cannot be shown: binary or oversized at the
    /// target, a failed read, a disconnected host.
    @Published public private(set) var error: String?
    /// Set by the view when the two sides were too large to align and are
    /// shown unlevelled, so an unaligned view is never mistaken for a wrong
    /// diff.
    @Published public var isUnaligned = false
    /// For a comparison on another host: no terminal is connected to it any
    /// more (`setConnected(_:)`). What was read stays on screen; nothing is
    /// read again until a terminal is back on the same destination.
    @Published public private(set) var isDisconnected = false

    private var reloadGeneration: UInt = 0
    private var subscriptions: [AnyCancellable] = []

    /// A comparison as the session snapshot records it. A `remoteHost`
    /// means the repository was on another machine, which a restored tab is
    /// no longer connected to.
    public convenience init(
        repositoryPath: String, path: String, origPath: String? = nil,
        sides: CompareSides, remoteHost: String? = nil, sharing shared: FileDocument? = nil
    ) {
        self.init(
            repository: GitDirectory(repositoryPath), path: path, origPath: origPath, sides: sides,
            disconnectedFrom: remoteHost, sharing: shared
        )
    }

    /// A comparison opened from a panel, on this machine or over the
    /// terminal's ssh connection (`repository.remote`).
    ///
    /// `sharing` is the document an editor tab or another comparison already
    /// has open for the same working-tree file (`Project.openDocument`):
    /// one file, one document — one dirty mark, one saved text, one
    /// changed-on-disk check — however many views show it. Taken only when
    /// it is that file: the same path at the same `workingLocation`.
    public init(
        repository: GitDirectory, path: String, origPath: String? = nil, sides: CompareSides,
        disconnectedFrom host: String? = nil, sharing shared: FileDocument? = nil
    ) {
        self.repository = repository
        self.path = path
        self.origPath = origPath
        self.sides = sides
        disconnectedHost = host
        let absolute = repository.appending(path)
        let location = Self.workingLocation(repository: repository, disconnectedFrom: host)
        // A working-tree file on this machine is held to its repository,
        // checked now (`FileConfinement`): the column is editable, and a
        // directory in the tree swapped for a link out of it must not carry
        // its reads or saves along.
        let confinement = location == .local && sides.rightSpec(path: path) == nil
            ? FileConfinement.forOpening(absolute, under: repository.path) : nil
        if let shared, sides.rightSpec(path: path) == nil, shared.path == absolute, shared.location == location {
            document = shared
            if let confinement { shared.confine(confinement) }
        } else if let host {
            document = FileDocument(path: absolute, location: .disconnected(host: host))
        } else if sides.rightSpec(path: path) != nil {
            // A staged diff has no file on disk to show: `git add` took a
            // copy, and the working tree may have moved on since. The blob
            // replaces this placeholder in `reload()`.
            document = FileDocument(path: absolute, snapshot: "", label: Self.snapshotLabel(sides))
        } else {
            // Reached over the same connection the panel uses, so a
            // repository on another machine opens that machine's file. Read
            // only here, as on macOS (`isEditable`): the editor is where a
            // remote file is changed.
            document = FileDocument(
                path: absolute, location: .init(reachedBy: repository.remote), confinement: confinement
            )
        }
        // The document's changes are this tab's: the pane header, the tab's
        // dirty mark and the close prompt all watch the tab.
        subscriptions.append(document.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() })
        subscriptions.append(document.$isDirty.sink { [weak self] dirty in
            guard let self, isDirty != dirty else { return }
            isDirty = dirty
        })
    }

    /// Where the working-tree file of a comparison is: this machine, the
    /// host of the connection the repository was reached over, or — for a
    /// restored one — the host it is no longer connected to.
    public static func workingLocation(repository: GitDirectory, disconnectedFrom host: String?) -> FileDocument.Location {
        host.map { .disconnected(host: $0) } ?? .init(reachedBy: repository.remote)
    }

    private static func snapshotLabel(_ sides: CompareSides) -> String {
        if case .commit(_, _, let shortHash) = sides { return shortHash }
        return "index"
    }

    // MARK: - Names

    /// The repository's root directory, as the session snapshot records it.
    public var repositoryPath: String { repository.path }
    /// The host the repository is on, for the session snapshot; nil when
    /// local.
    public var remoteHost: String? { repository.host ?? disconnectedHost }
    /// The right column's file, absolute on the repository's machine.
    public var absolutePath: String { repository.appending(path) }

    public var name: String { (path as NSString).lastPathComponent }
    /// The tab strip's label.
    public var title: String { name }

    /// The commit the left column reads, for `.revision`: pinned when the
    /// tab opened, so a branch moving underneath cannot silently change what
    /// an open tab shows. Empty for the Git panel's cases.
    public var targetOID: String {
        if case .revision(let oid, _) = sides { return oid }
        return ""
    }

    /// Shown beside the left column's name for a commit target.
    public var shortOID: String { String(targetOID.prefix(7)) }

    /// What to call the left column in the header.
    public var targetName: String {
        switch sides {
        case .revision(_, let name): name
        case .unstaged: AppLocalization.string("Index")
        case .staged: "HEAD"
        case .untracked: AppLocalization.string("New File")
        // A root commit's parent side is empty, and "before" would imply
        // there was something there.
        case .commit(_, let parent, _):
            parent == nil ? AppLocalization.string("New File") : AppLocalization.string("Before")
        }
    }

    /// What to call the right column: the file's own path when it is the
    /// file on disk, otherwise where its bytes came from.
    public var workingName: String {
        switch sides {
        case .staged: AppLocalization.string("Index")
        case .commit(_, _, let shortHash): shortHash
        case .revision, .unstaged, .untracked: path
        }
    }

    /// The commit the left column can be blamed at, or nil where blame would
    /// lie (see `CompareSides.baseBlameRevision`).
    public var baseBlameRevision: String? { sides.baseBlameRevision }

    /// Whether this tab already shows that comparison — what a panel checks
    /// before opening a new one, so each repository, path and pair of sides
    /// has one tab.
    public func matches(repository: GitDirectory, path: String, sides: CompareSides) -> Bool {
        self.repository == repository && self.path == path && self.sides == sides
    }

    // MARK: - The right column

    /// Whether the right column is the working tree, rather than a blob.
    public var showsWorkingTree: Bool { sides.rightSpec(path: path) == nil }

    /// The right column's text as last read from disk or Git — what a view
    /// loads into its buffer when `document.reloadRevision` moves. Empty when
    /// it has none (deleted, unreadable, not read yet). Not `document.text`,
    /// which is the buffer's own text while a view holds the document.
    public var workingText: String { document.content == .text ? document.savedText : "" }

    /// The file exists at the target but not in the working tree. The right
    /// column is then legitimately empty rather than unreadable.
    public var isDeletedFromWorkingTree: Bool {
        guard showsWorkingTree, disconnectedHost == nil, case .unavailable = document.content,
              !baseText.isEmpty else { return false }
        // On another host, "unavailable" already means the far side had
        // nothing to give; asking this machine's file system would answer
        // about a different file.
        guard repository.isLocal else { return true }
        return !FileManager.default.fileExists(atPath: absolutePath)
    }

    /// Why the right column cannot be shown — binary, too large,
    /// unreadable, still loading over ssh — or nil when it can. A deleted
    /// file is not a reason: target-against-empty is the comparison.
    public var workingUnavailableReason: String? {
        switch document.content {
        case .unavailable(let reason): isDeletedFromWorkingTree ? nil : reason
        // The diff shows text only; an image is not one.
        case .image: AppLocalization.string("Binary file")
        case .text, .notLoaded: nil
        }
    }

    /// Whether the right column takes edits: a local working-tree file this
    /// user can write, that is there. A remote one is read-only, as macOS
    /// shows it ("Read-only: this repository is on …"): an editor tab saves
    /// it, and closing a comparison never has to wait on a round trip.
    public var isEditable: Bool {
        repository.isLocal && showsWorkingTree && !document.isReadOnly && document.content == .text
    }

    // MARK: - Loading

    /// Reads the left side, and the right too: from Git when it is a blob,
    /// through the document when it is the working tree. A newer reload
    /// wins over one still in flight. Returns the read, for a caller that
    /// must wait for it.
    @discardableResult
    public func reload() -> Task<Void, Never>? {
        reloadGeneration &+= 1
        if let disconnectedHost {
            isLoading = false
            hasLoaded = true
            error = AppLocalization.string(
                "This repository is on \(disconnectedHost). Connect to it in a terminal to see the comparison.",
                comment: "Shown in place of a restored comparison whose repository is on a remote host. The placeholder is a hostname."
            )
            return nil
        }
        // What was read stays up while the host is out of reach; only a
        // comparison that never loaded says so in place of its columns.
        if isDisconnected, let host = repository.host {
            if !hasLoaded {
                isLoading = false
                hasLoaded = true
                error = Self.connectionLostMessage(host: host)
            }
            return nil
        }
        let generation = reloadGeneration
        isLoading = true
        let root = repository
        // An untracked file has no left side at all; skipping Git is also
        // what stops it reporting "no such path" as an error.
        let baseSpec = sides.baseSpec(path: origPath ?? path)
        let rightSpec = sides.rightSpec(path: path)
        // The working-tree file reads off the main actor too; the task
        // returned waits for it, so a caller sees both sides.
        var documentRead: Task<Void, Never>?
        if rightSpec == nil {
            if document.content == .notLoaded {
                documentRead = document.loadIfNeeded()
            } else {
                document.reloadFromDiskIfClean()
            }
        }

        return Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                var failure: String?
                // A path absent at the target yields an empty side: the
                // correct "everything here is new" comparison.
                let base = baseSpec.map { GitFileContent.firstBlob([$0], in: root, error: &failure) } ?? ""
                let right = rightSpec.map { GitFileContent.firstBlob([$0], in: root, error: &failure) }
                return (base: base, right: right, failure: failure)
            }.value
            await documentRead?.value
            guard let self, reloadGeneration == generation else { return }
            isLoading = false
            hasLoaded = true
            error = result.failure
            if baseText != result.base {
                baseText = result.base
                baseRevision &+= 1
            }
            if let right = result.right {
                document.replaceSnapshot(with: right)
            }
        }
    }

    /// Re-reads a clean working-tree file when the pane comes back into
    /// view, as an editor does; a dirty one is only checked for an outside
    /// change.
    public func reloadFromDiskIfClean() {
        guard showsWorkingTree, disconnectedHost == nil, !isDisconnected else { return }
        document.reloadFromDiskIfClean()
    }

    /// Whether a terminal is connected to this comparison's host; see
    /// `FileDocument.setConnected(_:)`. Ignored for a local comparison and a
    /// restored one, which was never connected. Coming back reads both
    /// sides again.
    public func setConnected(_ connected: Bool) {
        guard !repository.isLocal, disconnectedHost == nil, isDisconnected == connected else { return }
        isDisconnected = !connected
        if showsWorkingTree { document.setConnected(connected) }
        if connected {
            if error == Self.connectionLostMessage(host: repository.host ?? "") { error = nil }
            reload()
        } else {
            // A Git read still out lands on nothing.
            reloadGeneration &+= 1
            isLoading = false
            if !hasLoaded {
                hasLoaded = true
                error = Self.connectionLostMessage(host: repository.host ?? "")
            }
        }
    }

    /// Shown for a comparison on a remote host once no terminal is connected
    /// to it: over its columns, or in their place when it never loaded.
    public static func connectionLostMessage(host: String) -> String {
        AppLocalization.string(
            "Terminal is no longer connected to \(host). Connect to it in a terminal to see the comparison.",
            comment: "Shown in a comparison of a file on a remote host after the terminal left ssh or the connection dropped. The placeholder is a hostname."
        )
    }

    // MARK: - Saving

    /// Saves the right column; see `FileDocument.save()`. Returns whether
    /// the text is now on disk.
    @discardableResult
    public func save() -> Bool {
        guard isEditable else { return false }
        return document.save()
    }

    /// Re-points the tab after the file was renamed on disk, as
    /// `FileTab.updatePath` does. `newPath` is absolute; a path outside the
    /// repository is ignored. The left column is unaffected: it reads a
    /// commit, which a rename in the working tree cannot change.
    public func updatePath(_ newPath: String) {
        // Matched against the root verbatim: the document's path was built
        // by appending to this exact string, and standardizing it could
        // rewrite it (a symlinked root, a doubled separator) into a prefix
        // the path no longer starts with.
        let root = repository.path.hasSuffix("/") ? repository.path : repository.path + "/"
        guard newPath.hasPrefix(root) else { return }
        path = String(newPath.dropFirst(root.count))
        // A shared document may have followed already, through its other
        // view; `updatePath` then does nothing.
        document.updatePath(newPath)
    }

    // MARK: - Blame

    /// Which column a blame is for.
    public enum Column: Sendable {
        /// The target, read-only, blamed at `baseBlameRevision`.
        case old
        /// The right column, blamed against its current contents.
        case new
    }

    /// Who last changed a line: the end-of-line annotation and the hover's
    /// longer text.
    public struct BlameText: Equatable, Sendable {
        public var annotation: String
        public var tooltip: String

        public init(annotation: String, tooltip: String) {
            self.annotation = annotation
            self.tooltip = tooltip
        }
    }

    /// Whether blame means anything in `column`. Neither column of a staged
    /// diff has a commit behind it — the index is not one — so blaming
    /// either would name the wrong commit; a commit's own diff blames only
    /// its parent side. A disconnected comparison has no Git to ask.
    public func canBlame(_ column: Column) -> Bool {
        guard disconnectedHost == nil, !isDisconnected else { return false }
        switch column {
        case .old: return baseBlameRevision != nil
        case .new: return showsWorkingTree
        }
    }

    /// Blame for zero-based `line` of `column`. The right column is blamed
    /// against `contents` — the buffer, not the file on disk — so the answer
    /// stays right through unsaved edits and a line just typed reads as not
    /// committed yet. The left column is the file as of the target, so it is
    /// blamed at that commit under the target's own name for the file.
    public func blame(line: Int, in column: Column, contents: String?) async -> BlameText? {
        guard canBlame(column), line >= 0 else { return nil }
        let root = repository
        let path = column == .old ? (origPath ?? self.path) : self.path
        let revision = column == .old ? baseBlameRevision : nil
        let contents = column == .new ? contents : nil
        let blame = await Task.detached(priority: .utility) { () -> BlameLine? in
            GitBlame.line(line + 1, path: path, contents: contents, revision: revision, in: root)
        }.value
        return blame.map(Self.blameText)
    }

    /// Author and subject are anyone's commit: GTK lays a label out whole,
    /// so a multi-megabyte author line would stall every caret move onto
    /// the line. Both are cut down before they reach the view. The
    /// annotation already shortens the subject; its author leads it.
    static func blameText(_ blame: BlameLine) -> BlameText {
        var annotation = blame.inlineAnnotation
        let author = blame.author.unicodeScalars
        if !blame.isUncommitted, UntrustedText.isLonger(blame.author, thanScalars: maxBlameAuthor),
           annotation.unicodeScalars.starts(with: author) {
            annotation = bounded(blame.author, maxBlameAuthor)
                + String(annotation.unicodeScalars.dropFirst(author.count))
        }
        return BlameText(annotation: bounded(annotation, maxBlameAnnotation), tooltip: hoverText(blame))
    }

    static let maxBlameAuthor = 60
    static let maxBlameSubject = 300
    static let maxBlameAnnotation = 160

    /// `text`, or its first `limit - 1` Unicode scalars and an ellipsis
    /// when it has more than `limit` (TerminalCore's
    /// `UntrustedText.abbreviated`). Scalars, not characters: one character
    /// can be a base letter and a million combining marks, which a count of
    /// characters lets through whole.
    static func bounded(_ text: String, _ limit: Int) -> String {
        UntrustedText.abbreviated(text, maxScalars: limit)
    }

    /// The hover: subject, author and date, short hash.
    static func hoverText(_ blame: BlameLine) -> String {
        guard !blame.isUncommitted else {
            return AppLocalization.string(
                "Not committed yet", comment: "Blame hover for a line that is not in any commit."
            )
        }
        var lines = [
            blame.summary.isEmpty ? AppLocalization.string("(no commit subject)") : bounded(blame.summary, maxBlameSubject),
        ]
        let date = blame.fullDate
        let author = bounded(blame.author, maxBlameAuthor)
        lines.append(date.isEmpty ? author : "\(author) — \(date)")
        lines.append(blame.shortOID)
        return lines.joined(separator: "\n")
    }
}
