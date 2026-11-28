//
//  shim-sidebar.h
//  Casts and helpers the projects sidebar and the tab strip need beyond
//  shim-shell.h. Included by shim.h.
//

static inline GtkListBox *terminal_gtk_list_box(gpointer instance) { return GTK_LIST_BOX(instance); }
static inline GtkListBoxRow *terminal_gtk_list_box_row(gpointer instance) { return GTK_LIST_BOX_ROW(instance); }
static inline GtkFileChooser *terminal_gtk_file_chooser(gpointer instance) { return GTK_FILE_CHOOSER(instance); }
static inline GtkNativeDialog *terminal_gtk_native_dialog(gpointer instance) { return GTK_NATIVE_DIALOG(instance); }
static inline GtkShortcut *terminal_gtk_shortcut(gpointer instance) { return GTK_SHORTCUT(instance); }

/// Whether `instance` is a `GtkShortcut` — the items a shortcut controller's
/// list model holds, which tests walk to see which keys a widget binds.
static inline gboolean terminal_is_shortcut(gpointer instance) {
    return instance != NULL && GTK_IS_SHORTCUT(instance);
}

/// Emits `AdwTabView::setup-menu` for `page` (NULL once the menu closes), as
/// the tab bar does before it shows a tab's context menu. The signal is
/// variadic to emit, so tests reach it through here.
static inline void terminal_tab_view_emit_setup_menu(AdwTabView *view, AdwTabPage *page) {
    g_signal_emit_by_name(view, "setup-menu", page);
}
