//
//  FileDocument.swift
//  TerminalLinux
//
//  Ported from terminal/FileViewerView.swift (`FileTab`: `Location`, load,
//  save, the conflict check, the reload guards) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore
import TerminalResources

/// One file's bytes as the editor holds them: what was read, what is shown,
/// what was last saved, and whether the file on disk has moved on since.
///
/// The macOS `FileTab` keeps all of this on the pane's content object; here
/// it is a class of its own so a file pane (`FileTab.document`) and a
/// comparison's editable column can share one implementation. No
/// toolkit in it: the editor's buffer plugs in through `liveText` and
/// `editorBuffer`.
///
/// Rules kept from macOS, all for the same reason — Terminal assumes an
/// agent is editing the same tree:
/// - A save never overwrites a file that changed on disk since it was read;
///   it stops with `saveConflict`, and only `saveOverwritingChanges()` goes
///   through.
/// - A clean document re-reads the disk when it comes back on screen
///   (`reloadFromDiskIfClean`); a read never replaces an edit made while it
///   was in flight.
/// - A local file can be written, and so can a file on the host a terminal
///   is connected to — a Linux addition (`FileDocument+Remote.swift`); a
///   disconnected or Git snapshot document is read-only.
///
/// What Linux adds: the disk is compared by modification time *and* size,
/// inode and device; a dirty document notices an outside change before it
/// saves (`changedOnDisk`), so the bar can offer Reload, Keep or Overwrite
/// up front; a byte-order mark, UTF-16 and CRLF line endings survive a save;
/// a save keeps the file's permissions, owner and hard links.
///
/// Reading is lazy: nothing touches the disk until `loadIfNeeded()`, which
/// the editor calls when it first shows the document. A restored workspace
/// with twenty file tabs reads only the one on screen.
///
/// Threading: main actor; disk reads for a reload run detached and land back
/// here.
public final class FileDocument: nonisolated ObservableObject {
    /// Which machine the file is on. `.local` and `.remote` can be written;
    /// the rest are read-only. macOS keeps remote files read-only too, for
    /// want of a conflict check and a way to keep ownership or mode over ssh;
    /// `FileDocument+Remote.swift` has both, so here they save.
    public enum Location: Equatable {
        case local
        /// On the host a terminal is connected to, readable over that
        /// connection.
        case remote(RemoteShellDestination)
        /// On a host Terminal is no longer connected to — how a restored
        /// remote tab starts. The path does not name anything here, so the
        /// pane says where the file is rather than opening whatever happens
        /// to sit at the same path on this machine.
        case disconnected(host: String)
        /// Bytes Git handed over: a blob at some revision, or the index.
        /// Nothing on disk to write back or re-read. `label` names the side.
        case snapshot(label: String)

        /// Where a file opened from the Files panel lives: the connection
        /// its rows came from, or nothing for this machine.
        public init(reachedBy remote: RemoteShellDestination?) {
            self = remote.map(Location.remote) ?? .local
        }

        /// The host, for the session snapshot; nil for this machine.
        public var remoteHost: String? {
            switch self {
            case .local, .snapshot: nil
            case .remote(let destination): destination.host
            case .disconnected(let host): host
            }
        }
    }

    /// What the document shows.
    public enum Content: Equatable {
        /// Not read yet; see `loadIfNeeded()`.
        case notLoaded
        /// Editable text, in `text`.
        case text
        /// An image file's bytes. Decoding is the view's: a file the toolkit
        /// cannot decode is shown as a binary file, as macOS falls through
        /// when `NSImage` refuses the data.
        case image(Data)
        /// Nothing to show but `reason`: binary, too large, unreadable,
        /// loading, or on another host.
        case unavailable(String)
    }

