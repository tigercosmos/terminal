//
//  shim-webkit.h
//  WebKitGTK 6.0: the browser pane's web view.
//
//  Part of this module for the reason shim-source.h gives: a module of its
//  own would import GTK's headers a second time. The include path comes from
//  the flags-only sibling target `CWebKitFlags`, as GtkSourceView's comes
//  from `CGtkSourceFlags`.
//

#include <webkit/webkit.h>

static inline WebKitWebView *terminal_webkit_web_view(gpointer instance) { return WEBKIT_WEB_VIEW(instance); }
static inline WebKitSettings *terminal_webkit_settings(gpointer instance) { return WEBKIT_SETTINGS(instance); }
static inline WebKitPolicyDecision *terminal_webkit_policy_decision(gpointer instance) {
    return WEBKIT_POLICY_DECISION(instance);
}
static inline WebKitNavigationPolicyDecision *terminal_webkit_navigation_policy_decision(gpointer instance) {
    return WEBKIT_NAVIGATION_POLICY_DECISION(instance);
}
static inline WebKitResponsePolicyDecision *terminal_webkit_response_policy_decision(gpointer instance) {
    return WEBKIT_RESPONSE_POLICY_DECISION(instance);
}
static inline WebKitPermissionRequest *terminal_webkit_permission_request(gpointer instance) {
    return WEBKIT_PERMISSION_REQUEST(instance);
}
static inline WebKitScriptDialog *terminal_webkit_script_dialog(gpointer instance) {
    return (WebKitScriptDialog *)instance;
}
static inline WebKitContextMenu *terminal_webkit_context_menu(gpointer instance) {
    return WEBKIT_CONTEXT_MENU(instance);
}
static inline WebKitHitTestResult *terminal_webkit_hit_test_result(gpointer instance) {
    return WEBKIT_HIT_TEST_RESULT(instance);
}
static inline WebKitDownload *terminal_webkit_download(gpointer instance) { return WEBKIT_DOWNLOAD(instance); }
static inline WebKitFileChooserRequest *terminal_webkit_file_chooser_request(gpointer instance) {
    return WEBKIT_FILE_CHOOSER_REQUEST(instance);
}
static inline WebKitAuthenticationRequest *terminal_webkit_authentication_request(gpointer instance) {
    return WEBKIT_AUTHENTICATION_REQUEST(instance);
}
static inline WebKitColorChooserRequest *terminal_webkit_color_chooser_request(gpointer instance) {
    return WEBKIT_COLOR_CHOOSER_REQUEST(instance);
}

/// A web view in `context`, on `session`, with `settings`: construct-only
/// properties, set through `g_object_new`, which is variadic and so out of
/// Swift's reach. Returns a floating reference, as `gtk_*_new` do.
static inline GtkWidget *terminal_webkit_web_view_new(
    WebKitWebContext *context, WebKitNetworkSession *session, WebKitSettings *settings
) {
    return GTK_WIDGET(g_object_new(
        WEBKIT_TYPE_WEB_VIEW, "web-context", context, "network-session", session, "settings", settings, NULL
    ));
}

/// Sends every request but those to loopback through `proxy_uri`, which the
/// checks point at a closed loopback port: nothing a page asks for can then
/// leave the machine.
static inline void terminal_webkit_network_session_route_all_but_loopback(
    WebKitNetworkSession *session, const char *proxy_uri
) {
    const char *const ignored[] = { "localhost", "127.0.0.1", "::1", NULL };
    WebKitNetworkProxySettings *proxy = webkit_network_proxy_settings_new(proxy_uri, ignored);
    webkit_network_session_set_proxy_settings(session, WEBKIT_NETWORK_PROXY_MODE_CUSTOM, proxy);
    webkit_network_proxy_settings_free(proxy);
}

// GTK casts the browser pane needs that no other shim has.
static inline GtkProgressBar *terminal_gtk_progress_bar(gpointer instance) { return GTK_PROGRESS_BAR(instance); }
static inline GdkPaintable *terminal_gdk_paintable(gpointer instance) { return GDK_PAINTABLE(instance); }

/// Whether the browser pane takes `drop` as the user's own files: offered
/// as a file list — or a URI list, which GDK reads as one — with an action
/// `target` allows, and either from another application (a file manager)
/// or, from this one, as a file list it holds natively (the file tree). A
/// drag a web page started is never one: its content is the bytes WebKit
/// was handed, links the page chose, and WebKit's own drop handling — the
/// page's rules — gets it. The format check is `GtkDropTarget`'s own,
/// repeated because a handler of `accept` replaces it.
static inline gboolean terminal_browser_drop_is_users_files(GtkDropTarget *target, GdkDrop *drop) {
    if ((gdk_drop_get_actions(drop) & gtk_drop_target_get_actions(target)) == 0) return FALSE;
    GdkContentFormats *wanted = gdk_content_formats_union_deserialize_mime_types(
        gdk_content_formats_new_for_gtype(GDK_TYPE_FILE_LIST)
    );
    gboolean offered = gdk_content_formats_match(wanted, gdk_drop_get_formats(drop));
    gdk_content_formats_unref(wanted);
    if (!offered) return FALSE;
    GdkDrag *drag = gdk_drop_get_drag(drop);
    if (drag == NULL) return TRUE;
    GdkContentProvider *content = gdk_drag_get_content(drag);
    if (content == NULL) return FALSE;
    GdkContentFormats *held = gdk_content_provider_ref_formats(content);
    gboolean files = gdk_content_formats_contain_gtype(held, GDK_TYPE_FILE_LIST);
    gdk_content_formats_unref(held);
    return files;
}

/// Every file's URI in a `GdkFileList` value, as a NULL-terminated array
/// the caller frees with `g_strfreev`: local files as `file:` URIs, and
/// anything else GDK made a `GFile` of — a dropped web link — as written.
static inline char **terminal_value_dup_file_uris(const GValue *value) {
    GPtrArray *uris = g_ptr_array_new();
    if (value != NULL && G_VALUE_HOLDS(value, GDK_TYPE_FILE_LIST)) {
        for (GSList *node = g_value_get_boxed(value); node != NULL; node = node->next) {
            if (G_IS_FILE(node->data)) g_ptr_array_add(uris, g_file_get_uri(G_FILE(node->data)));
        }
    }
    g_ptr_array_add(uris, NULL);
    return (char **)g_ptr_array_free(uris, FALSE);
}
