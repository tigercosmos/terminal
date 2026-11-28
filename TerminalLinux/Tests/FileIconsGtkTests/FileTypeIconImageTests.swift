//
//  FileTypeIconImageTests.swift
//  TerminalLinux
//

import CGtk
import FileIconTable
import Foundation
import GtkInterop
import GtkTestSupport
import Testing

@testable import FileIconsGtk

/// Whether GTK could open a display for this test process, with libadwaita
/// on it for the appearance. CI has none, so these are skipped there.
enum TestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.open(adwaita: true)

    static func check() -> Bool { isAvailable }
}

/// The image every piece shows an icon in. Nothing is presented: images are
/// made, measured and filled, and the main loop is run by hand.
@Suite(.serialized, .enabled("a display can be opened") { TestDisplay.check() })
struct FileTypeIconImageTests {
    /// The texture arrives from the decoder after `show` returns; until
    /// then the image is blank at the icon's size, so nothing moves when it
    /// lands.
    @Test func theIconArrivesWithoutMovingAnything() async throws {
        let image = owned(gtk_image_new()!)
        defer { g_object_unref(UnsafeMutableRawPointer(image)) }
        // A size nothing else here asks for, so the decode is a real one.
        #expect(FileTypeIconImage.show(path: "/repo/Sources/main.go", size: 17, in: image))
        let before = measuredSize(image)
        #expect(await waitUntil(seconds: 5) { gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_PAINTABLE }, "timed out")
        let paintable = try #require(gtk_image_get_paintable(terminal_gtk_image(image)))
        let expected = FileTypeIcons.texture(for: FileTypeIcons.Key(variant: "go", size: 17, scale: 1))
        #expect(paintable == expected)
        #expect(before.width == 17 && before.height == 17)
        #expect(measuredSize(image) == before)
    }

