//
//  FilesInputTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import PanelFiles

/// The panel under real input: clicks, double-clicks, keys, a right-click
/// and a drag, injected with XTest into an isolated X server and read by GTK
/// as a hand on a mouse would be. Opt-in, like the screenshots, since it
/// presents a window and sends events: run with
/// `PANEL_FILES_INPUT_DISPLAY=:87` naming the Xvfb the test already runs on,
/// `DISPLAY=:87 GDK_BACKEND=x11 PANEL_FILES_INPUT_DISPLAY=:87 swift test --filter FilesPanelTests`.
/// It refuses `:0`, any display but the one `DISPLAY` names, and any name
/// that is not a local `:N`.
extension FilesPanelTests {
    @Suite(.enabled("PANEL_FILES_INPUT_DISPLAY names this test's isolated display") {
        await InputDisplay.name != nil && TestDisplay.check()
    })
    struct RealInput {
        @Test func clicksKeysMenusAndDrag() async throws {
            let display = try #require(InputDisplay.name)
            let input = try #require(XTestInput(display: display))
            let root = try TestSandbox.directory("input")
            try makeTree(at: root, ["a/a1.txt", "b/b1.txt", "f.txt"])

            let (workspace, _) = makeWorkspace()
            let services = PanelServices(workspace: workspace)
            let panel = FilesPanel(services: services)
            final class Record {
                var opened: [String] = []
                var copied: [String] = []
                var dropped: [String] = []
            }
            let record = Record()
            services.openFileHandler = { file, _ in record.opened.append(file.path) }
            services.confirmHandler = { _ in false }
            panel.copyText = { record.copied.append($0) }

            // A drop zone beside the panel that takes files, as a terminal's does.
            let zone = Widgets.label("drop here", xalign: 0.5)
            gtk_widget_set_size_request(zone, 200, -1)
            let target = gtk_drop_target_new(terminal_type_file_list(), GDK_ACTION_COPY)!
            GObjectSignal.onDrop(UnsafeMutableRawPointer(target)) { value, _, _ in
                guard let paths = terminal_value_dup_file_paths(value, nil) else { return false }
                defer { g_strfreev(paths) }
                var index = 0
                while let path = paths[index] {
                    record.dropped.append(String(cString: path))
                    index += 1
                }
                return true
            }
            gtk_widget_add_controller(zone, terminal_gtk_event_controller(UnsafeMutableRawPointer(target)))
            gtk_widget_set_size_request(panel.widget, 280, -1)
            let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [zone, panel.widget])
            let window = gtk_window_new()!
            gtk_window_set_default_size(terminal_gtk_window(window), 480, 400)
            gtk_window_set_child(terminal_gtk_window(window), content)
            gtk_window_present(terminal_gtk_window(window))
            defer { gtk_window_destroy(terminal_gtk_window(window)) }
            panel.follow(PanelLocation(root: .local(root), source: .shell, shellDirectory: root, projectID: UUID(), sessionID: UUID()))
            panel.setActive(true)
            await spin(500)
            if let surface = gtk_native_get_surface(OpaquePointer(window)), terminal_gdk_surface_is_x11(surface) != 0 {
                input.focus(window: gdk_x11_surface_get_xid(surface))
            }
            await spin(200)

            func center(_ path: String) -> (x: Int, y: Int)? {
                guard let row = panel.row(forPath: path) else { return nil }
                var x = 0.0
                var y = 0.0
                guard gtk_widget_translate_coordinates(
                    row.root, window, Double(gtk_widget_get_width(row.root)) / 2, Double(gtk_widget_get_height(row.root)) / 2, &x, &y
                ) != 0 else { return nil }
                return (Int(x), Int(y))
            }
            func click(_ path: String, button: UInt32 = 1, count: Int = 1) async throws {
                guard let point = center(path) else { throw MissingRow(path: path) }
                input.move(to: point)
                await spin(80)
                for _ in 0..<count {
                    input.button(button, down: true)
                    await spin(30)
                    input.button(button, down: false)
                    await spin(30)
                }
                await spin(300)
            }
            func press(_ keysym: UInt, holding modifiers: [UInt] = []) async {
                input.tap(keysym, holding: modifiers)
                await spin(250)
            }
            func outline() -> [String] {
                panel.store.elements.map { "\($0.item.depth)|\($0.item.name)" }
            }

