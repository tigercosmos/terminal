//
//  terminal_alacritty.h
//  Terminal's Alacritty backend — C ABI over the `alacritty_terminal` crate.
//
//  Hand-maintained to match `src/lib.rs`. Layouts are `#[repr(C)]` on the Rust
//  side; keep field order and types in step when either changes.
//

#ifndef TERMINAL_ALACRITTY_H
#define TERMINAL_ALACRITTY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Event kinds delivered on the PTY thread. The host bounces them to the main
/// thread before touching any view state.
#define TERMINAL_EVENT_WAKEUP 0u
#define TERMINAL_EVENT_TITLE 1u
#define TERMINAL_EVENT_BELL 2u
#define TERMINAL_EVENT_EXIT 3u
#define TERMINAL_EVENT_CLIPBOARD_STORE 4u
#define TERMINAL_EVENT_CLIPBOARD_LOAD 5u
/// UTF-8 path, or `host\0path` when OSC 7 named a machine — which the host
/// must compare against its own before treating the path as one it can open.
#define TERMINAL_EVENT_WORKING_DIRECTORY 6u
/// Three bytes: state (0-4), percent (0-100), and whether percent is present.
#define TERMINAL_EVENT_PROGRESS 7u
#define TERMINAL_EVENT_NOTIFICATION 8u
/// OSC 133 semantic prompt and command lifecycle markers.
#define TERMINAL_EVENT_SHELL_PROMPT_START 9u
#define TERMINAL_EVENT_SHELL_COMMAND_START 10u
#define TERMINAL_EVENT_SHELL_COMMAND_EXECUTING 11u
/// Four-byte little-endian int32 exit code; -1 when the shell omitted it.
#define TERMINAL_EVENT_SHELL_COMMAND_FINISHED 12u
/// UTF-8 OSC 22 pointer-shape name — a CSS cursor keyword such as "pointer".
#define TERMINAL_EVENT_MOUSE_SHAPE 13u

/// Per-cell attributes in `TerminalCell.flags`.
#define TERMINAL_CELL_INVERSE (1u << 0)
#define TERMINAL_CELL_BOLD (1u << 1)
#define TERMINAL_CELL_ITALIC (1u << 2)
#define TERMINAL_CELL_UNDERLINE (1u << 3)
#define TERMINAL_CELL_STRIKEOUT (1u << 4)
#define TERMINAL_CELL_DIM (1u << 5)
#define TERMINAL_CELL_HIDDEN (1u << 6)
#define TERMINAL_CELL_WIDE (1u << 7)
#define TERMINAL_CELL_WIDE_SPACER (1u << 8)
#define TERMINAL_CELL_SELECTED (1u << 9)

/// Bits returned by `terminal_alacritty_mode`.
#define TERMINAL_MODE_APP_CURSOR (1u << 0)
#define TERMINAL_MODE_APP_KEYPAD (1u << 1)
#define TERMINAL_MODE_ALT_SCREEN (1u << 2)
#define TERMINAL_MODE_BRACKETED_PASTE (1u << 3)
#define TERMINAL_MODE_MOUSE (1u << 4)
#define TERMINAL_MODE_FOCUS_REPORTING (1u << 5)
#define TERMINAL_MODE_MOUSE_CLICK (1u << 6)
#define TERMINAL_MODE_MOUSE_DRAG (1u << 7)
#define TERMINAL_MODE_MOUSE_MOTION (1u << 8)
#define TERMINAL_MODE_SGR_MOUSE (1u << 9)
#define TERMINAL_MODE_ALTERNATE_SCROLL (1u << 10)

typedef struct TerminalHandle TerminalHandle;

typedef void (*TerminalEventCallback)(void *context, uint32_t kind, const uint8_t *data, size_t len);

typedef struct {
  /// Unicode scalar; a space when the cell is empty.
  uint32_t ch;
  /// Packed 0x00RRGGBB, already resolved through the palette.
  uint32_t fg;
  uint32_t bg;
  /// UTF-8 text in `TerminalSnapshot.text` when this cell has combining marks.
  uint32_t text_offset;
  uint16_t text_len;
  uint16_t flags;
} TerminalCell;

typedef struct {
  /// Inclusive viewport-relative cell bounds. Lines can be outside the
  /// viewport when a soft-wrapped URL begins or ends in scrollback.
  int32_t start_line;
  size_t start_column;
  int32_t end_line;
  size_t end_column;
} TerminalURLRange;

typedef struct {
  uint32_t palette[256];
  uint32_t foreground;
  uint32_t background;
  uint32_t cursor;
} AlacrittyPalette;

