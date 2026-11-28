//
//  shim-git.h
//  Casts the Git panel needs beyond shim-shell.h. Included by shim.h.
//

/// The commit split button and the panel's other buttons name their actions
/// (`git.commit-primary`) through `GtkActionable`, so a disabled action greys
/// out the button — for `AdwSplitButton`, only its main half, which is what
/// keeps the commit options reachable while Commit has nothing to do.
static inline GtkActionable *terminal_gtk_actionable(gpointer instance) { return GTK_ACTIONABLE(instance); }

/// `G_VARIANT_TYPE_STRING` is a cast macro Swift does not import: the
/// parameter type of an action that takes a remote's name.
static inline const GVariantType *terminal_variant_type_string(void) { return G_VARIANT_TYPE_STRING; }

/// Emits `GtkButton::clicked`, as a click does. GTK 4 has no
/// `gtk_button_clicked`, `g_signal_emit_by_name` is variadic, and
/// `gtk_widget_activate` on a button only starts its press animation — it
/// clicks a quarter second later, and only once the button is realized —
/// so the tests, which never show a window, click through here.
static inline void terminal_button_emit_clicked(GtkButton *button) {
    g_signal_emit_by_name(button, "clicked");
}