    /// Rebinding a recycled row to the same file changes nothing; to
    /// another file, the icon follows.
    @Test func aRecycledImageFollowsItsFile() async throws {
        let image = owned(gtk_image_new()!)
        defer { g_object_unref(UnsafeMutableRawPointer(image)) }
        FileTypeIconImage.show(path: "README.md", size: 14, in: image)
        #expect(await waitUntil(seconds: 5) { gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_PAINTABLE }, "timed out")
        let readme = gtk_image_get_paintable(terminal_gtk_image(image))
        FileTypeIconImage.show(path: "README.md", size: 14, in: image)
        #expect(gtk_image_get_paintable(terminal_gtk_image(image)) == readme)
        FileTypeIconImage.show(path: "Package.swift", size: 14, in: image)
        #expect(await waitUntil(seconds: 5) { gtk_image_get_paintable(terminal_gtk_image(image)).map { $0 != readme } == true }, "timed out")
        #expect(gtk_image_get_paintable(terminal_gtk_image(image))
            == FileTypeIcons.texture(for: FileTypeIcons.Key(variant: "swift", size: 14, scale: 1)))
    }

    /// An image its owner has since set to something else — a folder, a
    /// lock — is left alone when a late texture lands or the appearance
    /// changes.
    @Test func anImageGivenAnotherIconIsLeftAlone() async throws {
        let image = owned(gtk_image_new()!)
        defer { g_object_unref(UnsafeMutableRawPointer(image)) }
        // Still decoding when the row is rebound to a folder.
        FileTypeIconImage.show(path: "notes.kt", size: 15, in: image)
        gtk_image_set_from_icon_name(terminal_gtk_image(image), "folder-symbolic")
        #expect(await waitUntil(seconds: 5) { FileTypeIcons.texture(for: FileTypeIcons.Key(variant: "kotlin", size: 15, scale: 1)) != nil }, "timed out")
        drainMainLoop()
        #expect(gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_ICON_NAME)
        withAppearance(light: true) {
            #expect(gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_ICON_NAME)
        }
    }

    /// An icons directory missing both the drawing and the default leaves
    /// the image with the theme's symbolic icon, not the blank it waited
    /// behind — and showing the same file again keeps it.
    @Test func anUndrawableIconShowsTheSymbolicOne() async throws {
        let scratch = try FileTypeIconsTests.scratchDirectory()
        let image = owned(gtk_image_new()!)
        defer { g_object_unref(UnsafeMutableRawPointer(image)) }
        // The empty directory only for as long as no other suite can run
        // (no `await` in between): the default fails here and now, and the
        // drawing's decode starts with its path, failing on its own thread.
        // A size nothing else asks for, so both decodes are real ones.
        let original = FileTypeIcons.directory
        FileTypeIcons.directory = scratch
        #expect(FileTypeIcons.textureNow(for: FileTypeIcons.Key(variant: "file", size: 31, scale: 1)) == nil)
        #expect(FileTypeIconImage.show(path: "/repo/notes.md", size: 31, in: image))
        FileTypeIcons.directory = original
        #expect(gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_EMPTY)
        #expect(await waitUntil(seconds: 5) { gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_GICON }, "timed out")
        let icon = gtk_image_get_gicon(terminal_gtk_image(image))
        #expect(icon != nil)
        FileTypeIconImage.show(path: "/repo/notes.md", size: 31, in: image)
        #expect(gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_GICON)
        #expect(gtk_image_get_gicon(terminal_gtk_image(image)) == icon)
        #expect(gtk_image_get_pixel_size(terminal_gtk_image(image)) == 31)
    }

    /// The few icons with a light drawing switch with the appearance; the
    /// rest keep the one texture they have.
    @Test func lightVariantsFollowTheAppearance() throws {
        let next = owned(gtk_image_new()!)
        let swift = owned(gtk_image_new()!)
        defer {
            g_object_unref(UnsafeMutableRawPointer(next))
            g_object_unref(UnsafeMutableRawPointer(swift))
        }
        // Decoded beforehand, so both appearances fill at once.
        for variant in ["next", "next_light", "swift"] {
            _ = FileTypeIcons.textureNow(for: FileTypeIcons.Key(variant: variant, size: 16, scale: 1))
        }
        var shown: [Bool: (next: OpaquePointer?, swift: OpaquePointer?)] = [:]
        for light in [false, true] {
            withAppearance(light: light) {
                FileTypeIconImage.show(path: "next.config.js", size: 16, in: next)
                FileTypeIconImage.show(path: "App.swift", size: 16, in: swift)
                shown[light] = (gtk_image_get_paintable(terminal_gtk_image(next)), gtk_image_get_paintable(terminal_gtk_image(swift)))
            }
        }
        let key = { (variant: String) in FileTypeIcons.texture(for: FileTypeIcons.Key(variant: variant, size: 16, scale: 1)) }
        #expect(shown[false]?.next == key("next"))
        #expect(shown[true]?.next == key("next_light"))
        #expect(shown[false]?.swift == key("swift") && shown[true]?.swift == key("swift"))

        // Without showing again: the change alone redraws it.
        withAppearance(light: false) {
            #expect(gtk_image_get_paintable(terminal_gtk_image(next)) == key("next"))
        }
    }

    /// A tab's icon is a GIcon drawn by the tab bar, not an image of the
    /// app's: its owner hears of the change and sets it again.
    @Test func ownersHearOfAnAppearanceChange() {
        final class Owner {}
        var owner: Owner? = Owner()
        var heard = 0
        FileTypeIconImage.whenAppearanceChanges(owner!) { heard += 1 }
        // Dark, then light: a change whichever the scheme was.
        withAppearance(light: false) { withAppearance(light: true) {} }
        #expect(heard >= 1)
        let afterOne = heard
        owner = nil
        withAppearance(light: false) { withAppearance(light: true) {} }
        #expect(heard == afterOne)
    }

    // MARK: - Helpers

    private func owned(_ widget: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget> {
        g_object_ref_sink(widget)
        return widget
    }

    private func measuredSize(_ widget: UnsafeMutablePointer<GtkWidget>) -> (width: Int32, height: Int32) {
        var width: Int32 = 0
        var height: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(widget, GTK_ORIENTATION_HORIZONTAL, -1, &width, &natural, nil, nil)
        gtk_widget_measure(widget, GTK_ORIENTATION_VERTICAL, -1, &height, &natural, nil, nil)
        return (width, height)
    }

    /// `body` with libadwaita forced light or dark, then the scheme it had.
    /// No `await` inside, so no other suite sees the forced scheme.
    private func withAppearance(light: Bool, _ body: () -> Void) {
        let manager = adw_style_manager_get_default()
        let original = adw_style_manager_get_color_scheme(manager)
        adw_style_manager_set_color_scheme(manager, light ? ADW_COLOR_SCHEME_FORCE_LIGHT : ADW_COLOR_SCHEME_FORCE_DARK)
        drainMainLoop()
        body()
        adw_style_manager_set_color_scheme(manager, original)
        drainMainLoop()
    }
}