    /// The largest text file opened, as on macOS: 5 MiB. GtkSourceView
    /// itself handles that size well (a 5 MB file shows its first frame in
    /// about 40 ms); the limit is kept so both platforms open the same
    /// files, and so a 20 MB log is refused before it is read.
    public nonisolated static let maxTextBytes = 5 << 20
    /// The largest image shown. macOS reads images of any size; a cap keeps
    /// a stray multi-gigabyte file named `.png` from being read whole.
    public nonisolated static let maxImageBytes = 64 << 20
    /// A line longer than this many bytes makes the editor give up syntax
    /// highlighting and wrapping for the file (`hasLongLines`). Measured on
    /// GtkSourceView 5.4: highlighting a 100,000-character line of
    /// JavaScript takes two seconds before GtkSourceView abandons it, and
    /// wrapping a 50,000-character line takes half a second per layout,
    /// while an unwrapped, unhighlighted 2 MB line opens in 0.4 s.
    public nonisolated static let longLineThreshold = 10_000
    /// macOS's list; the view decides which of them it can actually decode.
    public nonisolated static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "icns",
    ]

    /// Mutable so a rename re-points the document without rebuilding it.
    @Published public private(set) var path: String
    public let location: Location
    @Published public private(set) var content: Content = .notLoaded
    @Published public private(set) var isDirty = false
    /// Why the last save failed, or the conflict sentence; nil after a
    /// successful save.
    @Published public private(set) var saveError: String?
    /// A save was refused because the file changed on disk. Drives the
    /// Overwrite/Reload choice; `saveError` carries the sentence.
    @Published public private(set) var saveConflict = false
    /// The file changed on disk under unsaved edits, noticed before any
    /// save: the bar offers Reload, Keep and Overwrite. Cleared by any of
    /// the three, and by a save.
    @Published public private(set) var changedOnDisk = false
    /// The outside change behind `changedOnDisk` or `saveConflict` is the
    /// file being deleted, so the bar can say so. macOS takes a deleted file
    /// for an unchanged one and lets a save quietly recreate it.
    @Published public private(set) var isDeletedOnDisk = false
    /// Bumped whenever `text` is replaced from outside the editor — a
    /// reload, a discard, a new snapshot — so the buffer knows to take it.
    @Published public private(set) var reloadRevision: UInt = 0
    /// Whether the local file can be written by this user. A file that
    /// cannot opens read-only rather than failing at the first save.
    @Published public private(set) var isWritable = true

    /// How the bytes were encoded, so a save writes them back the same way.
    public private(set) var format = TextFormat.utf8
    /// The longest line of the text as read, in bytes.
    public private(set) var longestLineLength = 0
    /// The text as last read from or saved to disk, in buffer form (LF line
    /// breaks when the file uses CRLF throughout). `isDirty` is the
    /// difference between this and `text`, so undoing back to it — or
    /// retyping the same characters — clears the dirty mark.
    public private(set) var savedText = ""

    /// The editor's live text, when an editor buffer holds this document.
    /// Read on demand — a save, a dirty check — rather than copied on every
    /// keystroke; nil reads the last text set here.
    public var liveText: (@MainActor () -> String)?
    /// The editor's buffer for this document, owned here so its undo
    /// history lives as long as the document — across tab switches, pane
    /// moves and the view being rebuilt. Opaque to the model.
    public var editorBuffer: AnyObject?
    /// Called after `text` was replaced from outside the editor — the
    /// moment `reloadRevision` has its new value — so the editor's buffer
    /// can take the new text. Set by the buffer.
    public var onTextReplaced: (@MainActor () -> Void)?

    private var storedText = ""
    /// `savedText.unicodeScalars.count`: GTK counts characters as Unicode
    /// scalars, so a buffer of a different length is dirty without being
    /// copied out.
    private var savedCharacterCount = 0
    /// The disk as it was when `savedText` was read or written.
    private var baseline: DiskFingerprint?
    /// An outside change the user chose to keep their edits over. A later
    /// save writes over it without asking again; a newer change asks.
    private var acknowledged: DiskFingerprint?
    /// The user chose to keep their edits over the file being deleted; a
    /// save recreates it without asking again.
    private var acknowledgedDeletion = false
    var reloadGeneration: UInt = 0
    var reloadTask: Task<Void, Never>?

    /// For a remote file: the POSIX `cksum` of the bytes last read or
    /// written, which a save checks the host's copy against — the remote
    /// counterpart of `baseline`.
    var remoteBaseline: String?
    /// For a remote file, the counterparts of `acknowledged` and
    /// `acknowledgedDeletion`: the host copy's checksum the user chose Keep
    /// over, or that it was gone. A save writes over that without asking.
    var remoteAcknowledged: String?
    var remoteAcknowledgedDeletion = false
    /// The host copy's checksum behind `changedOnDisk`, which Keep takes.
    var remoteObserved: String?
    /// The outside-change check in flight, and when the last one started;
    /// see `checkRemoteOutsideChange`.
    var remoteOutsideCheck: Task<Void, Never>?
    var remoteCheckedAt: Date?
    /// Asks the host for its copy's checksum. A seam for tests, which have
    /// no host; the app never changes it.
    var remoteStateCheck: @Sendable (String, RemoteShellDestination) -> RemoteDocumentIO.State = {
        RemoteDocumentIO.state(of: $0, on: $1)
    }
    /// For a remote file: what the path was when the text was read — a
    /// regular file or a link, and where it led (`RemoteDocumentIO.Read.identity`).
    /// A save is held to it.
    var remoteIdentity: String?
    /// For a remote file: the checksum of what a save that was cut off was
    /// writing — it may still be running on the host, so the next save asks
    /// first (`startRemoteSave`). Nil once the host has said it is done.
    var remoteUnsettled: String?
    /// Runs one save over ssh, and asks the host about a file's lock and
    /// copy. Seams for tests, which have no host — and for a check of the
    /// close prompt in another piece, hence `package`; the app never
    /// changes them.
    package var remoteWriter: @Sendable (Data, RemoteDocumentIO.WriteRequest, RemoteShellDestination)
        -> RemoteDocumentIO.WriteOutcome = { RemoteDocumentIO.write($0, $1, on: $2) }
    package var remoteProbe: @Sendable (String, String?, RemoteShellDestination) -> RemoteDocumentIO.Probe = {
        RemoteDocumentIO.probe(path: $0, identity: $1, on: $2)
    }
    /// How often a save that was cut off is asked after; a test shortens it.
    var remoteSettleInterval: TimeInterval = 1
    /// A remote save is on its way; the editor's bar says so.
    @Published public internal(set) var isSaving = false
    /// For a remote file: no terminal is connected to its host any more —
    /// the pane left ssh, or the connection dropped. The text stays on
    /// screen, read-only, and the bar says why; `setConnected(true)` lifts
    /// it when a terminal is back on the same destination.
    @Published public internal(set) var isDisconnected = false
    /// For a remote file: the path on the host of a copy an interrupted
    /// in-place save left of it, as the last read found — the bar names it
    /// until the user has removed it (`leftoverBackupMessage`).
    @Published public internal(set) var remoteLeftoverBackup: String?
    var saveTask: Task<Bool, Never>?
    /// For a local file, what it was checked to be and the folder it must
    /// stay inside: every read and save is held to it. Every way the app
    /// makes a local document gives it one — the palette, the Files panel
    /// and a terminal's link the file the user chose, a comparison its
    /// repository, a restored tab its project (`Project.openFile`,
    /// `CompareTab`, `Project.restoreTab`). Nil only for a document made
    /// here without one, which reads and saves through its path as on
    /// macOS.
    public private(set) var confinement: FileConfinement?
    /// A save held back because the file has other hard links, until the
    /// user answers: see `write(overwritingExternalChanges:)`.
    private var linkQuestion: LinkQuestion?
    /// The file, and how many names it had, that the user agreed to save
    /// under all its names; a save asks again for another file or more
    /// names.
    private var acknowledgedLinks: LinkQuestion?

    private struct LinkQuestion: Equatable {
        let device: UInt64
        let inode: UInt64
        let count: Int
        /// The save that asked was an Overwrite, which the answer carries on.
        var overwriting = false
    }

    /// A document for `path` at `location`, not read yet. `confinement`
    /// applies to a local file only.
    public init(path: String, location: Location = .local, confinement: FileConfinement? = nil) {
        self.path = path
        self.location = location
        self.confinement = location == .local ? confinement : nil
        if case .disconnected(let host) = location {
            content = .unavailable(FileDocument.disconnectedMessage(host: host))
        }
    }

    /// Holds a document opened again from a checked choice to it — the
    /// palette or the Files panel finding a tab, a comparison or a restore
    /// already showing that file — so its later reads and saves are held to
    /// that check too. Returns whether it was taken.
    ///
    /// - Not read yet: taken, and its first read is checked against it.
    /// - Read already: taken only when the check found the very file the
    ///   document holds (device and inode as read) — a check of some other
    ///   file says nothing about these bytes — and then for later reads and
    ///   saves only.
    /// - Held to a folder already: only a folder inside that one is taken,
    ///   so a second open never loosens the first.
    @discardableResult
    public func confine(_ confinement: FileConfinement) -> Bool {
        guard location == .local else { return false }
        var taken = confinement
        if content != .notLoaded {
            guard let checked = confinement.identity, let baseline,
                  checked.device == baseline.device, checked.inode == baseline.inode
            else { return false }
            taken.noteRead()
        }
        if let current = self.confinement {
            guard FileConfinement.contains(taken.root, in: current.root) else { return false }
            // The same folder, already read: nothing to tighten.
            if taken.root == current.root, current.identity == nil, content != .notLoaded { return true }
        }
        self.confinement = taken
        return true
    }

    /// Bytes Git produced rather than a file to open: read-only and never
    /// re-read, since there is no file behind it.
    public init(path: String, snapshot snapshotText: String, label: String) {
        self.path = path
        location = .snapshot(label: label)
        isWritable = false
        setLoadedText(snapshotText, format: .utf8)
        content = .text
    }

    public var name: String { (path as NSString).lastPathComponent }

    /// Whether the editor may change the text: only a file this user can
    /// write, on this machine or on a host a terminal is still connected to.
    public var isReadOnly: Bool {
        switch location {
        case .local: !isWritable
        case .remote: isDisconnected || !isWritable
        case .disconnected, .snapshot: true
        }
    }

    /// The current text: the editor's when one holds the document, else the
    /// last text read or set.
    public var text: String { liveText?() ?? storedText }

    /// Lines too long for highlighting and wrapping; see `longLineThreshold`.
    public var hasLongLines: Bool { longestLineLength > Self.longLineThreshold }

    // MARK: - Reading

    /// Reads the file the first time it is needed, off the main actor: a
    /// local file in a detached read (`content` stays `.notLoaded`, which
    /// views show as an empty placeholder for the milliseconds it takes), a
    /// remote one over ssh, showing "Loading…" meanwhile. macOS reads a local
    /// file on the main thread; here a file on a stalled mount must not
    /// freeze the window. Views that already exist take the text through
    /// `onTextReplaced`, as for any later reload.
    ///
    /// Returns the local read in flight, for a caller that must wait for it.
    @discardableResult
    public func loadIfNeeded() -> Task<Void, Never>? {
        guard content == .notLoaded else { return nil }
        switch location {
        case .local:
            if let loadTask { return loadTask }
            let expectedPath = path
            let confinement = confinement
            let task = Task { [weak self] in
                let read = await Task.detached(priority: .userInitiated) {
                    FileDocument.read(path: expectedPath, confinement: confinement)
                }.value
                guard let self else { return }
                loadTask = nil
                guard content == .notLoaded else { return }
                // Renamed while the read was out, or held to a new check
                // (`confine`): read again, under the new name or that check.
                guard path == expectedPath, self.confinement == confinement else {
                    await loadIfNeeded()?.value
                    return
                }
                apply(read, fingerprint: nil)
            }
            loadTask = task
            return task
        case .remote(let destination):
            guard !isDisconnected else {
                content = .unavailable(Self.connectionLostMessage(host: destination.host))
                return nil
            }
            content = .unavailable(AppLocalization.string("Loading…"))
            loadFromRemote(destination)
        case .disconnected, .snapshot:
            break
        }
        return nil
    }

    /// The first local read, while it is out.
    private var loadTask: Task<Void, Never>?

    /// Re-reads a clean document when it comes back on screen — the app
    /// becoming active, the pane being shown or focused. The read runs off
    /// the main actor; a rename, save or edit made while it was in flight
    /// wins over it. A dirty document is only checked: an outside change
    /// sets `changedOnDisk` instead of replacing the edits.
    ///
    /// Returns the read in flight, for a caller that must wait for it.
    @discardableResult
    public func reloadFromDiskIfClean() -> Task<Void, Never>? {
        switch location {
        case .local:
            break
        case .remote(let destination):
            guard !isDisconnected, !isSaving else { return nil }
            // Dirty: only asked whether the host's copy moved on, as a
            // local file is `stat`ed.
            guard !isDirty else {
                checkRemoteOutsideChange(destination)
                return nil
            }
            loadFromRemote(destination)
            return reloadTask
        // Nothing to re-read: no connection, or no file behind the bytes.
        case .disconnected, .snapshot:
            return nil
        }
        guard !isDirty else {
            noteOutsideChange()
            return nil
        }
        reloadTask?.cancel()
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let expectedPath = path
        let confinement = confinement

        let task = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) {
                // Sampled before the read, as macOS does: a write between
                // the two makes the baseline older than the bytes, which
                // costs a spurious conflict later; sampling after would pair
                // new metadata with stale bytes and let a save overwrite
                // silently.
                let fingerprint = DiskFingerprint.of(path: expectedPath)
                return (fingerprint, FileDocument.read(path: expectedPath, confinement: confinement))
            }.value
            guard !Task.isCancelled, let self, reloadGeneration == generation, path == expectedPath,
                  !isDirty else { return }
            apply(read.1, fingerprint: read.0)
        }
        reloadTask = task
        return task
    }

    /// `reloadFromDiskIfClean`, but only when `stat` says the file moved on
    /// since it was read: what an editor on screen polls, so a 5 MiB file
    /// is not read again every few seconds to find it unchanged. A remote
    /// file is only checked while dirty, and far less often, since each
    /// check is an ssh round trip (`checkRemoteOutsideChange`).
    @discardableResult
    public func reloadIfChangedOnDisk() -> Task<Void, Never>? {
        if case .remote(let destination) = location {
            checkRemoteOutsideChange(destination)
            return nil
        }
        guard location == .local, content != .notLoaded, DiskFingerprint.of(path: path) != baseline else {
            return nil
        }
        return reloadFromDiskIfClean()
    }

    /// Takes a read into the document, unless it shows what is there
    /// already — so an unchanged file does not rebuild the editor or lose
    /// its undo history.
    func apply(_ loaded: LoadedFile, fingerprint: DiskFingerprint?) {
        // The checked file has been read; later reads are held to the
        // folder only. A refused read keeps the check for the next one.
        if loaded.wasRead { confinement?.noteRead() }
        baseline = fingerprint ?? loaded.fingerprint
        acknowledged = nil
        acknowledgedDeletion = false
        remoteAcknowledged = nil
        remoteAcknowledgedDeletion = false
        remoteObserved = nil
        isWritable = loaded.isWritable
        guard !matches(loaded) else { return }
        content = loaded.content
        format = loaded.format
        setLoadedText(loaded.text, format: loaded.format)
        saveConflict = false
        changedOnDisk = false
        saveError = nil
        // The first read too: with reading off the main actor, a view made
        // before it landed is waiting for the text.
        reloadRevision &+= 1
        onTextReplaced?()
    }

    /// Records `text` as both the current and the saved text.
    private func setLoadedText(_ text: String, format: TextFormat) {
        storedText = text
        savedText = text
        savedCharacterCount = text.unicodeScalars.count
        longestLineLength = Self.longestLine(in: text)
        isDirty = false
    }

    /// Records `written` as what is on disk now, after a write that lands
    /// later than it started — a remote save — so the text may have moved on
    /// meanwhile, and is dirty again if it did.
    func recordWritten(_ written: String) {
        if liveText == nil { storedText = written }
        savedText = written
        savedCharacterCount = written.unicodeScalars.count
        acknowledged = nil
        acknowledgedDeletion = false
        remoteAcknowledged = nil
        remoteAcknowledgedDeletion = false
        remoteObserved = nil
        saveConflict = false
        changedOnDisk = false
        isDeletedOnDisk = false
        saveError = nil
        isDirty = text != written
    }

    /// A save that did not go through: `conflict` when the file changed
    /// under the editor, which the bar turns into Reload or Overwrite;
    /// `deleted` when that change was the file being deleted.
    func recordSaveFailure(_ message: String, conflict: Bool, deleted: Bool = false) {
        saveConflict = conflict
        isDeletedOnDisk = conflict && deleted
        changedOnDisk = false
        saveError = message
    }

    /// Forgets a refused or failed save whose remedies — Reload, Overwrite —
    /// can no longer work, as when the connection to a remote file goes. The
    /// next save checks the host's copy again, so a conflict is found anew.
    func clearSaveState() {
        saveConflict = false
        isDeletedOnDisk = false
        changedOnDisk = false
        saveError = nil
    }

    private func matches(_ loaded: LoadedFile) -> Bool {
        switch (content, loaded.content) {
        case (.text, .text): savedText == loaded.text && format == loaded.format
        case (.image(let current), .image(let new)): current == new
        case (.unavailable(let current), .unavailable(let new)): current == new
        default: false
        }
    }

    /// For a dirty document: whether the disk moved on since the read, and
    /// not to a state the user already chose to keep their edits over.
    private func noteOutsideChange() {
        guard isDirty, !changedOnDisk else { return }
        let change = outsideChange(at: path)
        guard change != .none else { return }
        isDeletedOnDisk = change == .deleted
        changedOnDisk = true
    }

    /// The remote counterpart of `noteOutsideChange`, once the host has
    /// answered (`checkRemoteOutsideChange`).
    func noteRemoteOutsideChange(deleted: Bool) {
        guard isDirty, !changedOnDisk else { return }
        isDeletedOnDisk = deleted
        changedOnDisk = true
    }

    /// What happened on disk at `target` since the text was read or saved.
    enum OutsideChange: Equatable {
        case none, changed, deleted
    }

    /// Compares `target` with the baseline, and with the change the user
    /// already chose to keep their edits over. A file gone that was there
    /// is a change like any other: an agent deleting it under unsaved edits
    /// must not have the next save quietly recreate it. A difference in the
    /// change time alone — a `chmod`, a new hard link, or a write that put
    /// the old modification time back — is settled by the bytes, so only a
    /// real change asks; a match re-anchors the baseline, so it is read once.
    func outsideChange(at target: String) -> OutsideChange {
        guard let baseline else { return .none }
        guard let current = DiskFingerprint.of(path: target) else {
            return acknowledgedDeletion ? .none : .deleted
        }
        if current == baseline || current == acknowledged { return .none }
        if current.differsOnlyInChangeTime(from: baseline), diskMatchesSavedText(at: target) {
            self.baseline = current
            return .none
        }
        return .changed
    }

    /// Whether the bytes at `target` are exactly what `savedText` encodes
    /// to — the file as last read or written. Bounded like any read.
    private func diskMatchesSavedText(at target: String) -> Bool {
        guard content == .text,
              let data = try? PrivateFile.readRegularFile(at: URL(fileURLWithPath: target), maximumSize: Self.maxTextBytes)
        else { return false }
        return data == format.encode(savedText)
    }

    // MARK: - Editing

    /// Marks the document dirty the moment its buffer changes, before the
    /// exact comparison (`refreshDirtyState`), which a buffer runs once per
    /// burst of typing because it may copy 5 MiB out. Everything that can
    /// throw a buffer away — closing, quitting, a reload landing from disk —
    /// decides from `isDirty`, so it must never lag the keystroke: a
    /// character typed just before Ctrl+W would otherwise close unasked.
    /// The comparison clears the mark again when the edit undid itself.
    public func noteEdited() {
        guard content == .text else { return }
        // A read started while the buffer was clean must never replace an
        // edit made before the read completed.
        invalidateReload()
        if !isDirty { isDirty = true }
    }

    /// Recomputes `isDirty` against the saved text. The editor calls it
    /// after its buffer changes, undo and redo included, so reverting to the
    /// saved text clears the mark. `characterCount` is the buffer's length
    /// in Unicode scalars when the caller knows it cheaply: a length that
    /// differs from the saved text's is dirty without copying the text out.
    public func refreshDirtyState(characterCount: Int? = nil) {
        guard content == .text else { return }
        let dirty: Bool
        if let characterCount, characterCount != savedCharacterCount {
            dirty = true
        } else {
            dirty = text != savedText
        }
        guard dirty != isDirty else { return }
        isDirty = dirty
        if dirty {
            // A read started while the buffer was clean must never replace
            // an edit made before the read completed.
            invalidateReload()
        } else {
            changedOnDisk = false
        }
    }

    /// Sets the text, as an editor with no buffer of its own — a test, or a
    /// view that copies text in — would after an edit.
    public func setText(_ text: String) {
        storedText = text
        refreshDirtyState()
    }

    /// Re-points the document after the file, or a directory above it, was
    /// renamed. The bytes are the same, so nothing is re-read; the next save
    /// writes to the new path.
    public func updatePath(_ newPath: String) {
        guard newPath != path else { return }
        invalidateReload()
        path = newPath
        confinement?.noteMoved(to: newPath)
        // Same file, new name: re-anchor the baseline so the rename itself
        // is not taken for an outside write — unless the file changed as
        // well. A rename within one file system keeps the inode, size and
        // modification time (only the change time moves); one across file
        // systems is a copy with a new inode, so there the bytes decide.
        guard let current = DiskFingerprint.of(path: newPath) else { return }
        if let baseline, current.size == baseline.size,
           current.isSameFile(as: baseline) || diskMatchesSavedText(at: newPath) {
            self.baseline = current
        } else if let acknowledged, current.isSameFile(as: acknowledged) {
            // The change kept over is the one renamed.
            self.acknowledged = current
        }
    }

    /// Swaps in a freshly read blob for a Git snapshot document.
    public func replaceSnapshot(with snapshotText: String) {
        guard case .snapshot = location, savedText != snapshotText || content != .text else { return }
        content = .text
        setLoadedText(snapshotText, format: .utf8)
        reloadRevision &+= 1
        onTextReplaced?()
    }

    // MARK: - Saving

    /// Writes the text back, refusing to overwrite a file that changed
    /// under the editor (`saveConflict`). Returns whether the text is now
    /// on disk; a clean document has nothing to write and returns true.
    ///
    /// Terminal's premise is an agent working in the same tree: without this
    /// check, saving would silently discard whatever it wrote meanwhile.
    @discardableResult
    public func save() -> Bool {
        write(overwritingExternalChanges: false)
    }

    /// Saves over a file that changed on disk, discarding the other change.
    /// Only the conflict bar's explicit Overwrite reaches this — which is
    /// also the answer to the bar's question about a file's other hard
    /// links (`linkQuestion`): then it saves as the save that asked would
    /// have, its check for an outside change included.
    @discardableResult
    public func saveOverwritingChanges() -> Bool {
        if let question = linkQuestion {
            linkQuestion = nil
            acknowledgedLinks = question
            return write(overwritingExternalChanges: question.overwriting)
        }
        return write(overwritingExternalChanges: true)
    }

    private func write(overwritingExternalChanges: Bool) -> Bool {
        guard content == .text else { return false }
        guard isDirty else { return true }
        if case .remote(let destination) = location {
            // Over ssh the write is a round trip; it lands later, and this
            // says only that it is not on disk yet.
            startRemoteSave(to: destination, overwritingExternalChanges: overwritingExternalChanges)
            return false
        }
        // The editor is read-only for these, so this is a backstop rather
        // than a path the interface offers.
        guard location == .local else {
            saveError = AppLocalization.string("This file is on another host, so Terminal can’t save it from here.")
            return false
        }

        // The link resolved once: the file checked against the baseline is
        // the file written, even if the link is pointed elsewhere between.
        let target = FileWriter.destination(of: path)
        if !overwritingExternalChanges {
            let change = outsideChange(at: target)
            if change != .none {
                saveConflict = true
                isDeletedOnDisk = change == .deleted
                changedOnDisk = false
                // A full sentence rather than a "Could not save:" fragment:
                // it is a choice to make, not an error.
                saveError = change == .deleted
                    ? AppLocalization.string("This file was deleted on disk since you opened it.")
                    : AppLocalization.string("This file changed on disk since you opened it.")
                return false
            }
        }
        // A file with other hard links is written in place, by design
        // (`FileWriter`), so the save changes it under every one of its
        // names — names outside the folder it is held to as well, which no
        // check of this path can see. Asked once, on the conflict bar: its
        // Overwrite is the answer (`saveOverwritingChanges`), its Reload the
        // way out.
        if let links = Self.linkCount(at: target), links.count > 1 {
            let known = acknowledgedLinks.map {
                $0.device == links.device && $0.inode == links.inode && links.count <= $0.count
            } ?? false
            if !known {
                var question = links
                question.overwriting = overwritingExternalChanges
                linkQuestion = question
                saveConflict = true
                isDeletedOnDisk = false
                changedOnDisk = false
                saveError = Self.hardLinksMessage(links.count)
                return false
            }
        }

        invalidateReload()
        let current = text
        do {
            let data = format.encode(current)
            let written = try confinement.map { try $0.write(data, toResolved: target) }
                ?? FileWriter.write(data, toResolved: target)
            storedText = current
            savedText = current
            savedCharacterCount = current.unicodeScalars.count
            baseline = written
            acknowledged = nil
            acknowledgedDeletion = false
            isDirty = false
            saveConflict = false
            changedOnDisk = false
            saveError = nil
            return true
        } catch FileConfinement.Violation.replaced {
            // Something else is at the path than the file just checked: an
            // outside change like any other, for the bar to offer Reload.
            saveConflict = true
            isDeletedOnDisk = false
            changedOnDisk = false
            saveError = AppLocalization.string("This file changed on disk since you opened it.")
            return false
        } catch let violation as FileConfinement.Violation {
            saveError = violation.message
            return false
        } catch {
            saveError = (error as? FileWriter.Failure)?.message ?? error.localizedDescription
            return false
        }
    }

    /// Drops the edits for what is on disk now: the conflict bar's Reload.
    public func discardChangesAndReload() {
        linkQuestion = nil
        saveConflict = false
        changedOnDisk = false
        saveError = nil
        isDirty = false
        // Back to the last saved text first: the read below changes nothing
        // when the disk turns out to match it (a `touch`, a reverted
        // write), which would otherwise leave the discarded edits on
        // screen, marked clean.
        if content == .text, text != savedText {
            storedText = savedText
            reloadRevision &+= 1
            onTextReplaced?()
        }
        reloadFromDiskIfClean()
    }

    /// Keeps the edits over an outside change: the changed-on-disk bar's
    /// Keep. The next save writes over that change without asking again.
    public func keepChanges() {
        if case .remote = location {
            // The host's copy as the check saw it; a newer change asks.
            remoteAcknowledged = isDeletedOnDisk ? nil : remoteObserved
            remoteAcknowledgedDeletion = isDeletedOnDisk
            changedOnDisk = false
            return
        }
        acknowledged = DiskFingerprint.of(path: path)
        acknowledgedDeletion = acknowledged == nil
        changedOnDisk = false
    }

    /// The placeholder for a file too large to open — and for an image
    /// whose pixels would not fit, which the view decides.
    public static var tooLargeMessage: String { AppLocalization.string("File is too large to open") }

    /// The bar's question before the first save of a file with other hard
    /// links; see `write(overwritingExternalChanges:)`.
    public static func hardLinksMessage(_ count: Int) -> String {
        AppLocalization.string(
            "This file has \(count) hard links, so saving it changes the file under every one of those names, even outside the folder it was opened from. Choose Overwrite to save it anyway.",
            comment: "Bar shown before the first save of a file that has several hard links. The placeholder is how many names the file has."
        )
    }

    /// The file at `path` and how many names it has, following links.
    private static func linkCount(at path: String) -> LinkQuestion? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return LinkQuestion(device: UInt64(info.st_dev), inode: UInt64(info.st_ino), count: Int(info.st_nlink))
    }

    /// Bar text for an outside change under unsaved edits that was the file
    /// being deleted. Here rather than in the editor's text so both views of
    /// a document — an editor and a diff — word it alike.
    public static var deletedOnDiskMessage: String {
        AppLocalization.string(
            "This file was deleted on disk. You have unsaved changes.",
            comment: "Bar shown when a file with unsaved edits was deleted by another program."
        )
    }

    func invalidateReload() {
        reloadTask?.cancel()
        reloadTask = nil
        reloadGeneration &+= 1
    }

    // MARK: - Offsets

    /// The character offset (Unicode scalars, as GTK counts) of a UTF-16
    /// offset into the file as macOS sees it — the decoded text with its
    /// CRLFs, which is what `EditorState` saves. Clamped to the text.
    public func characterOffset(forUTF16Offset utf16Offset: Int) -> Int {
        Self.characterOffset(forUTF16Offset: utf16Offset, in: text, usesCRLF: format.usesCRLF)
    }

    /// The UTF-16 offset, as macOS saves it, of the end of `prefix` — the
    /// buffer's text up to some character offset.
    public func utf16Offset(ofPrefix prefix: String) -> Int {
        Self.utf16Length(of: prefix, usesCRLF: format.usesCRLF)
    }

    /// `characterOffset(forUTF16Offset:)` against a text already in hand, so
    /// an editor that copied its buffer out once need not copy it again.
    public nonisolated static func characterOffset(forUTF16Offset utf16Offset: Int, in text: String, usesCRLF: Bool) -> Int {
        var units = 0
        var characters = 0
        for scalar in text.unicodeScalars {
            let width = scalar.utf16.count + (usesCRLF && scalar == "\n" ? 1 : 0)
            // An offset inside a surrogate pair or a CRLF lands before it.
            guard units + width <= utf16Offset else { break }
            units += width
            characters += 1
        }
        return characters
    }

    nonisolated static func utf16Length(of text: String, usesCRLF: Bool) -> Int {
        let units = text.utf16.count
        guard usesCRLF else { return units }
        return units + text.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
    }

    nonisolated static func longestLine(in text: String) -> Int {
        var longest = 0
        var current = 0
        for byte in text.utf8 {
            if byte == 0x0A {
                longest = max(longest, current)
                current = 0
            } else {
                current += 1
            }
        }
        return max(longest, current)
    }

    // MARK: - Messages

    nonisolated static func disconnectedMessage(host: String) -> String {
        AppLocalization.string(
            "This file is on \(host). Connect to it in a terminal to open the file.",
            comment: "Shown in place of a restored file that lives on a remote host. The placeholder is a hostname."
        )
    }
}

