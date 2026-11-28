//
//  TerminalSession+Remote.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalSession.swift (`RemoteLocation`,
//  `remoteRoot(on:)`, `locateIfStale(on:)`, `located(_:on:)`) at c8401e4.
//

import Foundation
import TerminalCore

/// Where a terminal was last established to be on the host it has ssh'd
/// into, and when.
struct RemoteLocation {
    let destination: RemoteShellDestination
    let root: RemoteRoot
    let asOf: Date
}

/// Which machine a path printed in a terminal names, and what a relative
/// one starts from: the terminal context menu's question, asked as it opens.
public enum TerminalLinkLocation: Equatable, Sendable {
    /// This machine; relative paths from `TerminalSession.linkBaseDirectory`.
    case local(directory: String)
    /// The host the foreground ssh is on, which Terminal can reach; relative
    /// paths from the remote shell's directory there as last established
    /// (`remoteRoot(on:)`), nil while it is not.
    case remote(RemoteShellDestination, directory: String?)
    /// ssh is in front, to a destination Terminal will not connect to
    /// (`RemoteConnections.prepared` refused it): a path printed there is
    /// on a host nothing here can open it on — and never this machine's.
    case unreachableHost
}

extension TerminalSession {
    /// Where a path printed in this terminal is; see `TerminalLinkLocation`.
    ///
    /// Read from the foreground process each time, as `remoteDestination`
    /// is: the user may leave the host between two menus. A relative path
    /// inside ssh starts from the remote *shell's* directory, the one the
    /// panels follow; a program there that changed its own directory is not
    /// seen from here, unlike a local one (`foregroundDirectoryPath`).
    public var linkLocation: TerminalLinkLocation {
        guard let foreground = foregroundJobPID else { return .local(directory: linkBaseDirectory) }
        let parsed = resolveRemoteDestination(foreground)
        if let destination = parsed.flatMap(RemoteConnections.prepared) {
            return .remote(destination, directory: remoteRoot(on: destination).locatedPath)
        }
        // An ssh whose command line could not be read as a destination at
        // all is still ssh: its output is the far side's.
        if parsed != nil || Self.isRunningSSH(pid: foreground) { return .unreachableHost }
        return .local(directory: linkBaseDirectory)
    }

    /// What `~` in a path printed on `destination` stands for: the account's
    /// home there, taken as where an ssh command lands — sshd starts every
    /// command in the home — asked of the host once per destination and
    /// remembered (`GitCommand.directory(for:on:)`). Nil when the host gives
    /// no absolute answer. A round trip the first time: off the main actor.
    /// A shell startup file that moves `HOME` elsewhere is not seen.
    public nonisolated static func hostHome(on destination: RemoteShellDestination) -> String? {
        let login = GitCommand.directory(for: .loginDirectory, on: destination).path
        return login.hasPrefix("/") ? login : nil
    }

    /// Whether `pid` runs ssh, by the executable the kernel names — not
    /// `argv[0]`, which a process writes itself.
    static func isRunningSSH(pid: Int32) -> Bool {
        processExecutablePath(pid: pid).map { ($0 as NSString).lastPathComponent == "ssh" } == true
    }

    /// How long an established remote location is used before the host is
    /// asked again: the panels' own refresh, so following a `cd` costs no
    /// more delay than the panels already have.
    static let remoteLocationLifetime: TimeInterval = 2

    /// Where this terminal is on `destination`, as last established — what
    /// the app hands `PanelHost.resolveRemoteRoot`.
    ///
    /// Answers from what is known and starts a fresh enquiry when that has
    /// gone stale, because establishing it means asking the host and the
    /// main actor cannot wait on a round trip. Until the first answer the
    /// panels look in the login directory, as an ssh command lands there.
    /// Files, Git and Compare all ask this, so it is one question per two
    /// seconds rather than three.
    ///
    /// Which directory is believed, and when (`RemoteRoot.locate`):
    /// - The remote shell's own OSC 7 report, when the host it names is this
    ///   destination — by the name the user typed, or failing that by the
    ///   name the host gives itself (`uname -n`), so an `ssh_config` alias
    ///   still places it. A report naming any other host — a shell one ssh
    ///   further out, or a program printing a forged report — is not
    ///   believed, and the panels stay in the login directory.
    /// - Otherwise the directory of the shell whose `SSH_CONNECTION` names
    ///   this terminal's own ssh connection (its ports, read from this
    ///   machine's kernel) and is no older than it — asked of the host's
    ///   `/proc`, so a host without OSC 7 integration is followed too.
    /// - Otherwise the login directory.
    ///
    /// Either way the answer is only ever a path on `destination`: no report
    /// can move the panels to another host, since the host is the ssh
    /// process's own argument.
    public func remoteRoot(on destination: RemoteShellDestination) -> RemoteRoot {
        locateIfStale(on: destination)
        guard let remoteLocation, remoteLocation.destination == destination else { return .loginDirectory }
        return remoteLocation.root
    }

    /// Asks the host where this terminal is, unless a recent answer covers
    /// it or an enquiry is already out. The answer expires because the user
    /// is free to `cd`: on a host whose shell reports nothing this is the
    /// only way of noticing.
    private func locateIfStale(on destination: RemoteShellDestination) {
        guard !isLocatingRemote, !hasExited else { return }
        if let remoteLocation, remoteLocation.destination == destination,
           Date().timeIntervalSince(remoteLocation.asOf) < Self.remoteLocationLifetime {
            return
        }
        // Read here, on the actor that owns them, so the enquiry carries
        // values rather than a reference to this session.
        let report = remoteHost.flatMap { host in remoteWorkingDirectory.map { (host: host, path: $0) } }
        let foreground = foregroundJobPID
        // The connection is read on the worker, with the round trip: on
        // Linux it is a walk of the ssh process's descriptors and of the
        // TCP tables. Not at all when the shell's own report will do.
        let needsConnection = !(report.map { RemoteRoot.isUsablePath($0.path) } ?? false)
        let resolve = resolveSSHConnection
        isLocatingRemote = true
        Task { [weak self] in
            let root = await Task.detached(priority: .utility) {
                let connection = needsConnection ? foreground.flatMap(resolve) : nil
                return RemoteRoot.locate(report: report, connection: connection, on: destination)
            }.value
            self?.located(root, on: destination, foreground: foreground)
        }
    }

    /// Takes the answer to an enquiry, or the lack of one — unless the
    /// terminal's foreground process is no longer the ssh it was asked
    /// about, whose connection the answer describes.
    private func located(_ root: RemoteRoot?, on destination: RemoteShellDestination, foreground: Int32?) {
        isLocatingRemote = false
        guard foregroundJobPID == foreground else { return }
        let previous = remoteLocation?.destination == destination ? remoteLocation?.root : nil
        // A host that could not be reached keeps the last known directory: a
        // connection that blinked is not a terminal that moved. The time
        // moves either way, so an unreachable host is asked again on the
        // next expiry rather than on every tick.
        let settled = root ?? previous ?? .loginDirectory
        remoteLocation = RemoteLocation(destination: destination, root: settled, asOf: Date())
        if settled != previous { remoteLocationRevision &+= 1 }
    }
}
