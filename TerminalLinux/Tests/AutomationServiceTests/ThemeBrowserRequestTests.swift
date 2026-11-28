//
//  ThemeBrowserRequestTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing

@testable import AutomationService
@testable import terminal_cli

/// What `terminal +themes` asks the app, built by the command's own code.
@MainActor
struct ThemeBrowserRequestTests {
    /// A preview names the invocation and the choice, and no process: the
    /// app owns it by the socket's peer, so a `pid` would go unread.
    @Test func aPreviewNamesNoProcess() async throws {
        let parameters = ThemeBrowser.previewParameters(id: "invocation", appearance: .light, theme: "GitHub")
        #expect(parameters == [
            "id": .string("invocation"), "appearance": .string("light"), "theme": .string("GitHub"),
        ])

        // And the app takes it as it is.
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let log = ThemeControlLog()
        fixture.service.router.themePreviews.control = log.control
        let response = await fixture.service.router.route(
            KeroAutomationRequest(
                version: 1, id: "1", method: "theme.preview",
                token: fixture.service.capabilities.launchSecret, terminalID: "", params: parameters
            ),
            peer: AutomationProcessIdentity.current(pid: getpid())
        )
        #expect(response.ok, "\(response.error?.code ?? "")")
        #expect(log.calls == [.preview("GitHub", dark: false)])
    }
}