// MARK: - Reading and decoding

/// What one read of a file produced.
nonisolated struct LoadedFile: Sendable {
    var content: FileDocument.Content
    var text: String
    var format: TextFormat
    /// The disk as stat saw it just before the read.
    var fingerprint: DiskFingerprint?
    var isWritable: Bool
    /// The bytes were read — whatever they turned out to be — rather than
    /// refused or missing.
    var wasRead = true

    static func unavailable(_ reason: String) -> LoadedFile {
        LoadedFile(content: .unavailable(reason), text: "", format: .utf8, fingerprint: nil, isWritable: true, wasRead: false)
    }
}

extension FileDocument.Content: @unchecked Sendable {}

extension FileDocument {
    /// Reads and classifies the file at `path`: an image by extension,
    /// refused when too large *before* reading it, text when it decodes,
    /// otherwise binary. The order is macOS's, apart from the size check
    /// coming first, so a huge file is never read just to be refused.
    nonisolated static func read(path: String, confinement: FileConfinement? = nil) -> LoadedFile {
        let fingerprint = DiskFingerprint.of(path: path)
        let isImage = imageExtensions.contains((path as NSString).pathExtension.lowercased())
        if let fingerprint {
            if fingerprint.isDirectory { return .unavailable(AppLocalization.string("Could not read file")) }
            if fingerprint.size > Int64(isImage ? maxImageBytes : maxTextBytes) {
                return .unavailable(AppLocalization.string("File is too large to open"))
            }
        }
        // Regular files only, opened without blocking and read no further
        // than the cap: a FIFO with no writer would hang the read forever,
        // and `/dev/zero` (size 0 to `stat`) would never end.
        let data: Data
        do {
            data = try PrivateFile.readRegularFile(
                at: URL(fileURLWithPath: path), maximumSize: isImage ? maxImageBytes : maxTextBytes,
                verify: confinement.map { confinement in { try confinement.admit($0, $1) } }
            )
        } catch let violation as FileConfinement.Violation {
            return .unavailable(violation.message)
        } catch let error as POSIXError where error.code == .EFBIG {
            return .unavailable(AppLocalization.string("File is too large to open"))
        } catch {
            return .unavailable(AppLocalization.string("Could not read file"))
        }
        var loaded = decode(path: path, data: data)
        loaded.fingerprint = fingerprint
        loaded.isWritable = access(path, W_OK) == 0
        return loaded
    }

