//
//  BrowserSurfaceTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Testing
@testable import ShellBrowser
import TerminalCore
import TestScratch
import WorkspaceModel

/// Whether GTK could open a display for this test process, as the editor's
/// tests ask. Run under an isolated Xvfb, never the desktop's display:
/// `DISPLAY=:83 GDK_BACKEND=x11 GTK_A11Y=none swift test --filter ShellBrowserTests`.
enum BrowserTestDisplay {
    static let isAvailable: Bool = {
        guard gtk_init_check() != 0 && gdk_display_get_default() != nil else { return false }
        adw_init()
        return true
    }()
}

/// The pane's refusal to run web content unsandboxed. Nothing here makes a
/// web view: with the sandbox off, WebKit is never started.
@Suite(.serialized, .enabled(if: BrowserTestDisplay.isAvailable))
@MainActor
struct BrowserSurfaceTests {
    @Test func withTheSandboxOffNoPageIsShown() throws {
        // Inside a scratch directory, and not made: the factory must not
        // make it either.
        let directory = ScratchDirectory.make(prefix: "browser-surface").appendingPathComponent("browser")
        let factory = BrowserSurfaceFactory(configuration: .init(
            dataDirectory: directory.appendingPathComponent("data"), cacheDirectory: directory.appendingPathComponent("cache"),
            environment: ["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1"]
        ))
        let browser = BrowserTab(initialURL: "https://example.com")
        let surface = try #require(factory.makeSurface(for: .browser(browser)) as? BrowserSurface)
        defer { surface.close() }
        #expect(surface.webView == nil)
        #expect(surface.page == .error && surface.errorMessage == BrowserText.sandboxDisabled)
        #expect(gtk_widget_get_sensitive(surface.addressEntry) == 0 && gtk_widget_get_sensitive(surface.reloadButton) == 0)
        #expect(!factory.hasStartedWebKit, "WebKit was never started")
        #expect(!FileManager.default.fileExists(atPath: directory.path), "nor told of a directory")
        surface.navigate(to: "https://example.com")
        surface.reload()
        #expect(surface.currentURI == nil)
    }
}

/// A dialog that counts its answers, in place of WebKit's.
final class FakeDialog: ScriptDialogRequest {
    let kind: ScriptDialogKind
    let message: String
    let defaultText: String
    private(set) var answers: [Bool] = []
    /// A prompt's answered text, for each answer.
    private(set) var texts: [String?] = []

    init(_ kind: ScriptDialogKind = .alert, _ message: String, defaultText: String = "") {
        self.kind = kind
        self.message = message
        self.defaultText = defaultText
    }

    func complete(accepted: Bool, text: String?) {
        answers.append(accepted)
        texts.append(text)
    }
}

/// The dialog card's queue: every dialog answered exactly once, and none
/// shown once the page is stopped or the pane closes (cursor-P 1, codex-P 3).
@Suite(.serialized, .enabled(if: BrowserTestDisplay.isAvailable))
@MainActor
struct ScriptDialogCardTests {
    @Test func stopAnswersTheOneShownAndEveryOneWaitingAndShowsNone() {
        let card = ScriptDialogCard()
        var suppressed = 0
        var finished: [Bool] = []
        card.onSuppress = { suppressed += 1 }
        card.onFinished = { finished.append($0) }
        let dialogs = [FakeDialog(.alert, "A"), FakeDialog(.confirm, "B"), FakeDialog(.prompt, "C")]
        dialogs.forEach { card.present($0, title: "Page") }
        #expect(card.shownMessage == "A" && card.isQueued)
        card.stop()
        #expect(dialogs.map(\.answers) == [[false], [false], [false]], "each answered once, as dismissed")
        #expect(!card.isShowing && !card.isQueued && card.shownMessage == nil, "B was never shown")
        #expect(gtk_widget_get_visible(card.widget) == 0)
        #expect(suppressed == 1 && finished == [false])
    }

    @Test func closingThePaneAnswersEverythingOnce() {
        let card = ScriptDialogCard()
        var finished = 0
        card.onFinished = { _ in finished += 1 }
        let dialogs = [FakeDialog(.alert, "A"), FakeDialog(.alert, "B")]
        dialogs.forEach { card.present($0, title: "Page") }
        card.closeAll()
        card.closeAll()
        #expect(dialogs.map(\.answers) == [[false], [false]] && !card.isShowing && finished == 1)
    }

    @Test func answeringOneShowsTheNext() {
        let card = ScriptDialogCard()
        let dialogs = [FakeDialog(.confirm, "A"), FakeDialog(.alert, "B")]
        dialogs.forEach { card.present($0, title: "Page") }
        card.answer(accepted: true)
        #expect(dialogs[0].answers == [true] && dialogs[1].answers.isEmpty && card.shownMessage == "B")
        card.answer(accepted: true)
        #expect(dialogs[1].answers == [true] && !card.isShowing)
    }

    @Test func aCardLeftWithDialogsAnswersThemAsItGoes() {
        let dialogs = [FakeDialog(.alert, "A"), FakeDialog(.alert, "B")]
        do {
            let card = ScriptDialogCard()
            dialogs.forEach { card.present($0, title: "Page") }
        }
        #expect(dialogs.map(\.answers) == [[false], [false]])
    }

    /// codex-P 1: a card is shown waiting, not handed the keyboard.
    @Test func aCardWaitsForTheKeyboardUntilGivenIt() {
        let card = ScriptDialogCard()
        card.present(FakeDialog(.prompt, "Password?"), title: "Page")
        #expect(card.isWaitingForKeyboard && !card.hasKeyboard)
        card.focus()
        #expect(!card.isWaitingForKeyboard)
        card.closeAll()
    }

