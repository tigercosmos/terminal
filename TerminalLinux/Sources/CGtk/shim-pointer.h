//
//  shim-pointer.h
//  Casts and helpers only the pointer code needs. Included by shim.h.
//
//  Every GTK controller type is opaque, so Swift already sees each as an
//  `OpaquePointer`; these casts exist for GObject's runtime type check, which
//  logs a critical on a wrong cast instead of calling into the wrong class.
//

static inline GtkGesture *terminal_gtk_gesture(gpointer instance) { return GTK_GESTURE(instance); }
static inline GtkGestureSingle *terminal_gtk_gesture_single(gpointer instance) {
    return GTK_GESTURE_SINGLE(instance);
}
