//
//  FilesRemoteTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import PanelFiles

/// A tree on another host offers nothing that would hand one of its paths to
/// this machine: no reveal, no default app, no "cd Here", no editing. The
/// host ssh tries is unreachable on purpose — `ProxyCommand=/bin/false`,
/// with `-F /dev/null` keeping the user's config out — so the panel fails
/// fast, and says so, with no network.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct FilesRemoteTests {
    private func unreachable() throws -> RemoteShellDestination {
        let parsed = try #require(parseSSHArguments([
            "ssh", "-F", "/dev/null", "-o", "ProxyCommand=/bin/false", "-o", "IdentityFile=/dev/null",
            "-o", "UserKnownHostsFile=/dev/null", "-o", "GlobalKnownHostsFile=/dev/null", "nowhere",
        ]))
        return try #require(RemoteConnections.prepared(parsed))
    }

    @Test func aRemoteTreeOffersNothingThatActsOnThisMachine() async throws {
        let destination = try unreachable()
        let harness = PanelHarness(root: nil)
        defer { harness.close() }
        harness.panel.follow(PanelLocation(
            root: .remote(.located("/srv/app"), destination), source: .shell, shellDirectory: "/home/me",
            projectID: harness.workspace.selectedProject?.id ?? UUID(),
            sessionID: harness.workspace.selectedSession?.id ?? UUID()
        ))
        harness.settle()
        let model = try #require(harness.panel.model)
        #expect(!model.isEditable && model.remoteHost == "nowhere")

        let target = FileTarget.root("/srv/app")
        let actions = Set(MenuProbe.actions(harness.panel.menuItems(for: target)))
        #expect(actions.contains("files.copy-path") && actions.contains("files.copy-path-host"))
        for local in ["reveal", "open-default", "cd", "new-file", "new-folder", "rename", "trash"] {
            #expect(!actions.contains("files.\(local)"), "no \(local) on a remote row")
            #expect(!harness.isEnabled(local, on: target), "and \(local) is not enabled either")
        }
        harness.run("copy-path-host", on: target)
        #expect(harness.copied == ["nowhere:/srv/app"])

        // A row opens over the tree's connection: the path goes with its
        // host, never as a path on this machine.
        harness.panel.open("/srv/app/README", placement: .tab)
        #expect(harness.openedFiles == [.remote(path: "/srv/app/README", destination: destination)])
        #expect(model.file(atPath: "/srv/app/README").localFile == nil, "no file here to reveal, trash or drag")
        #expect(harness.workspace.selectedSession.map { (harness.factory.surface(for: $0)?.sentText ?? []).isEmpty } ?? true,
                "nothing was typed into a terminal")

        // ssh fails at once, and the panel says why instead of hanging.
        await until("the failure", timeout: 10) {
            harness.settle()
            if case .unreachable = model.status { return true }
            return false
        }
        #expect(true)
    }
}

/// The action names in a menu, sections and submenus flattened.
enum MenuProbe {
    static func actions(_ items: [MenuItem]) -> [String] {
        items.flatMap { item -> [String] in
            switch item {
            case .action(_, let action, _): [action]
            case .section(let inner, _): actions(inner)
            case .submenu(_, let inner): actions(inner)
            }
        }
    }
}
