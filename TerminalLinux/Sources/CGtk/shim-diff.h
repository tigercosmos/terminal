//
//  shim-diff.h
//  Casts the side-by-side diff view needs beyond shim-shell.h and
//  shim-source.h. Included by shim.h.
//

static inline GtkSourceGutterRenderer *terminal_gtk_source_gutter_renderer(gpointer instance) {
    return GTK_SOURCE_GUTTER_RENDERER(instance);
}

/// Whether `instance` is a gutter renderer — the children of a
/// `GtkSourceGutter`, which the diff walks to find the line numbers.
static inline gboolean terminal_is_source_gutter_renderer(gpointer instance) {
    return instance != NULL && GTK_SOURCE_IS_GUTTER_RENDERER(instance);
}

static inline GtkScrollable *terminal_gtk_scrollable(gpointer instance) { return GTK_SCROLLABLE(instance); }