    /// Classifies bytes already read, from disk or over ssh.
    nonisolated static func decode(path: String, data: Data) -> LoadedFile {
        if imageExtensions.contains((path as NSString).pathExtension.lowercased()) {
            return LoadedFile(content: .image(data), text: "", format: .utf8, fingerprint: nil, isWritable: true)
        }
        guard data.count <= maxTextBytes else { return .unavailable(AppLocalization.string("File is too large to open")) }
        guard let (text, format) = TextFormat.decode(data) else {
            return .unavailable(AppLocalization.string("Binary file"))
        }
        return LoadedFile(content: .text, text: text, format: format, fingerprint: nil, isWritable: true)
    }
}

/// How a text file's bytes encode its text, so a save writes it back the way
/// it came: the encoding, its byte-order mark, and its line breaks.
///
/// macOS opens UTF-8 only and saves without a byte-order mark, so a file
/// with one loses it on the first save. Here UTF-8 with or without a BOM
/// and UTF-16 with a BOM — what Windows tools write — open and keep their
/// form; anything else is binary, as there.
public nonisolated struct TextFormat: Equatable, Sendable {
    public enum Encoding: Equatable, Sendable {
        case utf8
        case utf16LittleEndian
        case utf16BigEndian
    }

    public var encoding: Encoding
    public var hasByteOrderMark: Bool
    /// Every line break in the file was CRLF. The text then holds LF — so
    /// the editor inserts the same break the rest of the file has — and a
    /// save writes CRLF again. A file mixing the two is kept byte for byte.
    public var usesCRLF: Bool

    public init(encoding: Encoding, hasByteOrderMark: Bool = false, usesCRLF: Bool = false) {
        self.encoding = encoding
        self.hasByteOrderMark = hasByteOrderMark
        self.usesCRLF = usesCRLF
    }

    public static let utf8 = TextFormat(encoding: .utf8)

    /// The text and its format, or nil for bytes that are not text: invalid
    /// in their encoding, or holding a NUL. GTK's text buffer cannot hold
    /// NUL, so such a file is binary here even where macOS would show it.
    static func decode(_ data: Data) -> (String, TextFormat)? {
        let bytes = [UInt8](data)
        var format = TextFormat.utf8
        let decoded: String?
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            format.hasByteOrderMark = true
            decoded = String(validating: bytes.dropFirst(3), as: UTF8.self)
        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            let littleEndian = bytes[0] == 0xFF
            // FF FE 00 00 opens UTF-32, which is not offered.
            guard bytes.count % 2 == 0, !(littleEndian && bytes.starts(with: [0xFF, 0xFE, 0, 0])) else { return nil }
            format = TextFormat(encoding: littleEndian ? .utf16LittleEndian : .utf16BigEndian, hasByteOrderMark: true)
            // Each byte typed on its own line: Swift 6.2 cannot type-check
            // the shifts and ors as one expression in reasonable time.
            let units = stride(from: 2, to: bytes.count, by: 2).map { index -> UInt16 in
                let first = UInt16(bytes[index])
                let second = UInt16(bytes[index + 1])
                return littleEndian ? first | second << 8 : first << 8 | second
            }
            decoded = String(validating: units, as: UTF16.self)
        } else {
            decoded = String(validating: bytes, as: UTF8.self)
        }
        guard let decoded, !decoded.utf8.contains(0) else { return nil }
        return normalizingLineBreaks(decoded, format: format)
    }

    /// Turns a CRLF-only text into LF, and says so in the format.
    private static func normalizingLineBreaks(_ text: String, format: TextFormat) -> (String, TextFormat) {
        var crlf = 0
        var bare = 0
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == 0x0A {
                if previous == 0x0D { crlf += 1 } else { bare += 1 }
            } else if previous == 0x0D {
                bare += 1
            }
            previous = byte
        }
        if previous == 0x0D { bare += 1 }
        guard crlf > 0, bare == 0 else { return (text, format) }
        var format = format
        format.usesCRLF = true
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count - crlf)
        for byte in text.utf8 where byte != 0x0D {
            bytes.append(byte)
        }
        return (String(decoding: bytes, as: UTF8.self), format)
    }

    /// The bytes to write for `text`.
    func encode(_ text: String) -> Data {
        var text = text
        if usesCRLF {
            // A CRLF pasted into an otherwise LF buffer stays one break.
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf8.count + text.utf8.count / 32)
            var previous: UInt8 = 0
            for byte in text.utf8 {
                if byte == 0x0A, previous != 0x0D { bytes.append(0x0D) }
                bytes.append(byte)
                previous = byte
            }
            text = String(decoding: bytes, as: UTF8.self)
        }
        switch encoding {
        case .utf8:
            return Data((hasByteOrderMark ? [0xEF, 0xBB, 0xBF] : []) + Array(text.utf8))
        case .utf16LittleEndian, .utf16BigEndian:
            let littleEndian = encoding == .utf16LittleEndian
            var data = Data(littleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF])
            data.reserveCapacity(2 + text.utf16.count * 2)
            for unit in text.utf16 {
                let high = UInt8(unit >> 8)
                let low = UInt8(unit & 0xFF)
                data.append(contentsOf: littleEndian ? [low, high] : [high, low])
            }
            return data
        }
    }
}