            // A click opens a folder.
            try await click(root + "/a")
            #expect(outline() == ["0|a", "1|a1.txt", "0|b", "0|f.txt"])
            // A double-click on a folder toggles it once, not twice.
            try await click(root + "/b", count: 2)
            #expect(outline() == ["0|a", "1|a1.txt", "0|b", "1|b1.txt", "0|f.txt"])
            // A single click on a file opens nothing; a double-click does.
            try await click(root + "/f.txt")
            #expect(record.opened.isEmpty)
            #expect(panel.focusedRow()?.entry?.path == root + "/f.txt")
            try await click(root + "/f.txt", count: 2)
            #expect(record.opened == [root + "/f.txt"])

            // The keyboard: Ctrl+C copies the focused row's path; Up moves;
            // Left closes the folder, Right opens it again.
            await press(XTestInput.Keysym.c, holding: [XTestInput.Keysym.controlL])
            #expect(record.copied == [root + "/f.txt"])
            await press(XTestInput.Keysym.up)
            await press(XTestInput.Keysym.up)
            #expect(panel.focusedRow()?.entry?.path == root + "/b")
            await press(XTestInput.Keysym.left)
            #expect(outline() == ["0|a", "1|a1.txt", "0|b", "0|f.txt"])
            await press(XTestInput.Keysym.right)
            #expect(outline() == ["0|a", "1|a1.txt", "0|b", "1|b1.txt", "0|f.txt"])
            // Return on a folder closes it.
            await press(XTestInput.Keysym.returnKey)
            #expect(outline() == ["0|a", "1|a1.txt", "0|b", "0|f.txt"])

            // F2 renames in place; Escape leaves the name alone.
            await press(XTestInput.Keysym.f2)
            let renaming = try #require(panel.row(forPath: root + "/b"))
            #expect(renaming.isShowingField)
            #expect(gtk_widget_has_focus(renaming.field) != 0 || gtk_widget_is_focus(renaming.field) != 0
                || gtk_widget_get_focus_child(renaming.field) != nil)
            await press(XTestInput.Keysym.escape)
            #expect(!renaming.isShowingField)
            #expect(FileManager.default.fileExists(atPath: root + "/b"))

            // Shift+F10 opens the focused row's menu; Escape closes it.
            await press(XTestInput.Keysym.f10, holding: [XTestInput.Keysym.shiftL])
            #expect(panel.menuTarget?.path == root + "/b")
            await press(XTestInput.Keysym.escape)
            await spin(200)
            #expect(panel.menuTarget == nil)

            // A right-click opens the row's menu.
            try await click(root + "/f.txt", button: 3)
            #expect(panel.menuTarget?.path == root + "/f.txt")
            await press(XTestInput.Keysym.escape)
            await spin(200)
            // Below the rows: the root's own menu.
            var emptyX = 0.0
            var emptyY = 0.0
            #expect(gtk_widget_translate_coordinates(
                panel.list, window, 100, Double(gtk_widget_get_height(panel.list)) - 20, &emptyX, &emptyY
            ) != 0)
            input.move(to: (Int(emptyX), Int(emptyY)))
            await spin(80)
            input.button(3, down: true)
            await spin(30)
            input.button(3, down: false)
            await spin(300)
            #expect(panel.menuTarget?.path == root)
            await press(XTestInput.Keysym.escape)
            await spin(200)

            // Drag the file onto the drop zone: it arrives as a file list.
            let start = try #require(center(root + "/f.txt"))
            var zoneX = 0.0
            var zoneY = 0.0
            #expect(gtk_widget_translate_coordinates(zone, window, 100, 100, &zoneX, &zoneY) != 0)
            input.move(to: start)
            await spin(100)
            input.button(1, down: true)
            await spin(100)
            for step in 1...12 {
                let t = Double(step) / 12
                input.move(to: (Int(Double(start.x) + (zoneX - Double(start.x)) * t), Int(Double(start.y) + (zoneY - Double(start.y)) * t)))
                await spin(60)
            }
            await spin(300)
            input.button(1, down: false)
            await spin(800)
            #expect(record.dropped == [root + "/f.txt"])
        }
    }
}

struct MissingRow: Error {
    let path: String
}

/// The display input may be sent to: the one `PANEL_FILES_INPUT_DISPLAY`
/// names, only when it is the display this process runs on and one of this
/// user's own Xvfb or Xephyr servers (`GtkTestDisplay.privateDisplayRefusal`).
enum InputDisplay {
    static var name: String? {
        let environment = ProcessInfo.processInfo.environment
        guard let name = environment["PANEL_FILES_INPUT_DISPLAY"], name == environment["DISPLAY"],
              GtkTestDisplay.privateDisplayRefusal(name) == nil
        else { return nil }
        return name
    }
}

// The input itself is `XTestInput`, in `Tests/GtkTestSupport`.
