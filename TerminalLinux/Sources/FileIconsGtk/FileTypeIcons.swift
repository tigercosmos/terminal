//
//  FileTypeIcons.swift
//  TerminalLinux
//
//  The drawing half of terminal/MaterialFileIcon.swift (`image(forPath:)`,
//  its cache and its light variants) at c8401e4.
//

import CGtk
import FileIconTable
import Foundation
import TerminalResources

/// The Material file icons as textures: each SVG decoded by gdk-pixbuf's SVG
/// loader at the pixel size it is drawn at, once, and kept.
///
/// Decoding happens off the main thread. A list asks for an icon as a row
/// binds, and the first look at a big folder binds a screenful of rows at
/// once, each maybe a drawing not decoded yet; done there, a fraction of a
/// millisecond apiece adds up to a stalled scroll, and a large or broken
/// SVG could take far longer. So `texture(for:)` answers from the cache or
/// starts the decode and says nil, and the widget that asked
/// (`FileTypeIconImage`) is filled in when the texture arrives, usually
/// within the frame.
///
/// The cache is keyed by (drawing, size, scale): the drawing is the icon's
/// own or its light variant, which is how the appearance enters the key, so
/// the ~270 icons with one drawing share a texture between light and dark.
/// It never needs evicting: names are untrusted, but every name maps to one
/// of the table's 328 drawings, and the app draws them at a handful of sizes.
///
/// Without gdk-pixbuf's SVG loader (`librsvg2-common` on Debian and Ubuntu)
/// or the icons' directory, `isAvailable` is false — said once on standard
/// error — and every caller keeps the theme's symbolic icon it drew before.
/// A directory that is there but lacks a drawing and the default one
/// (`isUndrawable`) gets the theme's symbolic icon back in the image.
///
/// Threading: main actor, except the decode itself.
public enum FileTypeIcons {
    /// One texture: a drawing at a size in points, on a display of a scale.
    public struct Key: Hashable, Sendable {
        public let variant: String
        public let size: Int32
        public let scale: Int32

        public init(variant: String, size: Int32, scale: Int32) {
            self.variant = variant
            self.size = size
            self.scale = max(1, scale)
        }

        /// The pixels on a side the SVG is rendered at: one texel per device
        /// pixel, so the icon is as crisp at 2× as at 1×.
        public var pixels: Int32 { size * scale }
    }

    /// Where the SVGs are; tests point it at a directory of their own.
    static var directory: URL? = AppResources.fileIconsDirectory

    /// Whether the icons can be drawn at all. Read once, at the first icon.
    public static var isAvailable: Bool {
        if let availability { return availability }
        let problem = unavailableReason(directory: directory, hasSVGLoader: hasSVGLoader())
        if let problem { FileHandle.standardError.write(Data(problem.utf8)) }
        availability = problem == nil
        return problem == nil
    }

    private static var availability: Bool?

    /// The line logged when the icons cannot be drawn; nil when they can.
    static func unavailableReason(directory: URL?, hasSVGLoader: Bool) -> String? {
        let problem: String
        if directory == nil {
            problem = "the icons' directory, MaterialFileIcons, was not found"
        } else if !hasSVGLoader {
            problem = "gdk-pixbuf has no SVG loader (librsvg2-common)"
        } else {
            return nil
        }
        return "terminal-linux: file icons: \(problem); showing the theme's symbolic icons instead\n"
    }

    /// Whether the system's background is light now: libadwaita's answer,
    /// which follows the app's own appearance setting.
    public static var isLight: Bool {
        guard let manager = adw_style_manager_get_default() else { return false }
        return adw_style_manager_get_dark(manager) == 0
    }

    /// The key for the file at `path` drawn `size` points square on a
    /// display of `scale`, in the current appearance.
    public static func key(forPath path: String, size: Int32, scale: Int32) -> Key {
        let icon = MaterialFileIcon.iconName(forPath: path)
        return Key(variant: MaterialFileIcon.variant(of: icon, light: isLight), size: size, scale: scale)
    }

    // MARK: - The cache

    private static var cache: [Key: OpaquePointer] = [:]
    private static var decoding: Set<Key> = []
    /// Drawings that would not decode, each tried once; drawn as the
    /// default icon instead.
    private static var failed: Set<Key> = []

    /// The texture for `key`, owned by the cache for the life of the
    /// process; nil when it is not decoded yet — the decode is then under
    /// way, and `FileTypeIconImage` is told when it lands — or when icons
    /// cannot be drawn at all.
    public static func texture(for key: Key) -> OpaquePointer? {
        guard isAvailable else { return nil }
        let key = failed.contains(key) ? defaultKey(like: key) : key
        if let texture = cache[key] { return texture }
        guard !decoding.contains(key), !failed.contains(key), let directory, let file = file(for: key) else { return nil }
        decoding.insert(key)
        let pixels = key.pixels
        let root = directory.path
        DispatchQueue.global(qos: .userInitiated).async {
            let decoded = DecodedPixbuf(pointer: decodePixbuf(file, pixels: pixels, inside: root))
            DispatchQueue.main.async {
                MainActor.assumeIsolated { finish(key, decoded) }
            }
        }
        return nil
    }