typedef struct {
  /// `columns * rows` cells in row-major order. Owned by the handle and valid
  /// only until the next call on it.
  const TerminalCell *cells;
  size_t columns;
  size_t rows;
  /// Viewport-relative cursor, or -1 when it should not be drawn.
  intptr_t cursor_line;
  intptr_t cursor_column;
  /// 0 block, 1 underline, 2 beam, 3 hollow block.
  uint32_t cursor_shape;
  uint32_t cursor_color;
  uint32_t background;
  bool cursor_blinking;
  /// UTF-8 backing for cells with a non-zero `text_len`.
  const uint8_t *text;
  size_t text_len;
  size_t display_offset;
  size_t total_lines;
  size_t screen_lines;
} TerminalSnapshot;

/// The row immediately below the viewport, used to fill the strip smooth
/// scrolling opens at the bottom edge when the grid slides part of a row.
typedef struct {
  /// `columns` cells owned by the handle and valid only until its next call.
  const TerminalCell *cells;
  size_t columns;
  /// UTF-8 backing for cells with a non-zero `text_len`. Separate from the
  /// snapshot's so fetching this row cannot invalidate a live snapshot.
  const uint8_t *text;
  size_t text_len;
} TerminalOverscanRow;

typedef struct {
  uint64_t placement_serial;
  uint32_t image_id;
  uint32_t placement_id;
  /// PNG bytes owned by the terminal handle and valid until its next FFI call.
  const uint8_t *png;
  size_t png_len;
  uint32_t image_width;
  uint32_t image_height;
  uint64_t image_generation;
  int32_t viewport_row;
  size_t column;
  uint32_t source_x;
  uint32_t source_y;
  uint32_t source_width;
  uint32_t source_height;
  uint32_t display_columns;
  uint32_t display_rows;
  uint32_t occupied_columns;
  uint32_t occupied_rows;
  uint32_t x_offset;
  uint32_t y_offset;
  int32_t z_index;
} TerminalKittyPlacement;

typedef struct {
  uint64_t revision;
  const TerminalKittyPlacement *placements;
  size_t placements_len;
} TerminalKittySnapshot;

typedef struct {
  const char *shell;
  const char *const *args;
  size_t args_len;
  const char *working_directory;
  /// `KEY=VALUE` pairs.
  const char *const *env;
  size_t env_len;
  uint16_t columns;
  uint16_t rows;
  uint16_t cell_width;
  uint16_t cell_height;
  size_t scrollback_lines;
  /// 0 block, 1 underline, 2 beam.
  uint8_t cursor_shape;
  bool cursor_blinking;
} TerminalConfig;

/// Spawns a shell on a new PTY and starts reading it. Returns NULL on failure.
/// `context` must outlive the handle.
TerminalHandle *terminal_alacritty_new(const TerminalConfig *config, const AlacrittyPalette *theme,
                                 TerminalEventCallback callback, void *context);

/// Stops the read loop and releases the handle.
void terminal_alacritty_free(TerminalHandle *handle);

/// PID of the shell, for the process panel and teardown signals.
int32_t terminal_alacritty_child_pid(TerminalHandle *handle);

/// Holds off the reaping of every shell the bridge started until
/// `terminal_alacritty_release_reaps`: an exited shell stays a zombie, so its
/// pid, and the id of the group it leads, is not handed out again meanwhile.
/// Waits for a reap in progress. For a check and a signal, on the thread that
/// then releases; not reentrant.
void terminal_alacritty_hold_reaps(void);
void terminal_alacritty_release_reaps(void);

/// PID of the PTY's foreground process group — the running job rather than the
/// shell that launched it. Falls back to the shell's own PID. 0 once the PTY has
/// closed — the shell has exited and been reaped — which can be before the host
/// hears of the exit.
int32_t terminal_alacritty_foreground_pid(TerminalHandle *handle);

void terminal_alacritty_write(TerminalHandle *handle, const uint8_t *bytes, size_t len);
/// Writes protocol input without moving the user's scrollback viewport.
void terminal_alacritty_write_control(TerminalHandle *handle, const uint8_t *bytes, size_t len);
/// Completes a pending OSC 52 clipboard read. `request_id` is the little-endian
/// UInt64 delivered with `TERMINAL_EVENT_CLIPBOARD_LOAD`.
void terminal_alacritty_resolve_clipboard(TerminalHandle *handle, uint64_t request_id,
                                      const uint8_t *bytes, size_t len, bool approved);
void terminal_alacritty_resize(TerminalHandle *handle, uint16_t columns, uint16_t rows,
                           uint16_t cell_width, uint16_t cell_height);
/// Scrolls by `delta` lines, positive toward older output.
void terminal_alacritty_scroll(TerminalHandle *handle, int32_t delta);
/// Puts the viewport `offset` lines above the live prompt.
void terminal_alacritty_scroll_to_offset(TerminalHandle *handle, size_t offset);

/// How many lines the viewport sits above the live prompt. Cheaper than a
/// snapshot, which rebuilds every visible cell.
size_t terminal_alacritty_display_offset(TerminalHandle *handle);
/// The viewport cell an input method's composition belongs at. Answers whether
/// or not the cursor is shown, and stays in the viewport when scrolled back.
void terminal_alacritty_composition_anchor(TerminalHandle *handle, intptr_t *line, intptr_t *column);
void terminal_alacritty_set_theme(TerminalHandle *handle, const AlacrittyPalette *theme);
/// Replaces the default cursor, unless the program selected its own with DECSCUSR.
void terminal_alacritty_set_cursor_style(TerminalHandle *handle, uint8_t shape, bool blinking);