// MARK: - The disk

/// What a file on disk looks like to `stat`, following symlinks: enough to
/// tell that it was written since. macOS compares the modification date
/// alone; an agent's atomic replace can land within one timestamp tick of
/// the read, which the inode and size still catch, and an in-place write of
/// the same length that put the old modification time back still moves the
/// change time.
public nonisolated struct DiskFingerprint: Equatable, Sendable {
    var seconds: Int
    var nanoseconds: Int
    /// The inode's change time: moved by any write, but also by a `chmod`,
    /// a `chown`, a new hard link or a rename — so a difference in it alone
    /// is settled by the bytes (`FileDocument.outsideChange(at:)`).
    var changeSeconds: Int
    var changeNanoseconds: Int
    var size: Int64
    var inode: UInt64
    var device: UInt64
    var isDirectory: Bool

    /// Nil when nothing is at `path`, or it cannot be examined.
    static func of(path: String) -> DiskFingerprint? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return DiskFingerprint(
            seconds: Int(info.st_mtim.tv_sec), nanoseconds: Int(info.st_mtim.tv_nsec),
            changeSeconds: Int(info.st_ctim.tv_sec), changeNanoseconds: Int(info.st_ctim.tv_nsec),
            size: Int64(info.st_size), inode: UInt64(info.st_ino), device: UInt64(info.st_dev),
            isDirectory: (info.st_mode & S_IFMT) == S_IFDIR
        )
    }

    /// The same inode, size and modification time: what a rename within
    /// one file system leaves, though it moves the change time.
    func isSameFile(as other: DiskFingerprint) -> Bool {
        inode == other.inode && device == other.device && size == other.size && seconds == other.seconds
            && nanoseconds == other.nanoseconds && isDirectory == other.isDirectory
    }

    /// Everything matches but the change time.
    func differsOnlyInChangeTime(from other: DiskFingerprint) -> Bool {
        isSameFile(as: other) && self != other
    }
}

