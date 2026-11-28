//
//  BrowserFavicon.swift
//  TerminalLinux
//
//  `faviconImage(from:)` of terminal/BrowserView.swift at c8401e4: a page's
//  icon decoded once into a bounded thumbnail before anything keeps it.
//

import CGtk
import Foundation

/// The page icon the app keeps: a thumbnail of WebKit's, at most
/// `BrowserPolicy.faviconThumbnailSide` pixels each way, made only from an
/// icon `BrowserPolicy.acceptsFavicon` takes.
///
/// macOS decodes the icon's bytes itself with a byte cap and a 64-pixel
/// thumbnail. WebKitGTK fetches and decodes the icon in its own favicon
/// store and hands over a texture; the app cannot bound that decode, only
/// what it copies and keeps. It copies out at most
/// `BrowserPolicy.maximumFaviconBytes` of pixels, scales them down, and
/// holds its own small texture — never a reference on WebKit's — so a
/// page's picture-sized icon is neither drawn nor kept by the tab strip,
/// the pane header or the switcher.
///
/// Ownership: holds one reference on its texture, released with it.
nonisolated final class BrowserFavicon: @unchecked Sendable {
    /// The thumbnail, a `GdkTexture`.
    let texture: OpaquePointer

    private init(owning texture: OpaquePointer) {
        self.texture = texture
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(texture))
    }

    /// The thumbnail of `source`, a `GdkTexture` the caller keeps; nil for
    /// none, or for an icon too large to be one.
    static func thumbnail(of source: OpaquePointer?) -> BrowserFavicon? {
        guard let source else { return nil }
        let texture = source
        let width = gdk_texture_get_width(texture)
        let height = gdk_texture_get_height(texture)
        guard BrowserPolicy.acceptsFavicon(width: width, height: height) else { return nil }
        let size = BrowserPolicy.faviconThumbnailSize(width: width, height: height)
        if size == (width, height) {
            // Already icon-sized: WebKit's own, which costs nothing more.
            g_object_ref(UnsafeMutableRawPointer(source))
            return BrowserFavicon(owning: source)
        }
        let stride = Int(width) * 4
        var pixels = [UInt8](repeating: 0, count: stride * Int(height))
        pixels.withUnsafeMutableBufferPointer { gdk_texture_download(texture, $0.baseAddress, gsize(stride)) }
        let scaled = scale(pixels, width: Int(width), height: Int(height), to: (Int(size.width), Int(size.height)))
        let bytes = scaled.withUnsafeBufferPointer { g_bytes_new($0.baseAddress, gsize($0.count)) }
        let made = gdk_memory_texture_new(size.width, size.height, downloadFormat, bytes, gsize(size.width) * 4)
        g_bytes_unref(bytes)
        guard let made else { return nil }
        return BrowserFavicon(owning: made)
    }

    /// `gdk_texture_download`'s format, `GDK_MEMORY_DEFAULT` — Cairo's
    /// native-endian ARGB — which Swift does not import, being a macro.
    #if _endian(little)
    static let downloadFormat = GDK_MEMORY_B8G8R8A8_PREMULTIPLIED
    #else
    static let downloadFormat = GDK_MEMORY_A8R8G8B8_PREMULTIPLIED
    #endif

    /// `pixels`, premultiplied four-byte pixels `width` by `height`, scaled
    /// down to `size` by averaging each output pixel's box of inputs —
    /// right for premultiplied colour, and smooth enough for an icon.
    static func scale(_ pixels: [UInt8], width: Int, height: Int, to size: (Int, Int)) -> [UInt8] {
        let (outWidth, outHeight) = size
        var out = [UInt8](repeating: 0, count: outWidth * outHeight * 4)
        for y in 0..<outHeight {
            let top = y * height / outHeight
            let bottom = max(top + 1, (y + 1) * height / outHeight)
            for x in 0..<outWidth {
                let left = x * width / outWidth
                let right = max(left + 1, (x + 1) * width / outWidth)
                var sums = (0, 0, 0, 0)
                for row in top..<bottom {
                    var index = (row * width + left) * 4
                    for _ in left..<right {
                        sums.0 += Int(pixels[index])
                        sums.1 += Int(pixels[index + 1])
                        sums.2 += Int(pixels[index + 2])
                        sums.3 += Int(pixels[index + 3])
                        index += 4
                    }
                }
                let count = (bottom - top) * (right - left)
                let target = (y * outWidth + x) * 4
                out[target] = UInt8(sums.0 / count)
                out[target + 1] = UInt8(sums.1 / count)
                out[target + 2] = UInt8(sums.2 / count)
                out[target + 3] = UInt8(sums.3 / count)
            }
        }
        return out
    }
}