/// `kind`: 0 simple, 1 semantic (word), 2 line — single, double, triple click.
void terminal_alacritty_selection_start(TerminalHandle *handle, int32_t line, size_t column,
                                    uint32_t kind, bool right_half);
void terminal_alacritty_selection_update(TerminalHandle *handle, int32_t line, size_t column,
                                     bool right_half);
/// Moves the loose end of an existing selection, as a shift-click does. False
/// means there was none, so the caller should start one instead.
bool terminal_alacritty_selection_extend(TerminalHandle *handle, int32_t line, size_t column,
                                     bool right_half);
void terminal_alacritty_selection_clear(TerminalHandle *handle);
void terminal_alacritty_select_all(TerminalHandle *handle);
bool terminal_alacritty_has_selection(TerminalHandle *handle);

/// Copies into `buffer`, returning bytes written — or the length required when
/// `buffer` is NULL or `capacity` is too small.
size_t terminal_alacritty_selection_text(TerminalHandle *handle, uint8_t *buffer, size_t capacity);

/// Whole buffer (or scrollback alone) as a styled VT stream, same length
/// protocol. ANSI attributes, truecolor, hyperlinks and combining marks are
/// retained so Terminal can restore history without flattening it.
size_t terminal_alacritty_buffer_text(TerminalHandle *handle, bool scrollback_only, uint8_t *buffer,
                                  size_t capacity);

/// The last `max_lines` lines of the whole-buffer stream above, byte for byte
/// what splitting it on "\n" and keeping its last `max_lines` pieces gives,
/// built from those rows alone. Same length protocol.
size_t terminal_alacritty_buffer_tail_text(TerminalHandle *handle, size_t max_lines, uint8_t *buffer,
                                       size_t capacity);

/// OSC 8 hyperlink or recognized plain-text URL under one viewport cell. Also
/// writes its inclusive cell bounds when `range` is non-NULL. The URL uses the
/// same length protocol as selection text; zero means neither kind was found.
size_t terminal_alacritty_url_at(TerminalHandle *handle, int32_t line, size_t column,
                             TerminalURLRange *range, uint8_t *buffer, size_t capacity);

/// Counts every literal match of `needle` in screen and scrollback. Regex
/// metacharacters are escaped, not interpreted.
size_t terminal_alacritty_find(TerminalHandle *handle, const char *needle);

/// Selects and reveals the next or previous match; returns its zero-based
/// index, or -1 when there are none.
intptr_t terminal_alacritty_find_step(TerminalHandle *handle, bool forward);

void terminal_alacritty_find_end(TerminalHandle *handle);

/// Whether the primary screen has rows above the viewport.
bool terminal_alacritty_has_scrollback(TerminalHandle *handle);

void terminal_alacritty_clear(TerminalHandle *handle);

/// Nothing changed; the host can drop the frame entirely.
#define TERMINAL_DAMAGE_NONE 0u
/// Only the listed rows changed.
#define TERMINAL_DAMAGE_PARTIAL 1u
/// Everything changed — a resize, a screen swap, a scroll.
#define TERMINAL_DAMAGE_FULL 2u

typedef struct {
  uint32_t kind;
  /// Viewport row indices, owned by the handle and valid only until the next
  /// call on it. Empty unless `kind` is TERMINAL_DAMAGE_PARTIAL.
  const size_t *rows;
  size_t rows_len;
} TerminalDamage;

/// Which viewport rows changed since the last call, resetting damage as it
/// goes. A wakeup only means bytes arrived — ask this before paying for a
/// snapshot, and rebuild only the rows it names.
void terminal_alacritty_take_damage(TerminalHandle *handle, TerminalDamage *out);

/// Whether a DEC synchronized update is still being buffered.
bool terminal_alacritty_synchronized_update(TerminalHandle *handle);

/// Fills `out` with the visible grid.
void terminal_alacritty_snapshot(TerminalHandle *handle, TerminalSnapshot *out);

/// Fills `out` with the row directly below the viewport. Returns false,
/// leaving `out` untouched, when the viewport already ends on the newest row
/// and no such line exists.
bool terminal_alacritty_overscan_row(TerminalHandle *handle, TerminalOverscanRow *out);

/// Fills `out` with visible Kitty image placements.
void terminal_alacritty_kitty_snapshot(TerminalHandle *handle, TerminalKittySnapshot *out);

/// `TERMINAL_MODE_*` bits.
uint32_t terminal_alacritty_mode(TerminalHandle *handle);

void terminal_alacritty_mark_exited(TerminalHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* TERMINAL_ALACRITTY_H */
