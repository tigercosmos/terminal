//
//  ImageFixtures.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TerminalSurface

/// The Kitty images the check draws, made here as the bridge would hand
/// them over: PNG, encoded by gdk-pixbuf from pixels the check chose. None
/// is read from outside the check.
enum ImageFixtures {
    /// Quadrants red, green, blue, white, all opaque. Drawn large with linear
    /// filtering, a quadrant is its pure colour within a quarter of the quad
    /// from each corner, where the probes go.
    static let quadrants = png(width: 2, height: 2, rgba: [
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 255, 255,
    ])
    /// Every pixel opaque yellow: no filtering edge anywhere to probe around.
    static let yellow = png(width: 2, height: 2, rgba: Array([255, 255, 0, 255].repeated(4)))
    /// Every pixel straight-alpha magenta at alpha 128, as a program sends.
    static let translucent = png(width: 2, height: 2, rgba: Array([255, 0, 255, 128].repeated(4)))
    /// Every pixel opaque cyan.
    static let cyan = png(width: 2, height: 2, rgba: Array([0, 255, 255, 255].repeated(4)))
    /// The quadrants PNG with its pixel data overwritten: a valid header the
    /// decoder lets through, then a failure from libpng.
    static let corrupted: Data = {
        var bytes = quadrants
        for index in 41..<(bytes.count - 12) { bytes[index] ^= 0x5A }
        return bytes
    }()

    static func png(width: Int, height: Int, rgba: [UInt8]) -> Data {
        var pixels = rgba
        return pixels.withUnsafeMutableBufferPointer { buffer -> Data in
            guard let pixbuf = gdk_pixbuf_new_from_data(
                buffer.baseAddress, GDK_COLORSPACE_RGB, 1, 8, Int32(width), Int32(height),
                Int32(width * 4), nil, nil)
            else { return Data() }
            defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
            var output: UnsafeMutablePointer<gchar>?
            var size: gsize = 0
            var error: UnsafeMutablePointer<GError>?
            let saved = gdk_pixbuf_save_to_bufferv(pixbuf, &output, &size, "png", nil, nil, &error)
            if let error { g_error_free(error) }
            guard saved != 0, let output else { return Data() }
            defer { g_free(output) }
            return Data(bytes: output, count: Int(size))
        }
    }

    /// A whole image drawn at `rect`.
    static func placement(
        _ png: Data, id: UInt32, generation: UInt64 = 1, _ x: Float, _ y: Float, _ width: Float, _ height: Float
    ) -> SurfaceImagePlacement {
        SurfaceImagePlacement(
            key: SurfaceImageKey(imageID: id, generation: generation), png: png,
            pixelWidth: 2, pixelHeight: 2, origin: SIMD2(x, y), size: SIMD2(width, height),
            uvOrigin: .zero, uvSize: SIMD2(1, 1)
        )
    }
}

private extension Array {
    func repeated(_ count: Int) -> [Element] {
        (0..<count).flatMap { _ in self }
    }
}
