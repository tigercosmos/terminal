//
//  PaneImageDecoderTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
@testable import PaneGLRenderer
import Testing

/// Kitty image bytes come from whatever program runs in the pane. These pin
/// what the decoder does with good PNGs — straight alpha kept, RGB made
/// opaque — and that every bad one is a failure value, refused before a
/// pixel buffer is allocated where the header alone condemns it.
struct PaneImageDecoderTests {
    private static let generous = PaneImageDecoder.Limits(maximumSide: 16_384, maximumBytes: 256 << 20)

    /// Encodes pixels with gdk-pixbuf's own PNG writer.
    private static func png(width: Int, height: Int, alpha: Bool, pixels: [UInt8]) throws -> Data {
        let channels = alpha ? 4 : 3
        let stride = width * channels
        #expect(pixels.count == stride * height)
        var copy = pixels
        return try copy.withUnsafeMutableBufferPointer { buffer in
            let pixbuf = try #require(gdk_pixbuf_new_from_data(
                buffer.baseAddress, GDK_COLORSPACE_RGB, alpha ? 1 : 0, 8,
                Int32(width), Int32(height), Int32(stride), nil, nil))
            defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
            var output: UnsafeMutablePointer<gchar>?
            var size: gsize = 0
            var error: UnsafeMutablePointer<GError>?
            let saved = gdk_pixbuf_save_to_bufferv(pixbuf, &output, &size, "png", nil, nil, &error)
            if let error { g_error_free(error) }
            try #require(saved != 0)
            let bytes = try #require(output)
            defer { g_free(bytes) }
            return Data(bytes: bytes, count: Int(size))
        }
    }

    /// Top-left red, top-right half-transparent green, bottom-left blue,
    /// bottom-right fully transparent white: straight alpha, as Kitty sends.
    private static let rgbaPixels: [UInt8] = [
        255, 0, 0, 255, 0, 255, 0, 128,
        0, 0, 255, 255, 255, 255, 255, 0,
    ]

    /// A PNG signature and an IHDR claiming `width`×`height`, and nothing
    /// after: enough for the header, not for any decoder.
    private static func forgedHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        for value in [width, height] {
            bytes += [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
        }
        bytes += [8, 6, 0, 0, 0, 0, 0, 0, 0]
        return Data(bytes)
    }

    @Test func rgbaDecodesToItsOwnStraightAlphaBytes() throws {
        let png = try Self.png(width: 2, height: 2, alpha: true, pixels: Self.rgbaPixels)
        #expect(PaneImageDecoder.header(of: png) == .init(width: 2, height: 2))
        let image = try PaneImageDecoder.decode(
            png, reportedWidth: 2, reportedHeight: 2, limits: Self.generous).get()
        #expect(image.width == 2 && image.height == 2)
        #expect(image.rgba == Self.rgbaPixels)
    }

    /// An RGB image's rows are padded to four bytes by gdk-pixbuf, and its
    /// last row is not; neither may show in the packed result.
    @Test func rgbDecodesOpaque() throws {
        let pixels: [UInt8] = [
            255, 0, 0, 0, 255, 0, 0, 0, 255,
            10, 20, 30, 40, 50, 60, 70, 80, 90,
        ]
        let png = try Self.png(width: 3, height: 2, alpha: false, pixels: pixels)
        let image = try PaneImageDecoder.decode(
            png, reportedWidth: 3, reportedHeight: 2, limits: Self.generous).get()
        #expect(image.rgba == [
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
            10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255,
        ])
    }

    @Test func bytesThatAreNotAPNGAreRefused() {
        for bytes in [Data(), Data("GIF89a and then some more bytes here".utf8), Data(repeating: 0x89, count: 40)] {
            #expect(PaneImageDecoder.header(of: bytes) == nil)
            #expect(PaneImageDecoder.validate(
                bytes, reportedWidth: 2, reportedHeight: 2, limits: Self.generous) == .failure(.notPNG))
        }
        // A signature and a first chunk that is not a 13-byte IHDR.
        var notIHDR = Self.forgedHeader(width: 2, height: 2)
        notIHDR[15] = UInt8(ascii: "X")
        #expect(PaneImageDecoder.header(of: notIHDR) == nil)
        #expect(PaneImageDecoder.header(of: Self.forgedHeader(width: 0, height: 2)) == nil)
        #expect(PaneImageDecoder.header(of: Self.forgedHeader(width: 2, height: 0x8000_0000)) == nil)
    }

    /// The bridge's size and the PNG's own must agree, so neither can be
    /// used to get past the other's limits.
    @Test func aHeaderThatDisagreesWithTheBridgeIsRefused() throws {
        let png = try Self.png(width: 2, height: 2, alpha: true, pixels: Self.rgbaPixels)
        #expect(PaneImageDecoder.decode(png, reportedWidth: 2, reportedHeight: 3, limits: Self.generous)
            .failure == .sizeMismatch(header: .init(width: 2, height: 2), reported: .init(width: 2, height: 3)))
    }

    /// Past a side or the byte limit is refused from the header: a forged
    /// 20000×20000 IHDR would have gdk-pixbuf allocate 1.6 GB before reading
    /// a single row.
    @Test func oversizedImagesAreRefusedFromTheHeaderAlone() {
        let forged = Self.forgedHeader(width: 20_000, height: 20_000)
        let limits = PaneImageDecoder.Limits(maximumSide: 32_768, maximumBytes: 256 << 20)
        #expect(PaneImageDecoder.decode(forged, reportedWidth: 20_000, reportedHeight: 20_000, limits: limits)
            .failure == .tooLarge(.init(width: 20_000, height: 20_000)))
        let tall = Self.forgedHeader(width: 1, height: 20_000)
        #expect(PaneImageDecoder.decode(tall, reportedWidth: 1, reportedHeight: 20_000, limits: Self.generous)
            .failure == .tooLarge(.init(width: 1, height: 20_000)))
    }

    /// Damaged data fails as a value: cut short inside its pixel data, or
    /// with that data overwritten so its checksums no longer hold. (Cut only
    /// after the last row is in — losing just the trailer — gdk-pixbuf hands
    /// back the whole image, which is as good an answer as any.)
    @Test func damagedPNGsFailWithoutCrashing() throws {
        let png = try Self.png(width: 2, height: 2, alpha: true, pixels: Self.rgbaPixels)
        let imageData = try #require(png.firstRange(of: Data("IDAT".utf8))).upperBound
        let truncated = PaneImageDecoder.decode(
            Data(png.prefix(imageData + 3)), reportedWidth: 2, reportedHeight: 2, limits: Self.generous)
        guard case .undecodable = truncated.failure
        else { Issue.record("a truncated PNG decoded: \(truncated)"); return }

        var corrupted = png
        for index in imageData..<(corrupted.count - 12) { corrupted[index] ^= 0x5A }
        let damaged = PaneImageDecoder.decode(corrupted, reportedWidth: 2, reportedHeight: 2, limits: Self.generous)
        guard case .undecodable = damaged.failure
        else { Issue.record("a corrupted PNG decoded: \(damaged)"); return }

        let headerOnly = Self.forgedHeader(width: 2, height: 2)
        guard case .undecodable = PaneImageDecoder.decode(
            headerOnly, reportedWidth: 2, reportedHeight: 2, limits: Self.generous).failure
        else { Issue.record("a PNG with no image data decoded"); return }
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
