//
//  shim.h
//  The GNOME stack as one Clang module, plus what Swift cannot import from it.
//
//  GObject's checked casts (GTK_WINDOW(x) and friends) are function-like
//  macros, which Swift does not import. Each is wrapped in a static inline
//  function here so Swift still gets the runtime type check — a wrong cast
//  logs a GLib critical instead of corrupting memory.
//
//  epoxy publishes GL entry points as `#define glClear epoxy_glClear` over
//  function-pointer variables. Swift sees the variables but not the macros,
//  so Swift code calls `epoxy_glClear!(…)`. The pointers are never NULL —
//  epoxy initializes each to a resolver stub — which is what makes the
//  unwrap safe.
//

// epoxy must come before anything that could pull in a system GL header.
#include <epoxy/gl.h>
#include <adwaita.h>
#include <pango/pangocairo.h>
// Pango's fontconfig backend, so the pane can register its bundled fonts with
// fontconfig directly. Pango links fontconfig already; the module map links it
// by name as well, since the pane now calls it.
#include <fontconfig/fontconfig.h>
#include <pango/pangofc-fontmap.h>
#include <glib-unix.h>
#include <sys/syscall.h>
#include <unistd.h>

static inline GObject *terminal_gtk_object(gpointer instance) { return G_OBJECT(instance); }
static inline GApplication *terminal_gtk_application(gpointer instance) { return G_APPLICATION(instance); }
static inline GtkApplication *terminal_gtk_gtk_application(gpointer instance) { return GTK_APPLICATION(instance); }
static inline GtkWidget *terminal_gtk_widget(gpointer instance) { return GTK_WIDGET(instance); }
static inline GtkWindow *terminal_gtk_window(gpointer instance) { return GTK_WINDOW(instance); }
static inline GtkBox *terminal_gtk_box(gpointer instance) { return GTK_BOX(instance); }
static inline GtkGLArea *terminal_gtk_gl_area(gpointer instance) { return GTK_GL_AREA(instance); }
static inline GtkOverlay *terminal_gtk_overlay(gpointer instance) { return GTK_OVERLAY(instance); }
static inline GtkLabel *terminal_gtk_label(gpointer instance) { return GTK_LABEL(instance); }
static inline GtkIMContext *terminal_gtk_im_context(gpointer instance) { return GTK_IM_CONTEXT(instance); }
static inline GtkEventController *terminal_gtk_event_controller(gpointer instance) {
    return GTK_EVENT_CONTROLLER(instance);
}
static inline GtkEventControllerKey *terminal_gtk_event_controller_key(gpointer instance) {
    return GTK_EVENT_CONTROLLER_KEY(instance);
}
static inline AdwApplicationWindow *terminal_gtk_adw_application_window(gpointer instance) {
    return ADW_APPLICATION_WINDOW(instance);
}
static inline AdwHeaderBar *terminal_gtk_adw_header_bar(gpointer instance) {
    return ADW_HEADER_BAR(instance);
}
static inline AdwWindowTitle *terminal_gtk_adw_window_title(gpointer instance) {
    return ADW_WINDOW_TITLE(instance);
}
static inline AdwStatusPage *terminal_gtk_adw_status_page(gpointer instance) {
    return ADW_STATUS_PAGE(instance);
}

// Casts and helpers that belong to one piece of the pane live beside this
// file, one header per piece, so two people adding to the interop at once
// never edit the same lines.
#include "shim-pointer.h"
#include "shim-clipboard.h"
#include "shim-pane.h"
#include "shim-shell.h"
#include "shim-sidebar.h"
#include "shim-settings.h"
#include "shim-source.h"
#include "shim-diff.h"
#include "shim-git.h"
#include "shim-files.h"
#include "shim-app.h"
#include "shim-webkit.h"

// GDK's X11 backend, by hand rather than through <gdk/x11/gdkx.h>: that
// header brings Xlib into the module, whose `None`, `Bool`, `Status`,
// `Window` and `Cursor` would shadow names every Swift file here uses. These
// are stable GDK 4 exports (gdkx11surface.h); `Window` is an unsigned long.
GType gdk_x11_surface_get_type(void);
unsigned long gdk_x11_surface_get_xid(GdkSurface *surface);
void gdk_x11_surface_set_user_time(GdkSurface *surface, guint32 timestamp);
guint32 gdk_x11_get_server_time(GdkSurface *surface);
guint32 gdk_x11_display_get_user_time(GdkDisplay *display);

/// Whether `surface` belongs to GDK's X11 backend, the only one where the X11
/// calls above mean anything.
static inline gboolean terminal_gdk_surface_is_x11(GdkSurface *surface) {
    return surface != NULL
        && g_type_check_instance_is_a((GTypeInstance *)surface, gdk_x11_surface_get_type());
}

/// `pidfd_open(2)`: a descriptor that polls readable once `pid` has exited.
/// `syscall` is variadic, which Swift cannot call. -1 with errno on failure.
static inline int terminal_pidfd_open(pid_t pid) {
    return (int)syscall(SYS_pidfd_open, pid, 0);
}
