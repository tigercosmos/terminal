//
//  FileTypeIconImage.swift
//  TerminalLinux
//
//  terminal/MaterialFileIcon.swift (`MaterialFileIconView`) at c8401e4.
//

import CGtk
import FileIconTable
import GtkInterop

/// A `GtkImage` showing a file's Material icon, kept right as things change
/// under it: the texture arriving from the decoder, the appearance turning
/// light or dark, the window moving to a display of another scale.
///
/// Every piece shows its icons through `show(path:size:in:)`, on an image of
/// its own, and stays free to show anything else in that image afterwards —
/// a folder, a lock — by setting it as before: the image is updated only
/// while it still shows what this put there.
///
/// Ownership: the image owns this object (`Ownership.attach`); the list of
/// live ones here holds it weakly.
public final class FileTypeIconImage {
    private let image: UnsafeMutablePointer<GtkWidget>
    private var path = ""
    private var size: Int32 = 16
    /// What the image is meant to show: on screen once `shown` is its
    /// texture, otherwise still decoding.
    private var key: FileTypeIcons.Key?
    private var shown: OpaquePointer?
    /// The symbolic icon shown in place of a drawing that will never come.
    private var fallback: OpaquePointer?

    /// Shows the icon of the file at `path` in `image`, `size` points
    /// square. False when icons cannot be drawn (`FileTypeIcons.isAvailable`):
    /// the caller shows its symbolic icon, as it did before there were
    /// these. Cheap when nothing changed, so a recycled row can call it on
    /// every bind.
    @discardableResult
    public static func show(path: String, size: Int32, in image: UnsafeMutablePointer<GtkWidget>) -> Bool {
        guard FileTypeIcons.isAvailable else { return false }
        let view = Ownership.controller(of: image, as: FileTypeIconImage.self) ?? FileTypeIconImage(image)
        view.path = path
        view.size = size
        view.update()
        return true
    }

    private init(_ image: UnsafeMutablePointer<GtkWidget>) {
        self.image = image
        Ownership.attach(self, to: image)
        Self.live.append(Weak(self))
        Self.watchAppearance()
        GObjectSignal.onNotify(image, property: "scale-factor") { [weak self] in
            self?.refreshIfStillShown()
        }
    }

    private func update() {
        let key = FileTypeIcons.key(forPath: path, size: size, scale: gtk_widget_get_scale_factor(image))
        if gtk_image_get_pixel_size(terminal_gtk_image(image)) != size {
            gtk_image_set_pixel_size(terminal_gtk_image(image), size)
        }
        if key == self.key, let shown, isShowing(shown) { return }
        if key == self.key, isShowingFallback, Self.symbolicIcon(forPath: path) == fallback { return }
        self.key = key
        if let texture = FileTypeIcons.texture(for: key) {
            show(texture)
        } else if FileTypeIcons.isUndrawable(key) {
            showFallback()
        } else {
            // Blank, at the icon's size, for the frame or so until the
            // decoder answers; never another icon that would flash.
            shown = nil
            gtk_image_clear(terminal_gtk_image(image))
            gtk_widget_set_size_request(image, size, size)
        }
    }

    private func show(_ texture: OpaquePointer) {
        shown = texture
        fallback = nil
        gtk_image_set_from_paintable(terminal_gtk_image(image), texture)
        gtk_widget_set_size_request(image, -1, -1)
    }

    /// The theme's symbolic icon for the file's type, for a drawing that
    /// will never come (`FileTypeIcons.isUndrawable`): what the callers
    /// show where file icons cannot be drawn at all, rather than the blank
    /// left while waiting.
    private func showFallback() {
        shown = nil
        let icon = Self.symbolicIcon(forPath: path)
        fallback = icon
        gtk_image_set_from_gicon(terminal_gtk_image(image), icon)
        gtk_widget_set_size_request(image, -1, -1)
    }

    /// The symbolic icon GIO gives the type guessed from the file's name,
    /// or the generic document; owned by the caches here for the process's
    /// life, as there are only as many as there are types.
    private static func symbolicIcon(forPath path: String) -> OpaquePointer {
        var uncertain: gboolean = 0
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let type = g_content_type_guess(name, nil, 0, &uncertain).map { pointer in
            defer { g_free(pointer) }
            return String(cString: pointer)
        } ?? "application/octet-stream"
        if let icon = symbolicIcons[type] { return icon }
        let icon = g_content_type_get_symbolic_icon(type) ?? g_themed_icon_new("text-x-generic-symbolic")!
        symbolicIcons[type] = icon
        return icon
    }

    private static var symbolicIcons: [String: OpaquePointer] = [:]

    /// Whether the image still shows the symbolic icon this put there.
    private var isShowingFallback: Bool {
        guard let fallback else { return false }
        return gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_GICON
            && gtk_image_get_gicon(terminal_gtk_image(image)) == fallback
    }

    /// Whether the image still shows `texture`, which is what this last put
    /// there — not an icon its owner has set since.
    private func isShowing(_ texture: OpaquePointer) -> Bool {
        gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_PAINTABLE
            && gtk_image_get_paintable(terminal_gtk_image(image)) == texture
    }

    /// Whether the image is still the blank this left while decoding.
    private var isWaiting: Bool {
        key != nil && shown == nil && gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_EMPTY
    }

    private func refreshIfStillShown() {
        if let shown, isShowing(shown) {
            update()
        } else if isWaiting || isShowingFallback {
            update()
        }
    }

    // MARK: - All of them

    private struct Weak {
        weak var view: FileTypeIconImage?
        init(_ view: FileTypeIconImage) { self.view = view }
    }

    /// Every image this has ever filled, while it lives. Dead entries are
    /// dropped whenever the list is walked.
    private static var live: [Weak] = []
    private static var isWatchingAppearance = false

    /// A decode finished: every image waiting for a texture that is there
    /// now shows it — its own, or the default one standing in for a
    /// drawing that would not decode — and one whose drawing and default
    /// both failed shows the symbolic icon.
    static func textureArrived() {
        live.removeAll { $0.view == nil }
        for entry in live {
            guard let view = entry.view, view.isWaiting, let key = view.key else { continue }
            if let texture = FileTypeIcons.texture(for: key) {
                view.show(texture)
            } else if FileTypeIcons.isUndrawable(key) {
                view.showFallback()
            }
        }
    }

    /// Light and dark draw a few icons differently (`next`, `vercel`,
    /// `toml`, …): on a change, every image still showing its icon is drawn
    /// again, and the observers of `whenAppearanceChanges` are told.
    private static func watchAppearance() {
        guard !isWatchingAppearance, let manager = adw_style_manager_get_default() else { return }
        isWatchingAppearance = true
        // The style manager lives as long as the process; this handler
        // holds nothing.
        GObjectSignal.onNotify(UnsafeMutableRawPointer(manager), property: "dark") {
            live.removeAll { $0.view == nil }
            for entry in live { entry.view?.refreshIfStillShown() }
            appearanceObservers.removeAll { $0.owner == nil }
            for observer in appearanceObservers where observer.owner != nil { observer.handler() }
        }
    }

    private struct AppearanceObserver {
        weak var owner: AnyObject?
        let handler: @MainActor () -> Void
    }

    private static var appearanceObservers: [AppearanceObserver] = []

    /// Calls `handler` whenever the appearance turns light or dark, for as
    /// long as `owner` lives: for an icon drawn somewhere other than an
    /// image of its own, such as a tab's (`FileTypeIcons.textureNow`).
    public static func whenAppearanceChanges(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        appearanceObservers.append(AppearanceObserver(owner: owner, handler: handler))
        watchAppearance()
    }
}