    /// codex-T 3: a prompt's default is shown safe — its override and soft
    /// hyphen visible — but OK on the untouched field answers with the
    /// page's own default, not the copy with U+FFFD in it. Edited, the
    /// field answers with what was typed.
    @Test func aPromptsUntouchedDefaultIsAnsweredAsThePageWroteIt() {
        let card = ScriptDialogCard()
        let original = "co\u{AD}operate \u{202E}gol \u{2714}\u{FE0F}"
        let untouched = FakeDialog(.prompt, "Name?", defaultText: original)
        let edited = FakeDialog(.prompt, "Name?", defaultText: original)
        card.present(untouched, title: "Page")
        card.present(edited, title: "Page")
        let field = terminal_gtk_editable(card.entry)
        #expect(String(cString: gtk_editable_get_text(field)) == "co\u{FFFD}operate \u{FFFD}gol \u{2714}\u{FE0F}")
        card.answer(accepted: true)
        #expect(untouched.texts == [original])
        gtk_editable_set_text(field, "typed")
        card.answer(accepted: true)
        #expect(edited.texts == ["typed"])
        // Cancel answers no text, as before.
        let cancelled = FakeDialog(.prompt, "Name?", defaultText: original)
        card.present(cancelled, title: "Page")
        card.answer(accepted: false)
        #expect(cancelled.texts == [nil])
        #expect(ScriptDialogCard.answer(typed: "a", shown: nil, original: "b") == "a", "no default given: what was typed")
    }

    @Test func aMessageAndAPromptAreReadBoundedInBytes() {
        #expect(ScriptDialogCard.maximumTextBytes <= 8 * 1_024)
        let marks = "e" + String(repeating: "\u{0301}", count: 1_000_000)
        #expect(ScriptDialogCard.shown(UntrustedText.prefix(marks, maxBytes: ScriptDialogCard.maximumTextBytes)).utf8.count <= 8 * 1_024)
    }
}

/// Every setting that bears on what a page can reach, written and read back
/// (cursor-P 5, 8; codex-P 9). No web view is made, but a display is needed
/// all the same: `webkit_settings_new` asks GDK's default display about GL,
/// and with none (CI's run without a display) WebKit 2.50 crashes on it.
@Suite(.enabled(if: BrowserTestDisplay.isAvailable))
@MainActor
struct BrowserSettingsTests {
    @Test func theSettingsAreTheAppsNotWebKitsDefaults() {
        let settings = BrowserSurfaceFactory.makeSettings()
        defer { g_object_unref(UnsafeMutableRawPointer(settings)) }
        let off: [(String, (OpaquePointer) -> gboolean)] = [
            ("enable-webrtc", webkit_settings_get_enable_webrtc),
            ("enable-media-stream", webkit_settings_get_enable_media_stream),
            ("enable-mock-capture-devices", webkit_settings_get_enable_mock_capture_devices),
            ("javascript-can-access-clipboard", webkit_settings_get_javascript_can_access_clipboard),
            ("javascript-can-open-windows-automatically", webkit_settings_get_javascript_can_open_windows_automatically),
            ("allow-modal-dialogs", webkit_settings_get_allow_modal_dialogs),
            ("enable-developer-extras", webkit_settings_get_enable_developer_extras),
            ("enable-write-console-messages-to-stdout", webkit_settings_get_enable_write_console_messages_to_stdout),
            ("allow-file-access-from-file-urls", webkit_settings_get_allow_file_access_from_file_urls),
            ("allow-universal-access-from-file-urls", webkit_settings_get_allow_universal_access_from_file_urls),
            ("disable-web-security", webkit_settings_get_disable_web_security),
            ("allow-top-navigation-to-data-urls", webkit_settings_get_allow_top_navigation_to_data_urls),
            ("enable-fullscreen", webkit_settings_get_enable_fullscreen),
            ("enable-encrypted-media", webkit_settings_get_enable_encrypted_media),
            ("enable-caret-browsing", webkit_settings_get_enable_caret_browsing),
            ("enable-spatial-navigation", webkit_settings_get_enable_spatial_navigation),
        ]
        for (name, get) in off {
            #expect(get(settings) == 0, "\(name) is off")
        }
        let on: [(String, (OpaquePointer) -> gboolean)] = [
            ("media-playback-requires-user-gesture", webkit_settings_get_media_playback_requires_user_gesture),
            ("enable-javascript", webkit_settings_get_enable_javascript),
            ("enable-back-forward-navigation-gestures", webkit_settings_get_enable_back_forward_navigation_gestures),
            ("media-playback-allows-inline", webkit_settings_get_media_playback_allows_inline),
        ]
        for (name, get) in on {
            #expect(get(settings) != 0, "\(name) is on")
        }
        for (identifier, _) in BrowserSurfaceFactory.disabledFeatures {
            #expect(BrowserSurfaceFactory.isFeatureEnabled(identifier, in: settings) == false, "\(identifier) is off")
        }
        #expect(BrowserSurfaceFactory.isFeatureEnabled("NoSuchFeature", in: settings) == nil)
    }

    /// codex-P 2: every feature the settings name is one this WebKit lists.
    /// A misspelled or renamed identifier sets nothing, and the feature —
    /// a page's speculative DNS lookups and connections — stays on.
    @Test func everyFeatureNamedIsOneWebKitHas() {
        let known = Set(BrowserSurfaceFactory.featureIdentifiers)
        #expect(known.count > 50, "WebKit lists its features (\(known.count))")
        for (identifier, _) in BrowserSurfaceFactory.disabledFeatures {
            #expect(known.contains(identifier), "WebKit has no feature \(identifier)")
        }
    }
}
