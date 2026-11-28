//
//  ShellCheck+FocusRepairs.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellBrowser
import TerminalApp

/// `FocusRepairs` across two windows: a menu left open in one window
/// closes while the user is in the other; and on a popover not the app's,
/// a web page's context menu, whose closing leaves the keyboard in the page.
extension ShellCheck {
    /// The repair acts on every popover that closes, in whichever window,
    /// active or not. What it must not do is take the activation from the
    /// window in front: it only moves a window's own focus and toggles the
    /// popover's sensitivity, neither of which presents or raises a surface
    /// (`gtk_window_root_set_focus`, `gtk_widget_set_sensitive` in GTK 4.6).
    /// A menu closed in an inactive window was not seen to keep the keyboard
    /// even without the repair, so this step guards the activation and the
    /// return to that window, not the repair itself (`+Small` does that).
    func menuClosedInTheWindowBehind(_ shell: AppShell, first: AppWindow, second: AppWindow) async throws {
        let input = try unwrap(input, "the injector")
        let button = terminal_gtk_menu_button(first.window.menuButton)
        func menu() -> UnsafeMutablePointer<GtkWidget>? {
            descendants(of: first.window.menuButton, type: gtk_popover_menu_get_type()).first { gtk_widget_get_mapped($0) != 0 }
        }
        func keyboardInMenu() -> Bool {
            guard let focus = gtk_window_get_focus(first.window.window),
                  let popover = descendants(of: first.window.menuButton, type: gtk_popover_menu_get_type()).first
            else { return false }
            return focus == popover || gtk_widget_is_ancestor(focus, popover) != 0
        }

        // The user is in the second window when the first window's menu
        // opens and closes by calls, its keyboard inside the menu: an open
        // menu's grab takes the clicks and keys that would go to another
        // window, so on X the window behind is inactive only this way.
        try await focus(second, x: 890)
        gtk_menu_button_popup(button)
        try await until("the menu in the window behind") { menu() != nil }
        if !keyboardInMenu(), let popover = menu() { gtk_widget_child_focus(popover, GTK_DIR_TAB_FORWARD) }
        try await until("the keyboard inside the menu behind") { keyboardInMenu() }
        let openedInFront = gtk_window_is_active(second.window.window) != 0
        gtk_menu_button_popdown(button)
        try await until("the menu behind to close") { menu() == nil }
        await settle(0.5)
        expect(
            openedInFront && gtk_window_is_active(second.window.window) != 0
                && gtk_window_is_active(first.window.window) == 0 && shell.frontWindow === second,
            "a menu closing in the window behind leaves the window in front active (in front as it opened: \(openedInFront))"
        )
        expect(!keyboardInMenu(), "and takes the keyboard of the window behind out of the closed menu")

        // Back in the first window, its keys reach it at once.
        try await focus(first)
        input.tap(UInt(Character("p").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        func palette() -> UnsafeMutablePointer<GtkWindow>? {
            otherWindows().first { candidate in
                gtk_window_get_transient_for(candidate) == first.window.window
                    && !descendants(of: terminal_gtk_widget(UnsafeMutableRawPointer(candidate)), type: gtk_search_entry_get_type()).isEmpty
                    && terminal_object_is_a(UnsafeMutableRawPointer(candidate), gtk_dialog_get_type()) == 0
            }
        }
        try await until("the palette from Ctrl+Shift+P in the window whose menu closed behind") { palette() != nil }
        expect(true, "and back in that window, Ctrl+Shift+P opens the palette")
        let shown = try unwrap(palette(), "the palette")
        input.focus(try unwrap(xid(of: shown), "the palette's X window"))
        try await until("the palette to be active") { gtk_window_is_active(shown) != 0 }
        input.tap(Keysym.escape)
        try await until("the palette to close") { palette() == nil }
        try await focus(first)
    }

    /// The closed-popover repair runs for every popover in the process,
    /// WebKit's own context menu among them: closing the page's menu —
    /// by Escape, or by a click back in the page — must leave the keyboard
    /// in the page, never on nothing.
    func pageContextMenuKeepsTheKeyboard() async throws {
        let input = try unwrap(input, "the injector")
        let server = try CheckWebServer(pages: [
            "/keys.html": (
                "text/html; charset=utf-8",
                Data(("<!doctype html><title>Keys</title><body style=\"margin:0;height:100vh\"><script>"
                    + "addEventListener(\"keydown\", e => { document.title = \"key:\" + e.key; });</script>").utf8)
            ),
        ])
        defer { server.stop() }
        let project = try unwrap(workspace.selectedProject, "a project")
        let tabsBefore = project.tabs.count
        let browser = workspace.newBrowserTab(initialURL: "http://127.0.0.1:\(server.port)/keys.html", source: .addressField)
        try await until("the keys page", timeout: 15) { browser.title == "Keys" && !browser.isLoading }
        let surface = try unwrap(browser.surface as? BrowserSurface, "the browser's surface")
        let view = try unwrap(surface.webView, "the web view")
        try await placeAndFocusWindow()

        func press(_ button: UInt32, x: Int, y: Int) async throws {
            let center = try unwrap(rootCenter(of: view), "the web view on screen")
            input.move(
                toRootX: center.x - Int(gtk_widget_get_width(view)) / 2 + x,
                y: center.y - Int(gtk_widget_get_height(view)) / 2 + y
            )
            await settle(0.1)
            input.button(button, down: true)
            input.button(button, down: false)
            await settle(0.3)
        }
        func pageMenu() -> UnsafeMutablePointer<GtkWidget>? {
            descendants(of: view, type: gtk_popover_get_type()).first { gtk_widget_get_mapped($0) != 0 }
        }
        // The page answers a right-click from its web process, which may
        // still be busy with the last menu's close: asked again if need be.
        func openPageMenu(_ what: String) async throws {
            for _ in 0..<3 {
                try await press(3, x: 200, y: 200)
                if (try? await until(what, timeout: 2) { pageMenu() != nil }) != nil { return }
            }
            try await until(what) { pageMenu() != nil }
        }
        func keysReachThePage(_ key: Character, _ what: String) async throws {
            input.type(String(key))
            try await until("'\(key)' in the page") { browser.title == "key:\(key)" }
            expect(isFocus(inside: view), what)
        }

        try await press(1, x: 200, y: 200)
        try await until("the page to have the keyboard") { [self] in isFocus(inside: view) }
        try await keysReachThePage("a", "a click puts the keyboard in the page")

        try await openPageMenu("the page's context menu")
        captureScreen("page-context-menu")
        input.tap(Keysym.escape)
        try await until("the page's menu to close") { pageMenu() == nil }
        try await keysReachThePage("b", "after the page's context menu closes by Escape, keys reach the page")

        try await openPageMenu("the page's context menu again")
        try await press(1, x: 400, y: 300)
        try await until("the page's menu to close by the click") { pageMenu() == nil }
        try await keysReachThePage("c", "and after it closes by a click in the page")

        let browserTab = project.tabs.first { tab in
            tab.allContents.contains { content in
                if case .browser(let shown) = content { return shown === browser }
                return false
            }
        }
        if let browserTab { project.close(browserTab) }
        try await until("the keys page's tab to close") { project.tabs.count == tabsBefore }
    }
}
