//
//  shim-shell.h
//  Casts and type getters the app shell — window, sidebar, tabs, splits and
//  panels — needs. Included by shim.h.
//
//  Most of these types are opaque to Swift already (`G_DECLARE_FINAL_TYPE`
//  hides the struct), so a cast does not change what Swift can call; it adds
//  GObject's runtime check, which logs a critical on a wrong cast instead of
//  calling into the wrong class. Casts other pieces already declare —
//  scrolled window, popover, popover menu, dialog, message dialog, text view,
//  button, action group and map, menu model, drop target, gestures — are in
//  their headers and not repeated here.
//

// MARK: - GIO

static inline GListModel *terminal_g_list_model(gpointer instance) { return G_LIST_MODEL(instance); }
static inline GListStore *terminal_g_list_store(gpointer instance) { return G_LIST_STORE(instance); }
static inline GAction *terminal_g_action(gpointer instance) { return G_ACTION(instance); }
static inline GSimpleAction *terminal_g_simple_action(gpointer instance) { return G_SIMPLE_ACTION(instance); }
static inline GSimpleActionGroup *terminal_g_simple_action_group(gpointer instance) {
    return G_SIMPLE_ACTION_GROUP(instance);
}
static inline GMenu *terminal_g_menu(gpointer instance) { return G_MENU(instance); }

// MARK: - GTK lists

static inline GtkListView *terminal_gtk_list_view(gpointer instance) { return GTK_LIST_VIEW(instance); }
static inline GtkListItem *terminal_gtk_list_item(gpointer instance) { return GTK_LIST_ITEM(instance); }
static inline GtkListItemFactory *terminal_gtk_list_item_factory(gpointer instance) {
    return GTK_LIST_ITEM_FACTORY(instance);
}
static inline GtkSelectionModel *terminal_gtk_selection_model(gpointer instance) {
    return GTK_SELECTION_MODEL(instance);
}
static inline GtkSingleSelection *terminal_gtk_single_selection(gpointer instance) {
    return GTK_SINGLE_SELECTION(instance);
}
static inline GtkFlowBox *terminal_gtk_flow_box(gpointer instance) { return GTK_FLOW_BOX(instance); }
static inline GtkDropDown *terminal_gtk_drop_down(gpointer instance) { return GTK_DROP_DOWN(instance); }

// MARK: - GTK containers

static inline GtkPaned *terminal_gtk_paned(gpointer instance) { return GTK_PANED(instance); }
static inline GtkStack *terminal_gtk_stack(gpointer instance) { return GTK_STACK(instance); }
static inline GtkRevealer *terminal_gtk_revealer(gpointer instance) { return GTK_REVEALER(instance); }
static inline GtkCenterBox *terminal_gtk_center_box(gpointer instance) { return GTK_CENTER_BOX(instance); }
static inline GtkExpander *terminal_gtk_expander(gpointer instance) { return GTK_EXPANDER(instance); }
static inline GtkOrientable *terminal_gtk_orientable(gpointer instance) { return GTK_ORIENTABLE(instance); }

// MARK: - GTK controls

static inline GtkImage *terminal_gtk_image(gpointer instance) { return GTK_IMAGE(instance); }
static inline GtkPicture *terminal_gtk_picture(gpointer instance) { return GTK_PICTURE(instance); }
static inline GtkEditable *terminal_gtk_editable(gpointer instance) { return GTK_EDITABLE(instance); }
static inline GtkEntry *terminal_gtk_entry(gpointer instance) { return GTK_ENTRY(instance); }
static inline GtkSearchEntry *terminal_gtk_search_entry(gpointer instance) { return GTK_SEARCH_ENTRY(instance); }
static inline GtkEditableLabel *terminal_gtk_editable_label(gpointer instance) {
    return GTK_EDITABLE_LABEL(instance);
}
static inline GtkMenuButton *terminal_gtk_menu_button(gpointer instance) { return GTK_MENU_BUTTON(instance); }
static inline GtkToggleButton *terminal_gtk_toggle_button(gpointer instance) {
    return GTK_TOGGLE_BUTTON(instance);
}
static inline GtkCheckButton *terminal_gtk_check_button(gpointer instance) { return GTK_CHECK_BUTTON(instance); }
static inline GtkSwitch *terminal_gtk_switch(gpointer instance) { return GTK_SWITCH(instance); }
static inline GtkSpinButton *terminal_gtk_spin_button(gpointer instance) { return GTK_SPIN_BUTTON(instance); }
static inline GtkSpinner *terminal_gtk_spinner(gpointer instance) { return GTK_SPINNER(instance); }
static inline GtkTextBuffer *terminal_gtk_text_buffer(gpointer instance) { return GTK_TEXT_BUFFER(instance); }
static inline GtkAccessible *terminal_gtk_accessible(gpointer instance) { return GTK_ACCESSIBLE(instance); }
static inline GtkRoot *terminal_gtk_root(gpointer instance) { return GTK_ROOT(instance); }

