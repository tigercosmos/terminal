//
//  CGtkSupport.c
//  TerminalLinux
//

#include "CGtkSupport.h"

// MARK: - TerminalSwiftItem

struct _TerminalSwiftItem {
    GObject parent_instance;
    gpointer payload;
    GDestroyNotify release;
};

G_DEFINE_FINAL_TYPE(TerminalSwiftItem, terminal_swift_item, G_TYPE_OBJECT)

static void terminal_swift_item_finalize(GObject *object) {
    TerminalSwiftItem *self = TERMINAL_SWIFT_ITEM(object);
    // Cleared before the release runs, so a payload whose deinit somehow
    // reaches back into the item finds nothing to release twice.
    gpointer payload = g_steal_pointer(&self->payload);
    if (payload != NULL && self->release != NULL) self->release(payload);
    G_OBJECT_CLASS(terminal_swift_item_parent_class)->finalize(object);
}

static void terminal_swift_item_class_init(TerminalSwiftItemClass *klass) {
    G_OBJECT_CLASS(klass)->finalize = terminal_swift_item_finalize;
}

static void terminal_swift_item_init(TerminalSwiftItem *self) {}

TerminalSwiftItem *terminal_swift_item_new(gpointer payload, GDestroyNotify release) {
    TerminalSwiftItem *self = g_object_new(TERMINAL_TYPE_SWIFT_ITEM, NULL);
    self->payload = payload;
    self->release = release;
    return self;
}

gpointer terminal_swift_item_get_payload(gpointer item) {
    if (item == NULL || !TERMINAL_IS_SWIFT_ITEM(item)) return NULL;
    return TERMINAL_SWIFT_ITEM(item)->payload;
}

void terminal_swift_item_replace_payload(TerminalSwiftItem *self, gpointer payload) {
    g_return_if_fail(TERMINAL_IS_SWIFT_ITEM(self));
    gpointer old = self->payload;
    self->payload = payload;
    if (old != NULL && old != payload && self->release != NULL) self->release(old);
}

// MARK: - TerminalContainer

struct _TerminalContainer {
    GtkWidget parent_instance;
    TerminalContainerMeasure measure;
    TerminalContainerAllocate allocate;
    gpointer user_data;
    GDestroyNotify destroy;
};

G_DEFINE_FINAL_TYPE(TerminalContainer, terminal_container, GTK_TYPE_WIDGET)

static void terminal_container_dispose(GObject *object) {
    TerminalContainer *self = TERMINAL_CONTAINER(object);
    // A widget's children are its own to unparent: GTK does not do it for a
    // custom widget, and a child left parented to a dead widget is a leak at
    // best and a critical at worst.
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(GTK_WIDGET(self))) != NULL) {
        gtk_widget_unparent(child);
    }
    // Dispose can run more than once; the callbacks go with the first run so
    // a late size request never reaches a released Swift object.
    self->measure = NULL;
    self->allocate = NULL;
    gpointer user_data = g_steal_pointer(&self->user_data);
    if (user_data != NULL && self->destroy != NULL) self->destroy(user_data);
    self->destroy = NULL;
    G_OBJECT_CLASS(terminal_container_parent_class)->dispose(object);
}

// GTK calls these vfuncs only while the widget has no layout manager; with
// one set, `gtk_widget_measure` and `gtk_widget_allocate` go to it instead.
// So the container has none by default, and the fallbacks below do what a
// `GtkBinLayout` would.

static void terminal_container_measure(
    GtkWidget *widget, GtkOrientation orientation, int for_size,
    int *minimum, int *natural, int *minimum_baseline, int *natural_baseline
) {
    TerminalContainer *self = TERMINAL_CONTAINER(widget);
    int measured_minimum = 0, measured_natural = 0;
    if (self->measure != NULL) {
        self->measure(widget, orientation, for_size, &measured_minimum, &measured_natural, self->user_data);
    } else {
        for (GtkWidget *child = gtk_widget_get_first_child(widget); child != NULL;
             child = gtk_widget_get_next_sibling(child)) {
            if (!gtk_widget_should_layout(child)) continue;
            int child_minimum = 0, child_natural = 0;
            gtk_widget_measure(child, orientation, for_size, &child_minimum, &child_natural, NULL, NULL);
            measured_minimum = MAX(measured_minimum, child_minimum);
            measured_natural = MAX(measured_natural, child_natural);
        }
    }
    *minimum = measured_minimum;
    // GTK asserts natural >= minimum; a Swift layout that forgets is clamped
    // here rather than failing the size request.
    *natural = MAX(measured_minimum, measured_natural);
    *minimum_baseline = -1;
    *natural_baseline = -1;
}

static void terminal_container_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    TerminalContainer *self = TERMINAL_CONTAINER(widget);
    if (self->allocate != NULL) {
        self->allocate(widget, width, height, baseline, self->user_data);
        return;
    }
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child != NULL;
         child = gtk_widget_get_next_sibling(child)) {
        if (gtk_widget_should_layout(child)) gtk_widget_allocate(child, width, height, baseline, NULL);
    }
}

