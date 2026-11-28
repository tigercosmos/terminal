//
//  PaneGlyphsTestSupport.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface

@testable import PaneGlyphs

/// The repository's bundled fonts, registered once for the test process the
/// way the app registers them at launch. Referenced in place, never copied, so
/// the tests measure exactly the faces the app ships and do not depend on
/// what happens to be installed.
enum BundledFonts {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../../../terminal/Fonts", isDirectory: true)
        .standardizedFileURL

    static func register() {
        PaneFontLibrary.registerFonts(in: directory)
    }

    static func font(size: CGFloat = 13, fontThicken: Bool = false) -> PaneFont {
        register()
        return PaneFont(family: PaneFont.bundledFamily, size: size, fontThicken: fontThicken)
    }
}

extension GlyphKey {
    static func text(_ text: String, bold: Bool = false, italic: Bool = false) -> GlyphKey {
        let scalars = Array(text.unicodeScalars)
        let content: GlyphContent = scalars.count == 1
            ? .scalar(scalars[0].value)
            : .cluster(Data(text.utf8))
        return GlyphKey(content: content, bold: bold, italic: italic)
    }
}

/// An entry's box in atlas texels.
struct TexelBox: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    init(_ entry: GlyphEntry, dimension: Int) {
        let size = Float(dimension)
        x = Int((entry.uvOrigin.x * size).rounded())
        y = Int((entry.uvOrigin.y * size).rounded())
        width = Int((entry.uvSize.x * size).rounded())
        height = Int((entry.uvSize.y * size).rounded())
    }
}

extension PaneGlyphAtlas {
    /// BGRA of one texel.
    func texel(x: Int, y: Int) -> [UInt8] {
        withPixels { pixels in
            let offset = (y * dimension + x) * 4
            return Array(pixels[offset..<(offset + 4)])
        }
    }

    func texels(in box: TexelBox) -> [[UInt8]] {
        (box.y..<(box.y + box.height)).flatMap { y in
            (box.x..<(box.x + box.width)).map { texel(x: $0, y: y) }
        }
    }

    /// Total alpha inside a box: a rough measure of how much ink it holds.
    func coverage(in box: TexelBox) -> Int {
        texels(in: box).reduce(0) { $0 + Int($1[3]) }
    }
}
