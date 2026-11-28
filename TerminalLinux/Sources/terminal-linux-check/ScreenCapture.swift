//
//  ScreenCapture.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation

/// Screenshots of a rectangle of the nested X server's root window, for the
/// shell check's reviewer: what the server shows, the GL terminals
/// included, as `XGetImage` reads it back.
///
/// Only ever from the nested server the check was pointed at — the same
/// guard as `NestedInput` (`NestedDisplay.validate`) — so the desktop is
/// never read. Xlib is loaded with `dlopen` for the reason `NestedInput` gives.
final class ScreenCapture {
    private let display: OpaquePointer
    private let x: XImageLibrary

    init(displayName: String, expected: String) throws {
        try NestedDisplay.validate(displayName, expected: expected)
        let library = try XImageLibrary()
        guard let display = displayName.withCString({ library.openDisplay($0) }) else {
            throw CheckFailure("could not open display \(displayName)")
        }
        self.display = display
        x = library
    }

    deinit {
        _ = x.closeDisplay(display)
    }

    /// Writes the root window's `x, y, width, height` rectangle to `path` as
    /// a PNG. False when the server or the file refused.
    func capture(x left: Int, y top: Int, width: Int, height: Int, to path: String) -> Bool {
        guard width > 0, height > 0 else { return false }
        _ = x.sync(display, 0)
        let root = x.defaultRootWindow(display)
        // AllPlanes, ZPixmap.
        guard let image = x.getImage(display, root, Int32(left), Int32(top), UInt32(width), UInt32(height), ~0, 2)
        else { return false }
        defer {
            // `XDestroyImage` is a macro over the image's own destroy hook,
            // the second function of its `funcs` (offset 96 on LP64).
            let destroy = image.load(fromByteOffset: 96, as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?.self)
            _ = destroy?(image)
        }
        // `XImage` on LP64: data at 16, bytes_per_line at 44, bits_per_pixel
        // at 48.
        guard let data = image.load(fromByteOffset: 16, as: UnsafeMutablePointer<UInt8>?.self) else { return false }
        let stride = Int(image.load(fromByteOffset: 44, as: Int32.self))
        let bitsPerPixel = image.load(fromByteOffset: 48, as: Int32.self)
        guard bitsPerPixel == 32 else { return false }
        // BGRX in memory on a little-endian server; the pad byte is not
        // alpha, so it is made opaque.
        var pixels = [UInt8](repeating: 0, count: width * 4 * height)
        for row in 0..<height {
            for column in 0..<width {
                let source = row * stride + column * 4
                let target = (row * width + column) * 4
                pixels[target] = data[source]
                pixels[target + 1] = data[source + 1]
                pixels[target + 2] = data[source + 2]
                pixels[target + 3] = 255
            }
        }
        let bytes = pixels.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        guard let texture = gdk_memory_texture_new(
            Int32(width), Int32(height), GDK_MEMORY_B8G8R8A8, bytes, gsize(width * 4)
        ) else { return false }
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) }
        return gdk_texture_save_to_png(texture, path) != 0
    }

    /// The colour the server shows at a point of the root window, for steps
    /// that check what an overlay drew. Nil when the server refused.
    func pixel(x left: Int, y top: Int) -> (red: Int, green: Int, blue: Int)? {
        _ = x.sync(display, 0)
        let root = x.defaultRootWindow(display)
        guard let image = x.getImage(display, root, Int32(left), Int32(top), 1, 1, ~0, 2) else { return nil }
        defer {
            let destroy = image.load(fromByteOffset: 96, as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?.self)
            _ = destroy?(image)
        }
        guard let data = image.load(fromByteOffset: 16, as: UnsafeMutablePointer<UInt8>?.self),
              image.load(fromByteOffset: 48, as: Int32.self) == 32
        else { return nil }
        // BGRX, as in `capture`.
        return (Int(data[2]), Int(data[1]), Int(data[0]))
    }
}

/// The Xlib entry points the capture uses, resolved once.
private struct XImageLibrary {
    typealias OpenDisplay = @convention(c) (UnsafePointer<CChar>?) -> OpaquePointer?
    typealias CloseDisplay = @convention(c) (OpaquePointer?) -> Int32
    typealias Sync = @convention(c) (OpaquePointer?, Int32) -> Int32
    typealias DefaultRootWindow = @convention(c) (OpaquePointer?) -> UInt
    typealias GetImage = @convention(c) (
        OpaquePointer?, UInt, Int32, Int32, UInt32, UInt32, UInt, Int32
    ) -> UnsafeMutableRawPointer?

    let openDisplay: OpenDisplay
    let closeDisplay: CloseDisplay
    let sync: Sync
    let defaultRootWindow: DefaultRootWindow
    let getImage: GetImage

    init() throws {
        guard let xlib = dlopen("libX11.so.6", RTLD_NOW) else {
            throw CheckFailure("could not load libX11.so.6")
        }
        func symbol<Function>(_ name: String, as _: Function.Type) throws -> Function {
            guard let address = dlsym(xlib, name) else { throw CheckFailure("missing \(name)") }
            return unsafeBitCast(address, to: Function.self)
        }
        openDisplay = try symbol("XOpenDisplay", as: OpenDisplay.self)
        closeDisplay = try symbol("XCloseDisplay", as: CloseDisplay.self)
        sync = try symbol("XSync", as: Sync.self)
        defaultRootWindow = try symbol("XDefaultRootWindow", as: DefaultRootWindow.self)
        getImage = try symbol("XGetImage", as: GetImage.self)
    }
}