// A plain GtkWidget never expands; a container should when a child does, as
// GtkBox does, or a pane grid inside a box would sit at its minimum size.
static void terminal_container_compute_expand(GtkWidget *widget, gboolean *hexpand, gboolean *vexpand) {
    gboolean horizontal = FALSE, vertical = FALSE;
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child != NULL;
         child = gtk_widget_get_next_sibling(child)) {
        horizontal = horizontal || gtk_widget_compute_expand(child, GTK_ORIENTATION_HORIZONTAL);
        vertical = vertical || gtk_widget_compute_expand(child, GTK_ORIENTATION_VERTICAL);
    }
    *hexpand = horizontal;
    *vexpand = vertical;
}

static GtkSizeRequestMode terminal_container_get_request_mode(GtkWidget *widget) {
    // Frames come from a model, not from children's height-for-width.
    return GTK_SIZE_REQUEST_CONSTANT_SIZE;
}

static void terminal_container_class_init(TerminalContainerClass *klass) {
    GObjectClass *object_class = G_OBJECT_CLASS(klass);
    GtkWidgetClass *widget_class = GTK_WIDGET_CLASS(klass);
    object_class->dispose = terminal_container_dispose;
    widget_class->measure = terminal_container_measure;
    widget_class->size_allocate = terminal_container_size_allocate;
    widget_class->compute_expand = terminal_container_compute_expand;
    widget_class->get_request_mode = terminal_container_get_request_mode;
    gtk_widget_class_set_css_name(widget_class, "terminal-container");
    gtk_widget_class_set_accessible_role(widget_class, GTK_ACCESSIBLE_ROLE_GROUP);
}

static void terminal_container_init(TerminalContainer *self) {}

GtkWidget *terminal_container_new(
    TerminalContainerMeasure measure, TerminalContainerAllocate allocate,
    gpointer user_data, GDestroyNotify destroy
) {
    TerminalContainer *self = g_object_new(TERMINAL_TYPE_CONTAINER, NULL);
    self->measure = measure;
    self->allocate = allocate;
    self->user_data = user_data;
    self->destroy = destroy;
    return GTK_WIDGET(self);
}

// MARK: - Properties

void terminal_object_set_bool(gpointer object, const char *property, gboolean value) {
    g_object_set(object, property, value, NULL);
}

void terminal_object_set_int(gpointer object, const char *property, int value) {
    g_object_set(object, property, value, NULL);
}

void terminal_object_set_uint(gpointer object, const char *property, guint value) {
    g_object_set(object, property, value, NULL);
}

void terminal_object_set_double(gpointer object, const char *property, double value) {
    g_object_set(object, property, value, NULL);
}

void terminal_object_set_string(gpointer object, const char *property, const char *value) {
    g_object_set(object, property, value, NULL);
}

int terminal_object_get_int(gpointer object, const char *property) {
    int value = 0;
    g_object_get(object, property, &value, NULL);
    return value;
}

// MARK: - Accessibility

void terminal_accessible_set_label(GtkAccessible *accessible, const char *label) {
    gtk_accessible_update_property(accessible, GTK_ACCESSIBLE_PROPERTY_LABEL, label, -1);
}

void terminal_accessible_set_description(GtkAccessible *accessible, const char *description) {
    gtk_accessible_update_property(accessible, GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, description, -1);
}

void terminal_accessible_set_expanded(GtkAccessible *accessible, gboolean expanded) {
    gtk_accessible_update_state(accessible, GTK_ACCESSIBLE_STATE_EXPANDED, expanded, -1);
}

void terminal_accessible_set_selected(GtkAccessible *accessible, gboolean selected) {
    gtk_accessible_update_state(accessible, GTK_ACCESSIBLE_STATE_SELECTED, selected, -1);
}

GtkWidget *terminal_box_new_with_role(GtkOrientation orientation, int spacing, GtkAccessibleRole role) {
    return g_object_new(GTK_TYPE_BOX, "orientation", orientation, "spacing", spacing, "accessible-role", role, NULL);
}

void terminal_accessible_set_labelled_by(GtkAccessible *accessible, GtkAccessible *label) {
    // The relation's value is a NULL-terminated list of accessibles.
    gtk_accessible_update_relation(accessible, GTK_ACCESSIBLE_RELATION_LABELLED_BY, label, NULL, -1);
}

// MARK: - Dialogs and actions

GtkWidget *terminal_message_dialog_new_typed(
    GtkWindow *parent, GtkMessageType type, const char *message, const char *detail
) {
    GtkWidget *dialog = gtk_message_dialog_new(
        parent, GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT, type, GTK_BUTTONS_NONE, "%s", message
    );
    if (detail != NULL && detail[0] != '\0') {
        gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(dialog), "%s", detail);
    }
    return dialog;
}

char *terminal_widget_class_dup_action_parameter_type(GtkWidget *widget, const char *action) {
    GtkWidgetClass *klass = GTK_WIDGET_GET_CLASS(widget);
    GType owner;
    const char *name;
    const GVariantType *parameter_type;
    const char *property;
    for (guint index = 0;
         gtk_widget_class_query_action(klass, index, &owner, &name, &parameter_type, &property);
         index++) {
        if (g_strcmp0(name, action) != 0) continue;
        return parameter_type != NULL ? g_variant_type_dup_string(parameter_type) : g_strdup("");
    }
    return NULL;
}
