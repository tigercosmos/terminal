//
//  CCheckInputMethod.c
//  TerminalLinux
//

#include "CCheckInputMethod.h"
// The extension point's name: gtk.h leaves this header to those who write an
// input method.
#include <gtk/gtkimmodule.h>

#define TERMINAL_CHECK_INPUT_METHOD_ID "terminal-check"

// What the last cursor report was, for whichever instance took it: a check
// drives one pane at a time, and the multicontext makes and drops instances
// as it pleases.
static int cursor_updates = 0;
static gboolean has_cursor_location = FALSE;
static GdkRectangle cursor_location;

#define TERMINAL_TYPE_CHECK_INPUT_METHOD (terminal_check_input_method_get_type())
G_DECLARE_FINAL_TYPE(TerminalCheckInputMethod, terminal_check_input_method, TERMINAL, CHECK_INPUT_METHOD, GtkIMContext)

struct _TerminalCheckInputMethod {
    GtkIMContext parent_instance;
    GString *composition;
};

G_DEFINE_FINAL_TYPE(TerminalCheckInputMethod, terminal_check_input_method, GTK_TYPE_IM_CONTEXT)

// The signals in the order GTK's own input methods send them: a start before
// the first change, an end after the change that empties it.
static void composition_changed(TerminalCheckInputMethod *self, gboolean was_empty) {
    if (was_empty && self->composition->len > 0) g_signal_emit_by_name(self, "preedit-start");
    g_signal_emit_by_name(self, "preedit-changed");
    if (!was_empty && self->composition->len == 0) g_signal_emit_by_name(self, "preedit-end");
}

static void clear_composition(TerminalCheckInputMethod *self) {
    if (self->composition->len == 0) return;
    g_string_truncate(self->composition, 0);
    composition_changed(self, FALSE);
}

static gboolean terminal_check_input_method_filter_keypress(GtkIMContext *context, GdkEvent *event) {
    TerminalCheckInputMethod *self = TERMINAL_CHECK_INPUT_METHOD(context);
    if (gdk_event_get_event_type(event) != GDK_KEY_PRESS) return FALSE;
    GdkModifierType held = gdk_event_get_modifier_state(event)
        & (GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_SUPER_MASK | GDK_HYPER_MASK | GDK_META_MASK);
    if (held != 0) return FALSE;

    guint keyval = gdk_key_event_get_keyval(event);
    gboolean composing = self->composition->len > 0;
    if (keyval >= GDK_KEY_a && keyval <= GDK_KEY_z) {
        // U+3105 ㄅ onward: 26 of the 37 Bopomofo letters, one per key.
        g_string_append_unichar(self->composition, 0x3105 + (keyval - GDK_KEY_a));
        composition_changed(self, !composing);
        return TRUE;
    }
    if (!composing) return FALSE;
    switch (keyval) {
    case GDK_KEY_BackSpace: {
        const char *last = g_utf8_find_prev_char(self->composition->str,
                                                 self->composition->str + self->composition->len);
        g_string_truncate(self->composition, last - self->composition->str);
        composition_changed(self, FALSE);
        return TRUE;
    }
    case GDK_KEY_Return:
    case GDK_KEY_KP_Enter: {
        // Emptied before the commit, as fcitx5 and IBus do: whoever takes
        // the text must not still see it as uncommitted.
        char *text = g_strdup(self->composition->str);
        clear_composition(self);
        g_signal_emit_by_name(self, "commit", text);
        g_free(text);
        return TRUE;
    }
    case GDK_KEY_Escape:
        clear_composition(self);
        return TRUE;
    default:
        return FALSE;
    }
}

static void terminal_check_input_method_get_preedit_string(
    GtkIMContext *context, char **text, PangoAttrList **attributes, int *cursor
) {
    TerminalCheckInputMethod *self = TERMINAL_CHECK_INPUT_METHOD(context);
    if (text != NULL) *text = g_strdup(self->composition->str);
    if (attributes != NULL) {
        *attributes = pango_attr_list_new();
        PangoAttribute *underline = pango_attr_underline_new(PANGO_UNDERLINE_SINGLE);
        underline->start_index = 0;
        underline->end_index = self->composition->len;
        pango_attr_list_insert(*attributes, underline);
    }
    if (cursor != NULL) *cursor = g_utf8_strlen(self->composition->str, -1);
}

static void terminal_check_input_method_set_cursor_location(GtkIMContext *context, GdkRectangle *area) {
    (void)context;
    cursor_updates += 1;
    has_cursor_location = TRUE;
    cursor_location = *area;
}

static void terminal_check_input_method_reset(GtkIMContext *context) {
    clear_composition(TERMINAL_CHECK_INPUT_METHOD(context));
}

static void terminal_check_input_method_finalize(GObject *object) {
    TerminalCheckInputMethod *self = TERMINAL_CHECK_INPUT_METHOD(object);
    g_string_free(self->composition, TRUE);
    G_OBJECT_CLASS(terminal_check_input_method_parent_class)->finalize(object);
}

static void terminal_check_input_method_class_init(TerminalCheckInputMethodClass *klass) {
    GtkIMContextClass *context_class = GTK_IM_CONTEXT_CLASS(klass);
    context_class->filter_keypress = terminal_check_input_method_filter_keypress;
    context_class->get_preedit_string = terminal_check_input_method_get_preedit_string;
    context_class->set_cursor_location = terminal_check_input_method_set_cursor_location;
    context_class->reset = terminal_check_input_method_reset;
    G_OBJECT_CLASS(klass)->finalize = terminal_check_input_method_finalize;
}

static void terminal_check_input_method_init(TerminalCheckInputMethod *self) {
    self->composition = g_string_new(NULL);
}

void terminal_check_input_method_use(GtkIMContext *multicontext, gboolean enabled) {
    static gsize registered = 0;
    if (g_once_init_enter(&registered)) {
        // GTK finds an input method by name among the implementations of
        // this extension point, which is where its loadable modules put
        // theirs. Implemented from inside the program, there is no module
        // to install. GTK registers the point when it starts; registering
        // it again is harmless and makes the order not matter.
        GIOExtensionPoint *point = g_io_extension_point_register(GTK_IM_MODULE_EXTENSION_POINT_NAME);
        g_io_extension_point_set_required_type(point, GTK_TYPE_IM_CONTEXT);
        g_io_extension_point_implement(
            GTK_IM_MODULE_EXTENSION_POINT_NAME, TERMINAL_TYPE_CHECK_INPUT_METHOD,
            TERMINAL_CHECK_INPUT_METHOD_ID, 0
        );
        g_once_init_leave(&registered, 1);
    }
    gtk_im_multicontext_set_context_id(
        GTK_IM_MULTICONTEXT(multicontext), enabled ? TERMINAL_CHECK_INPUT_METHOD_ID : NULL
    );
}

int terminal_check_input_method_cursor_updates(void) { return cursor_updates; }

gboolean terminal_check_input_method_cursor_location(GdkRectangle *location) {
    if (!has_cursor_location) return FALSE;
    *location = cursor_location;
    return TRUE;
}
