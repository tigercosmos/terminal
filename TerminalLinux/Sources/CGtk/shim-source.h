//
//  shim-source.h
//  GtkSourceView 5: the editor's and the diff view's text widget.
//
//  Part of this module rather than one of its own: a second module would
//  import GTK's headers a second time, and Swift would then see every GTK
//  type twice. A SwiftPM system-library target takes one pkg-config name,
//  though, and this module's is libadwaita's, which says nothing of where
//  GtkSourceView lives — the sibling target `CGtkSourceFlags` exists only to
//  carry that, and every target that imports `CGtk` depends on it.
//

#include <gtksourceview/gtksource.h>

static inline GtkSourceView *terminal_gtk_source_view(gpointer instance) { return GTK_SOURCE_VIEW(instance); }
static inline GtkSourceBuffer *terminal_gtk_source_buffer(gpointer instance) { return GTK_SOURCE_BUFFER(instance); }
