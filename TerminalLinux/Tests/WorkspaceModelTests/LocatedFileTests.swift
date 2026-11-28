//
//  LocatedFileTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// A file travels with where it is, from the panel that found it to the
/// document it opens as, and only a file on this machine gives up a
/// `LocalFile` — what reveal, trash, open-externally, drag and VS Code take.
@MainActor
struct LocatedFileTests {
    /// Never reached: nothing here reads a file, and the proxy is `false`.
    private func destination(_ host: String) throws -> RemoteShellDestination {
        try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "-o", "ProxyCommand=/bin/false", host]))
    }

    @Test func onlyAFileOnThisMachineIsALocalFile() throws {
        let box = try destination("box")
        let local = LocatedFile.local(LocalFile(path: "/etc/hosts"))
        let remote = LocatedFile.remote(path: "/etc/hosts", destination: box)
        let disconnected = LocatedFile.detached(path: "/etc/hosts", source: .disconnected(host: "box"))
        let snapshot = LocatedFile.detached(path: "/etc/hosts", source: .snapshot(label: "HEAD"))

        #expect(local.localFile == LocalFile(path: "/etc/hosts"))
        for elsewhere in [remote, disconnected, snapshot] {
            #expect(elsewhere.localFile == nil, "\(elsewhere) names nothing here")
            #expect(elsewhere.path == "/etc/hosts")
            #expect(elsewhere != local, "the same path elsewhere is another file")
        }
        #expect(remote.remote == box && local.remote == nil && disconnected.remote == nil)
    }

    /// The cases are a document's locations, both ways round.
    @Test func aFileIsADocumentsPathAndLocation() throws {
        let box = try destination("box")
        let locations: [FileDocument.Location] = [
            .local, .remote(box), .disconnected(host: "box"), .snapshot(label: "Index"),
        ]
        for location in locations {
            let file = LocatedFile(path: "/srv/a", location: location)
            #expect(file.documentLocation == location)
            #expect(file.path == "/srv/a")
        }
        let document = FileDocument(path: "/srv/a", location: .remote(box))
        #expect(document.file == .remote(path: "/srv/a", destination: box))
    }

    /// What a panel found under its root is on the root's machine.
    @Test func aPanelRootsFilesAreOnItsMachine() throws {
        let box = try destination("box")
        #expect(PanelRoot.local("/work").file(atPath: "/work/a") == .local(LocalFile(path: "/work/a")))
        #expect(PanelRoot.remote(.located("/srv"), box).file(atPath: "/srv/a")
            == .remote(path: "/srv/a", destination: box))
    }

    /// Opening a remote file makes a remote document, a second time finds
    /// the same tab, and the same path here is another tab.
    @Test func aRemoteFileOpensOverItsConnectionAndIsNotTheLocalOne() throws {
        let box = try destination("box")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let remote = project.openFile(.remote(path: "/srv/app/config", destination: box))
        #expect(remote.location == .remote(box))
        #expect(remote.file.localFile == nil)
        #expect(project.openFile(.remote(path: "/srv/app/config", destination: box)) === remote, "found again")
        let local = project.openFile("/srv/app/config")
        #expect(local !== remote && local.location == .local)
        #expect(local.file.localFile == LocalFile(path: "/srv/app/config"))
        #expect(project.openFileToSide(.remote(path: "/srv/app/config", destination: box)).location == .remote(box))
    }
}
