//
//  CGtkSupport.h
//  TerminalLinux
//
//  GObject types and helpers that have to be written in C: Swift can neither
//  declare a GObject subclass nor call GLib's variadic functions.
//
//  Panel code never calls these directly; `GtkInterop` wraps each one in
//  Swift. They are here, rather than in `CGtk`'s headers, because a GObject
//  type needs compiled code — a class struct and an init function — that a
//  system-library module cannot carry.
//

#ifndef TERMINAL_CGTK_SUPPORT_H
#define TERMINAL_CGTK_SUPPORT_H

// The same top-level header `CGtk`'s shim includes, so both modules see one
// set of GTK declarations, which Clang merges.
#include <adwaita.h>

G_BEGIN_DECLS

// MARK: - A Swift object in a GListModel

// A GObject that carries one retained Swift object, so a `GListStore` — which
// holds only GObjects — can list Swift values.
//
// Ownership: the item owns `payload` from `terminal_swift_item_new` on, and
// gives it back through `release` when it is finalized or the payload is
// replaced. The store owns the items. So a Swift object lives as long as any
// list model, list view or selection model still holds its item.
#define TERMINAL_TYPE_SWIFT_ITEM (terminal_swift_item_get_type())
G_DECLARE_FINAL_TYPE(TerminalSwiftItem, terminal_swift_item, TERMINAL, SWIFT_ITEM, GObject)

/// A new item (full reference) owning `payload`. `release` may be NULL for a
/// payload the item does not own.
TerminalSwiftItem *terminal_swift_item_new(gpointer payload, GDestroyNotify release);

/// The payload, still owned by the item. NULL when `item` is not a
/// `TerminalSwiftItem` — a model holding something else — which is checked
/// rather than trusted, since the pointer comes back from GTK untyped.
gpointer terminal_swift_item_get_payload(gpointer item);

/// Swaps in `payload`, releasing the old one with the item's `release`. For a
/// list update that keeps a row but changes which object stands behind it.
void terminal_swift_item_replace_payload(TerminalSwiftItem *self, gpointer payload);

// MARK: - A container widget laid out by Swift

// `GtkWidget` is abstract, and every concrete container in GTK lays its
// children out its own way. The split-pane grid places children at frames a
// model computes, so it needs a container that does nothing but hold children
// and ask someone else where they go.
//
// The callbacks get `user_data`, which `GtkCustomLayout`'s do not — the
// reason this is not just a `GtkCustomLayout` on some existing widget. A NULL
// callback falls back to what a `GtkBinLayout` does: the largest child's
// size, and every child gets the whole area. Setting a layout manager on the
// container replaces both callbacks, since GTK then skips the widget's own
// measure and allocate.
//
// Ownership: children are added with `gtk_widget_set_parent` and the container
// unparents whatever is left when it is disposed, which is what drops its
// references to them. `user_data` is released through `destroy` at dispose
// too, so a Swift layout object never outlives the widget it lays out.
#define TERMINAL_TYPE_CONTAINER (terminal_container_get_type())
G_DECLARE_FINAL_TYPE(TerminalContainer, terminal_container, TERMINAL, CONTAINER, GtkWidget)

/// `GtkWidgetClass.measure`, with the container's user data.
typedef void (*TerminalContainerMeasure)(
    GtkWidget *container, GtkOrientation orientation, int for_size,
    int *minimum, int *natural, gpointer user_data
);
/// `GtkWidgetClass.size_allocate`: allocate every child with
/// `gtk_widget_size_allocate`, in the container's coordinates.
typedef void (*TerminalContainerAllocate)(
    GtkWidget *container, int width, int height, int baseline, gpointer user_data
);

/// A new, floating container. Either callback may be NULL.
GtkWidget *terminal_container_new(
    TerminalContainerMeasure measure, TerminalContainerAllocate allocate,
    gpointer user_data, GDestroyNotify destroy
);

// MARK: - Properties without varargs

// `g_object_set`/`g_object_get` take a NULL-terminated vararg list. Each of
// these sets or reads one property of one fundamental type; a wrong name or
// type logs a GLib critical and changes nothing.

void terminal_object_set_bool(gpointer object, const char *property, gboolean value);
void terminal_object_set_int(gpointer object, const char *property, int value);
void terminal_object_set_uint(gpointer object, const char *property, guint value);
void terminal_object_set_double(gpointer object, const char *property, double value);
void terminal_object_set_string(gpointer object, const char *property, const char *value);
int terminal_object_get_int(gpointer object, const char *property);

// MARK: - Accessibility without varargs

// `gtk_accessible_update_property`, `_state` and `_relation` are variadic.
// These cover what the panels set: the label an icon-only control is read
// as, a description, whether a row is expanded or selected, and which label
// names a control.

void terminal_accessible_set_label(GtkAccessible *accessible, const char *label);
void terminal_accessible_set_description(GtkAccessible *accessible, const char *description);
void terminal_accessible_set_expanded(GtkAccessible *accessible, gboolean expanded);
void terminal_accessible_set_selected(GtkAccessible *accessible, gboolean selected);
void terminal_accessible_set_labelled_by(GtkAccessible *accessible, GtkAccessible *label);
/// A `GtkBox` with `role` for screen readers — a tab, a tab list. The role
/// is given at construction: GTK refuses to change it once the widget's
/// accessible has been realized.
GtkWidget *terminal_box_new_with_role(GtkOrientation orientation, int spacing, GtkAccessibleRole role);

// MARK: - Dialogs and actions

/// A modal `GtkMessageDialog` with no buttons yet, destroyed with its parent.
/// `message` and `detail` are shown verbatim — `gtk_message_dialog_new`
/// takes a printf format, so text is never passed as one. `detail` may be
/// NULL.
GtkWidget *terminal_message_dialog_new_typed(
    GtkWindow *parent, GtkMessageType type, const char *message, const char *detail
);

/// The parameter type `widget`'s class declares for the class action
/// `action` (installed with `gtk_widget_class_install_action`), as a
/// GVariant type string the caller frees; "" for a parameterless action,
/// NULL when the class has no such action. For checking the private actions
/// 4.6 offers in place of API it lacks, such as `list.scroll-to-item`.
char *terminal_widget_class_dup_action_parameter_type(GtkWidget *widget, const char *action);

G_END_DECLS

#endif
