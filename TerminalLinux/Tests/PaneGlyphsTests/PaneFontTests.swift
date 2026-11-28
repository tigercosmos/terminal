//
//  PaneFontTests.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface
import TestScratch
import Testing

@testable import PaneGlyphs

/// Font resolution and cell metrics against the bundled JetBrains Mono.
struct PaneFontTests {
    @Test func bundledFamilyIsRegisteredWithoutInstalling() {
        BundledFonts.register()
        #expect(PaneFontLibrary.hasFamily(PaneFont.bundledFamily))
        #expect(PaneFontLibrary.hasFamily(PaneFont.symbolsFamily))
        // Registering the same files again adds nothing.
        #expect(PaneFontLibrary.registerFonts(in: BundledFonts.directory) == 0)
    }

    /// JetBrains Mono's "0" advances 600/1000 em and its hhea extents are
    /// 1020 up, 300 down, no line gap: at 13 points that is 7.8 → 8 wide,
    /// 17.16 → 17 tall, baseline 13.26 → 13 — what `AlacrittyMetrics` yields.
    @Test func metricsAreWholePointsAndStable() {
        let font = BundledFonts.font(size: 13)
        let metrics = font.cellMetrics(scale: 1)
        #expect(font.family == PaneFont.bundledFamily)
        #expect(metrics == CellMetrics(cellWidth: 8, cellHeight: 17, baseline: 13, scale: 1))
        #expect(BundledFonts.font(size: 13) == font)

        for size in stride(from: CGFloat(9), through: 24, by: 0.5) {
            let metrics = BundledFonts.font(size: size).cellMetrics(scale: 2)
            #expect(metrics.cellWidth == metrics.cellWidth.rounded())
            #expect(metrics.cellHeight == metrics.cellHeight.rounded())
            #expect(metrics.baseline == metrics.baseline.rounded())
            #expect(abs(metrics.cellWidth - size * 0.6) <= 0.5)
            #expect(metrics.scale == 2)
        }
    }

    @Test func emptyAndUnknownFamiliesFallBackToBundled() {
        BundledFonts.register()
        #expect(PaneFont(family: "", size: 13).family == PaneFont.bundledFamily)
        #expect(PaneFont(family: "No Such Family 7f3a", size: 13).family == PaneFont.bundledFamily)
    }

    /// Needs DejaVu Sans Mono, which Ubuntu installs with fontconfig itself
    /// but a minimal system need not have.
    @Test(.enabled {
        await MainActor.run {
            BundledFonts.register()
            return PaneFontLibrary.hasFamily("DejaVu Sans Mono")
        }
    })
    func installedFamilyIsHonoured() throws {
        let font = PaneFont(family: "DejaVu Sans Mono", size: 13)
        #expect(font.family == "DejaVu Sans Mono")
        #expect(font.faceDescription(bold: false, italic: false).hasPrefix("DejaVu Sans Mono"))
    }

    @Test func styledFacesAreTheBundledStyles() {
        let font = BundledFonts.font()
        let regular = font.faceDescription(bold: false, italic: false)
        let bold = font.faceDescription(bold: true, italic: false)
        let italic = font.faceDescription(bold: false, italic: true)
        let boldItalic = font.faceDescription(bold: true, italic: true)
        #expect(regular.hasPrefix("JetBrains Mono"))
        #expect(Set([regular, bold, italic, boldItalic]).count == 4)
        #expect(bold.contains("Bold") && !bold.contains("Italic"))
        #expect(italic.contains("Italic") && !italic.contains("Bold"))
        #expect(boldItalic.contains("Bold") && boldItalic.contains("Italic"))
    }

    @Test func fontDirectoryLookupFindsTheCheckout() {
        let directory = PaneFontLibrary.bundledFontDirectory()
        #expect(directory?.standardizedFileURL == BundledFonts.directory)
    }

    /// The checkout is the one the binary is in, not the one it was compiled
    /// in: a binary anywhere else finds no fonts of the checkout's.
    @Test func fontDirectoryComesFromWhereTheBinaryIs() throws {
        let root = ScratchDirectory.make(prefix: "pane-fonts")
        let fonts = root.appendingPathComponent("moved/terminal/Fonts", isDirectory: true)
        let package = root.appendingPathComponent("moved/TerminalLinux", isDirectory: true)
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: fonts.appendingPathComponent("Face.ttf"))
        try Data().write(to: package.appendingPathComponent("Package.swift"))

        let built = root.appendingPathComponent("moved/TerminalLinux/.build/debug/terminal-linux")
        try FileManager.default.createDirectory(at: built.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(PaneFontLibrary.checkoutFontDirectory(executable: built) == fonts.standardizedFileURL)
        // Fonts planted in the build tree are not the checkout's, nor are a
        // checkout's that others could write to.
        let planted = root.appendingPathComponent("moved/TerminalLinux/.build/terminal/Fonts", isDirectory: true)
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        try Data().write(to: planted.appendingPathComponent("Planted.ttf"))
        try Data().write(to: root.appendingPathComponent("moved/TerminalLinux/.build/TerminalLinux/Package.swift", isDirectory: false)
            .creatingParent())
        #expect(PaneFontLibrary.checkoutFontDirectory(executable: built) == fonts.standardizedFileURL)
        #expect(chmod(fonts.path, 0o777) == 0)
        #expect(PaneFontLibrary.checkoutFontDirectory(executable: built) == nil)
        chmod(fonts.path, 0o755)
        let copied = root.appendingPathComponent("elsewhere/bin/terminal-linux")
        #expect(PaneFontLibrary.checkoutFontDirectory(executable: copied) == nil)
    }
}

private extension URL {
    /// This file URL, once its directory exists.
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}
