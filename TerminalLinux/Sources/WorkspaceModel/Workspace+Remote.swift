//
//  Workspace+Remote.swift
//  TerminalLinux
//
//  New on Linux. macOS only ever shows a remote tab as disconnected after a
//  restore; here a file or comparison opened over ssh also says so when the
//  connection it was opened through goes away.
//

import Foundation
import TerminalCore

extension Workspace {
    /// The destinations some terminal of this workspace is in ssh to now,
    /// read from each terminal's foreground process. Two syscalls and a
    /// small read per terminal.
    public var liveRemoteDestinations: Set<RemoteShellDestination> {
        Set(remoteDestinationsBySession.values.compactMap { $0 })
    }

    /// Every terminal of this workspace that has not exited, by session,
    /// with the destination it is in ssh to now — nil for one that is not.
    /// What `liveRemoteDestinations` is made of, for a caller that also
    /// wants one terminal's destination without reading its process again.
    public var remoteDestinationsBySession: [UUID: RemoteShellDestination?] {
        var destinations: [UUID: RemoteShellDestination?] = [:]
        for session in projects.lazy.flatMap(\.sessions) where !session.hasExited {
            destinations.updateValue(session.remoteDestination, forKey: session.id)
        }
        return destinations
    }

    /// Tells every file and comparison opened over ssh whether a terminal is
    /// still on its destination — `live`, normally
    /// `liveRemoteDestinations` — so a pane whose connection went away says
    /// so instead of failing at its next read. The very destination it was
    /// opened through, options and all: a terminal that ssh'd to the same
    /// host another way is a different connection, and Terminal reconnects
    /// only through one the user made.
    public func updateRemoteConnections(live: Set<RemoteShellDestination>) {
        for project in projects {
            for tab in project.tabs {
                for content in tab.allContents {
                    switch content {
                    case .file(let file):
                        if case .remote(let destination) = file.location {
                            file.document.setConnected(live.contains(destination))
                        }
                    case .diff(let compare), .compare(let compare):
                        if let destination = compare.repository.remote {
                            compare.setConnected(live.contains(destination))
                        }
                    case .session, .browser:
                        break
                    }
                }
            }
        }
    }

    /// Whether any pane holds a file or comparison reached over ssh.
    public var hasRemoteContent: Bool {
        projects.contains { project in
            project.tabs.contains { tab in
                tab.allContents.contains { content in
                    switch content {
                    case .file(let file): if case .remote = file.location { return true }
                    case .diff(let compare), .compare(let compare): return compare.repository.remote != nil
                    case .session, .browser: break
                    }
                    return false
                }
            }
        }
    }
}
