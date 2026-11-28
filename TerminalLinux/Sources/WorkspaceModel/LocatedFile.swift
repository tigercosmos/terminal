//
//  LocatedFile.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

/// A path on this machine: the only kind of file the actions that hand one
/// to this machine take — Reveal in File Manager, Move to Trash, Open in
/// Default Application, a drag out of the app, Open in VS Code.
///
/// A path from another host names nothing here, and every one of those
/// actions resolves it here: `/etc/passwd` on a build machine would reveal,
/// trash, open or drop this machine's. So none of them takes a `String` or a
/// `LocatedFile`; a remote file does not compile where a `LocalFile` is
/// wanted, and a `LocatedFile` gives one up only for its `.local` case
/// (`localFile`).
public nonisolated struct LocalFile: Hashable, Sendable {
    public let path: String

    /// `path`, which the caller knows is on this machine because this
    /// machine is where it came from: a local tree's row, a local document,
    /// the shell's own directory, a path this process made. A path a panel
    /// found under its root goes through the root instead
    /// (`PanelRoot.file(atPath:)`), which knows whether it is remote.
    public init(path: String) {
        self.path = path
    }

    public var url: URL { URL(fileURLWithPath: path) }
}

/// A file together with where it is. What the panels hand the shell to open,
/// and what an open document reports, so the distinction between this
/// machine and another travels with the path instead of beside it.
///
/// The cases are `FileDocument.Location`'s, with the path: a document is
/// always one of these, and opening one of these makes that document.
public nonisolated enum LocatedFile: Hashable, Sendable {
    /// On this machine.
    case local(LocalFile)
    /// On the host a terminal is connected to, read and saved over that
    /// connection.
    case remote(path: String, destination: RemoteShellDestination)
    /// A copy that is no longer, or never was, a live file anywhere this app
    /// can reach: a restored remote view whose host is not connected, or
    /// Git's bytes for one side of a comparison. Shown, never resolved —
    /// there is no way from here to a `LocalFile`.
    case detached(path: String, source: DetachedSource)

    public enum DetachedSource: Hashable, Sendable {
        /// A file on `host`, which Terminal is not connected to now.
        case disconnected(host: String)
        /// Git's bytes; `label` names the side.
        case snapshot(label: String)
    }

    /// The path, as its own machine spells it. For showing and copying; an
    /// action on this machine takes `localFile`.
    public var path: String {
        switch self {
        case .local(let file): file.path
        case .remote(let path, _), .detached(let path, _): path
        }
    }

    /// The file, when it is on this machine; nil for every other case.
    public var localFile: LocalFile? {
        if case .local(let file) = self { return file }
        return nil
    }

    /// The connection a remote file is read over; nil otherwise.
    public var remote: RemoteShellDestination? {
        if case .remote(_, let destination) = self { return destination }
        return nil
    }

    /// The document location this file opens as.
    public var documentLocation: FileDocument.Location {
        switch self {
        case .local: .local
        case .remote(_, let destination): .remote(destination)
        case .detached(_, .disconnected(let host)): .disconnected(host: host)
        case .detached(_, .snapshot(let label)): .snapshot(label: label)
        }
    }

    /// `path` at `location`: what a document of that path and location is.
    public init(path: String, location: FileDocument.Location) {
        switch location {
        case .local: self = .local(LocalFile(path: path))
        case .remote(let destination): self = .remote(path: path, destination: destination)
        case .disconnected(let host): self = .detached(path: path, source: .disconnected(host: host))
        case .snapshot(let label): self = .detached(path: path, source: .snapshot(label: label))
        }
    }
}

// MARK: - Where a panel's files are

public extension PanelRoot {
    /// `path`, found under this root, on the root's machine: local for a
    /// local root, over the root's connection for a remote one.
    nonisolated func file(atPath path: String) -> LocatedFile {
        switch self {
        case .local: .local(LocalFile(path: path))
        case .remote(_, let destination): .remote(path: path, destination: destination)
        }
    }
}

public extension FileTreeModel {
    /// A row's file, on the machine the rows come from.
    func file(atPath path: String) -> LocatedFile {
        switch source {
        case .local: .local(LocalFile(path: path))
        case .remote(let destination): .remote(path: path, destination: destination)
        }
    }
}

public extension GitStatusModel {
    /// `entry`'s file in the working tree, on the repository's machine.
    func file(for entry: Entry) -> LocatedFile {
        panelRoot.file(atPath: absolutePath(for: entry))
    }

    /// The repository's top directory, on its machine.
    var repositoryFile: LocatedFile { panelRoot.file(atPath: repoRoot) }
}

public extension GitCompareModel {
    /// `entry`'s file in the working tree, on the repository's machine.
    func file(for entry: Entry) -> LocatedFile {
        panelRoot.file(atPath: absolutePath(for: entry))
    }
}

// MARK: - Where a document is

public extension FileDocument {
    /// The document's file and where it is.
    var file: LocatedFile { LocatedFile(path: path, location: location) }
}

public extension FileTab {
    /// The tab's file and where it is: what `matches(path:remote:)` compares.
    var file: LocatedFile { LocatedFile(path: path, location: location) }
}
