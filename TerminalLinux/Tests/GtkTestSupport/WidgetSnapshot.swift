//
//  WidgetSnapshot.swift
//  TerminalLinux
//

import CGtk

/// A picture of a widget as its window's renderer draws it, for a person to
/// look at: what the opt-in screenshot tests save.
public enum WidgetSnapshot {
    /// Renders `widget` — usually a window — with its native's renderer at
    /// `scale` device pixels per point and saves it as a PNG at `path`.
    /// False when it has no size yet, no renderer, or nothing was written.
    /// A test passes the widget's scale factor to picture what a HiDPI
    /// screen shows (`GDK_SCALE=2`).
    public static func savePNG(of widget: UnsafeMutablePointer<GtkWidget>, to path: String, scale: Int32 = 1) -> Bool {
        let width = gtk_widget_get_width(widget)
        let height = gtk_widget_get_height(widget)
        guard width > 0, height > 0, let paintable = gtk_widget_paintable_new(widget),
              let snapshot = gtk_snapshot_new() else { return false }
        defer { g_object_unref(UnsafeMutableRawPointer(paintable)) }
        if scale != 1 { gtk_snapshot_scale(snapshot, Float(scale), Float(scale)) }
        gdk_paintable_snapshot(paintable, snapshot, Double(width), Double(height))
        guard let node = gtk_snapshot_free_to_node(snapshot),
              let native = gtk_widget_get_native(widget),
              let renderer = gtk_native_get_renderer(native) else { return false }
        defer { gsk_render_node_unref(node) }
        var bounds = graphene_rect_t()
        graphene_rect_init(&bounds, 0, 0, Float(width * scale), Float(height * scale))
        guard let texture = gsk_renderer_render_texture(renderer, node, &bounds) else { return false }
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) }
        return gdk_texture_save_to_png(texture, path) != 0
    }
}
