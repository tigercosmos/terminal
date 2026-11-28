//
//  PaneImageDecoder.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// Turns a Kitty image's PNG into the tightly packed, straight-alpha RGBA the
/// renderer uploads: what `MTKTextureLoader` does for the macOS renderer.
///
/// The bridge hands over PNG whatever format the program sent — raw RGB and
/// RGBA are re-encoded there — but the bytes still come from an untrusted
/// program. So nothing is allocated for the pixels until the PNG's own header
/// has been read here and its size checked against the bridge's and against
/// the limits; libpng then never writes past the size that header declares.
/// Every failure is a value: the caller draws nothing for that image.
///
/// Threading: any thread. The renderer decodes on `PaneImageDecodeQueue`'s
/// worker; each decode has a loader of its own and shares nothing.
nonisolated enum PaneImageDecoder {
    struct Limits: Equatable, Sendable {
        /// Widest and tallest image accepted: `GL_MAX_TEXTURE_SIZE`, at most.
        var maximumSide: Int
        /// The decoded RGBA, in bytes.
        var maximumBytes: Int
    }

    struct Header: Equatable, Sendable {
        let width: Int
        let height: Int
    }

    struct Image: Sendable {
        let width: Int
        let height: Int
        /// `width * height * 4` bytes, top row first.
        let rgba: [UInt8]
    }

    enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        case notPNG
        /// The PNG's header and the bridge disagree on the size.
        case sizeMismatch(header: Header, reported: Header)
        case tooLarge(Header)
        case undecodable(String)
        /// gdk-pixbuf handed back something other than 8-bit RGB or RGBA of
        /// the header's size.
        case unexpectedLayout(String)

        var description: String {
            switch self {
            case .notPNG: "not a PNG"
            case .sizeMismatch(let header, let reported):
                "PNG is \(header.width)x\(header.height), the bridge said \(reported.width)x\(reported.height)"
            case .tooLarge(let header): "\(header.width)x\(header.height) is past the image limits"
            case .undecodable(let message): "PNG did not decode: \(message)"
            case .unexpectedLayout(let detail): "decoded pixels have an unexpected layout: \(detail)"
            }
        }
    }

    private static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The size the PNG's IHDR chunk declares, or nil when the bytes do not
    /// start like a PNG. IHDR must be the first chunk, 13 bytes long; the
    /// PNG specification caps each side at 2³¹ − 1.
    static func header(of png: Data) -> Header? {
        // Signature, then length, type, width and height: 24 bytes.
        guard png.count >= 24 else { return nil }
        return png.withUnsafeBytes { raw -> Header? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.prefix(8).elementsEqual(signature) else { return nil }
            func word(at offset: Int) -> UInt32 {
                (offset..<offset + 4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[$1]) }
            }
            // "IHDR" in ASCII.
            guard word(at: 8) == 13, word(at: 12) == 0x4948_4452 else { return nil }
            let width = word(at: 16)
            let height = word(at: 20)
            guard width > 0, height > 0, width <= UInt32(Int32.max), height <= UInt32(Int32.max)
            else { return nil }
            return Header(width: Int(width), height: Int(height))
        }
    }

    /// Checks what can be checked without decoding: the header, its
    /// agreement with the size the bridge reported, and the limits.
    static func validate(
        _ png: Data, reportedWidth: Int, reportedHeight: Int, limits: Limits
    ) -> Result<Header, Failure> {
        guard let header = header(of: png) else { return .failure(.notPNG) }
        let reported = Header(width: reportedWidth, height: reportedHeight)
        guard header == reported else {
            return .failure(.sizeMismatch(header: header, reported: reported))
        }
        // Each side is below 2³¹ here, so neither product can overflow Int.
        guard header.width <= limits.maximumSide, header.height <= limits.maximumSide,
              header.width * header.height <= limits.maximumBytes / 4
        else { return .failure(.tooLarge(header)) }
        return .success(header)
    }

    /// Decodes a PNG that passed `validate`, through gdk-pixbuf's PNG loader
    /// alone: naming the type keeps the bytes from being sniffed into any
    /// other format's loader.
    static func decode(
        _ png: Data, reportedWidth: Int, reportedHeight: Int, limits: Limits
    ) -> Result<Image, Failure> {
        let header: Header
        switch validate(png, reportedWidth: reportedWidth, reportedHeight: reportedHeight, limits: limits) {
        case .success(let valid): header = valid
        case .failure(let failure): return .failure(failure)
        }

        var error: UnsafeMutablePointer<GError>?
        guard let loader = gdk_pixbuf_loader_new_with_type("png", &error) else {
            return .failure(.undecodable(consume(&error) ?? "no PNG loader"))
        }
        defer { g_object_unref(loader) }
        // gdk-pixbuf's PNG loader closes a stream cut short without an error
        // and hands back the image with its missing rows left grey. So the
        // rows it actually decoded are counted, and anything short of all of
        // them fails.
        let rows = RowCoverage(height: header.height)
        let handler = g_signal_connect_data(
            loader, "area-updated", unsafeBitCast(RowCoverage.areaUpdated, to: GCallback.self),
            Unmanaged.passUnretained(rows).toOpaque(), nil, GConnectFlags(rawValue: 0))
        defer { g_signal_handler_disconnect(loader, handler) }
        let wrote = png.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return gdk_pixbuf_loader_write(
                loader, base.assumingMemoryBound(to: guchar.self), gsize(raw.count), &error
            ) != 0
        }
        let writeError = consume(&error)
        // Closed even after a failed write: a loader finalized unclosed
        // warns, and the shell check fails on any GLib warning.
        let closed = gdk_pixbuf_loader_close(loader, &error) != 0
        let closeError = consume(&error)
        guard wrote, closed, let pixbuf = gdk_pixbuf_loader_get_pixbuf(loader) else {
            return .failure(.undecodable(writeError ?? closeError ?? "no image"))
        }
        guard rows.isComplete else {
            return .failure(.undecodable("image data ends after \(rows.coveredCount) of \(header.height) rows"))
        }
        return withExtendedLifetime(rows) { pixels(of: pixbuf, header: header) }
    }

    /// Which rows the loader has reported decoded, through `area-updated`,
    /// which it emits synchronously inside `write` and `close`. An interlaced
    /// PNG reports every row on each pass, so its first pass completes it.
    private final class RowCoverage {
        private var covered: [Bool]
        private(set) var coveredCount = 0

        init(height: Int) {
            covered = Array(repeating: false, count: height)
        }

        var isComplete: Bool { coveredCount == covered.count }

        func mark(y: Int, height: Int) {
            let rows = max(y, 0)..<min(y + max(height, 0), covered.count)
            for row in rows where !covered[row] {
                covered[row] = true
                coveredCount += 1
            }
        }

        /// `GdkPixbufLoader::area-updated`: loader, x, y, width, height, data.
        static let areaUpdated: @convention(c) (
            UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, UnsafeMutableRawPointer?
        ) -> Void = { _, _, y, _, height, data in
            guard let data else { return }
            Unmanaged<RowCoverage>.fromOpaque(data).takeUnretainedValue()
                .mark(y: Int(y), height: Int(height))
        }
    }

    /// Copies a pixbuf's rows into packed RGBA, adding opaque alpha to RGB.
    ///
    /// Every pixbuf property is checked against the header before a byte is
    /// read: the copy trusts nothing but the lengths it verified.
    private static func pixels(of pixbuf: OpaquePointer, header: Header) -> Result<Image, Failure> {
        let width = Int(gdk_pixbuf_get_width(pixbuf))
        let height = Int(gdk_pixbuf_get_height(pixbuf))
        let channels = Int(gdk_pixbuf_get_n_channels(pixbuf))
        let hasAlpha = gdk_pixbuf_get_has_alpha(pixbuf) != 0
        let rowstride = Int(gdk_pixbuf_get_rowstride(pixbuf))
        let length = Int(gdk_pixbuf_get_byte_length(pixbuf))
        guard width == header.width, height == header.height else {
            return .failure(.unexpectedLayout("\(width)x\(height) for a \(header.width)x\(header.height) header"))
        }
        guard gdk_pixbuf_get_colorspace(pixbuf) == GDK_COLORSPACE_RGB,
              gdk_pixbuf_get_bits_per_sample(pixbuf) == 8,
              channels == (hasAlpha ? 4 : 3)
        else { return .failure(.unexpectedLayout("\(channels) channels, alpha \(hasAlpha)")) }
        // gdk-pixbuf's last row may stop at its pixels, short of a stride.
        let rowBytes = width * channels
        guard rowstride >= rowBytes, length >= (height - 1) * rowstride + rowBytes,
              let source = gdk_pixbuf_read_pixels(pixbuf)
        else { return .failure(.unexpectedLayout("rowstride \(rowstride), \(length) bytes")) }

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        rgba.withUnsafeMutableBufferPointer { destination in
            for row in 0..<height {
                let from = source + row * rowstride
                let to = row * width * 4
                if hasAlpha {
                    UnsafeMutableRawPointer(destination.baseAddress! + to)
                        .copyMemory(from: from, byteCount: rowBytes)
                } else {
                    for column in 0..<width {
                        destination[to + column * 4] = from[column * 3]
                        destination[to + column * 4 + 1] = from[column * 3 + 1]
                        destination[to + column * 4 + 2] = from[column * 3 + 2]
                    }
                }
            }
        }
        return .success(Image(width: width, height: height, rgba: rgba))
    }

    /// The error's message, freeing it and clearing the pointer for reuse.
    private static func consume(_ error: inout UnsafeMutablePointer<GError>?) -> String? {
        guard let current = error else { return nil }
        let message = current.pointee.message.map { String(cString: $0) } ?? "unknown error"
        g_error_free(current)
        error = nil
        return message
    }
}
