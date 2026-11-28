//
//  MaterialFileIcon.swift
//  TerminalLinux
//
//  The lookup of terminal/MaterialFileIcon.swift (`iconName(forPath:)`,
//  the light variants) at c8401e4.
//

import Foundation

/// Which of the Material Icon Theme's coloured file icons a file shows: the
/// macOS app's table and its lookup, with no toolkit in them, so every piece
/// that draws a file — the Files and Git panels, tabs, pane headers, the
/// switcher, the palette — can import it. `FileIconsGtk` draws the icons.
///
/// The table (`MaterialFileIconTable.swift`) is derived from the macOS file by
/// `scripts/derive-linux-file-icons.ts`, never edited by hand; a test holds
/// the two to the same entries.
///
/// Files only. macOS draws a folder with the system's folder symbol, not
/// with the theme's folder icons, which it does not ship; so does Linux.
public nonisolated enum MaterialFileIcon {
    /// What every SVG's file name starts with, in `terminal/MaterialFileIcons`.
    public static let resourcePrefix = "material-file-icon-"

    /// The icon of a file the table does not know: the theme's plain page.
    public static let defaultIconName = "file"

    /// The icon for the file at `path`, by macOS's precedence: a name under
    /// a known directory (`.github/workflows/…`, `.config/…`), the whole
    /// file name, the longest extension (`foo.test.ts` before `foo.ts`),
    /// then the default. Case never matters, and a backslash separates
    /// directories as a slash does, as in a path from Windows.
    ///
    /// `path` may be absolute, relative or a bare name; only its end is
    /// read. Names are untrusted, which is fine: the answer is always one of
    /// the table's names.
    public static func iconName(forPath path: String) -> String {
        let normalizedPath = path
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased()
        let fileName = (normalizedPath as NSString).lastPathComponent

        let pathParts = normalizedPath.split(separator: "/", omittingEmptySubsequences: true)
        if pathParts.count > 1 {
            for index in 0..<(pathParts.count - 1) {
                let suffix = pathParts[index...].joined(separator: "/")
                if let exact = pathFileNames[suffix] { return exact }
            }
        }
        if let exact = fileNames[fileName] { return exact }

        let parts = fileName.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count > 1 {
            for index in 1..<parts.count {
                let suffix = parts[index...].joined(separator: ".")
                if let iconName = fileExtensions[suffix] { return iconName }
            }
        }
        return defaultIconName
    }

    /// The SVG to draw `iconName` from on a light or a dark background: the
    /// few icons that would vanish against a light one (`next`, `vercel`,
    /// `toml`, …) have a `_light` drawing, as on macOS.
    public static func variant(of iconName: String, light: Bool) -> String {
        light && lightIconNames.contains(iconName) ? iconName + "_light" : iconName
    }

    /// The file `variant` is drawn from, in the icons' directory.
    public static func fileName(ofVariant variant: String) -> String {
        resourcePrefix + variant + ".svg"
    }

    /// Every icon the table can answer and every drawing they need: the
    /// names `iconName(forPath:)` returns, and the light variants.
    public static var allVariants: Set<String> {
        var names = Set(fileNames.values).union(pathFileNames.values).union(fileExtensions.values)
        names.insert(defaultIconName)
        return names.union(lightIconNames.map { $0 + "_light" })
    }
}
