//
//  FileTypeIconsTests.swift
//  TerminalLinux
//

import CGtk
import FileIconTable
import Foundation
import GtkInterop
import TestScratch
import Testing

@testable import FileIconsGtk

/// Decoding needs only gdk-pixbuf, so those tests run anywhere; the images
/// need GTK, so those run only where a display can be opened — locally, an
/// isolated Xvfb, never the desktop's:
/// `DISPLAY=:97 GDK_BACKEND=x11 GTK_A11Y=none swift test --filter FileIconsGtkTests`.
///
/// Serialized: some tests point the icons' directory elsewhere for a while.
@Suite(.serialized)
struct FileTypeIconsTests {
    /// The checkout's icons, as the app finds them.
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("terminal/MaterialFileIcons")

    // MARK: - Decoding

    @Test func theSVGLoaderIsInstalled() {
        // What the app checks before drawing any; CI installs it
        // (`librsvg2-common`), as every GNOME desktop has it.
        #expect(FileTypeIcons.hasSVGLoader())
        #expect(FileTypeIcons.directory?.resolvingSymlinksInPath().path == Self.directory.resolvingSymlinksInPath().path)
    }

    /// Every SVG the app ships decodes, at 1× and 2× of the sidebar's
    /// size, to a square of that many pixels that is not blank.
    @Test func everySVGDecodes() throws {
        let svgs = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path).filter { $0.hasSuffix(".svg") }
        // Which SVGs there are is `FileIconTableTests`' to check.
        #expect(svgs.count > 300)
        for variant in svgs.sorted() {
            let file = Self.directory.appendingPathComponent(variant).path
            for pixels: Int32 in [14, 28] {
                guard let pixbuf = FileTypeIcons.decodePixbuf(file, pixels: pixels, inside: Self.directory.path) else {
                    Issue.record("\(variant) does not decode at \(pixels) px")
                    continue
                }
                defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
                let width = gdk_pixbuf_get_width(pixbuf)
                let height = gdk_pixbuf_get_height(pixbuf)
                #expect(max(width, height) == pixels, "\(variant): \(width)×\(height) at \(pixels)")
                #expect(gdk_pixbuf_get_has_alpha(pixbuf) != 0, "\(variant)")
                #expect(Self.paintedPixels(pixbuf) > Int(pixels), "\(variant) at \(pixels) px is blank")
            }
        }
    }

    @Test func aMissingOrBrokenFileDoesNotDecode() throws {
        let scratch = try Self.scratchDirectory()
        let broken = scratch.appendingPathComponent("broken.svg")
        try Data("<svg this is not".utf8).write(to: broken)
        #expect(FileTypeIcons.decodePixbuf(broken.path, pixels: 16, inside: scratch.path) == nil)
        #expect(FileTypeIcons.decodePixbuf(scratch.appendingPathComponent("none.svg").path, pixels: 16, inside: scratch.path) == nil)
    }

    /// Only a regular file of modest size inside the icons' directory, once
    /// every link is resolved, is read: an install the user can write to is
    /// not a way to hand librsvg any file on the machine, or to hang the
    /// decoder on a FIFO.
    @Test func onlyAModestRegularFileInsideTheDirectoryIsRead() throws {
        let scratch = try Self.scratchDirectory()
        let icons = scratch.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: false)
        let source = Self.directory.appendingPathComponent("material-file-icon-file.svg")
        let real = icons.appendingPathComponent("material-file-icon-file.svg")
        try FileManager.default.copyItem(at: source, to: real)
        let outside = scratch.appendingPathComponent("outside.svg")
        try FileManager.default.copyItem(at: source, to: outside)
        func path(_ name: String) -> String { icons.appendingPathComponent(name).path }
        try FileManager.default.createSymbolicLink(atPath: path("inside-link.svg"), withDestinationPath: real.path)
        try FileManager.default.createSymbolicLink(atPath: path("outside-link.svg"), withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(atPath: path("dotdot.svg"), withDestinationPath: "../outside.svg")
        try FileManager.default.createDirectory(atPath: path("folder.svg"), withIntermediateDirectories: false)
        #expect(mkfifo(path("fifo.svg"), 0o600) == 0)
        try Data(repeating: 0x20, count: FileTypeIcons.iconByteLimit + 1).write(to: URL(fileURLWithPath: path("huge.svg")))
        try Data(repeating: 0x20, count: FileTypeIcons.iconByteLimit).write(to: URL(fileURLWithPath: path("limit.svg")))

        let expected = try Data(contentsOf: source)
        #expect(FileTypeIcons.iconBytes(real.path, inside: icons.path) == expected)
        #expect(FileTypeIcons.iconBytes(path("inside-link.svg"), inside: icons.path) == expected)
        #expect(FileTypeIcons.iconBytes(path("limit.svg"), inside: icons.path)?.count == FileTypeIcons.iconByteLimit)
        for refused in ["outside-link.svg", "dotdot.svg", "folder.svg", "fifo.svg", "huge.svg", "missing.svg"] {
            #expect(FileTypeIcons.iconBytes(path(refused), inside: icons.path) == nil, "\(refused)")
            #expect(FileTypeIcons.decodePixbuf(path(refused), pixels: 16, inside: icons.path) == nil, "\(refused)")
        }
        // A directory whose name merely starts with the icons' is outside it.
        let sibling = scratch.appendingPathComponent("icons-other")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: source, to: sibling.appendingPathComponent("a.svg"))
        #expect(FileTypeIcons.iconBytes(sibling.appendingPathComponent("a.svg").path, inside: icons.path) == nil)
        // And the icons' directory may itself be reached through a link.
        let linkedDirectory = scratch.appendingPathComponent("linked-icons")
        try FileManager.default.createSymbolicLink(atPath: linkedDirectory.path, withDestinationPath: icons.path)
        #expect(FileTypeIcons.iconBytes(linkedDirectory.appendingPathComponent("material-file-icon-file.svg").path,
                                        inside: linkedDirectory.path) == expected)
        let decoded = try #require(FileTypeIcons.decodePixbuf(real.path, pixels: 16, inside: icons.path))
        #expect(gdk_pixbuf_get_width(decoded) == 16)
        g_object_unref(UnsafeMutableRawPointer(decoded))
    }

    /// A drawing replaced by a link out of the directory is drawn as the
    /// plain page, as a broken one is.
    @Test func aDrawingLinkedOutOfTheDirectoryFallsBackToTheDefault() throws {
        let scratch = try Self.scratchDirectory()
        let outside = scratch.appendingPathComponent("elsewhere.svg")
        try FileManager.default.copyItem(at: Self.directory.appendingPathComponent("material-file-icon-rust.svg"), to: outside)
        let icons = scratch.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: icons.appendingPathComponent("material-file-icon-swift.svg").path, withDestinationPath: outside.path
        )
        try FileManager.default.copyItem(
            at: Self.directory.appendingPathComponent("material-file-icon-file.svg"),
            to: icons.appendingPathComponent("material-file-icon-file.svg")
        )
        let original = FileTypeIcons.directory
        FileTypeIcons.directory = icons
        defer { FileTypeIcons.directory = original }
        let swift = FileTypeIcons.Key(variant: "swift", size: 27, scale: 1)
        let fallback = try #require(FileTypeIcons.textureNow(for: swift))
        #expect(fallback == FileTypeIcons.textureNow(for: FileTypeIcons.Key(variant: "file", size: 27, scale: 1)))
        #expect(!FileTypeIcons.isUndrawable(swift))
    }

    /// A directory with neither the drawing nor the default: nothing can be
    /// drawn for it, and the cache says so, once each.
    @Test func aDirectoryWithoutTheDrawingOrTheDefaultIsUndrawable() throws {
        let scratch = try Self.scratchDirectory()
        let original = FileTypeIcons.directory
        FileTypeIcons.directory = scratch
        defer { FileTypeIcons.directory = original }
        let key = FileTypeIcons.Key(variant: "go", size: 29, scale: 1)
        #expect(!FileTypeIcons.isUndrawable(key))
        #expect(FileTypeIcons.textureNow(for: key) == nil)
        #expect(FileTypeIcons.isUndrawable(key))
        #expect(FileTypeIcons.texture(for: key) == nil)
    }

    /// One line, said once, when there is nothing to draw with.
    @Test func whyIconsCannotBeDrawn() {
        #expect(FileTypeIcons.unavailableReason(directory: Self.directory, hasSVGLoader: true) == nil)
        let noLoader = FileTypeIcons.unavailableReason(directory: Self.directory, hasSVGLoader: false)
        #expect(noLoader?.contains("SVG loader") == true)
        #expect(noLoader?.contains("symbolic icons instead") == true)
        #expect(FileTypeIcons.unavailableReason(directory: nil, hasSVGLoader: true)?.contains("MaterialFileIcons") == true)
    }

    @Test func aKeyIsTheDrawingAtItsDevicePixels() {
        let key = FileTypeIcons.Key(variant: "swift", size: 14, scale: 2)
        #expect(key.pixels == 28)
        // A scale GTK has not reported yet is 1, never 0.
        #expect(FileTypeIcons.Key(variant: "swift", size: 14, scale: 0).pixels == 14)
        #expect(key != FileTypeIcons.Key(variant: "swift", size: 14, scale: 1))
        #expect(key != FileTypeIcons.Key(variant: "swift_light", size: 14, scale: 2))
    }

    // MARK: - The cache

    @Test func aTextureIsDecodedOnceAndKept() throws {
        let key = FileTypeIcons.Key(variant: "rust", size: 19, scale: 1)
        let first = try #require(FileTypeIcons.textureNow(for: key))
        #expect(gdk_texture_get_width(first) == 19)
        #expect(FileTypeIcons.textureNow(for: key) == first)
        #expect(FileTypeIcons.texture(for: key) == first)
        let twice = try #require(FileTypeIcons.textureNow(for: FileTypeIcons.Key(variant: "rust", size: 19, scale: 2)))
        #expect(twice != first)
        #expect(gdk_texture_get_width(twice) == 38)
    }

    /// However many names come through, the cache holds at most one
    /// texture per drawing and size: names are untrusted, drawings are not.
    @Test func untrustedNamesDoNotGrowTheCache() throws {
        _ = FileTypeIcons.textureNow(for: FileTypeIcons.key(forPath: "seed.qqq", size: 21, scale: 1))
        let before = FileTypeIcons.cachedCount
        for index in 0..<2000 {
            let key = FileTypeIcons.key(forPath: "random-\(index).ext\(index)", size: 21, scale: 1)
            #expect(key.variant == "file")
            _ = FileTypeIcons.textureNow(for: key)
        }
        #expect(FileTypeIcons.cachedCount == before)
    }

    /// A drawing that will not decode is drawn as the plain page, and not
    /// tried again.
    @Test func aBrokenDrawingFallsBackToTheDefault() throws {
        let scratch = try Self.scratchDirectory()
        try Data("<svg broken".utf8).write(to: scratch.appendingPathComponent("material-file-icon-swift.svg"))
        try FileManager.default.copyItem(
            at: Self.directory.appendingPathComponent("material-file-icon-file.svg"),
            to: scratch.appendingPathComponent("material-file-icon-file.svg")
        )
        let original = FileTypeIcons.directory
        FileTypeIcons.directory = scratch
        defer { FileTypeIcons.directory = original }
        // A size no other test uses, so nothing is cached for it yet.
        let swift = FileTypeIcons.Key(variant: "swift", size: 23, scale: 1)
        let fallback = try #require(FileTypeIcons.textureNow(for: swift))
        #expect(fallback == FileTypeIcons.textureNow(for: FileTypeIcons.Key(variant: "file", size: 23, scale: 1)))
        #expect(FileTypeIcons.texture(for: swift) == fallback)
    }

    // MARK: - Helpers

    /// Pixels with any opacity at all.
    static func paintedPixels(_ pixbuf: OpaquePointer) -> Int {
        let width = Int(gdk_pixbuf_get_width(pixbuf))
        let height = Int(gdk_pixbuf_get_height(pixbuf))
        let stride = Int(gdk_pixbuf_get_rowstride(pixbuf))
        let channels = Int(gdk_pixbuf_get_n_channels(pixbuf))
        guard channels == 4, let pixels = gdk_pixbuf_read_pixels(pixbuf) else { return 0 }
        var painted = 0
        for y in 0..<height {
            for x in 0..<width where pixels[y * stride + x * channels + 3] > 0 { painted += 1 }
        }
        return painted
    }

    /// A new, empty directory of this run's — beside a `ScratchDirectory`'s
    /// marker — left in place afterwards.
    static func scratchDirectory() throws -> URL {
        let directory = ScratchDirectory.make(prefix: "file-icons-tests").appendingPathComponent("icons", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