/// Writes a text file back the way an editor should: through symlinks,
/// atomically, keeping its permissions, group and extended attributes — and
/// in place where an atomic replace would change more than the bytes.
///
/// macOS writes `String.write(atomically:)` to the resolved path. Linux
/// adds what that loses: the new file gets the old one's mode (a script
/// stays executable), group, ACLs and other extended attributes; and a file
/// owned by someone else or with several hard links is overwritten in
/// place, since a rename would hand it to this user or split the links. So
/// is a file whose group or attributes the replacement cannot be given, and
/// a file in a directory this user cannot write to, where no temporary file
/// can be made beside it. `writeInPlace` says what an in-place save
/// guarantees.
nonisolated enum FileWriter {
    struct Failure: Error {
        let message: String
    }

    /// The file a write to `path` replaces: the end of its chain of
    /// symlinks — which need not exist yet: a dangling link is written
    /// through, its target created, as the macOS resolve-then-write does —
    /// or `path` itself.
    static func destination(of path: String) -> String {
        (try? PrivateFile.resolvedDestination(of: URL(fileURLWithPath: path)).path) ?? path
    }

    /// Writes `data` to the file `path` names, through any symlinks, and
    /// returns the disk's fingerprint afterwards.
    static func write(_ data: Data, to path: String) throws -> DiskFingerprint? {
        try write(data, toResolved: destination(of: path))
    }

    /// What a confined save (`FileConfinement.write`) found at the name
    /// just before handing it here, which must still be there when the
    /// writer looks, and again on the descriptor an in-place write opens.
    enum Expectation: Equatable {
        case any
        /// This very file.
        case file(device: UInt64, inode: UInt64)
        /// Nothing: a deleted file made again.
        case nothing

        func admits(_ info: stat?) -> Bool {
            switch self {
            case .any: true
            case .file(let device, let inode):
                info.map { UInt64($0.st_dev) == device && UInt64($0.st_ino) == inode } ?? false
            case .nothing: info == nil
            }
        }
    }

    /// Writes `data` to `target`, whose links the caller resolved already —
    /// so the file it checked is the file written — and returns the disk's
    /// fingerprint afterwards. Throws `FileConfinement.Violation.replaced`
    /// when `target` is not what `expecting` says.
    static func write(_ data: Data, toResolved target: String, expecting: Expectation = .any) throws -> DiskFingerprint? {
        var info = stat()
        let exists = stat(target, &info) == 0
        guard expecting.admits(exists ? info : nil) else { throw FileConfinement.Violation.replaced }
        if exists, info.st_uid != geteuid() || info.st_nlink > 1 {
            try writeInPlace(data, to: target, expecting: expecting)
        } else {
            try writeAtomically(data, to: target, existing: exists ? info : nil, expecting: expecting)
        }
        return DiskFingerprint.of(path: target)
    }

    // MARK: Replacing

    private static func writeAtomically(_ data: Data, to target: String, existing: stat?, expecting: Expectation) throws {
        let descriptor: Int32
        let temporary: String
        switch makeTemporary(named: ".\((target as NSString).lastPathComponent)", in: directory(of: target)) {
        case .success(let made):
            (descriptor, temporary) = made
        case .failure(let reason):
            // No temporary file beside it, but the file itself may still be
            // writable: a config file in a root-owned directory.
            if reason == EACCES || reason == EROFS || reason == EPERM, existing != nil, access(target, W_OK) == 0 {
                return try writeInPlace(data, to: target, expecting: expecting)
            }
            throw failure(reason.code)
        }
        // Closed exactly once: Linux releases a descriptor even when `close`
        // reports an error, so closing it again in the `catch` could close
        // one another thread has just been handed.
        var isOpen = true
        do {
            if let existing {
                guard try carryMetadata(of: target, existing, to: descriptor) else {
                    // The replacement would lose a group or an attribute
                    // the file has: overwrite the file itself instead.
                    isOpen = false
                    close(descriptor)
                    unlink(temporary)
                    return try writeInPlace(data, to: target, expecting: expecting)
                }
            } else {
                // `mkstemp` makes the file 0600; a new file gets what `open`
                // would have given it under the umask.
                guard fchmod(descriptor, 0o666 & ~currentUmask()) == 0 else { throw failure(errno) }
            }
            try writeAll(data, to: descriptor)
            // On disk before the rename, so a crash leaves the old file or
            // the new one, never an empty one under the real name.
            guard fsync(descriptor) == 0 else { throw failure(errno) }
            isOpen = false
            guard close(descriptor) == 0 else { throw failure(errno) }
            if let code = injected(.rename, at: target) { throw failure(code) }
            guard rename(temporary, target) == 0 else { throw failure(errno) }
        } catch {
            if isOpen { close(descriptor) }
            unlink(temporary)
            throw error
        }
        syncDirectory(of: target)
    }

    /// Gives the replacement what the file has beyond its bytes: its
    /// extended attributes (ACLs among them, as `system.posix_acl_access`),
    /// its group and its mode. False when one of them cannot be carried —
    /// a group this user is not in, an attribute only root may set — so the
    /// caller writes in place, which keeps them all.
    private static func carryMetadata(of target: String, _ existing: stat, to descriptor: Int32) throws -> Bool {
        // Attributes that cannot even be listed cannot be carried either.
        guard let names = ExtendedAttributes.names(ofPath: target),
              let given = ExtendedAttributes.names(ofDescriptor: descriptor) else { return false }
        for name in names {
            guard let value = ExtendedAttributes.value(ofPath: target, name: name),
                  ExtendedAttributes.set(name, value, on: descriptor) else { return false }
        }
        // What the directory gave the new file and the old one lacks — a
        // default ACL inherited — goes again.
        for name in given where !names.contains(name) {
            guard ExtendedAttributes.remove(name, from: descriptor) else { return false }
        }
        var made = stat()
        guard fstat(descriptor, &made) == 0 else { throw failure(errno) }
        if made.st_gid != existing.st_gid {
            guard fchown(descriptor, uid_t.max, existing.st_gid) == 0 else { return false }
        }
        // After the group: `chown` clears set-ID bits.
        guard fchmod(descriptor, existing.st_mode & 0o7777) == 0 else { throw failure(errno) }
        return true
    }

    // MARK: Overwriting in place

    /// Overwrites the file's own inode, for a file a rename would change
    /// more than the bytes of — another owner, other hard links, a group or
    /// attribute that cannot be carried, a directory this user cannot write.
    ///
    /// What it guarantees: no byte of the file is touched until the new
    /// bytes are written to a temporary file, synced and read back intact,
    /// and a copy of the old bytes is written and synced beside it; and the
    /// space the new bytes need past the old length is reserved first, so a
    /// full disk stops the save with the file as it was. Should a write fail
    /// part-way anyway, the old bytes go back from the copy — into blocks the
    /// file already has, which needs no new space — and the file is cut back
    /// to its old length; should even that fail, the copy is kept and the
    /// error says where it is. Every hard link sees exactly the old bytes or
    /// the new ones.
    ///
    /// What it cannot guarantee: a crash or power cut in the middle of the
    /// overwrite can leave the file part new and part old, as any in-place
    /// write can; both copies then survive it. They sit beside the file, or
    /// — when its directory is not writable — in the temporary directory,
    /// which a reboot may clear.
    private static func writeInPlace(_ data: Data, to target: String, expecting: Expectation = .any) throws {
        let descriptor = open(target, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(errno) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(errno) }
        // The file opened, not the name looked at: a name swapped for a link
        // since then is refused before a byte is written.
        guard expecting.admits(info) else { throw FileConfinement.Violation.replaced }
        let oldSize = Int(info.st_size)
        let name = (target as NSString).lastPathComponent

        // The new bytes, safe somewhere before the file is touched.
        let staged = try stage(name: ".\(name).new", near: target) { try writeAll(data, to: $0) }
        defer { unlink(staged) }
        guard try contents(ofPath: staged) == data else { throw failure(EIO) }
        // The old bytes, to put back.
        let backup = try stage(name: ".\(name).orig", near: target) { try copyAll(from: descriptor, to: $0) }
        var keepBackup = false
        defer { if !keepBackup { unlink(backup) } }

        if data.count > oldSize {
            let code = posix_fallocate(descriptor, off_t(oldSize), off_t(data.count - oldSize))
            if code != 0 {
                // Nothing was overwritten; only the length may have grown.
                ftruncate(descriptor, off_t(oldSize))
                // A file system that cannot reserve space at all still
                // saves, with the copy to fall back on; no room stops here.
                if code == ENOSPC || code == EDQUOT || code == EFBIG { throw failure(code) }
            }
        }
        do {
            try writeAll(data, to: descriptor, at: 0, injecting: target)
            if data.count < oldSize, ftruncate(descriptor, off_t(data.count)) != 0 { throw failure(errno) }
            guard fsync(descriptor) == 0 else { throw failure(errno) }
        } catch {
            if restore(descriptor, from: backup, size: oldSize) { throw error }
            keepBackup = true
            let reason = (error as? Failure)?.message ?? error.localizedDescription
            throw Failure(message: AppLocalization.string(
                "\(reason). The file’s previous contents are saved in \(backup).",
                comment: "Save error when an in-place save failed and the original could not be put back. The first placeholder is the reason, the second a file path."
            ))
        }
    }

    /// Puts the old bytes back after a failed overwrite. Whether it worked.
    private static func restore(_ descriptor: Int32, from backup: String, size: Int) -> Bool {
        guard let original = try? contents(ofPath: backup), original.count == size else { return false }
        do {
            try writeAll(original, to: descriptor, at: 0)
        } catch {
            return false
        }
        return ftruncate(descriptor, off_t(size)) == 0 && fsync(descriptor) == 0
    }

    /// A new private file named after `name`, beside `target` when its
    /// directory is writable and in the temporary directory otherwise,
    /// filled by `fill`, synced and closed. Its path; removed again when
    /// anything fails.
    private static func stage(name: String, near target: String, fill: (Int32) throws -> Void) throws -> String {
        let made: (Int32, String)
        switch makeTemporary(named: name, in: directory(of: target)) {
        case .success(let beside):
            made = beside
        case .failure:
            switch makeTemporary(named: name, in: FileManager.default.temporaryDirectory.path) {
            case .success(let elsewhere): made = elsewhere
            case .failure(let reason): throw failure(reason.code)
            }
        }
        let (descriptor, path) = made
        var isOpen = true
        do {
            try fill(descriptor)
            guard fsync(descriptor) == 0 else { throw failure(errno) }
            isOpen = false
            guard close(descriptor) == 0 else { throw failure(errno) }
        } catch {
            if isOpen { close(descriptor) }
            unlink(path)
            throw error
        }
        return path
    }

    /// The bytes of a file this writer made: a staged copy.
    private static func contents(ofPath path: String) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(errno) }
        defer { close(descriptor) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(errno)
            }
            if count == 0 { return data }
            data.append(contentsOf: chunk[0..<count])
        }
    }

    /// Copies everything `source` holds, from its start, to `destination`.
    private static func copyAll(from source: Int32, to destination: Int32) throws {
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var offset: off_t = 0
        while true {
            let count = pread(source, &chunk, chunk.count, offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(errno)
            }
            if count == 0 { return }
            try chunk.withUnsafeBytes { try writeAll(UnsafeRawBufferPointer(rebasing: $0[0..<count]), to: destination) }
            offset += off_t(count)
        }
    }

    // MARK: Writing

    private static let chunkSize = 1 << 16

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { try writeAll($0, to: descriptor) }
    }

    private static func writeAll(_ buffer: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        var offset = 0
        while offset < buffer.count {
            let written = Glibc.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw failure(errno)
            }
            offset += written
        }
    }

    /// Writes `data` at `start` in chunks — the in-place overwrite, which a
    /// test can make fail part-way (`injectFailure`).
    private static func writeAll(_ data: Data, to descriptor: Int32, at start: Int, injecting target: String? = nil) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                if let target, let code = injected(.overwrite(after: offset), at: target) { throw failure(code) }
                let length = min(chunkSize, buffer.count - offset)
                let written = pwrite(descriptor, buffer.baseAddress! + offset, length, off_t(start + offset))
                if written < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno)
                }
                offset += written
            }
        }
    }

    // MARK: Helpers

    private static func directory(of target: String) -> String {
        (target as NSString).deletingLastPathComponent
    }

    /// `mkstemp` on `<directory>/<name>.XXXXXX`: the descriptor and path, or
    /// the error number.
    private static func makeTemporary(named name: String, in directory: String) -> Result<(Int32, String), Errno> {
        var template = Array(((directory as NSString).appendingPathComponent("\(name).XXXXXX")).utf8CString)
        let descriptor = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.map { mkstemp($0) } ?? -1
        }
        guard descriptor >= 0 else { return .failure(Errno(errno)) }
        return .success((descriptor, template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }))
    }

    /// The rename in the directory's own entries on disk too, so a crash
    /// right after the save does not bring the old name back. Best effort:
    /// the bytes are already safe.
    private static func syncDirectory(of target: String) {
        let descriptor = open(directory(of: target), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    /// The process umask, which can only be read by setting it.
    private static func currentUmask() -> mode_t {
        let mask = umask(0o022)
        umask(mask)
        return mask
    }

    /// The C library's words for `code`, which Foundation on Linux reduces
    /// to an error number.
    private static func failure(_ code: Int32) -> Failure {
        Failure(message: String(cString: strerror(code)))
    }

    /// An error number as a `Result` failure.
    struct Errno: Error, Equatable {
        let code: Int32
        init(_ code: Int32) { self.code = code }
        static func == (lhs: Errno, rhs: Int32) -> Bool { lhs.code == rhs }
    }

    // MARK: Failures, for tests

    /// A failure a test asks for, at the one file it names, since tests run
    /// side by side.
    enum Injection: Equatable {
        /// The in-place overwrite fails with `code` once `after` bytes went.
        case overwrite(after: Int)
        /// The rename of the replacement into place fails.
        case rename
    }

    private static let injections = InjectionTable()

    /// Makes `injection` fail with `code` at `target` from now on, running
    /// `perform` first each time it does.
    static func injectFailure(
        _ injection: Injection, code: Int32, at target: String, perform: (@Sendable () -> Void)? = nil
    ) {
        injections.set(Entry(injection: injection, code: code, perform: perform), at: target)
    }

    private static func injected(_ point: Injection, at target: String) -> Int32? {
        guard let entry = injections.entry(for: point, at: target) else { return nil }
        entry.perform?()
        return entry.code
    }

    private struct Entry {
        let injection: Injection
        let code: Int32
        let perform: (@Sendable () -> Void)?
    }

    private final class InjectionTable: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func set(_ entry: Entry, at target: String) {
            lock.withLock { entries[target] = entry }
        }

        func entry(for point: Injection, at target: String) -> Entry? {
            lock.withLock {
                guard let entry = entries[target] else { return nil }
                switch (entry.injection, point) {
                case (.rename, .rename): return entry
                case (.overwrite(let after), .overwrite(let offset)): return offset >= after ? entry : nil
                default: return nil
                }
            }
        }
    }
}