    /// The texture for `key`, decoded here and now if it must be: for the
    /// few places that draw an icon once and cannot wait for it — the tab
    /// strip's page icon — and for tests. Nil only when icons cannot be
    /// drawn, or neither this drawing nor the default one decodes.
    public static func textureNow(for key: Key) -> OpaquePointer? {
        guard isAvailable else { return nil }
        let key = failed.contains(key) ? defaultKey(like: key) : key
        if let texture = cache[key] { return texture }
        guard !failed.contains(key), let directory, let file = file(for: key) else { return nil }
        store(key, DecodedPixbuf(pointer: decodePixbuf(file, pixels: key.pixels, inside: directory.path)))
        if let texture = cache[key] { return texture }
        return key.variant == MaterialFileIcon.defaultIconName ? nil : textureNow(for: defaultKey(like: key))
    }

    /// Whether neither `key`'s drawing nor the default one standing in for
    /// it will ever be drawn: both were tried and would not decode — an
    /// icons directory missing its files, or holding something that is not
    /// an icon. The image then shows the theme's symbolic icon again
    /// (`FileTypeIconImage`), rather than the blank it waited behind.
    public static func isUndrawable(_ key: Key) -> Bool {
        failed.contains(key) && failed.contains(defaultKey(like: key))
    }

    /// How many textures are kept: for tests of the cache's bound.
    static var cachedCount: Int { cache.count }

    private static func finish(_ key: Key, _ decoded: DecodedPixbuf) {
        decoding.remove(key)
        store(key, decoded)
        FileTypeIconImage.textureArrived()
    }

    private static func store(_ key: Key, _ decoded: DecodedPixbuf) {
        guard let pixbuf = decoded.pointer else {
            failed.insert(key)
            return
        }
        defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
        guard cache[key] == nil, let texture = gdk_texture_new_for_pixbuf(pixbuf) else { return }
        cache[key] = texture
    }

    private static func defaultKey(like key: Key) -> Key {
        Key(variant: MaterialFileIcon.defaultIconName, size: key.size, scale: key.scale)
    }

    private static func file(for key: Key) -> String? {
        directory?.appendingPathComponent(MaterialFileIcon.fileName(ofVariant: key.variant)).path
    }

    // MARK: - Decoding

    /// The SVG at `file` rendered `pixels` square, or nil when it will not
    /// decode or is not one of the icons in `directory` (`iconBytes`). Any
    /// thread: gdk-pixbuf and its loaders are safe to use from several at
    /// once, each on objects of its own.
    nonisolated static func decodePixbuf(_ file: String, pixels: Int32, inside directory: String) -> OpaquePointer? {
        guard let data = iconBytes(file, inside: directory) else { return nil }
        // From memory, not the path: what was checked is what is decoded,
        // whatever is renamed into place meanwhile. The icons are
        // self-contained, so the SVG needs no base location for references.
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        guard let stream = g_memory_input_stream_new_from_bytes(bytes) else { return nil }
        defer { g_object_unref(UnsafeMutableRawPointer(stream)) }
        var error: UnsafeMutablePointer<GError>?
        let pixbuf = gdk_pixbuf_new_from_stream_at_scale(stream, pixels, pixels, 1, nil, &error)
        if let error { g_error_free(error) }
        return pixbuf
    }

    /// The most of one icon read: the largest shipped is about 16 KB, and
    /// anything past this is not one of them and is not handed to librsvg.
    nonisolated static let iconByteLimit = 256 << 10

    /// The contents of `file`, when it is a regular file of at most
    /// `iconByteLimit` bytes that lies inside `directory` once both are
    /// resolved; nil otherwise.
    ///
    /// The icons sit in the app's resources, and an install under the
    /// user's home is writable by whatever else runs as the user. A name is
    /// only ever one of the table's, but the file behind it is checked too:
    /// a symbolic link out of the directory, a FIFO (opened without blocking),
    /// a device or an oversized file is refused rather than decoded. The
    /// check is made on the descriptor that is then read, so the file cannot
    /// be swapped between the two.
    nonisolated static func iconBytes(_ file: String, inside directory: String) -> Data? {
        guard let resolvedDirectory = realpath(directory, nil) else { return nil }
        let root = String(cString: resolvedDirectory)
        free(resolvedDirectory)
        let descriptor = open(file, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= iconByteLimit,
              let opened = openedPath(descriptor), opened.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        else { return nil }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        // One byte past the limit is enough to know the file grew past it.
        while bytes.count <= iconByteLimit {
            let count = read(descriptor, &buffer, min(buffer.count, iconByteLimit + 1 - bytes.count))
            if count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else if errno != EINTR {
                return nil
            }
        }
        return bytes.count <= iconByteLimit ? Data(bytes) : nil
    }

    /// Where the kernel says `descriptor` leads: every link on the way
    /// resolved, as it was when the file was opened.
    private nonisolated static func openedPath(_ descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink("/proc/self/fd/\(descriptor)", &buffer, buffer.count - 1)
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Whether gdk-pixbuf lists a loader named "svg".
    nonisolated static func hasSVGLoader() -> Bool {
        guard let formats = gdk_pixbuf_get_formats() else { return false }
        defer { g_slist_free(formats) }
        var node: UnsafeMutablePointer<GSList>? = formats
        while let current = node {
            if let format = current.pointee.data, let name = gdk_pixbuf_format_get_name(OpaquePointer(format)) {
                let isSVG = String(cString: name) == "svg"
                g_free(name)
                if isSVG { return true }
            }
            node = current.pointee.next
        }
        return false
    }
}

/// A decoded pixbuf on its way from the decoding thread to the main one,
/// which takes over its one reference.
private struct DecodedPixbuf: @unchecked Sendable {
    let pointer: OpaquePointer?
}
