//
//  shim-app.h
//  Casts the app and its integration pass need that no other shim has.
//

static inline GtkEventControllerFocus *terminal_gtk_event_controller_focus(gpointer instance) {
    return GTK_EVENT_CONTROLLER_FOCUS(instance);
}
