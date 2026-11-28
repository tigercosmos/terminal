//
//  FileTab.swift
//  TerminalLinux
//
//  Ported from terminal/FileViewerView.swift (`FileTab`) at c8401e4. The
//  document half — load, save, conflict, reload guards — is FileDocument.swift.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// An open file as a pane's content: which file, where the editor's cursor
/// and scroll were, and the surface drawing it. Its bytes, its edits and
/// saving are its `document`'s.
///
/// The macOS `FileTab` is the document and the content object in one. They
/// are split here so the diff view's editable column can use the same
/// document; this class keeps the macOS name and members, so the snapshot,
/// the tab strip and the close prompt read it as before.
///
/// Ownership: the tab owns its document and its surface; the document owns
/// the editor's buffer. So the text, its undo history and the editor live as
/// long as the pane does, whichever split or tab holds it.
///
/// Threading: main actor.
public final class FileTab: nonisolated ObservableObject, nonisolated Identifiable {
    public nonisolated let id = UUID()
    /// Mutable so a rename in the file tree re-points the tab without
    /// tearing it down: the ID — and so the editor and its state — stays.
    @Published public private(set) var path: String
    /// The host the file was opened from over ssh; nil for a local file. A
    /// path only names a file together with its host.
    public let remoteHost: String?
    /// Selection (UTF-16 offsets, as macOS saves them) and scroll, restored
    /// into the editor and saved back in the snapshot. The editor writes it
    /// back once the caret or scroll has settled, not on every move, since
    /// each write schedules an autosave.
    @Published public var editorState: EditorState?
    /// Unsaved edits: the document's, mirrored here so the tab strip and the
    /// close prompt see them through the content object they observe.
    @Published public var isDirty = false
    /// The editor surface; nil until the app's factory makes one.
    public internal(set) var surface: (any PaneSurface)?
    public let document: FileDocument

    private var observations: [AnyCancellable] = []

    /// A file on this machine, or — with `remoteHost` — a restored file on a
    /// host Terminal is no longer connected to, which shows where it is
    /// rather than opening the same path here.
    public convenience init(path: String, remoteHost: String? = nil, editorState: EditorState? = nil) {
        let location: FileDocument.Location = remoteHost.map { .disconnected(host: $0) } ?? .local
        self.init(document: FileDocument(path: path, location: location), editorState: editorState)
    }

    /// A file opened from the Files panel: on this machine, or on the host
    /// the panel's rows came from.
    public convenience init(path: String, remote: RemoteShellDestination?, editorState: EditorState? = nil) {
        self.init(
            document: FileDocument(path: path, location: FileDocument.Location(reachedBy: remote)),
            editorState: editorState
        )
    }

    public init(document: FileDocument, editorState: EditorState? = nil) {
        self.document = document
        path = document.path
        remoteHost = document.location.remoteHost
        self.editorState = editorState
        isDirty = document.isDirty
        // The document's other state — errors, conflicts, reloads — is the
        // editor's to show; only these two change what the rest of the
        // window shows, and forwarding more would schedule an autosave for
        // every one.
        observations.append(document.$isDirty.removeDuplicates().sink { [weak self] dirty in
            self?.isDirty = dirty
        })
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var location: FileDocument.Location { document.location }
    public var isReadOnly: Bool { document.isReadOnly }

    /// Re-points the tab after a rename on disk. The bytes are unchanged, so
    /// nothing reloads; the next save writes to the new path.
    public func updatePath(_ newPath: String) {
        guard newPath != path else { return }
        document.updatePath(newPath)
        path = newPath
    }

    public func matches(path: String, remoteHost: String?) -> Bool {
        self.path == path && self.remoteHost == remoteHost
    }

    /// Whether this tab already shows that file — the same path *on the same
    /// machine*. A disconnected tab does not match a live connection to its
    /// host, as on macOS: opening the file again over the connection gets a
    /// tab that can read it.
    public func matches(path: String, remote: RemoteShellDestination?) -> Bool {
        self.path == path && location == FileDocument.Location(reachedBy: remote)
    }
}
