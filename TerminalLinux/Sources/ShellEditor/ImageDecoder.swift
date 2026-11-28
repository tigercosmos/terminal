//
//  ImageDecoder.swift
//  TerminalLinux
//
//  New on Linux: macOS hands an image file's bytes to `NSImage` whole.
//

import CGtk
import Foundation

/// Decodes an image file's bytes for a file pane, refusing one whose pixels
/// would not fit the budget before any of them are allocated.
///
/// `FileDocument.maxImageBytes` caps the compressed bytes, but a small file
/// can declare enormous dimensions: a 100 KB PNG of 60,000 × 60,000 pixels
/// asks for 14 GB once decoded. GdkPixbuf's loaders report the declared size
/// (`size-prepared`) before they allocate; a size over the budget is set to
/// 0 × 0 there, which every loader takes as "stop" (GdkPixbuf's
/// `GdkPixbufModuleSizeFunc` contract), and the image is refused.
///
/// Threading: any thread — a loader is a plain GObject used by one thread
/// at a time; the pane decodes off the main actor and makes the texture on
/// it.
nonisolated enum ImageDecoder {
    /// 64 Mi pixels: a 256 MiB RGBA image, larger than any camera's photo
    /// (a 61-megapixel full frame is 9504 × 6336).
    static let maxPixels = 1 << 26

    enum Outcome: @unchecked Sendable {
        case image(Pixbuf)
        /// The image declares more pixels than `maxPixels`.
        case tooLarge
        /// No loader knows the format, or the bytes are damaged.
        case undecodable
    }

    /// One reference on a decoded `GdkPixbuf`, given back when it goes.
    final class Pixbuf: @unchecked Sendable {
        let pixbuf: OpaquePointer

        init(adopting pixbuf: OpaquePointer) {
            self.pixbuf = pixbuf
        }

        deinit {
            g_object_unref(UnsafeMutableRawPointer(pixbuf))
        }
    }

    static func decode(_ data: Data, maxPixels: Int = maxPixels) -> Outcome {
        guard let loader = gdk_pixbuf_loader_new() else { return .undecodable }
        defer { g_object_unref(UnsafeMutableRawPointer(loader)) }
        let budget = Budget(maxPixels: maxPixels)
        let handler = g_signal_connect_data(
            UnsafeMutableRawPointer(loader), "size-prepared",
            unsafeBitCast(sizePrepared, to: GCallback.self), Unmanaged.passUnretained(budget).toOpaque(), nil,
            GConnectFlags(0)
        )
        var error: UnsafeMutablePointer<GError>?
        let written = data.withUnsafeBytes { bytes -> gboolean in
            guard let base = bytes.bindMemory(to: guchar.self).baseAddress else { return 0 }
            return gdk_pixbuf_loader_write(loader, base, gsize(bytes.count), &error)
        }
        if let error { g_error_free(error) }
        error = nil
        // Always closed, even after a failed write, or the loader warns.
        let closed = gdk_pixbuf_loader_close(loader, &error)
        if let error { g_error_free(error) }
        g_signal_handler_disconnect(UnsafeMutableRawPointer(loader), handler)
        if budget.refused { return .tooLarge }
        guard written != 0, closed != 0, let pixbuf = gdk_pixbuf_loader_get_pixbuf(loader) else { return .undecodable }
        // The loader's reference goes with it; this one is the caller's.
        g_object_ref(UnsafeMutableRawPointer(pixbuf))
        return .image(Pixbuf(adopting: pixbuf))
    }

    /// Read by the `size-prepared` handler, which runs inside
    /// `gdk_pixbuf_loader_write` on the decoding thread.
    private final class Budget {
        let maxPixels: Int
        var refused = false

        init(maxPixels: Int) {
            self.maxPixels = maxPixels
        }
    }

    private static let sizePrepared: @convention(c) (UnsafeMutablePointer<GdkPixbufLoader>?, Int32, Int32, gpointer?) -> Void
        = { loader, width, height, data in
            guard let loader, let data else { return }
            let budget = Unmanaged<Budget>.fromOpaque(data).takeUnretainedValue()
            guard width > 0, height > 0, Int(width) * Int(height) <= budget.maxPixels else {
                budget.refused = true
                gdk_pixbuf_loader_set_size(loader, 0, 0)
                return
            }
        }
}
