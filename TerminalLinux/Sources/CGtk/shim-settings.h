//
//  shim-settings.h
//  Casts and helpers the settings window needs beyond shim-shell.h.
//  Included by shim.h.
//

static inline GtkFontChooser *terminal_gtk_font_chooser(gpointer instance) { return GTK_FONT_CHOOSER(instance); }
static inline GtkFontButton *terminal_gtk_font_button(gpointer instance) { return GTK_FONT_BUTTON(instance); }
static inline GtkStringObject *terminal_gtk_string_object(gpointer instance) { return GTK_STRING_OBJECT(instance); }

/// `GtkFontFilterFunc` keeping fixed-pitch families only. In C because the
/// callback takes `const` Pango pointers that `pango_font_family_is_monospace`
/// wants non-const, and a cast is all it needs.
static inline gboolean terminal_font_filter_monospace(
    const PangoFontFamily *family, const PangoFontFace *face, gpointer data
) {
    (void)face;
    (void)data;
    return pango_font_family_is_monospace((PangoFontFamily *)family);
}

/// Restricts `chooser` to fixed-pitch families, the terminal's only usable
/// kind, as the macOS picker lists only those.
static inline void terminal_font_chooser_restrict_to_monospace(GtkFontChooser *chooser) {
    gtk_font_chooser_set_filter_func(chooser, terminal_font_filter_monospace, NULL, NULL);
}
