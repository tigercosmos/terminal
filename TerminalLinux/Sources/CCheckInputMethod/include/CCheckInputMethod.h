//
//  CCheckInputMethod.h
//  TerminalLinux
//
//  An input method for the checks: one that composes the way a Chinese
//  phonetic input method does, with no daemon, engine or dictionary behind
//  it. A real one (fcitx5, IBus) cannot be assumed on the machine a check
//  runs on, and without one nothing ever sends the pane a composition
//  through the keys — the path a person typing Chinese uses on every press.
//
//  Not a piece of the app: only the checks link it. It is C because a
//  GtkIMContext is a GObject subclass, which Swift cannot declare.
//

#ifndef TERMINAL_CCHECK_INPUT_METHOD_H
#define TERMINAL_CCHECK_INPUT_METHOD_H

// The same top-level header `CGtk`'s shim includes, so both modules see one
// set of GTK declarations, which Clang merges.
#include <adwaita.h>

G_BEGIN_DECLS

// Puts the check's input method behind `multicontext` — the pane's own
// GtkIMMulticontext, so everything between the key and the pane is GTK's —
// or, with `enabled` false, gives the multicontext back to the default.
//
// What it does with a key press, modifiers aside:
//   a–z        adds one Bopomofo letter to the composition (a is ㄅ, b is ㄆ…)
//   BackSpace  takes the last one away, while composing
//   Return     commits the composition, while composing, and sends no newline
//   Escape     abandons it, while composing
// Every other key is declined, as is every key release.
void terminal_check_input_method_use(GtkIMContext *multicontext, gboolean enabled);

// How many times the input method has been told where the cursor is, since
// the program started. An input method moves its candidate window each time.
int terminal_check_input_method_cursor_updates(void);

// Where it was last told the cursor is; false if it never was.
gboolean terminal_check_input_method_cursor_location(GdkRectangle *location);

G_END_DECLS

#endif