/// `listxattr` and its kin, which Swift's Glibc module does not declare:
/// looked up in the C library once. Every call reports failure rather than
/// trapping when a symbol is missing.
nonisolated enum ExtendedAttributes {
    private typealias ListPath = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int
    private typealias ListDescriptor = @convention(c) (Int32, UnsafeMutablePointer<CChar>?, Int) -> Int
    private typealias GetPath = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?, Int) -> Int
    private typealias SetDescriptor = @convention(c) (Int32, UnsafePointer<CChar>?, UnsafeRawPointer?, Int, Int32) -> Int32
    private typealias RemoveDescriptor = @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32

    private static let listPath: ListPath? = symbol("listxattr")
    private static let listDescriptor: ListDescriptor? = symbol("flistxattr")
    private static let getPath: GetPath? = symbol("getxattr")
    private static let setDescriptor: SetDescriptor? = symbol("fsetxattr")
    private static let removeDescriptor: RemoveDescriptor? = symbol("fremovexattr")

    private static func symbol<Function>(_ name: String) -> Function? {
        guard let address = dlsym(nil, name) else { return nil }
        return unsafeBitCast(address, to: Function.self)
    }

    /// The attribute names at `path`, following links; nil when they
    /// cannot be listed — a file system without them says so with
    /// `ENOTSUP`, which is an empty list.
    static func names(ofPath path: String) -> [String]? {
        guard let listPath else { return nil }
        return names { listPath(path, $0, $1) }
    }

    static func names(ofDescriptor descriptor: Int32) -> [String]? {
        guard let listDescriptor else { return nil }
        return names { listDescriptor(descriptor, $0, $1) }
    }

    /// Asks for the size, then the list; again if it grew in between.
    private static func names(_ list: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> [String]? {
        for _ in 0..<4 {
            let size = list(nil, 0)
            if size < 0 { return errno == ENOTSUP ? [] : nil }
            if size == 0 { return [] }
            var buffer = [CChar](repeating: 0, count: size)
            let count = list(&buffer, size)
            if count < 0 {
                if errno == ERANGE { continue }
                return nil
            }
            return buffer[0..<count].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        }
        return nil
    }

    static func value(ofPath path: String, name: String) -> [UInt8]? {
        guard let getPath else { return nil }
        for _ in 0..<4 {
            let size = getPath(path, name, nil, 0)
            if size < 0 { return nil }
            var buffer = [UInt8](repeating: 0, count: max(size, 1))
            let count = getPath(path, name, &buffer, size)
            if count < 0 {
                if errno == ERANGE { continue }
                return nil
            }
            return Array(buffer[0..<count])
        }
        return nil
    }

    static func set(_ name: String, _ value: [UInt8], on descriptor: Int32) -> Bool {
        guard let setDescriptor else { return false }
        return value.withUnsafeBytes { setDescriptor(descriptor, name, $0.baseAddress, $0.count, 0) } == 0
    }

    static func remove(_ name: String, from descriptor: Int32) -> Bool {
        guard let removeDescriptor else { return false }
        return removeDescriptor(descriptor, name) == 0
    }
}
