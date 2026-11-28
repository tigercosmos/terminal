//
//  shim-clipboard.h
//  Casts and helpers only the clipboard code needs. Included by shim.h.
//
//  Swift cannot call C variadic functions, and GObject's type macros and
//  `G_VALUE_HOLDS` are function-like macros it does not import. Everything
//  below wraps one of those; none of it holds state.
//

static inline GtkDropTarget *terminal_gtk_drop_target(gpointer instance) { return GTK_DROP_TARGET(instance); }
static inline GtkPopover *terminal_gtk_popover(gpointer instance) { return GTK_POPOVER(instance); }
static inline GtkPopoverMenu *terminal_gtk_popover_menu(gpointer instance) { return GTK_POPOVER_MENU(instance); }
static inline GtkDialog *terminal_gtk_dialog(gpointer instance) { return GTK_DIALOG(instance); }
static inline GtkMessageDialog *terminal_gtk_message_dialog(gpointer instance) {
    return GTK_MESSAGE_DIALOG(instance);
}
static inline GtkTextView *terminal_gtk_text_view(gpointer instance) { return GTK_TEXT_VIEW(instance); }
static inline GtkScrolledWindow *terminal_gtk_scrolled_window(gpointer instance) {
    return GTK_SCROLLED_WINDOW(instance);
}
static inline GtkButton *terminal_gtk_button(gpointer instance) { return GTK_BUTTON(instance); }
static inline GActionGroup *terminal_g_action_group(gpointer instance) { return G_ACTION_GROUP(instance); }
static inline GActionMap *terminal_g_action_map(gpointer instance) { return G_ACTION_MAP(instance); }
static inline GMenuModel *terminal_g_menu_model(gpointer instance) { return G_MENU_MODEL(instance); }

static inline GType terminal_type_string(void) { return G_TYPE_STRING; }
static inline GType terminal_type_file_list(void) { return GDK_TYPE_FILE_LIST; }
static inline GType terminal_type_texture(void) { return GDK_TYPE_TEXTURE; }

static inline gboolean terminal_value_holds(const GValue *value, GType type) {
    return value != NULL && G_VALUE_HOLDS(value, type);
}

/// The local paths in a `GdkFileList` value, as a NULL-terminated array the
/// caller frees with `g_strfreev`. Files with no local path — an `http:` or
/// `sftp:` URI turned into a `GFile` — are left out, as the macOS view reads
/// only file URLs. `skipped`, when not NULL, counts what was left out.
static inline char **terminal_value_dup_file_paths(const GValue *value, int *skipped) {
    GPtrArray *paths = g_ptr_array_new();
    int left_out = 0;
    if (terminal_value_holds(value, GDK_TYPE_FILE_LIST)) {
        for (GSList *node = g_value_get_boxed(value); node != NULL; node = node->next) {
            char *path = G_IS_FILE(node->data) ? g_file_get_path(G_FILE(node->data)) : NULL;
            if (path != NULL) {
                g_ptr_array_add(paths, path);
            } else {
                left_out += 1;
            }
        }
    }
    g_ptr_array_add(paths, NULL);
    if (skipped != NULL) *skipped = left_out;
    return (char **)g_ptr_array_free(paths, FALSE);
}

/// Fills an uninitialized `GValue` with a `GdkFileList` of these paths, as a
/// drag from a file manager delivers it.
static inline void terminal_value_init_file_list(GValue *value, const char *const *paths) {
    GSList *files = NULL;
    for (const char *const *path = paths; path != NULL && *path != NULL; path++) {
        files = g_slist_prepend(files, g_file_new_for_path(*path));
    }
    g_value_init(value, GDK_TYPE_FILE_LIST);
    g_value_take_boxed(value, g_slist_reverse(files));
}

/// Emits `GtkDropTarget::drop` the way GTK does when a drag is released over
/// the widget: every handler runs and the first true return wins.
static inline gboolean terminal_drop_target_emit_drop(
    GtkDropTarget *target, const GValue *value, double x, double y
) {
    gboolean handled = FALSE;
    g_signal_emit_by_name(target, "drop", value, x, y, &handled);
    return handled;
}

/// A modal warning with no buttons yet, `message` and `detail` shown
/// verbatim. `gtk_message_dialog_new` takes a printf format, so text is never
/// passed as one.
static inline GtkWidget *terminal_message_dialog_new(
    GtkWindow *parent, const char *message, const char *detail
) {
    GtkWidget *dialog = gtk_message_dialog_new(
        parent, GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT,
        GTK_MESSAGE_WARNING, GTK_BUTTONS_NONE, "%s", message
    );
    gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(dialog), "%s", detail);
    return dialog;
}

/// A string property, copied for the caller to `g_free`; NULL when unset.
static inline char *terminal_object_dup_string(gpointer object, const char *property) {
    char *value = NULL;
    g_object_get(object, property, &value, NULL);
    return value;
}

/// A string attribute of a menu item — its label or action — copied for the
/// caller to `g_free`; NULL when the item has none.
static inline char *terminal_menu_item_dup_string(GMenuModel *model, int index, const char *attribute) {
    GVariant *value = g_menu_model_get_item_attribute_value(model, index, attribute, G_VARIANT_TYPE_STRING);
    if (value == NULL) return NULL;
    char *text = g_variant_dup_string(value, NULL);
    g_variant_unref(value);
    return text;
}

/// Whether `instance` is a `GtkDropTarget`: for finding the one on a widget
/// among the controllers `gtk_widget_observe_controllers` lists.
static inline gboolean terminal_is_drop_target(gpointer instance) {
    return instance != NULL && GTK_IS_DROP_TARGET(instance);
}

/// The whole of a text buffer, for the caller to `g_free`.
static inline char *terminal_text_buffer_dup_text(GtkTextBuffer *buffer) {
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    return gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
}