// MARK: - GTK input and style

static inline GtkShortcutController *terminal_gtk_shortcut_controller(gpointer instance) {
    return GTK_SHORTCUT_CONTROLLER(instance);
}
static inline GtkGestureClick *terminal_gtk_gesture_click(gpointer instance) {
    return GTK_GESTURE_CLICK(instance);
}
static inline GtkGestureDrag *terminal_gtk_gesture_drag(gpointer instance) { return GTK_GESTURE_DRAG(instance); }
static inline GtkDragSource *terminal_gtk_drag_source(gpointer instance) { return GTK_DRAG_SOURCE(instance); }
static inline GtkStyleProvider *terminal_gtk_style_provider(gpointer instance) {
    return GTK_STYLE_PROVIDER(instance);
}
static inline GtkLayoutManager *terminal_gtk_layout_manager(gpointer instance) {
    return GTK_LAYOUT_MANAGER(instance);
}

// MARK: - libadwaita

static inline AdwApplication *terminal_gtk_adw_application(gpointer instance) { return ADW_APPLICATION(instance); }
static inline AdwTabView *terminal_gtk_adw_tab_view(gpointer instance) { return ADW_TAB_VIEW(instance); }
static inline AdwTabBar *terminal_gtk_adw_tab_bar(gpointer instance) { return ADW_TAB_BAR(instance); }
static inline AdwTabPage *terminal_gtk_adw_tab_page(gpointer instance) { return ADW_TAB_PAGE(instance); }
static inline AdwFlap *terminal_gtk_adw_flap(gpointer instance) { return ADW_FLAP(instance); }
static inline AdwBin *terminal_gtk_adw_bin(gpointer instance) { return ADW_BIN(instance); }
static inline AdwViewStack *terminal_gtk_adw_view_stack(gpointer instance) { return ADW_VIEW_STACK(instance); }
static inline AdwToastOverlay *terminal_gtk_adw_toast_overlay(gpointer instance) {
    return ADW_TOAST_OVERLAY(instance);
}
static inline AdwSplitButton *terminal_gtk_adw_split_button(gpointer instance) {
    return ADW_SPLIT_BUTTON(instance);
}
static inline AdwPreferencesWindow *terminal_gtk_adw_preferences_window(gpointer instance) {
    return ADW_PREFERENCES_WINDOW(instance);
}
static inline AdwPreferencesPage *terminal_gtk_adw_preferences_page(gpointer instance) {
    return ADW_PREFERENCES_PAGE(instance);
}
static inline AdwPreferencesGroup *terminal_gtk_adw_preferences_group(gpointer instance) {
    return ADW_PREFERENCES_GROUP(instance);
}
static inline AdwPreferencesRow *terminal_gtk_adw_preferences_row(gpointer instance) {
    return ADW_PREFERENCES_ROW(instance);
}
static inline AdwActionRow *terminal_gtk_adw_action_row(gpointer instance) { return ADW_ACTION_ROW(instance); }
static inline AdwComboRow *terminal_gtk_adw_combo_row(gpointer instance) { return ADW_COMBO_ROW(instance); }
static inline AdwExpanderRow *terminal_gtk_adw_expander_row(gpointer instance) {
    return ADW_EXPANDER_ROW(instance);
}

// MARK: - Types

// `G_TYPE_*` constants and `G_OBJECT_TYPE` are macros. `G_TYPE_STRING` and
// the GDK value types are in shim-clipboard.h.

static inline GType terminal_type_boolean(void) { return G_TYPE_BOOLEAN; }
static inline GType terminal_type_int(void) { return G_TYPE_INT; }
static inline GType terminal_type_uint(void) { return G_TYPE_UINT; }
static inline GType terminal_type_double(void) { return G_TYPE_DOUBLE; }
static inline GType terminal_type_object(void) { return G_TYPE_OBJECT; }
static inline GType terminal_object_type(gpointer instance) { return G_OBJECT_TYPE(instance); }
static inline const char *terminal_object_type_name(gpointer instance) { return G_OBJECT_TYPE_NAME(instance); }
static inline gboolean terminal_object_is_a(gpointer instance, GType type) {
    return instance != NULL && g_type_check_instance_is_a((GTypeInstance *)instance, type);
}
