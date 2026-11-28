//
//  shim-files.h
//  Helpers the Files panel needs beyond shim-shell.h and shim-clipboard.h.
//  Included by shim.h.
//

/// Hides `accessible` from assistive technologies, or shows it again:
/// `gtk_accessible_update_state` is variadic, which Swift cannot call. For a
/// decoration whose meaning is already in its row's accessible name.
static inline void terminal_accessible_set_hidden(GtkAccessible *accessible, gboolean hidden) {
    gtk_accessible_update_state(accessible, GTK_ACCESSIBLE_STATE_HIDDEN, hidden, -1);
}

/// A content provider offering `paths` as a `GdkFileList`, which GDK also
/// serializes as `text/uri-list` for other applications — what a row of the
/// file tree offers when dragged. Full reference, as `GtkDragSource::prepare`
/// wants it.
static inline GdkContentProvider *terminal_file_list_provider_new(const char *const *paths) {
    GSList *files = NULL;
    for (const char *const *path = paths; path != NULL && *path != NULL; path++) {
        files = g_slist_prepend(files, g_file_new_for_path(*path));
    }
    GValue value = G_VALUE_INIT;
    g_value_init(&value, GDK_TYPE_FILE_LIST);
    g_value_take_boxed(&value, g_slist_reverse(files));
    GdkContentProvider *provider = gdk_content_provider_new_for_value(&value);
    g_value_unset(&value);
    return provider;
}

/// The local paths a content provider holds as a `GdkFileList`, as a
/// NULL-terminated array the caller frees with `g_strfreev`; NULL when it
/// holds none. For checking what a drag would deliver without dropping it.
static inline char **terminal_content_provider_dup_file_paths(GdkContentProvider *provider) {
    GValue value = G_VALUE_INIT;
    g_value_init(&value, GDK_TYPE_FILE_LIST);
    if (!gdk_content_provider_get_value(provider, &value, NULL)) {
        g_value_unset(&value);
        return NULL;
    }
    GPtrArray *paths = g_ptr_array_new();
    for (GSList *node = g_value_get_boxed(&value); node != NULL; node = node->next) {
        char *path = G_IS_FILE(node->data) ? g_file_get_path(G_FILE(node->data)) : NULL;
        if (path != NULL) g_ptr_array_add(paths, path);
    }
    g_ptr_array_add(paths, NULL);
    g_value_unset(&value);
    return (char **)g_ptr_array_free(paths, FALSE);
}
