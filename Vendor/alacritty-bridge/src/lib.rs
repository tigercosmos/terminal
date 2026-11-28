//! C ABI over `alacritty_terminal` for Terminal's Alacritty backend.
//!
//! `alacritty_terminal` is emulation only — VT parser, grid, PTY, selection —
//! with no renderer of any kind. This crate owns the terminal state and the
//! PTY read loop, and hands Swift a flat snapshot of the visible grid to draw
//! with a Metal renderer backed by a CoreText glyph atlas. Everything that
//! would need a reply written back to the PTY (DSR, color queries, text-area
//! size) is answered here rather than crossing the boundary twice.
//!
//! Threading: the PTY read loop runs on its own thread and mutates the
//! terminal behind a `FairMutex`. Every `terminal_alacritty_*` entry point takes
//! that lock, so Swift may call them from the main thread while the loop runs.
//! The snapshot buffer is owned by the handle and is only valid until the next
//! call on that handle.

mod graphics_event_loop;
mod kitty_graphics;
mod kitty_graphics_tracking;

use std::borrow::Cow;
use std::collections::VecDeque;
use std::ffi::{c_char, c_void, CStr};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, RawFd};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use alacritty_terminal::event::{Event, EventListener, Notify, OnResize, WindowSize};
use alacritty_terminal::grid::{BidirectionalIterator, Dimensions, Scroll};
use alacritty_terminal::index::Direction;
use alacritty_terminal::index::{Boundary, Column, Line, Point, Side};
use alacritty_terminal::selection::{Selection, SelectionType};
use alacritty_terminal::sync::FairMutex;
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::color::Colors;
use alacritty_terminal::term::search::{Match, RegexIter, RegexSearch};
use alacritty_terminal::term::{Config, Osc52, Term, TermDamage, TermMode};
use alacritty_terminal::tty::{self, EventedPty, EventedReadWrite};
use alacritty_terminal::vte::ansi::{Color, CursorShape, CursorStyle, NamedColor, Rgb};
use polling::{Event as PollingEvent, PollMode, Poller};

use graphics_event_loop::{
    GraphicsEventLoop, GraphicsEventLoopSender, GraphicsMsg, GraphicsNotifier,
};
use kitty_graphics::{KittyGraphicsScreen, KittyGraphicsSize, KittyGraphicsStore};

// MARK: - C types

/// Event kinds pushed to Swift from the PTY thread. Swift bounces these onto
/// the main thread before touching any view state.
pub const TERMINAL_EVENT_WAKEUP: u32 = 0;
pub const TERMINAL_EVENT_TITLE: u32 = 1;
pub const TERMINAL_EVENT_BELL: u32 = 2;
pub const TERMINAL_EVENT_EXIT: u32 = 3;
pub const TERMINAL_EVENT_CLIPBOARD_STORE: u32 = 4;
pub const TERMINAL_EVENT_CLIPBOARD_LOAD: u32 = 5;
pub const TERMINAL_EVENT_WORKING_DIRECTORY: u32 = 6;
pub const TERMINAL_EVENT_PROGRESS: u32 = 7;
pub const TERMINAL_EVENT_NOTIFICATION: u32 = 8;
pub const TERMINAL_EVENT_SHELL_PROMPT_START: u32 = 9;
pub const TERMINAL_EVENT_SHELL_COMMAND_START: u32 = 10;
pub const TERMINAL_EVENT_SHELL_COMMAND_EXECUTING: u32 = 11;
pub const TERMINAL_EVENT_SHELL_COMMAND_FINISHED: u32 = 12;
pub const TERMINAL_EVENT_MOUSE_SHAPE: u32 = 13;

/// Per-cell attributes handed to the renderer. A subset of
/// `alacritty_terminal`'s `Flags` plus Terminal's own `SELECTED`.
pub const TERMINAL_CELL_INVERSE: u16 = 1 << 0;
pub const TERMINAL_CELL_BOLD: u16 = 1 << 1;
pub const TERMINAL_CELL_ITALIC: u16 = 1 << 2;
pub const TERMINAL_CELL_UNDERLINE: u16 = 1 << 3;
pub const TERMINAL_CELL_STRIKEOUT: u16 = 1 << 4;
pub const TERMINAL_CELL_DIM: u16 = 1 << 5;
pub const TERMINAL_CELL_HIDDEN: u16 = 1 << 6;
pub const TERMINAL_CELL_WIDE: u16 = 1 << 7;
pub const TERMINAL_CELL_WIDE_SPACER: u16 = 1 << 8;
pub const TERMINAL_CELL_SELECTED: u16 = 1 << 9;

/// Nothing changed; the host can drop the frame entirely.
pub const TERMINAL_DAMAGE_NONE: u32 = 0;
/// Only the listed rows changed.
pub const TERMINAL_DAMAGE_PARTIAL: u32 = 1;
/// Everything changed — a resize, a screen swap, a scroll.
pub const TERMINAL_DAMAGE_FULL: u32 = 2;

#[repr(C)]
pub struct TerminalDamage {
    pub kind: u32,
    /// Viewport row indices, owned by the handle and valid only until the next
    /// call on it. Empty unless `kind` is `TERMINAL_DAMAGE_PARTIAL`.
    pub rows: *const usize,
    pub rows_len: usize,
}

pub type TerminalEventCallback =
    extern "C" fn(context: *mut c_void, kind: u32, data: *const u8, len: usize);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct TerminalCell {
    /// Unicode scalar; a space for an empty cell.
    pub ch: u32,
    /// Packed 0x00RRGGBB, already resolved through the palette and any OSC 4
    /// overrides — the renderer never resolves colors itself.
    pub fg: u32,
    pub bg: u32,
    /// UTF-8 text in `TerminalSnapshot::text` when this cell has combining marks.
    pub text_offset: u32,
    pub text_len: u16,
    pub flags: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct TerminalURLRange {
    /// Inclusive viewport-relative cell bounds. Lines can be outside the
    /// viewport when a soft-wrapped URL begins or ends in scrollback.
    pub start_line: i32,
    pub start_column: usize,
    pub end_line: i32,
    pub end_column: usize,
}

/// A theme in the form the bridge resolves colors against. Terminal owns the
/// palette so Alacritty panes match Ghostty panes exactly.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct AlacrittyPalette {
    pub palette: [u32; 256],
    pub foreground: u32,
    pub background: u32,
    pub cursor: u32,
}

#[repr(C)]
pub struct TerminalSnapshot {
    /// `columns * rows` cells in row-major order, owned by the handle and
    /// valid only until the next call on it.
    pub cells: *const TerminalCell,
    pub columns: usize,
    pub rows: usize,
    /// Viewport-relative cursor, or -1 when it should not be drawn.
    pub cursor_line: isize,
    pub cursor_column: isize,
    pub cursor_shape: u32,
    pub cursor_color: u32,
    pub background: u32,
    pub cursor_blinking: bool,
    /// UTF-8 backing for cells whose `text_len` is non-zero.
    pub text: *const u8,
    pub text_len: usize,
    /// Rows scrolled back from the live prompt, and the total including
    /// scrollback — together these drive Terminal's overlay scrollbar.
    pub display_offset: usize,
    pub total_lines: usize,
    pub screen_lines: usize,
}

/// The row immediately below the viewport. Smooth scrolling slides the grid up
/// by a fraction of a row, and this is the row that fills the strip the shift
/// opens at the bottom edge.
#[repr(C)]
pub struct TerminalOverscanRow {
    /// `columns` cells, owned by the handle and valid only until its next call.
    pub cells: *const TerminalCell,
    pub columns: usize,
    /// UTF-8 backing for cells whose `text_len` is non-zero. Separate from the
    /// snapshot's so fetching this row cannot invalidate a live snapshot.
    pub text: *const u8,
    pub text_len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct TerminalKittyPlacement {
    pub placement_serial: u64,
    pub image_id: u32,
    pub placement_id: u32,
    /// PNG bytes retained by the terminal handle until its next FFI call.
    pub png: *const u8,
    pub png_len: usize,
    pub image_width: u32,
    pub image_height: u32,
    pub image_generation: u64,
    pub viewport_row: i32,
    pub column: usize,
    pub source_x: u32,
    pub source_y: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub display_columns: u32,
    pub display_rows: u32,
    pub occupied_columns: u32,
    pub occupied_rows: u32,
    pub x_offset: u32,
    pub y_offset: u32,
    pub z_index: i32,
}

#[repr(C)]
pub struct TerminalKittySnapshot {
    pub revision: u64,
    pub placements: *const TerminalKittyPlacement,
    pub placements_len: usize,
}

#[repr(C)]
pub struct TerminalConfig {
    /// Shell to exec, and its argv beyond argv[0].
    pub shell: *const c_char,
    pub args: *const *const c_char,
    pub args_len: usize,
    pub working_directory: *const c_char,
    /// `KEY=VALUE` pairs.
    pub env: *const *const c_char,
    pub env_len: usize,
    pub columns: u16,
    pub rows: u16,
    pub cell_width: u16,
    pub cell_height: u16,
    pub scrollback_lines: usize,
    /// 0 block, 1 underline, 2 beam.
    pub cursor_shape: u8,
    pub cursor_blinking: bool,
}

/// How a cursor shape reaches the host renderer, which draws from the integer
/// rather than from the emulator's enum. Separate from the host's *setting*
/// encoding (``configured_cursor_style``): this one also has to carry
/// `HollowBlock`, which a program can produce but a user cannot choose.
fn snapshot_cursor_shape(shape: CursorShape) -> u32 {
    match shape {
        CursorShape::Block => 0,
        CursorShape::Underline => 1,
        CursorShape::Beam => 2,
        CursorShape::HollowBlock => 3,
        _ => 0,
    }
}

/// The cursor a program sees before it selects one with DECSCUSR. The host
/// passes the user's setting; anything unrecognized is the block Alacritty
/// would have defaulted to.
fn configured_cursor_style(shape: u8, blinking: bool) -> CursorStyle {
    CursorStyle {
        shape: match shape {
            1 => CursorShape::Underline,
            2 => CursorShape::Beam,
            _ => CursorShape::Block,
        },
        blinking,
    }
}

// MARK: - OSC interception

/// `alacritty_terminal` handles OSC sequences that mutate its grid, but does
/// not expose host events for working directories or desktop notifications.
/// Termy solves this at the PTY boundary; Terminal uses the same seam so the
/// emulator still receives every sequence it understands while app
/// integrations are lifted out first.
#[derive(Debug, Clone, PartialEq, Eq)]
enum OscEvent {
    WorkingDirectory(String),
    Progress { state: u8, percent: Option<u8> },
    Notification(String),
    ShellPromptStart,
    ShellCommandStart,
    ShellCommandExecuting,
    ShellCommandFinished(Option<i32>),
    MouseShape(String),
}

#[derive(Debug, Default)]
struct OscInterceptor {
    state: OscParseState,
    buffer: Vec<u8>,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum OscParseState {
    #[default]
    Ground,
    Escape,
    Start,
    Payload,
    PayloadEscape,
}

/// Terminal output is untrusted and an unterminated OSC must not grow forever.
const MAX_OSC_BYTES: usize = 64 * 1024;

impl OscInterceptor {
    fn process<'a>(&mut self, input: &'a [u8]) -> (Cow<'a, [u8]>, Vec<OscEvent>) {
        if self.state == OscParseState::Ground
            && input.last() != Some(&0x1b)
            && !input.windows(2).any(|pair| pair == b"\x1b]")
        {
            return (Cow::Borrowed(input), Vec::new());
        }

        let mut output = Vec::with_capacity(input.len());
        let mut events = Vec::new();

        for &byte in input {
            match self.state {
                OscParseState::Ground => {
                    if byte == 0x1b {
                        self.state = OscParseState::Escape;
                    } else {
                        output.push(byte);
                    }
                }
                OscParseState::Escape => {
                    if byte == b']' {
                        self.buffer.clear();
                        self.state = OscParseState::Start;
                    } else {
                        output.extend_from_slice(&[0x1b, byte]);
                        self.state = OscParseState::Ground;
                    }
                }
                OscParseState::Start => {
                    self.buffer.push(byte);
                    self.state = OscParseState::Payload;
                }
                OscParseState::Payload => {
                    if byte == 0x07 {
                        self.finish(&mut output, &mut events);
                    } else if byte == 0x1b {
                        self.state = OscParseState::PayloadEscape;
                    } else if self.buffer.len() < MAX_OSC_BYTES {
                        self.buffer.push(byte);
                    } else {
                        self.emit_passthrough(&mut output);
                        self.reset();
                    }
                }
                OscParseState::PayloadEscape => {
                    if byte == b'\\' {
                        self.finish(&mut output, &mut events);
                    } else if self.buffer.len() + 2 <= MAX_OSC_BYTES {
                        self.buffer.extend_from_slice(&[0x1b, byte]);
                        self.state = OscParseState::Payload;
                    } else {
                        self.emit_passthrough(&mut output);
                        self.reset();
                    }
                }
            }
        }

        (Cow::Owned(output), events)
    }

    fn finish(&mut self, output: &mut Vec<u8>, events: &mut Vec<OscEvent>) {
        if let Some(event) = self.parse_payload() {
            events.push(event);
        } else if !self.should_consume_payload() {
            // Alacritty still needs titles, colors, OSC 8 links, OSC 52, and
            // every other sequence it already implements.
            self.emit_passthrough(output);
        }
        self.reset();
    }

    fn reset(&mut self) {
        self.buffer.clear();
        self.state = OscParseState::Ground;
    }

    /// BEL and ST are equivalent OSC terminators. Normalizing passthrough to
    /// BEL avoids retaining another bit of parser state.
    fn emit_passthrough(&self, output: &mut Vec<u8>) {
        output.extend_from_slice(b"\x1b]");
        output.extend_from_slice(&self.buffer);
        output.push(0x07);
    }

    fn should_consume_payload(&self) -> bool {
        std::str::from_utf8(&self.buffer).is_ok_and(|payload| {
            payload.starts_with("7;")
                || payload.starts_with("9;")
                || payload.starts_with("22;")
                || payload.starts_with("777;notify;")
        })
    }

    fn parse_payload(&self) -> Option<OscEvent> {
        let payload = std::str::from_utf8(&self.buffer).ok()?;

        if let Some(url) = payload.strip_prefix("7;") {
            return working_directory_from_osc7(url).map(OscEvent::WorkingDirectory);
        }

        if let Some(name) = payload.strip_prefix("22;") {
            // OSC 22 pointer shape. Like Ghostty, Terminal takes a single CSS
            // cursor keyword and no kitty push/pop stack; the host owns the
            // keyword list, so the name crosses as-is and typos die there.
            return clean_terminal_text(name, 64).map(OscEvent::MouseShape);
        }

        if let Some(value) = payload.strip_prefix("133;") {
            return parse_shell_integration(value);
        }

        if let Some(value) = payload.strip_prefix("777;notify;") {
            return parse_osc777_notification(value);
        }

        let rest = payload.strip_prefix("9;")?;
        if let Some(progress) = rest.strip_prefix("4;") {
            return parse_progress(progress);
        }
        if let Some(path) = rest.strip_prefix("9;") {
            return clean_terminal_text(path.trim().trim_matches('"'), 4096)
                .map(OscEvent::WorkingDirectory);
        }

        clean_terminal_text(rest, 4096).map(OscEvent::Notification)
    }
}

// MARK: - Escape-stream scanning

/// Watches the raw stream for escape sequences the host must react to but
/// `alacritty_terminal` will not surface. DEC private mode 2026: Alacritty
/// buffers the enclosed bytes atomically, but Terminal's host-driven cursor
/// timer can otherwise request a frame while that buffer is still being
/// assembled. Pointer shape: Ghostty's stream handler moves the pointer when
/// mouse reporting toggles and when RIS lands, and the emulator reports
/// neither.
#[derive(Debug, Default)]
struct StreamScanner {
    state: ScanState,
    parameters: Vec<u8>,
    /// Continuation bytes still owed by a UTF-8 lead byte. C1 byte values
    /// (0x80–0xBF) double as continuation bytes, so without this the middle
    /// byte of a glyph like `❯` (E2 9D AF) reads as an OSC introducer and the
    /// scanner swallows every real sequence after it — leaving the host's
    /// synchronized-update flag set and the pane frozen.
    utf8_remaining: u8,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum ScanState {
    #[default]
    Ground,
    Escape,
    Csi,
    ControlString,
    ControlStringEscape,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanEvent {
    SyncUpdate(SyncUpdateEvent),
    /// A pointer-shape name for the host, coupled exactly as Ghostty's stream
    /// handler couples them: enabling any mouse-reporting mode shows
    /// `default`, disabling one restores `text`, and RIS restores `text`.
    MouseShape(&'static str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SyncUpdateEvent {
    Start,
    End,
}

const SYNCHRONIZED_UPDATE_TIMEOUT: Duration = Duration::from_millis(150);

/// Alacritty's default URL hint plus local file paths containing a slash.
/// Requiring a slash avoids turning ordinary dotted words into links while
/// still covering absolute, home-relative, explicit-relative, and project-
/// relative paths.
#[rustfmt::skip]
const LINK_REGEX: &str = "((ipfs:|ipns:|magnet:|mailto:|gemini://|gopher://|https://|http://|news:|file:|git://|ssh:|ftp://)|\
                          (/|~/|\\./|\\.\\./|[A-Za-z0-9._@%+~-]+/))\
                         [^\u{0000}-\u{001F}\u{007F}-\u{009F}<>\"\\s{-}\\^⟨⟩`\\\\]+";

/// Avoid walking an effectively unbounded soft-wrapped logical line on hover.
const MAX_URL_SEARCH_LINES: i32 = 100;

impl StreamScanner {
    fn process(&mut self, input: &[u8]) -> Vec<ScanEvent> {
        let mut events = Vec::new();

        for &byte in input {
            // Decode the UTF-8 boundary the way `vte` does before giving C1
            // byte values any meaning, so the scanner and the emulator agree
            // on where sequences start. A truncated sequence falls through:
            // the interrupting byte is scanned normally.
            if self.utf8_remaining > 0 {
                if (0x80..=0xbf).contains(&byte) {
                    self.utf8_remaining -= 1;
                    continue;
                }
                self.utf8_remaining = 0;
            }
            if matches!(self.state, ScanState::Ground | ScanState::ControlString) {
                match byte {
                    0xc2..=0xdf => {
                        self.utf8_remaining = 1;
                        continue;
                    }
                    0xe0..=0xef => {
                        self.utf8_remaining = 2;
                        continue;
                    }
                    0xf0..=0xf4 => {
                        self.utf8_remaining = 3;
                        continue;
                    }
                    _ => {}
                }
            }
            match self.state {
                ScanState::Ground => match byte {
                    0x1b => self.state = ScanState::Escape,
                    0x9b => self.start_csi(),
                    0x90 | 0x98 | 0x9d | 0x9e | 0x9f => self.state = ScanState::ControlString,
                    _ => {}
                },
                ScanState::Escape => match byte {
                    b'[' => self.start_csi(),
                    b']' | b'P' | b'X' | b'^' | b'_' => self.state = ScanState::ControlString,
                    // RIS. Bare `ESC c` only: a preceding intermediate byte —
                    // a charset designation like `ESC ( c` — leaves Escape
                    // state before this arm can see the final byte.
                    b'c' => {
                        events.push(ScanEvent::MouseShape("text"));
                        self.state = ScanState::Ground;
                    }
                    0x1b => {}
                    _ => self.state = ScanState::Ground,
                },
                ScanState::Csi => match byte {
                    0x1b => {
                        self.parameters.clear();
                        self.state = ScanState::Escape;
                    }
                    0x40..=0x7e => {
                        self.dispatch_csi(byte, &mut events);
                        self.parameters.clear();
                        self.state = ScanState::Ground;
                    }
                    0x20..=0x3f if self.parameters.len() < 32 => {
                        self.parameters.push(byte);
                    }
                    0x18 | 0x1a => {
                        self.parameters.clear();
                        self.state = ScanState::Ground;
                    }
                    _ => {}
                },
                ScanState::ControlString => match byte {
                    0x07 | 0x9c => self.state = ScanState::Ground,
                    0x1b => self.state = ScanState::ControlStringEscape,
                    _ => {}
                },
                ScanState::ControlStringEscape => match byte {
                    b'\\' | 0x9c => self.state = ScanState::Ground,
                    0x1b => {}
                    _ => self.state = ScanState::ControlString,
                },
            }
        }

        events
    }

    fn start_csi(&mut self) {
        self.parameters.clear();
        self.state = ScanState::Csi;
    }

    /// DECSET/DECRST, one event per recognized mode in the parameter list:
    /// 2026 gates frames, and the mouse-reporting family moves the pointer
    /// shape the way Ghostty's stream handler does.
    fn dispatch_csi(&self, final_byte: u8, events: &mut Vec<ScanEvent>) {
        let enabled = match final_byte {
            b'h' => true,
            b'l' => false,
            _ => return,
        };
        let Some(modes) = self.parameters.strip_prefix(b"?") else {
            return;
        };
        for mode in modes.split(|&byte| byte == b';') {
            match mode {
                b"2026" => events.push(ScanEvent::SyncUpdate(if enabled {
                    SyncUpdateEvent::Start
                } else {
                    SyncUpdateEvent::End
                })),
                b"9" | b"1000" | b"1002" | b"1003" => {
                    events.push(ScanEvent::MouseShape(if enabled {
                        "default"
                    } else {
                        "text"
                    }))
                }
                _ => {}
            }
        }
    }
}

/// Parses an OSC 7 report into the payload the host expects: the path alone
/// for a shell on this machine, or `host\0path` for one that named another.
///
/// The hostname is kept rather than discarded because it is the only thing in
/// the report that says whether the path exists here at all. A shell on the
/// far side of an ssh connection reports a path that is perfectly plausible
/// locally, and a host that quietly dropped it would have the app open the
/// wrong directory, or an empty one, and believe it. Neither part can contain
/// a NUL: `clean_terminal_text` rejects any control character.
fn working_directory_from_osc7(value: &str) -> Option<String> {
    let (host, path) = match value.strip_prefix("file://") {
        Some(rest) => {
            let slash = rest.find('/')?;
            (&rest[..slash], &rest[slash..])
        }
        None => ("", value),
    };
    let path = clean_terminal_text(&percent_decode(path), 4096)?;
    if host.is_empty() {
        return Some(path);
    }
    // A host that fails the same check the path gets — a control character in
    // it, or an absurd length — drops the whole report rather than the host
    // alone. Reporting the path by itself would be indistinguishable from a
    // local shell, which is the one thing the host is here to rule out.
    let host = clean_terminal_text(&percent_decode(host), 256)?;
    Some(format!("{host}\0{path}"))
}

fn parse_progress(value: &str) -> Option<OscEvent> {
    let mut parts = value.split(';');
    let state = parts.next()?.parse::<u8>().ok()?;
    if state > 4 {
        return None;
    }
    let percent = parts
        .next()
        .and_then(|value| value.parse::<u8>().ok())
        .map(|value| value.min(100));
    Some(OscEvent::Progress { state, percent })
}

/// Rxvt/VTE/Ghostty desktop notifications use
/// `OSC 777 ; notify ; title ; body ST`. Terminal presents its own app title,
/// so prefer the body and fall back to the protocol title when no body is sent.
fn parse_osc777_notification(value: &str) -> Option<OscEvent> {
    let (title, body) = value.split_once(';').unwrap_or((value, ""));
    let message = if body.is_empty() { title } else { body };
    clean_terminal_text(message, 4096).map(OscEvent::Notification)
}

/// FinalTerm semantic prompt markers, also emitted by modern shell
/// integrations in Ghostty, iTerm2, VS Code, and Windows Terminal.
fn parse_shell_integration(value: &str) -> Option<OscEvent> {
    let mut fields = value.split(';');
    match fields.next()? {
        "A" => Some(OscEvent::ShellPromptStart),
        "B" => Some(OscEvent::ShellCommandStart),
        "C" => Some(OscEvent::ShellCommandExecuting),
        "D" => {
            let exit_code = fields
                .next()
                .filter(|value| !value.is_empty())
                .and_then(|value| value.parse::<i32>().ok());
            Some(OscEvent::ShellCommandFinished(exit_code))
        }
        _ => None,
    }
}

fn clean_terminal_text(value: &str, max_bytes: usize) -> Option<String> {
    if value.is_empty() || value.chars().any(|character| character.is_control()) {
        return None;
    }
    let end = value
        .char_indices()
        .map(|(index, _)| index)
        .take_while(|index| *index <= max_bytes)
        .last()
        .unwrap_or(0);
    let end = if value.len() <= max_bytes {
        value.len()
    } else if end == 0 {
        return None;
    } else {
        end
    };
    Some(value[..end].to_owned())
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) =
                (hex_value(bytes[index + 1]), hex_value(bytes[index + 2]))
            {
                decoded.push((high << 4) | low);
                index += 3;
                continue;
            }
        }
        decoded.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

// MARK: - Event proxy

/// Swift's view pointer, carried to the PTY thread. Terminal keeps the surface
/// alive for as long as the handle exists, and every callback is bounced onto
/// the main thread on the Swift side before it touches anything.
#[derive(Clone, Copy)]
struct SwiftContext(*mut c_void);
unsafe impl Send for SwiftContext {}
unsafe impl Sync for SwiftContext {}

/// Wraps an OSC 52 reply around the clipboard text once the user has allowed
/// the read. Held rather than rebuilt so the reply keeps the terminator — BEL
/// or ST — that the requesting program used.
type ClipboardFormatter = Arc<dyn Fn(&str) -> String + Sync + Send + 'static>;

/// State the PTY thread needs in order to answer queries without calling into
/// Swift: the palette for color reports, and the geometry for size reports.
/// Per terminal, since Terminal runs many panes at different sizes.
struct Shared {
    theme: AlacrittyPalette,
    window_size: WindowSize,
    synchronized_update: bool,
    synchronized_update_ending: bool,
    synchronized_update_deadline: Option<Instant>,
    /// OSC 52 read formatters waiting for Terminal's confirmation sheet. Keeping
    /// the formatter here preserves whether the request used BEL or ST.
    pending_clipboard: VecDeque<(u64, ClipboardFormatter)>,
    next_clipboard_id: u64,
}

impl Shared {
    fn synchronized_update_timed_out(&self) -> bool {
        self.synchronized_update_deadline
            .is_some_and(|deadline| deadline <= Instant::now())
    }

    fn clear_synchronized_update(&mut self) {
        self.synchronized_update = false;
        self.synchronized_update_ending = false;
        self.synchronized_update_deadline = None;
    }
}

#[derive(Clone)]
struct Proxy {
    callback: TerminalEventCallback,
    context: SwiftContext,
    /// Filled once the event loop exists. Replies that the terminal generates
    /// on its own (DSR, color and size queries) are written straight back here
    /// instead of crossing into Swift and back.
    sender: Arc<OnceLock<GraphicsEventLoopSender>>,
    shared: Arc<FairMutex<Shared>>,
}

impl Proxy {
    fn emit(&self, kind: u32, payload: &[u8]) {
        (self.callback)(self.context.0, kind, payload.as_ptr(), payload.len());
    }

    fn write_pty(&self, text: String) {
        if let Some(sender) = self.sender.get() {
            let _ = sender.send(GraphicsMsg::Input(text.into_bytes().into()));
        }
    }

    fn record_synchronized_update(&self, event: SyncUpdateEvent) {
        let mut shared = self.shared.lock();
        match event {
            SyncUpdateEvent::Start => {
                shared.synchronized_update = true;
                shared.synchronized_update_ending = false;
                shared.synchronized_update_deadline =
                    Some(Instant::now() + SYNCHRONIZED_UPDATE_TIMEOUT);
            }
            SyncUpdateEvent::End if shared.synchronized_update => {
                // The reader sees ESU before Alacritty has parsed the bytes.
                // Keep suppression active until its Wakeup confirms the
                // buffered frame has been committed.
                shared.synchronized_update_ending = true;
            }
            SyncUpdateEvent::End => {}
        }
    }

    fn finish_synchronized_update_if_ready(&self) {
        let mut shared = self.shared.lock();
        if shared.synchronized_update
            && (shared.synchronized_update_ending || shared.synchronized_update_timed_out())
        {
            shared.clear_synchronized_update();
        }
    }

    fn emit_osc(&self, event: OscEvent) {
        match event {
            OscEvent::WorkingDirectory(path) => {
                self.emit(TERMINAL_EVENT_WORKING_DIRECTORY, path.as_bytes())
            }
            OscEvent::Progress { state, percent } => self.emit(
                TERMINAL_EVENT_PROGRESS,
                &[state, percent.unwrap_or(0), u8::from(percent.is_some())],
            ),
            OscEvent::Notification(message) => {
                self.emit(TERMINAL_EVENT_NOTIFICATION, message.as_bytes())
            }
            OscEvent::ShellPromptStart => self.emit(TERMINAL_EVENT_SHELL_PROMPT_START, &[]),
            OscEvent::ShellCommandStart => self.emit(TERMINAL_EVENT_SHELL_COMMAND_START, &[]),
            OscEvent::ShellCommandExecuting => {
                self.emit(TERMINAL_EVENT_SHELL_COMMAND_EXECUTING, &[])
            }
            OscEvent::ShellCommandFinished(exit_code) => self.emit(
                TERMINAL_EVENT_SHELL_COMMAND_FINISHED,
                &exit_code.unwrap_or(-1).to_le_bytes(),
            ),
            OscEvent::MouseShape(name) => self.emit(TERMINAL_EVENT_MOUSE_SHAPE, name.as_bytes()),
        }
    }
}

/// Reader installed in front of Alacritty's stock event loop. Most reads take
/// the borrowed fast path and return directly from the caller's buffer.
struct OscReader {
    inner: File,
    interceptor: OscInterceptor,
    scanner: StreamScanner,
    pending: VecDeque<u8>,
    proxy: Proxy,
}

impl Read for OscReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if output.is_empty() {
            return Ok(0);
        }
        if !self.pending.is_empty() {
            return Ok(drain_bytes(&mut self.pending, output));
        }

        let count = self.inner.read(output)?;
        if count == 0 {
            return Ok(0);
        }

        for event in self.scanner.process(&output[..count]) {
            match event {
                ScanEvent::SyncUpdate(sync) => self.proxy.record_synchronized_update(sync),
                // Synthetic OSC 22: the host treats Ghostty's implied shape
                // changes exactly like ones a program asked for by name.
                ScanEvent::MouseShape(name) => {
                    self.proxy.emit_osc(OscEvent::MouseShape(name.to_owned()));
                }
            }
        }

        let (filtered, events) = self.interceptor.process(&output[..count]);
        for event in events {
            self.proxy.emit_osc(event);
        }

        match filtered {
            Cow::Borrowed(_) => Ok(count),
            Cow::Owned(bytes) => {
                let written = bytes.len().min(output.len());
                output[..written].copy_from_slice(&bytes[..written]);
                self.pending.extend(bytes[written..].iter().copied());
                Ok(written)
            }
        }
    }
}

fn drain_bytes(bytes: &mut VecDeque<u8>, output: &mut [u8]) -> usize {
    let count = bytes.len().min(output.len());
    for target in &mut output[..count] {
        *target = bytes.pop_front().expect("count is bounded by queue length");
    }
    count
}

/// The PTY master's descriptor as the handle may use it, which is only for as
/// long as the PTY that owns it is open.
///
/// The event loop owns the PTY and drops it when the child exits or the loop
/// fails, long before the host frees the handle; the number is then free for
/// the next file this process opens, very likely another terminal's master.
/// The PTY takes the descriptor away under the lock before it closes, and a
/// query holds the lock for as long as it uses the descriptor, so a query
/// either runs against this PTY or finds nothing — never another file.
type MasterFd = Arc<std::sync::Mutex<Option<RawFd>>>;

/// While held, no shell this process started is reaped: a shell that has
/// exited stays a zombie, which keeps its pid — and so the id of the process
/// group it leads — from being handed to another process. The Linux host's
/// pane teardown holds it across "is the shell still there?" and the
/// `kill(-group, …)` that follows, so the number it signals is still the
/// shell's group when the signal goes. Every reap here — a SIGCHLD's
/// `try_wait`, and the final wait when the PTY is dropped — holds it, and
/// only for the reap itself: a holder waits at most that long.
struct ReapLock {
    held: std::sync::Mutex<bool>,
    released: std::sync::Condvar,
}

static REAPS: ReapLock = ReapLock {
    held: std::sync::Mutex::new(false),
    released: std::sync::Condvar::new(),
};

impl ReapLock {
    fn hold(&'static self) -> ReapsHeld {
        let mut held = self
            .held
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while *held {
            held = self
                .released
                .wait(held)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        *held = true;
        ReapsHeld(self)
    }

    fn release(&self) {
        *self
            .held
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = false;
        self.released.notify_all();
    }
}

/// `REAPS` held until dropped.
struct ReapsHeld(&'static ReapLock);

impl Drop for ReapsHeld {
    fn drop(&mut self) {
        self.0.release();
    }
}

/// Holds off every reap of a shell this process started until
/// `terminal_alacritty_release_reaps`, waiting first for one in progress.
/// For a moment's work only — a check and a signal — on the thread that then
/// releases; not reentrant.
#[no_mangle]
pub extern "C" fn terminal_alacritty_hold_reaps() {
    std::mem::forget(REAPS.hold());
}

/// Ends a `terminal_alacritty_hold_reaps`.
#[no_mangle]
pub extern "C" fn terminal_alacritty_release_reaps() {
    REAPS.release();
}

/// Delegates polling, writes, resizes, and child-exit handling to Alacritty's
/// PTY while substituting the OSC-aware reader above.
struct OscPty {
    /// Dropped by hand in `drop`, so that on Linux the reap it ends with can
    /// hold `REAPS`.
    inner: std::mem::ManuallyDrop<tty::Pty>,
    reader: OscReader,
    master_fd: MasterFd,
    /// Set once a SIGCHLD's `try_wait` has reaped the shell: its pid is then
    /// only a number, and is neither signalled nor waited for again here.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    reaped: bool,
}

impl OscPty {
    fn new(inner: tty::Pty, proxy: Proxy) -> io::Result<Self> {
        let reader = inner.file().try_clone()?;
        let master_fd = Arc::new(std::sync::Mutex::new(Some(inner.file().as_raw_fd())));
        Ok(Self {
            inner: std::mem::ManuallyDrop::new(inner),
            reader: OscReader {
                inner: reader,
                interceptor: OscInterceptor::default(),
                scanner: StreamScanner::default(),
                pending: VecDeque::new(),
                proxy,
            },
            master_fd,
            reaped: false,
        })
    }
}

impl Drop for OscPty {
    /// Takes the descriptor away first, then drops `inner`, which hangs up
    /// and reaps the child and only then closes the master. The descriptor's
    /// lock is not held across that: the wait lasts as long as the child
    /// ignores SIGHUP.
    ///
    /// On Linux the hang-up and the wait for the exit come first, here, and
    /// leave the child a zombie; only then is `REAPS` held while `inner`'s
    /// own SIGHUP reaches that zombie and its wait reaps it at once. So the
    /// lock is never held for as long as a child ignores SIGHUP, and the
    /// host's teardown, which ends such a child, is never kept waiting on it.
    fn drop(&mut self) {
        *self
            .master_fd
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        #[cfg(target_os = "linux")]
        let _reaps = {
            if !self.reaped {
                let pid = self.inner.child().id() as i32;
                // Unreaped, so still this child's pid.
                unsafe { reap_lock_ffi::kill(pid, reap_lock_ffi::SIGHUP) };
                reap_lock_ffi::wait_for_exit_leaving_zombie(pid);
            }
            REAPS.hold()
        };
        // SAFETY: dropped once, here, and never used again.
        unsafe { std::mem::ManuallyDrop::drop(&mut self.inner) };
    }
}

/// The C library calls the Linux reap path needs, declared here as the
/// bridge declares `tcgetpgrp`.
#[cfg(target_os = "linux")]
mod reap_lock_ffi {
    pub const SIGHUP: i32 = 1;
    const P_PID: i32 = 1;
    const WEXITED: i32 = 4;
    const WNOWAIT: i32 = 0x0100_0000;
    const EINTR: i32 = 4;

    extern "C" {
        pub fn kill(pid: i32, signal: i32) -> i32;
        /// `infop` is a `siginfo_t`, 128 bytes on Linux; nothing in it is
        /// read.
        fn waitid(idtype: i32, id: u32, infop: *mut [u64; 16], options: i32) -> i32;
        fn __errno_location() -> *mut i32;
    }

    /// Returns once the child `pid` has exited — or at once if it is not a
    /// child to wait for — without reaping it.
    pub fn wait_for_exit_leaving_zombie(pid: i32) {
        let mut info = [0u64; 16];
        loop {
            let result = unsafe { waitid(P_PID, pid as u32, &mut info, WEXITED | WNOWAIT) };
            if result == 0 || unsafe { *__errno_location() } != EINTR {
                return;
            }
        }
    }
}

impl EventedReadWrite for OscPty {
    type Reader = OscReader;
    type Writer = File;

    unsafe fn register(
        &mut self,
        poller: &Arc<Poller>,
        interest: PollingEvent,
        mode: PollMode,
    ) -> io::Result<()> {
        unsafe { self.inner.register(poller, interest, mode) }
    }

    fn reregister(
        &mut self,
        poller: &Arc<Poller>,
        interest: PollingEvent,
        mode: PollMode,
    ) -> io::Result<()> {
        self.inner.reregister(poller, interest, mode)
    }

    fn deregister(&mut self, poller: &Arc<Poller>) -> io::Result<()> {
        self.inner.deregister(poller)
    }

    fn reader(&mut self) -> &mut Self::Reader {
        &mut self.reader
    }

    fn writer(&mut self) -> &mut Self::Writer {
        self.inner.writer()
    }
}

impl EventedPty for OscPty {
    /// Reaps the shell, if it has exited, with `REAPS` held on Linux. Only
    /// the Linux host holds `REAPS` around its group kills; on macOS nothing
    /// does, so the lock would only serialize every pane's exit check there.
    fn next_child_event(&mut self) -> Option<tty::ChildEvent> {
        #[cfg(target_os = "linux")]
        let _reaps = REAPS.hold();
        let event = self.inner.next_child_event();
        if matches!(event, Some(tty::ChildEvent::Exited(_))) {
            self.reaped = true;
        }
        event
    }
}

impl OnResize for OscPty {
    fn on_resize(&mut self, window_size: WindowSize) {
        self.inner.on_resize(window_size);
    }
}

impl EventListener for Proxy {
    fn send_event(&self, event: Event) {
        match event {
            Event::Wakeup => {
                self.finish_synchronized_update_if_ready();
                self.emit(TERMINAL_EVENT_WAKEUP, &[]);
            }
            Event::Bell => self.emit(TERMINAL_EVENT_BELL, &[]),
            Event::Title(title) => self.emit(TERMINAL_EVENT_TITLE, title.as_bytes()),
            // Terminal derives the tab title from the shell and directory, so a
            // reset is simply the absence of a title.
            Event::ResetTitle => self.emit(TERMINAL_EVENT_TITLE, &[]),
            Event::Exit | Event::ChildExit(_) => self.emit(TERMINAL_EVENT_EXIT, &[]),
            Event::ClipboardStore(_, text) => {
                self.emit(TERMINAL_EVENT_CLIPBOARD_STORE, text.as_bytes())
            }
            Event::ClipboardLoad(_, format) => {
                let id = {
                    let mut shared = self.shared.lock();
                    let id = shared.next_clipboard_id;
                    shared.next_clipboard_id = shared.next_clipboard_id.wrapping_add(1).max(1);
                    // A malicious stream must not retain unbounded formatters
                    // while confirmation sheets are waiting.
                    if shared.pending_clipboard.len() >= 16 {
                        shared.pending_clipboard.pop_front();
                    }
                    shared.pending_clipboard.push_back((id, format));
                    id
                };
                self.emit(TERMINAL_EVENT_CLIPBOARD_LOAD, &id.to_le_bytes());
            }
            Event::PtyWrite(text) => self.write_pty(text),
            Event::ColorRequest(index, format) => {
                let theme = self.shared.lock().theme;
                self.write_pty(format(unpack(color_for_index(index, &theme))));
            }
            Event::TextAreaSizeRequest(format) => {
                let size = self.shared.lock().window_size;
                self.write_pty(format(size));
            }
            Event::MouseCursorDirty | Event::CursorBlinkingChange => {}
        }
    }
}

// MARK: - Handle

struct TermSize {
    columns: usize,
    screen_lines: usize,
}

impl Dimensions for TermSize {
    fn total_lines(&self) -> usize {
        self.screen_lines
    }

    fn screen_lines(&self) -> usize {
        self.screen_lines
    }

    fn columns(&self) -> usize {
        self.columns
    }
}

pub struct TerminalHandle {
    term: Arc<FairMutex<Term<Proxy>>>,
    /// Kept so a cursor change can restate the whole config: `Term` takes
    /// options wholesale, and rebuilding one here would silently reset the
    /// scrollback and OSC 52 policy chosen at spawn.
    term_config: Config,
    notifier: GraphicsNotifier,
    shared: Arc<FairMutex<Shared>>,
    kitty_graphics: Arc<FairMutex<KittyGraphicsStore>>,
    kitty_graphics_size: Arc<FairMutex<KittyGraphicsSize>>,
    cells: Vec<TerminalCell>,
    /// Variable-length UTF-8 cell contents for combining character clusters.
    cell_text: Vec<u8>,
    /// The overscan row keeps its own buffers so asking for it never moves the
    /// cells a snapshot handed out moments earlier.
    overscan_cells: Vec<TerminalCell>,
    overscan_text: Vec<u8>,
    child_pid: i32,
    /// Kept so the host can ask which process group is in the foreground —
    /// that is how Terminal tells a shell at its prompt from a running TUI.
    /// Shared with the PTY, which takes it away before it closes.
    master_fd: MasterFd,
    /// Every match of the active find, in buffer order, and which one is
    /// selected. Collected up front so the host can show a total.
    matches: Vec<(Point, Point)>,
    match_index: usize,
    /// Alacritty's URL hint DFA is reused because this lookup runs on every
    /// mouse move while the pointer is over the terminal.
    url_regex: RegexSearch,
    /// Reused per frame so damage reporting does not allocate.
    dirty_rows: Vec<usize>,
    kitty_placements: Vec<TerminalKittyPlacement>,
    /// Retains each placement's PNG while C pointers are visible to Swift.
    kitty_images: Vec<Arc<[u8]>>,
    last_kitty_damage_revision: u64,
    /// Set once the shell has exited, so teardown does not wait on a loop that
    /// has already stopped.
    exited: bool,
}

fn pack(rgb: Rgb) -> u32 {
    ((rgb.r as u32) << 16) | ((rgb.g as u32) << 8) | rgb.b as u32
}

fn unpack(value: u32) -> Rgb {
    Rgb {
        r: (value >> 16) as u8,
        g: (value >> 8) as u8,
        b: value as u8,
    }
}

/// Two thirds brightness, matching how terminals conventionally render SGR 2.
fn dim(value: u32) -> u32 {
    let scale = |channel: u32| (channel * 2 / 3) & 0xff;
    (scale((value >> 16) & 0xff) << 16) | (scale((value >> 8) & 0xff) << 8) | scale(value & 0xff)
}

/// Resolves a `Colors` index — which is `NamedColor as usize` — to the theme.
fn color_for_index(index: usize, theme: &AlacrittyPalette) -> u32 {
    match index {
        0..=255 => theme.palette[index],
        i if i == NamedColor::Foreground as usize => theme.foreground,
        i if i == NamedColor::Background as usize => theme.background,
        i if i == NamedColor::Cursor as usize => theme.cursor,
        i if i == NamedColor::BrightForeground as usize => theme.foreground,
        i if i == NamedColor::DimForeground as usize => dim(theme.foreground),
        i if i >= NamedColor::DimBlack as usize && i <= NamedColor::DimWhite as usize => {
            dim(theme.palette[i - NamedColor::DimBlack as usize])
        }
        _ => theme.foreground,
    }
}

/// OSC 4 / OSC 10-11 overrides win over the theme, exactly as they do in
/// Terminal's Ghostty panes.
fn resolve(color: Color, colors: &Colors, theme: &AlacrittyPalette) -> u32 {
    match color {
        Color::Spec(rgb) => pack(rgb),
        Color::Indexed(index) => colors[index as usize]
            .map(pack)
            .unwrap_or_else(|| theme.palette[index as usize]),
        Color::Named(named) => {
            let index = named as usize;
            colors[index]
                .map(pack)
                .unwrap_or_else(|| color_for_index(index, theme))
        }
    }
}

/// Pulls a viewport that has drifted past the oldest scrollback row back
/// onto it.
///
/// Alacritty's grid bumps the display offset on every scroll-up so a reader in
/// the scrollback stays on the same rows while output arrives. It does so
/// before checking whether the scroll region starts at the top, and only a
/// region that does pushes rows into history. A TUI scrolling a region lower
/// down — a transcript redrawn beneath fixed rows, as coding agents do —
/// therefore walks the offset past `history_size` while the user is scrolled
/// back, and the ring buffer wraps: the viewport fills with rows from the
/// live screen, repeated. The vendored crate no longer moves the offset for
/// such a region (see vendor/alacritty_terminal/PATCHES.md); this stays as
/// the safety net for every other way the offset can outrun the history,
/// since a wrapped index is a panic in debug builds and repeated rows in
/// release ones. `scroll_display` clamps to the history on its own and marks
/// the grid fully damaged when it moves.
fn clamp_display_offset<T: EventListener>(term: &mut Term<T>) {
    if term.grid().display_offset() > term.grid().history_size() {
        term.scroll_display(Scroll::Delta(0));
    }
}

/// The line one row past the bottom of the viewport, or `None` when the
/// viewport already ends on the newest row.
///
/// Lines run top-down from `-display_offset`, so the viewport's last row is
/// `screen_lines - display_offset - 1` and the one after it is one lower.
fn overscan_line<T>(term: &Term<T>) -> Option<Line> {
    let display_offset = term.grid().display_offset() as i32;
    let line = Line(term.screen_lines() as i32 - display_offset);
    (line <= term.bottommost_line()).then_some(line)
}

/// Flattens one grid cell into the host's representation. Combining marks are
/// appended to `text`, which the caller exposes alongside the cells.
fn convert_cell(
    cell: &Cell,
    selected: bool,
    colors: &Colors,
    theme: &AlacrittyPalette,
    text: &mut Vec<u8>,
) -> TerminalCell {
    let mut flags = 0u16;
    let source = cell.flags;
    if source.contains(Flags::INVERSE) {
        flags |= TERMINAL_CELL_INVERSE;
    }
    if source.contains(Flags::BOLD) {
        flags |= TERMINAL_CELL_BOLD;
    }
    if source.contains(Flags::ITALIC) {
        flags |= TERMINAL_CELL_ITALIC;
    }
    if source.intersects(Flags::ALL_UNDERLINES) {
        flags |= TERMINAL_CELL_UNDERLINE;
    }
    if source.contains(Flags::STRIKEOUT) {
        flags |= TERMINAL_CELL_STRIKEOUT;
    }
    if source.contains(Flags::DIM) {
        flags |= TERMINAL_CELL_DIM;
    }
    if source.contains(Flags::HIDDEN) {
        flags |= TERMINAL_CELL_HIDDEN;
    }
    if source.contains(Flags::WIDE_CHAR) {
        flags |= TERMINAL_CELL_WIDE;
    }
    if source.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
        flags |= TERMINAL_CELL_WIDE_SPACER;
    }
    if selected {
        flags |= TERMINAL_CELL_SELECTED;
    }

    let (text_offset, text_len) =
        if let Some(marks) = cell.zerowidth().filter(|marks| !marks.is_empty()) {
            let offset = text.len();
            let mut encoded = [0; 4];
            text.extend_from_slice(cell.c.encode_utf8(&mut encoded).as_bytes());
            for mark in marks {
                text.extend_from_slice(mark.encode_utf8(&mut encoded).as_bytes());
            }
            let len = text.len() - offset;
            if offset <= u32::MAX as usize && len <= u16::MAX as usize {
                (offset as u32, len as u16)
            } else {
                text.truncate(offset);
                (0, 0)
            }
        } else {
            (0, 0)
        };

    TerminalCell {
        ch: u32::from(cell.c),
        fg: resolve(cell.fg, colors, theme),
        bg: resolve(cell.bg, colors, theme),
        text_offset,
        text_len,
        flags,
    }
}

unsafe fn cstr(pointer: *const c_char) -> Option<String> {
    if pointer.is_null() {
        return None;
    }
    CStr::from_ptr(pointer).to_str().ok().map(str::to_owned)
}

unsafe fn cstr_array(pointer: *const *const c_char, len: usize) -> Vec<String> {
    if pointer.is_null() {
        return Vec::new();
    }
    (0..len).filter_map(|i| cstr(*pointer.add(i))).collect()
}

// MARK: - Lifecycle

/// Spawns a shell on a new PTY and starts reading it.
///
/// # Safety
/// Every pointer in `config` must be valid for the duration of the call, and
/// `context` must outlive the returned handle.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_new(
    config: *const TerminalConfig,
    theme: *const AlacrittyPalette,
    callback: TerminalEventCallback,
    context: *mut c_void,
) -> *mut TerminalHandle {
    if config.is_null() || theme.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(url_regex) = RegexSearch::new(LINK_REGEX) else {
        return std::ptr::null_mut();
    };
    let config = &*config;
    let columns = config.columns.max(1) as usize;
    let screen_lines = config.rows.max(1) as usize;

    let window_size = WindowSize {
        num_lines: config.rows.max(1),
        num_cols: config.columns.max(1),
        cell_width: config.cell_width.max(1),
        cell_height: config.cell_height.max(1),
    };

    let shell = cstr(config.shell);
    let args = cstr_array(config.args, config.args_len);
    let mut options = tty::Options {
        shell: shell.map(|program| tty::Shell::new(program, args)),
        working_directory: cstr(config.working_directory).map(PathBuf::from),
        drain_on_exit: false,
        ..Default::default()
    };
    for entry in cstr_array(config.env, config.env_len) {
        if let Some((key, value)) = entry.split_once('=') {
            options.env.insert(key.to_owned(), value.to_owned());
        }
    }

    let shared = Arc::new(FairMutex::new(Shared {
        theme: *theme,
        window_size,
        synchronized_update: false,
        synchronized_update_ending: false,
        synchronized_update_deadline: None,
        pending_clipboard: VecDeque::new(),
        next_clipboard_id: 1,
    }));
    let proxy = Proxy {
        callback,
        context: SwiftContext(context),
        sender: Arc::new(OnceLock::new()),
        shared: shared.clone(),
    };

    let term_config = Config {
        scrolling_history: config.scrollback_lines.max(1),
        default_cursor_style: configured_cursor_style(config.cursor_shape, config.cursor_blinking),
        // Terminal owns clipboard policy at the app level. Reads are enabled in
        // the emulator only so the host can present its confirmation sheet;
        // the bridge writes nothing back until that request is approved.
        osc52: Osc52::CopyPaste,
        ..Default::default()
    };
    let size = TermSize {
        columns,
        screen_lines,
    };
    let term = Arc::new(FairMutex::new(Term::new(
        term_config.clone(),
        &size,
        proxy.clone(),
    )));
    let kitty_graphics = Arc::new(FairMutex::new(KittyGraphicsStore::default()));
    let kitty_graphics_size = Arc::new(FairMutex::new(KittyGraphicsSize {
        columns,
        rows: screen_lines,
        cell_width: f32::from(config.cell_width.max(1)),
        cell_height: f32::from(config.cell_height.max(1)),
    }));

    let pty = match tty::new(&options, window_size, 0) {
        Ok(pty) => pty,
        Err(_) => return std::ptr::null_mut(),
    };
    let child_pid = pty.child().id() as i32;

    let pty = match OscPty::new(pty, proxy.clone()) {
        Ok(pty) => pty,
        Err(_) => return std::ptr::null_mut(),
    };
    let master_fd = pty.master_fd.clone();
    let event_loop = match GraphicsEventLoop::new(
        term.clone(),
        proxy.clone(),
        pty,
        kitty_graphics.clone(),
        kitty_graphics_size.clone(),
    ) {
        Ok(event_loop) => event_loop,
        Err(_) => return std::ptr::null_mut(),
    };
    let sender = event_loop.channel();
    // Now that the loop exists, terminal-generated replies have somewhere to go.
    let _ = proxy.sender.set(sender.clone());
    event_loop.spawn();

    Box::into_raw(Box::new(TerminalHandle {
        term,
        term_config,
        notifier: GraphicsNotifier(sender),
        shared,
        kitty_graphics,
        kitty_graphics_size,
        cells: Vec::new(),
        cell_text: Vec::new(),
        overscan_cells: Vec::new(),
        overscan_text: Vec::new(),
        child_pid,
        master_fd,
        matches: Vec::new(),
        match_index: 0,
        url_regex,
        dirty_rows: Vec::new(),
        kitty_placements: Vec::new(),
        kitty_images: Vec::new(),
        last_kitty_damage_revision: 0,
        exited: false,
    }))
}

/// Stops the read loop and releases the handle.
///
/// # Safety
/// `handle` must come from `terminal_alacritty_new` and must not be used after.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_free(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    let terminal = Box::from_raw(handle);
    let _ = terminal.notifier.0.send(GraphicsMsg::Shutdown);
}

/// PID of the shell, for Terminal's process panel and its teardown signals.
///
/// # Safety
/// `handle` must be a live handle from `terminal_alacritty_new`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_child_pid(handle: *mut TerminalHandle) -> i32 {
    if handle.is_null() {
        return 0;
    }
    (*handle).child_pid
}

/// PID of the foreground process group on the PTY — the running job rather
/// than the shell that launched it. Falls back to the shell's own PID, and is
/// 0 once the PTY has closed: the shell has then exited and been reaped, and
/// the descriptor's number may already belong to another terminal.
///
/// # Safety
/// `handle` must be a live handle from `terminal_alacritty_new`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_foreground_pid(handle: *mut TerminalHandle) -> i32 {
    if handle.is_null() {
        return 0;
    }
    let terminal = &*handle;
    // Held across `tcgetpgrp`, so the PTY cannot close the descriptor under it.
    let master_fd = terminal
        .master_fd
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(master_fd) = *master_fd else {
        return 0;
    };
    let pgid = libc_tcgetpgrp(master_fd);
    if pgid > 0 {
        pgid
    } else {
        terminal.child_pid
    }
}

extern "C" {
    #[link_name = "tcgetpgrp"]
    fn libc_tcgetpgrp(fd: RawFd) -> i32;
}

// MARK: - Input

/// # Safety
/// `handle` must be live and `bytes` valid for `len`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_write(
    handle: *mut TerminalHandle,
    bytes: *const u8,
    len: usize,
) {
    if handle.is_null() || bytes.is_null() || len == 0 {
        return;
    }
    let terminal = &mut *handle;
    let payload = std::slice::from_raw_parts(bytes, len).to_vec();
    // Any keystroke means the user is done reading scrollback.
    terminal.term.lock().scroll_display(Scroll::Bottom);
    terminal.notifier.notify(payload);
}

/// Writes focus/mouse protocol input without snapping a viewport the user is
/// reading back to the live prompt.
///
/// # Safety
/// `handle` must be live and `bytes` valid for `len`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_write_control(
    handle: *mut TerminalHandle,
    bytes: *const u8,
    len: usize,
) {
    if handle.is_null() || bytes.is_null() || len == 0 {
        return;
    }
    let terminal = &mut *handle;
    let payload = std::slice::from_raw_parts(bytes, len).to_vec();
    terminal.notifier.notify(payload);
}

/// Completes a pending OSC 52 clipboard read after Terminal's confirmation sheet
/// has resolved it. Denied requests are removed without ever writing clipboard
/// contents to the PTY.
///
/// # Safety
/// `handle` must be live and `bytes` valid for `len` when non-null.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_resolve_clipboard(
    handle: *mut TerminalHandle,
    request_id: u64,
    bytes: *const u8,
    len: usize,
    approved: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let format = {
        let mut shared = terminal.shared.lock();
        let Some(index) = shared
            .pending_clipboard
            .iter()
            .position(|(id, _)| *id == request_id)
        else {
            return;
        };
        shared
            .pending_clipboard
            .remove(index)
            .map(|(_, format)| format)
    };
    let Some(format) = format else { return };
    if !approved {
        return;
    }
    let text = if bytes.is_null() || len == 0 {
        ""
    } else {
        std::str::from_utf8(std::slice::from_raw_parts(bytes, len)).unwrap_or("")
    };
    terminal.notifier.notify(format(text).into_bytes());
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_resize(
    handle: *mut TerminalHandle,
    columns: u16,
    rows: u16,
    cell_width: u16,
    cell_height: u16,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let window_size = WindowSize {
        num_lines: rows.max(1),
        num_cols: columns.max(1),
        cell_width: cell_width.max(1),
        cell_height: cell_height.max(1),
    };
    terminal.shared.lock().window_size = window_size;
    *terminal.kitty_graphics_size.lock() = KittyGraphicsSize {
        columns: columns.max(1) as usize,
        rows: rows.max(1) as usize,
        cell_width: f32::from(cell_width.max(1)),
        cell_height: f32::from(cell_height.max(1)),
    };

    let size = TermSize {
        columns: columns.max(1) as usize,
        screen_lines: rows.max(1) as usize,
    };
    terminal.term.lock().resize(size);
    terminal.notifier.on_resize(window_size);
}

/// Scrolls by `delta` lines, positive toward older output.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_scroll(handle: *mut TerminalHandle, delta: i32) {
    if handle.is_null() {
        return;
    }
    (*handle).term.lock().scroll_display(Scroll::Delta(delta));
}

/// Puts the viewport `offset` lines above the live prompt.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_scroll_to_offset(
    handle: *mut TerminalHandle,
    offset: usize,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let current = term.grid().display_offset() as i32;
    term.scroll_display(Scroll::Delta(offset as i32 - current));
}

/// How many lines the viewport sits above the live prompt. Separate from
/// `terminal_alacritty_snapshot` because a scroll gesture needs this several
/// times a frame and a snapshot rebuilds every visible cell.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_display_offset(handle: *mut TerminalHandle) -> usize {
    if handle.is_null() {
        return 0;
    }
    let mut term = (*handle).term.lock();
    clamp_display_offset(&mut term);
    term.grid().display_offset()
}

/// The viewport cell an input method's uncommitted text belongs at.
///
/// Not the snapshot's cursor, which is -1 whenever there is no cursor to draw.
/// A TUI hides its cursor constantly — some for good, most around each redraw
/// — and a composition must stay on screen regardless, because it is the only
/// sight of what is being typed. Scrolled back, the cursor can be below the
/// viewport; the composition then takes the last row rather than moving the
/// reader's view before anything has been committed.
fn composition_anchor<T: EventListener>(term: &Term<T>) -> (isize, isize) {
    let content = term.renderable_content();
    let point = content.cursor.point;
    let last_row = term.screen_lines().saturating_sub(1) as isize;
    let line = point.line.0 as isize + content.display_offset as isize;
    (line.clamp(0, last_row), point.column.0 as isize)
}

/// Separate from `terminal_alacritty_snapshot` because an input method asks
/// on every keystroke and a snapshot rebuilds every visible cell.
///
/// # Safety
/// `handle` must be live; `line` and `column` must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_composition_anchor(
    handle: *mut TerminalHandle,
    line: *mut isize,
    column: *mut isize,
) {
    if handle.is_null() || line.is_null() || column.is_null() {
        return;
    }
    let mut term = (*handle).term.lock();
    clamp_display_offset(&mut term);
    let (anchor_line, anchor_column) = composition_anchor(&term);
    *line = anchor_line;
    *column = anchor_column;
}

/// # Safety
/// `handle` must be live and `theme` valid for the call.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_set_theme(
    handle: *mut TerminalHandle,
    theme: *const AlacrittyPalette,
) {
    if handle.is_null() || theme.is_null() {
        return;
    }
    (*handle).shared.lock().theme = *theme;
}

/// Replaces the cursor a program sees before it selects one with DECSCUSR.
/// A program that already asked for its own style keeps it — `Term` holds
/// that choice separately from the configured default.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_set_cursor_style(
    handle: *mut TerminalHandle,
    shape: u8,
    blinking: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.term_config.default_cursor_style = configured_cursor_style(shape, blinking);
    let term_config = terminal.term_config.clone();
    terminal.term.lock().set_options(term_config);
}

// MARK: - Selection

/// The grid point under a viewport row, at the current scroll position. A
/// selection is kept in grid coordinates, which is what lets a shift-click
/// extend one after the view has scrolled away from where it started.
fn viewport_point<T: EventListener>(term: &mut Term<T>, line: i32, column: usize) -> Point {
    clamp_display_offset(term);
    let offset = term.grid().display_offset() as i32;
    Point::new(Line(line - offset), Column(column))
}

/// Starts a selection at a viewport cell. `kind` is 0 simple, 1 semantic
/// (word), 2 line — matching single, double, and triple click.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_selection_start(
    handle: *mut TerminalHandle,
    line: i32,
    column: usize,
    kind: u32,
    right_half: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let point = viewport_point(&mut term, line, column);
    let side = if right_half { Side::Right } else { Side::Left };
    let selection_type = match kind {
        1 => SelectionType::Semantic,
        2 => SelectionType::Lines,
        _ => SelectionType::Simple,
    };
    term.selection = Some(Selection::new(selection_type, point, side));
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_selection_update(
    handle: *mut TerminalHandle,
    line: i32,
    column: usize,
    right_half: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let point = viewport_point(&mut term, line, column);
    let side = if right_half { Side::Right } else { Side::Left };
    if let Some(selection) = term.selection.as_mut() {
        selection.update(point, side);
    }
}

/// Moves the loose end of the selection already there to a viewport cell,
/// which is what a shift-click does, and reports whether there was one to
/// move. False means the caller should start a selection instead.
///
/// This is not `terminal_alacritty_has_selection` plus an update: that asks
/// whether there is text to copy, and a bare click leaves an anchor holding
/// none. Extending has to follow the anchor, or a click then a shift-click
/// would select nothing.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_selection_extend(
    handle: *mut TerminalHandle,
    line: i32,
    column: usize,
    right_half: bool,
) -> bool {
    if handle.is_null() {
        return false;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let point = viewport_point(&mut term, line, column);
    let side = if right_half { Side::Right } else { Side::Left };
    let Some(selection) = term.selection.as_mut() else {
        return false;
    };
    selection.update(point, side);
    true
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_selection_clear(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    (*handle).term.lock().selection = None;
}

/// Selects every row, scrollback included.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_select_all(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let start = Point::new(term.topmost_line(), Column(0));
    let end = Point::new(term.bottommost_line(), term.last_column());
    let mut selection = Selection::new(SelectionType::Simple, start, Side::Left);
    selection.update(end, Side::Right);
    term.selection = Some(selection);
}

/// Whether anything is selected.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_has_selection(handle: *mut TerminalHandle) -> bool {
    if handle.is_null() {
        return false;
    }
    (*handle)
        .term
        .lock()
        .selection_to_string()
        .is_some_and(|text| !text.is_empty())
}

/// Copies the selection into `buffer`, returning the byte length written, or
/// the length required when `buffer` is null or `capacity` is too small.
///
/// # Safety
/// `handle` must be live and `buffer` valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_selection_text(
    handle: *mut TerminalHandle,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let text = (*handle)
        .term
        .lock()
        .selection_to_string()
        .unwrap_or_default();
    let bytes = text.as_bytes();
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

// MARK: - Find

/// Counts every match of `needle` in the screen and scrollback, and selects
/// the one nearest the viewport.
///
/// The needle is matched literally: Terminal's find bar is a plain text field, so
/// regex metacharacters in it are escaped rather than interpreted.
///
/// # Safety
/// `handle` must be live and `needle` a valid C string.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_find(
    handle: *mut TerminalHandle,
    needle: *const c_char,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    terminal.matches.clear();
    terminal.match_index = 0;

    let Some(needle) = cstr(needle).filter(|value| !value.is_empty()) else {
        terminal.term.lock().selection = None;
        return 0;
    };
    let Ok(mut regex) = RegexSearch::new(&regex_escape(&needle)) else {
        return 0;
    };

    let term = terminal.term.lock();
    let start = Point::new(term.topmost_line(), Column(0));
    let end = Point::new(term.bottommost_line(), term.last_column());
    for found in RegexIter::new(start, end, Direction::Right, &term, &mut regex) {
        terminal.matches.push((*found.start(), *found.end()));
        // A pathological pattern on a full scrollback would otherwise scan for
        // long enough to stall the caller, which is on the main thread.
        if terminal.matches.len() >= 10_000 {
            break;
        }
    }
    terminal.matches.len()
}

/// Selects and reveals the next or previous match, returning its zero-based
/// index, or -1 when there are none.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_find_step(
    handle: *mut TerminalHandle,
    forward: bool,
) -> isize {
    if handle.is_null() {
        return -1;
    }
    let terminal = &mut *handle;
    let count = terminal.matches.len();
    if count == 0 {
        return -1;
    }

    terminal.match_index = if forward {
        (terminal.match_index + 1) % count
    } else {
        (terminal.match_index + count - 1) % count
    };
    let (start, end) = terminal.matches[terminal.match_index];

    let mut term = terminal.term.lock();
    let mut selection = Selection::new(SelectionType::Simple, start, Side::Left);
    selection.update(end, Side::Right);
    term.selection = Some(selection);
    term.scroll_to_point(start);
    terminal.match_index as isize
}

/// Clears the find and its selection.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_find_end(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.matches.clear();
    terminal.match_index = 0;
    terminal.term.lock().selection = None;
}

/// Escapes a literal needle for the regex engine, so a search for `a.b` does
/// not also match `axb`.
fn regex_escape(needle: &str) -> String {
    let mut escaped = String::with_capacity(needle.len() * 2);
    for character in needle.chars() {
        if "\\.+*?()|[]{}^$".contains(character) {
            escaped.push('\\');
        }
        escaped.push(character);
    }
    escaped
}

// MARK: - Screen contents

#[derive(Clone, Debug, PartialEq, Eq)]
struct VtStyle {
    foreground: u32,
    background: u32,
    flags: u16,
    hyperlink: Option<String>,
}

fn style_for(cell: &Cell, colors: &Colors, theme: &AlacrittyPalette) -> VtStyle {
    let mut flags = 0;
    for (source, target) in [
        (Flags::BOLD, TERMINAL_CELL_BOLD),
        (Flags::ITALIC, TERMINAL_CELL_ITALIC),
        (Flags::STRIKEOUT, TERMINAL_CELL_STRIKEOUT),
        (Flags::DIM, TERMINAL_CELL_DIM),
        (Flags::HIDDEN, TERMINAL_CELL_HIDDEN),
        (Flags::INVERSE, TERMINAL_CELL_INVERSE),
    ] {
        if cell.flags.contains(source) {
            flags |= target;
        }
    }
    if cell.flags.intersects(Flags::ALL_UNDERLINES) {
        flags |= TERMINAL_CELL_UNDERLINE;
    }
    VtStyle {
        foreground: resolve(cell.fg, colors, theme),
        background: resolve(cell.bg, colors, theme),
        flags,
        hyperlink: cell.hyperlink().map(|link| link.uri().to_owned()),
    }
}

fn push_sgr(output: &mut Vec<u8>, style: &VtStyle) {
    let foreground = unpack(style.foreground);
    let background = unpack(style.background);
    let mut codes = vec![
        "0".to_owned(),
        format!("38;2;{};{};{}", foreground.r, foreground.g, foreground.b),
        format!("48;2;{};{};{}", background.r, background.g, background.b),
    ];
    for (flag, code) in [
        (TERMINAL_CELL_BOLD, "1"),
        (TERMINAL_CELL_DIM, "2"),
        (TERMINAL_CELL_ITALIC, "3"),
        (TERMINAL_CELL_UNDERLINE, "4"),
        (TERMINAL_CELL_INVERSE, "7"),
        (TERMINAL_CELL_HIDDEN, "8"),
        (TERMINAL_CELL_STRIKEOUT, "9"),
    ] {
        if style.flags & flag != 0 {
            codes.push(code.to_owned());
        }
    }
    output.extend_from_slice(b"\x1b[");
    output.extend_from_slice(codes.join(";").as_bytes());
    output.push(b'm');
}

fn push_hyperlink(output: &mut Vec<u8>, uri: Option<&str>) {
    output.extend_from_slice(b"\x1b]8;;");
    if let Some(uri) = uri {
        output.extend_from_slice(uri.as_bytes());
    }
    output.extend_from_slice(b"\x1b\\");
}

fn cell_has_visible_content(cell: &Cell) -> bool {
    cell.c != ' '
        || cell.zerowidth().is_some_and(|marks| !marks.is_empty())
        || cell.fg != Color::Named(NamedColor::Foreground)
        || cell.bg != Color::Named(NamedColor::Background)
        || cell.flags.intersects(
            Flags::BOLD
                | Flags::ITALIC
                | Flags::ALL_UNDERLINES
                | Flags::STRIKEOUT
                | Flags::DIM
                | Flags::HIDDEN
                | Flags::INVERSE,
        )
        || cell.hyperlink().is_some()
}

/// Serializes screen contents with enough VT state to replay their appearance
/// into either backend. Soft-wrapped rows stay joined so the new terminal can
/// reflow them at its current width.
fn serialize_vt<T: EventListener>(
    term: &Term<T>,
    theme: &AlacrittyPalette,
    scrollback_only: bool,
) -> Vec<u8> {
    let first_line = term.topmost_line();
    let last_line = if scrollback_only {
        Line(-1)
    } else {
        term.bottommost_line()
    };
    serialize_vt_rows(term, theme, first_line, last_line)
}

/// Whether `line` continues on the next row: its text is joined to the next
/// row's in the export rather than ended with `\r\n`.
fn row_is_wrapped<T: EventListener>(term: &Term<T>, line: Line) -> bool {
    term.grid()[line][Column(term.columns() - 1)]
        .flags
        .contains(Flags::WRAPLINE)
}

/// The whole-buffer export's last `max_lines` pieces, split on `\n`, joined
/// again: byte for byte what cutting `serialize_vt(term, theme, false)` gives,
/// built from those rows alone. It can start fresh there because every `\n`
/// in the export ends a row that is not wrapped, after which no style or link
/// is open.
fn serialize_vt_tail<T: EventListener>(
    term: &Term<T>,
    theme: &AlacrittyPalette,
    max_lines: usize,
) -> Vec<u8> {
    if max_lines == 0 {
        return Vec::new();
    }
    let first_line = term.topmost_line();
    let last_line = term.bottommost_line();
    // Upward from the bottom: the piece after the last `\r\n` is one, and
    // each row that is not wrapped ends another. The row after the one whose
    // `\r\n` would make one piece too many is where the tail starts.
    let mut start = first_line;
    let mut newlines = 0;
    let mut line = last_line;
    while line >= first_line {
        if !row_is_wrapped(term, line) {
            if newlines == max_lines - 1 {
                start = line + 1;
                break;
            }
            newlines += 1;
        }
        line -= 1;
    }
    serialize_vt_rows(term, theme, start, last_line)
}

fn serialize_vt_rows<T: EventListener>(
    term: &Term<T>,
    theme: &AlacrittyPalette,
    first_line: Line,
    last_line: Line,
) -> Vec<u8> {
    if last_line < first_line {
        return Vec::new();
    }

    let colors = term.colors();
    let columns = term.columns();
    let mut output = Vec::new();
    let mut active_style: Option<VtStyle> = None;
    let mut active_link: Option<String> = None;

    for line in (first_line.0..=last_line.0).map(Line::from) {
        let row = &term.grid()[line];
        let wrapped = row[Column(columns - 1)].flags.contains(Flags::WRAPLINE);
        let length = if wrapped {
            columns
        } else {
            row[..]
                .iter()
                .rposition(cell_has_visible_content)
                .map_or(0, |column| column + 1)
        };

        for column in 0..length {
            let cell = &row[Column(column)];
            if cell
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }

            let style = style_for(cell, colors, theme);
            if active_style.as_ref() != Some(&style) {
                if active_link.as_deref() != style.hyperlink.as_deref() {
                    if active_link.is_some() {
                        push_hyperlink(&mut output, None);
                    }
                    if let Some(uri) = style.hyperlink.as_deref() {
                        push_hyperlink(&mut output, Some(uri));
                    }
                    active_link = style.hyperlink.clone();
                }
                push_sgr(&mut output, &style);
                active_style = Some(style);
            }

            let mut encoded = [0; 4];
            output.extend_from_slice(cell.c.encode_utf8(&mut encoded).as_bytes());
            for mark in cell.zerowidth().into_iter().flatten() {
                output.extend_from_slice(mark.encode_utf8(&mut encoded).as_bytes());
            }
        }

        if !wrapped {
            if active_link.take().is_some() {
                push_hyperlink(&mut output, None);
            }
            if active_style.take().is_some() {
                output.extend_from_slice(b"\x1b[0m");
            }
            output.extend_from_slice(b"\r\n");
        }
    }
    if active_link.is_some() {
        push_hyperlink(&mut output, None);
    }
    if active_style.is_some() {
        output.extend_from_slice(b"\x1b[0m");
    }
    output
}

/// Writes the whole buffer — scrollback and screen — as a styled VT stream
/// into `buffer`, using the same length protocol as selection text. This backs
/// Terminal's history capture and its tab-switcher previews.
///
/// # Safety
/// `handle` must be live and `buffer` valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_buffer_text(
    handle: *mut TerminalHandle,
    scrollback_only: bool,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let term = terminal.term.lock();
    let bytes = serialize_vt(&term, &theme, scrollback_only);
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

/// The last `max_lines` lines of `terminal_alacritty_buffer_text`'s
/// whole-buffer stream — exactly what splitting that stream on `\n` and
/// keeping its last `max_lines` pieces gives — without building the rest, so
/// a read of a pane's newest lines costs those lines, not the scrollback.
/// Same length protocol.
///
/// # Safety
/// `handle` must be live and `buffer` valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_buffer_tail_text(
    handle: *mut TerminalHandle,
    max_lines: usize,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let term = terminal.term.lock();
    let bytes = serialize_vt_tail(&term, &theme, max_lines);
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

/// Apply the same URL delimiter heuristics as Alacritty's hint system.
fn post_process_url_match<T: EventListener>(term: &Term<T>, regex_match: &Match) -> Option<Match> {
    let mut iter = term.grid().iter_from(*regex_match.start());
    let mut c = iter.cell().c;

    // A URL inside prose commonly ends immediately before an unmatched
    // closing bracket, while balanced brackets can legitimately be in a URL.
    let end = *regex_match.end();
    let mut open_parens = 0;
    let mut open_brackets = 0;
    loop {
        match c {
            '(' => open_parens += 1,
            '[' => open_brackets += 1,
            ')' if open_parens == 0 => {
                iter.prev();
                break;
            }
            ')' => open_parens -= 1,
            ']' if open_brackets == 0 => {
                iter.prev();
                break;
            }
            ']' => open_brackets -= 1,
            _ => {}
        }

        if iter.point() == end {
            break;
        }

        let Some(indexed) = iter.next() else {
            break;
        };
        c = indexed.cell.c;
    }

    let start = *regex_match.start();
    while iter.point() != start {
        if !matches!(c, '.' | ',' | ':' | ';' | '?' | '!' | '(' | '[' | '\'') {
            break;
        }

        let Some(indexed) = iter.prev() else {
            break;
        };
        c = indexed.cell.c;
    }

    (start <= iter.point()).then(|| start..=iter.point())
}

/// Finds Alacritty's default plain-text URL hint under a grid point.
fn plain_url_at<T: EventListener>(
    term: &Term<T>,
    regex: &mut RegexSearch,
    point: Point,
) -> Option<(String, Match)> {
    let mut start = term.line_search_left(point);
    let mut end = term.line_search_right(point);
    start.line = start.line.max(point.line - MAX_URL_SEARCH_LINES);
    end.line = end.line.min(point.line + MAX_URL_SEARCH_LINES);

    let raw_match =
        RegexIter::new(start, end, Direction::Right, term, regex).find(|rm| rm.contains(&point))?;
    let raw_end = *raw_match.end();
    let mut next_match = Some(raw_match);

    // Post-processing can split a greedy regex match at an unmatched closing
    // bracket. Keep searching inside the original range so a later URL remains
    // clickable, matching Alacritty's hint behavior.
    while let Some(regex_match) = next_match {
        let processed = post_process_url_match(term, &regex_match);
        if processed.as_ref().is_some_and(|rm| rm.contains(&point)) {
            let bounds = processed.unwrap();
            let url = term.bounds_to_string(*bounds.start(), *bounds.end());
            return Some((url, bounds));
        }

        let next_start = processed
            .as_ref()
            .map_or_else(|| *regex_match.start(), |rm| *rm.end())
            .add(term, Boundary::Grid, 1);
        if next_start > raw_end {
            return None;
        }
        next_match = term.regex_search_right(regex, next_start, raw_end);
    }

    None
}

/// Finds the contiguous OSC 8 hyperlink under a grid point.
fn hyperlink_url_at<T: EventListener>(term: &Term<T>, point: Point) -> Option<(String, Match)> {
    let hyperlink = term.grid()[point].hyperlink()?;
    let grid = term.grid();

    let mut end = point;
    for cell in grid.iter_from(point) {
        if cell.hyperlink().as_ref() == Some(&hyperlink) {
            end = cell.point;
        } else {
            break;
        }
    }

    let mut start = point;
    let mut iter = grid.iter_from(point);
    while let Some(cell) = iter.prev() {
        if cell.hyperlink().as_ref() == Some(&hyperlink) {
            start = cell.point;
        } else {
            break;
        }
    }

    Some((hyperlink.uri().to_owned(), start..=end))
}

/// Returns the OSC 8 hyperlink or plain-text URL under a viewport cell.
///
/// # Safety
/// `handle` must be live; `range` must be null or valid; and `buffer` must be
/// null or valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_url_at(
    handle: *mut TerminalHandle,
    line: i32,
    column: usize,
    range: *mut TerminalURLRange,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    if line < 0 || line as usize >= term.screen_lines() || column >= term.columns() {
        return 0;
    }
    clamp_display_offset(&mut term);
    let offset = term.grid().display_offset();
    let point = Point::new(Line(line - offset as i32), Column(column));
    let Some((url, bounds)) = hyperlink_url_at(&term, point)
        .or_else(|| plain_url_at(&term, &mut terminal.url_regex, point))
    else {
        return 0;
    };
    if !range.is_null() {
        *range = TerminalURLRange {
            start_line: bounds.start().line.0 + offset as i32,
            start_column: bounds.start().column.0,
            end_line: bounds.end().line.0 + offset as i32,
            end_column: bounds.end().column.0,
        };
    }
    let bytes = url.as_bytes();
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

/// Whether the primary screen has rows above the viewport — Terminal uses this to
/// tell a scrolled shell from a full-screen TUI.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_has_scrollback(handle: *mut TerminalHandle) -> bool {
    if handle.is_null() {
        return false;
    }
    let term = (*handle).term.lock();
    !term.mode().contains(TermMode::ALT_SCREEN) && term.grid().history_size() > 0
}

/// Clears the screen and the scrollback.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_clear(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    let mut term = (*handle).term.lock();
    term.grid_mut().clear_viewport();
    term.grid_mut().clear_history();
    let mut graphics = (*handle).kitty_graphics.lock();
    let primary = graphics.state.clear_screen(KittyGraphicsScreen::Primary);
    let alternate = graphics.state.clear_screen(KittyGraphicsScreen::Alternate);
    if primary || alternate {
        graphics.mark_changed();
    }
}

/// Whether Alacritty is buffering a DEC synchronized update.
///
/// Expires the deadline here as well as on wakeup: wakeups stop when the PTY
/// goes idle, so an update whose terminator never arrived would otherwise
/// gate frames until the program produced output again — a stuck pane rather
/// than a stale one. The ending flag stays wakeup-only, because it precedes
/// the parser committing the buffered frame.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_synchronized_update(
    handle: *mut TerminalHandle,
) -> bool {
    if handle.is_null() {
        return false;
    }
    let mut shared = (*handle).shared.lock();
    if shared.synchronized_update && shared.synchronized_update_timed_out() {
        shared.clear_synchronized_update();
    }
    shared.synchronized_update
}

/// Which viewport rows changed since the last call, resetting the emulator's
/// damage as it goes.
///
/// A wakeup only means bytes arrived, not that the grid moved: a heartbeat, a
/// cursor-position query, or output that overwrites a cell with identical
/// contents all wake the host for nothing. And when something *has* changed it
/// is usually one row — a prompt redraw, a cursor blink — so rebuilding every
/// cell's draw instance is almost all waste.
///
/// Rows rather than the full spans: the renderer caches per row and columns
/// would not let it skip any more work, so carrying them would only widen the
/// FFI. The row list belongs to the handle and is valid until the next call.
///
/// # Safety
/// `handle` must be live and `out` a valid `TerminalDamage`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_take_damage(
    handle: *mut TerminalHandle,
    out: *mut TerminalDamage,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.dirty_rows.clear();

    let mut term = terminal.term.lock();
    clamp_display_offset(&mut term);
    let mut kind = match term.damage() {
        TermDamage::Full => TERMINAL_DAMAGE_FULL,
        TermDamage::Partial(iter) => {
            for bounds in iter {
                terminal.dirty_rows.push(bounds.line);
            }
            if terminal.dirty_rows.is_empty() {
                TERMINAL_DAMAGE_NONE
            } else {
                TERMINAL_DAMAGE_PARTIAL
            }
        }
    };
    term.reset_damage();
    drop(term);
    let graphics_revision = terminal.kitty_graphics.lock().revision;
    if graphics_revision != terminal.last_kitty_damage_revision {
        terminal.last_kitty_damage_revision = graphics_revision;
        kind = TERMINAL_DAMAGE_FULL;
        terminal.dirty_rows.clear();
    }

    *out = TerminalDamage {
        kind,
        rows: terminal.dirty_rows.as_ptr(),
        rows_len: terminal.dirty_rows.len(),
    };
}

/// Fills `out` with the visible grid.
///
/// The cell array belongs to the handle and stays valid only until the next
/// call on it, which keeps a redraw from allocating.
///
/// # Safety
/// `handle` must be live and `out` must be a valid `TerminalSnapshot`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_snapshot(
    handle: *mut TerminalHandle,
    out: *mut TerminalSnapshot,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let mut term = terminal.term.lock();
    clamp_display_offset(&mut term);

    let columns = term.columns();
    let screen_lines = term.screen_lines();
    let background = term.colors()[NamedColor::Background as usize]
        .map(pack)
        .unwrap_or(theme.background);

    terminal.cells.clear();
    terminal.cell_text.clear();
    terminal.cells.resize(
        columns * screen_lines,
        TerminalCell {
            ch: u32::from(' '),
            fg: theme.foreground,
            bg: background,
            text_offset: 0,
            text_len: 0,
            flags: 0,
        },
    );

    let content = term.renderable_content();
    let selection = content.selection;
    let colors = content.colors;

    for item in content.display_iter {
        // `display_iter` numbers lines relative to the *display*, not the
        // viewport: scrolled back by N, it yields -N..screen_lines-N. Adding
        // the offset maps that onto viewport rows 0..screen_lines. Dropping
        // the negative half instead would blank exactly the N rows the user
        // just scrolled to.
        let line = item.point.line.0 + content.display_offset as i32;
        let column = item.point.column.0;
        if line < 0 || line as usize >= screen_lines || column >= columns {
            continue;
        }
        terminal.cells[line as usize * columns + column] = convert_cell(
            item.cell,
            selection.is_some_and(|range| range.contains(item.point)),
            colors,
            &theme,
            &mut terminal.cell_text,
        );
    }

    let cursor = content.cursor;
    let hidden = !term.mode().contains(TermMode::SHOW_CURSOR)
        || matches!(cursor.shape, CursorShape::Hidden)
        || content.display_offset != 0;
    let (cursor_line, cursor_column) = if hidden {
        (-1, -1)
    } else {
        (cursor.point.line.0 as isize, cursor.point.column.0 as isize)
    };

    *out = TerminalSnapshot {
        cells: terminal.cells.as_ptr(),
        columns,
        rows: screen_lines,
        cursor_line,
        cursor_column,
        cursor_shape: snapshot_cursor_shape(cursor.shape),
        cursor_color: colors[NamedColor::Cursor as usize]
            .map(pack)
            .unwrap_or(theme.cursor),
        background,
        cursor_blinking: term.cursor_style().blinking,
        text: terminal.cell_text.as_ptr(),
        text_len: terminal.cell_text.len(),
        display_offset: content.display_offset,
        total_lines: term.total_lines(),
        screen_lines,
    };
}

/// Fills `out` with the row directly below the viewport, so a host scrolled a
/// fraction of a row upward has something to draw in the strip that shift
/// opens at the bottom edge. Returns false — leaving `out` untouched — when
/// the viewport already ends on the newest row and no such line exists.
///
/// # Safety
/// `handle` must be live and `out` must be a valid `TerminalOverscanRow`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_overscan_row(
    handle: *mut TerminalHandle,
    out: *mut TerminalOverscanRow,
) -> bool {
    if handle.is_null() || out.is_null() {
        return false;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let mut term = terminal.term.lock();
    clamp_display_offset(&mut term);

    let Some(line) = overscan_line(&term) else {
        return false;
    };

    let columns = term.columns();
    let colors = term.colors();
    let selection = term.selection.as_ref().and_then(|s| s.to_range(&term));

    terminal.overscan_cells.clear();
    terminal.overscan_text.clear();
    terminal.overscan_cells.reserve(columns);
    let row = &term.grid()[line];
    for column in 0..columns {
        let point = Point::new(line, Column(column));
        let cell = convert_cell(
            &row[Column(column)],
            selection.is_some_and(|range| range.contains(point)),
            colors,
            &theme,
            &mut terminal.overscan_text,
        );
        terminal.overscan_cells.push(cell);
    }

    *out = TerminalOverscanRow {
        cells: terminal.overscan_cells.as_ptr(),
        columns,
        text: terminal.overscan_text.as_ptr(),
        text_len: terminal.overscan_text.len(),
    };
    true
}

/// Fills `out` with visible Kitty image placements. PNG pointers belong to the
/// handle and remain valid until its next FFI call.
///
/// # Safety
/// `handle` must be live and `out` must be a valid `TerminalKittySnapshot`.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_kitty_snapshot(
    handle: *mut TerminalHandle,
    out: *mut TerminalKittySnapshot,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let (history_size, display_offset, rows, columns, screen) = {
        let term = terminal.term.lock();
        (
            term.grid().history_size(),
            term.grid().display_offset(),
            term.grid().screen_lines(),
            term.grid().columns(),
            KittyGraphicsScreen::from_alternate_screen(term.mode().contains(TermMode::ALT_SCREEN)),
        )
    };
    let (revision, mut placements) = {
        let graphics = terminal.kitty_graphics.lock();
        (
            graphics.revision,
            graphics
                .state
                .render_placements(history_size, display_offset, rows, columns, screen),
        )
    };
    placements.sort_by(|left, right| {
        left.z_index
            .cmp(&right.z_index)
            .then(left.image_id.cmp(&right.image_id))
            .then(left.placement_id.cmp(&right.placement_id))
            .then(left.placement_serial.cmp(&right.placement_serial))
    });

    terminal.kitty_placements.clear();
    terminal.kitty_images.clear();
    terminal.kitty_placements.reserve(placements.len());
    terminal.kitty_images.reserve(placements.len());
    for placement in placements {
        terminal.kitty_images.push(placement.png);
        let png = terminal
            .kitty_images
            .last()
            .expect("image was retained for the placement");
        terminal.kitty_placements.push(TerminalKittyPlacement {
            placement_serial: placement.placement_serial,
            image_id: placement.image_id,
            placement_id: placement.placement_id,
            png: png.as_ptr(),
            png_len: png.len(),
            image_width: placement.image_width,
            image_height: placement.image_height,
            image_generation: placement.image_generation,
            viewport_row: placement.viewport_row,
            column: placement.column,
            source_x: placement.source_x,
            source_y: placement.source_y,
            source_width: placement.source_width,
            source_height: placement.source_height,
            display_columns: placement.display_columns,
            display_rows: placement.display_rows,
            occupied_columns: placement.occupied_columns,
            occupied_rows: placement.occupied_rows,
            x_offset: placement.x_offset,
            y_offset: placement.y_offset,
            z_index: placement.z_index,
        });
    }

    *out = TerminalKittySnapshot {
        revision,
        placements: terminal.kitty_placements.as_ptr(),
        placements_len: terminal.kitty_placements.len(),
    };
}

/// Whether the terminal is in an application/alt-screen mode where arrow keys
/// and the keypad take their application forms.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_mode(handle: *mut TerminalHandle) -> u32 {
    if handle.is_null() {
        return 0;
    }
    let term = (*handle).term.lock();
    let mode = term.mode();
    let mut result = 0u32;
    if mode.contains(TermMode::APP_CURSOR) {
        result |= 1 << 0;
    }
    if mode.contains(TermMode::APP_KEYPAD) {
        result |= 1 << 1;
    }
    if mode.contains(TermMode::ALT_SCREEN) {
        result |= 1 << 2;
    }
    if mode.contains(TermMode::BRACKETED_PASTE) {
        result |= 1 << 3;
    }
    if mode.intersects(TermMode::MOUSE_MODE) {
        result |= 1 << 4;
    }
    if mode.contains(TermMode::FOCUS_IN_OUT) {
        result |= 1 << 5;
    }
    if mode.contains(TermMode::MOUSE_REPORT_CLICK) {
        result |= 1 << 6;
    }
    if mode.contains(TermMode::MOUSE_DRAG) {
        result |= 1 << 7;
    }
    if mode.contains(TermMode::MOUSE_MOTION) {
        result |= 1 << 8;
    }
    if mode.contains(TermMode::SGR_MOUSE) {
        result |= 1 << 9;
    }
    if mode.contains(TermMode::ALTERNATE_SCROLL) {
        result |= 1 << 10;
    }
    result
}

/// Marks the shell as gone so teardown does not wait on a stopped loop.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn terminal_alacritty_mark_exited(handle: *mut TerminalHandle) {
    if handle.is_null() {
        return;
    }
    (*handle).exited = true;
}

#[cfg(test)]
mod tests {
    use super::*;
    use alacritty_terminal::event::VoidListener;
    use alacritty_terminal::vte::ansi::Processor;

    fn intercept(interceptor: &mut OscInterceptor, input: &[u8]) -> (Vec<u8>, Vec<OscEvent>) {
        let (output, events) = interceptor.process(input);
        (output.into_owned(), events)
    }

    /// A scroll region that does not start at the top pushes nothing into the
    /// scrollback, so a scrolled-back viewport must not move for it. Upstream
    /// moved it a row per scroll and eventually past the history, where the
    /// ring buffer wraps and the viewport repeats rows of the live screen;
    /// the vendored grid fix keeps it where the user left it.
    #[test]
    fn a_region_scroll_leaves_a_scrolled_back_viewport_where_it_was() {
        let size = TermSize {
            columns: 20,
            screen_lines: 10,
        };
        let config = Config {
            scrolling_history: 1000,
            ..Config::default()
        };
        let mut term = Term::new(config, &size, VoidListener);
        let mut processor: Processor = Processor::new();
        // Fourteen lines on a ten-row screen leave five in the scrollback.
        for index in 0..14 {
            processor.advance(&mut term, format!("line{index}\r\n").as_bytes());
        }
        assert_eq!(term.grid().history_size(), 5);
        term.scroll_display(Scroll::Delta(3));

        // Rows five to ten scroll six times with the cursor on the region's
        // last row. Nothing reaches the scrollback.
        processor.advance(&mut term, b"\x1b[5;10r\x1b[10;1H");
        for index in 0..6 {
            processor.advance(&mut term, format!("region{index}\r\n").as_bytes());
        }
        assert_eq!(term.grid().history_size(), 5);
        assert_eq!(term.grid().display_offset(), 3);
        // The safety net has nothing to do for a viewport inside the history.
        clamp_display_offset(&mut term);
        assert_eq!(term.grid().display_offset(), 3);

        let content = term.renderable_content();
        let mut rows = vec![String::new(); 10];
        for item in content.display_iter {
            let line = item.point.line.0 + content.display_offset as i32;
            if (0..10).contains(&line) {
                rows[line as usize].push(item.cell.c);
            }
        }
        let rows: Vec<&str> = rows.iter().map(|row| row.trim_end()).collect();
        // Three rows of scrollback, the fixed rows above the region, then the
        // region's newest rows, with nothing shown twice.
        assert_eq!(
            rows,
            [
                "line2", "line3", "line4", "line5", "line6", "line7", "line8", "region1",
                "region2", "region3"
            ]
        );
    }

    /// A program can stack combining marks onto one cell without end. The
    /// vendored cell keeps the first nine and drops the rest, so a stream of
    /// them cannot grow the grid's memory without bound.
    #[test]
    fn a_cell_keeps_at_most_nine_combining_marks() {
        let size = TermSize {
            columns: 20,
            screen_lines: 3,
        };
        let mut term = Term::new(Config::default(), &size, VoidListener);
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, format!("e{}", "\u{301}".repeat(100)).as_bytes());

        let cell = &term.grid()[Point::new(Line(0), Column(0))];
        assert_eq!(cell.c, 'e');
        assert_eq!(cell.zerowidth(), Some(&['\u{301}'; 9][..]));
    }

    /// Upstream dropped the bottom of the title stack, not the keyboard mode
    /// stack, once a program pushed past the keyboard stack's depth, and
    /// panicked when the title stack was empty. Terminal leaves the kitty
    /// keyboard protocol off, so this guards the day it is turned on.
    #[test]
    fn overflowing_the_keyboard_mode_stack_drops_its_oldest_mode() {
        let size = TermSize {
            columns: 20,
            screen_lines: 3,
        };
        let config = Config {
            kitty_keyboard: true,
            ..Config::default()
        };
        let mut term = Term::new(config, &size, VoidListener);
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, "\x1b[>1u".repeat(5000).as_bytes());

        assert!(term.mode().contains(TermMode::DISAMBIGUATE_ESC_CODES));
    }

    #[test]
    fn configured_cursor_style_maps_shape_and_blinking() {
        let block = configured_cursor_style(0, true);
        assert_eq!(block.shape, CursorShape::Block);
        assert!(block.blinking);

        let underline = configured_cursor_style(1, false);
        assert_eq!(underline.shape, CursorShape::Underline);
        assert!(!underline.blinking);

        let beam = configured_cursor_style(2, true);
        assert_eq!(beam.shape, CursorShape::Beam);
        assert!(beam.blinking);

        // An unknown discriminant is the host disagreeing with this file about
        // the enum; a block cursor is a better answer than a panic.
        assert_eq!(configured_cursor_style(9, false).shape, CursorShape::Block);
    }

    #[test]
    fn setting_options_replaces_the_default_cursor_on_a_live_term() {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        let mut config = Config::default();
        let mut term = Term::new(config.clone(), &size, VoidListener);

        config.default_cursor_style = configured_cursor_style(1, false);
        term.set_options(config);

        let cursor = term.cursor_style();
        assert_eq!(cursor.shape, CursorShape::Underline);
        assert!(!cursor.blinking);
    }

    /// The whole chain the setting travels: the host's integer becomes a
    /// `CursorStyle`, the live `Term` adopts it, and the snapshot hands the
    /// renderer back the integer it draws from. Nothing here reads pixels, but
    /// this is the last value the Metal renderer is given.
    #[test]
    fn a_configured_shape_reaches_the_snapshot_the_renderer_draws_from() {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        for (setting, expected) in [(0u8, 0u32), (1, 1), (2, 2)] {
            let config = Config {
                default_cursor_style: configured_cursor_style(setting, false),
                ..Default::default()
            };
            let term = Term::new(config, &size, VoidListener);
            assert_eq!(
                snapshot_cursor_shape(term.cursor_style().shape),
                expected,
                "setting {setting} should reach the renderer as {expected}"
            );
            assert!(!term.cursor_style().blinking);
        }
    }

    #[test]
    fn a_program_selected_cursor_survives_a_settings_change() {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        let mut config = Config::default();
        let mut term = Term::new(config.clone(), &size, VoidListener);

        // DECSCUSR 5: a blinking beam, chosen by the program rather than the
        // user. Changing the setting underneath it must not take it away.
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b[5 q");

        config.default_cursor_style = configured_cursor_style(1, false);
        term.set_options(config);

        assert_eq!(term.cursor_style().shape, CursorShape::Beam);
    }

    #[test]
    fn stream_scanner_handles_every_chunk_boundary() {
        // The frame text includes ❯ (E2 9D AF) so the splits also land inside
        // a multibyte character.
        let input = "\x1b[?2026h \u{276f} frame\x1b[?2026l\x1bc".as_bytes();
        let expected = vec![
            ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
            ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ScanEvent::MouseShape("text"),
        ];

        for split in 0..=input.len() {
            let mut scanner = StreamScanner::default();
            let mut events = scanner.process(&input[..split]);
            events.extend(scanner.process(&input[split..]));
            assert_eq!(events, expected, "split at {split}");
        }
    }

    #[test]
    fn stream_scanner_ignores_sequences_inside_control_strings() {
        let mut scanner = StreamScanner::default();
        let events = scanner.process(b"\x1b]0;\x1b[?2026h\x07\x1bPpayload\x1b[?2026l\x1b\\");

        assert!(events.is_empty());
    }

    #[test]
    fn stream_scanner_reads_c1_values_inside_utf8_as_text() {
        // Claude Code's selection list: a synchronized update whose frame
        // contains ❯ (E2 9D AF). Taken as a lone byte, 0x9D introduces an OSC
        // string, which would swallow the closing sequence and freeze the
        // pane on the frame before the list.
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process("\x1b[?2026h \u{276f} option\x1b[?2026l".as_bytes()),
            vec![
                ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
                ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ]
        );

        // ✓ (E2 9C 93) carries 0x9C, the string terminator: a title must not
        // end early and expose its remaining payload to the scanner.
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process("\x1b]0;\u{2713}\x1b[?2026h\x07".as_bytes()),
            vec![]
        );

        // A truncated sequence must not eat the escape that interrupts it.
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\xe2\x9d\x1b[?2026h"),
            vec![ScanEvent::SyncUpdate(SyncUpdateEvent::Start)]
        );
    }

    #[test]
    fn stream_scanner_accepts_c1_csi() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x9b?2026h\x9b?2026l"),
            vec![
                ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
                ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ]
        );
    }

    #[test]
    fn stream_scanner_couples_mouse_reporting_to_pointer_shape() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x1b[?1002;1006h\x1b[?1000l"),
            vec![
                ScanEvent::MouseShape("default"),
                ScanEvent::MouseShape("text"),
            ]
        );
        // Non-private modes and unrelated DEC modes stay silent.
        assert!(scanner.process(b"\x1b[9h\x1b[?25l").is_empty());
    }

    #[test]
    fn stream_scanner_restores_text_shape_on_full_reset() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x1bc"),
            vec![ScanEvent::MouseShape("text")]
        );
        // A charset designation's final byte and a `c` inside a control
        // string must not read as RIS.
        assert!(scanner.process(b"\x1b(c").is_empty());
        assert!(scanner.process(b"\x1b]0;\x1bc\x07").is_empty());
    }

    fn theme() -> AlacrittyPalette {
        let mut palette = [0; 256];
        for (index, color) in palette.iter_mut().enumerate() {
            *color = index as u32 * 0x010101;
        }
        AlacrittyPalette {
            palette,
            foreground: 0xeeeeee,
            background: 0x111111,
            cursor: 0xffffff,
        }
    }

    fn parse(input: &[u8]) -> Term<VoidListener> {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        let mut term = Term::new(Config::default(), &size, VoidListener);
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, input);
        term
    }

    fn url_in(term: &Term<VoidListener>, point: Point) -> Option<String> {
        let mut regex = RegexSearch::new(LINK_REGEX).unwrap();
        plain_url_at(term, &mut regex, point).map(|(url, _)| url)
    }

    fn url_match_in(term: &Term<VoidListener>, point: Point) -> Option<(String, Match)> {
        let mut regex = RegexSearch::new(LINK_REGEX).unwrap();
        plain_url_at(term, &mut regex, point)
    }

    fn ascii_point(content: &str, needle: &str) -> Point {
        let offset = content.find(needle).unwrap();
        Point::new(Line((offset / 40) as i32), Column(offset % 40))
    }

    #[test]
    fn plain_url_lookup_uses_alacritty_hint_delimiters() {
        let content = "visit (https://example.com/docs). next";
        let term = parse(content.as_bytes());

        assert_eq!(
            url_in(&term, ascii_point(content, "example")),
            Some("https://example.com/docs".to_owned())
        );
        assert_eq!(url_in(&term, ascii_point(content, ").")), None);
    }

    #[test]
    fn plain_url_lookup_follows_soft_wrapped_lines() {
        let content = "prefix https://example.com/a/very/long/path/that/wraps suffix";
        let term = parse(content.as_bytes());

        let (url, bounds) = url_match_in(&term, ascii_point(content, "that")).unwrap();
        assert_eq!(url, "https://example.com/a/very/long/path/that/wraps");
        assert_eq!(*bounds.start(), ascii_point(content, "https"));
        assert_eq!(bounds.end().line, Line(1));
    }

    #[test]
    fn plain_url_lookup_keeps_balanced_parentheses() {
        let content = "https://example.com/a_(balanced)";
        let term = parse(content.as_bytes());

        assert_eq!(
            url_in(&term, ascii_point(content, "balanced")),
            Some(content.to_owned())
        );
    }

    #[test]
    fn plain_url_lookup_matches_local_file_paths() {
        for path in [
            "/tmp/terminal/main.swift",
            "~/Developer/terminal/main.swift",
            "./Sources/main.swift",
            "../Shared/main.swift",
            "Sources/Terminal/main.swift:42:8",
        ] {
            let term = parse(path.as_bytes());
            assert_eq!(
                url_in(&term, ascii_point(path, "main")),
                Some(path.to_owned())
            );
        }
    }

    #[test]
    fn plain_url_lookup_does_not_match_bare_file_names() {
        let path = "main.swift";
        let term = parse(path.as_bytes());

        assert_eq!(url_in(&term, ascii_point(path, "main")), None);
    }

    #[test]
    fn history_export_preserves_style_and_combining_marks() {
        let term = parse(b"\x1b[1;3;38;2;12;34;56mCafe\xcc\x81\x1b[0m");
        let output = serialize_vt(&term, &theme(), false);
        let text = String::from_utf8(output).unwrap();

        assert!(text.contains("\x1b[0;38;2;12;34;56;48;2;17;17;17;1;3m"));
        assert!(text.contains("Cafe\u{301}"));
        assert!(text.contains("\x1b[0m\r\n"));
    }

    /// The tail export against the whole export cut on `\n`, for every
    /// count: styles and a link running over soft-wrapped rows, a wrapped
    /// bottom row, scrollback, blank lines and an empty last piece.
    #[test]
    fn tail_export_is_the_whole_export_cut_to_its_last_lines() {
        let size = TermSize {
            columns: 10,
            screen_lines: 4,
        };
        let config = Config {
            scrolling_history: 100,
            ..Config::default()
        };
        let scripts: [&[u8]; 3] = [
            b"one\r\n\x1b[1;31mred text that wraps over rows\x1b[0m\r\n\r\n\x1b]8;;https://example.com\x1b\\a link that wraps too\x1b]8;;\x1b\\\r\nplain\r\n\x1b[4munder\r\nstill under\x1b[0m\r\nlast",
            b"0123456789abcdefghij0123456789\x1b[7mtail wraps at the bottom",
            b"a\r\nb\r\nc\r\n",
        ];
        for script in scripts {
            let mut term = Term::new(config.clone(), &size, VoidListener);
            let mut processor: Processor = Processor::new();
            processor.advance(&mut term, script);
            let whole = serialize_vt(&term, &theme(), false);
            let pieces: Vec<&[u8]> = whole.split(|byte| *byte == b'\n').collect();
            for count in 0..pieces.len() + 3 {
                let expected = pieces[pieces.len().saturating_sub(count)..].join(&b'\n');
                assert_eq!(
                    serialize_vt_tail(&term, &theme(), count),
                    if count == 0 { Vec::new() } else { expected },
                    "{count} of {} pieces of {:?}",
                    pieces.len(),
                    String::from_utf8_lossy(&whole),
                );
            }
        }
    }

    #[test]
    fn history_export_preserves_osc8_links() {
        let term = parse(b"\x1b]8;;https://example.com\x1b\\Terminal\x1b]8;;\x1b\\");
        let output = serialize_vt(&term, &theme(), false);
        let text = String::from_utf8(output).unwrap();

        assert!(text.contains("\x1b]8;;https://example.com\x1b\\"));
        assert!(text.contains("Terminal"));
        assert!(text.contains("\x1b]8;;\x1b\\"));
    }

    #[test]
    fn osc8_url_lookup_returns_visible_cell_bounds() {
        let term = parse(b"x\x1b]8;;https://example.com\x1b\\Terminal\x1b]8;;\x1b\\ y");
        let (url, bounds) = hyperlink_url_at(&term, Point::new(Line(0), Column(2))).unwrap();

        assert_eq!(url, "https://example.com");
        // "Terminal" is the anchor text: 8 cells, starting after the leading "x".
        assert_eq!(
            bounds,
            Point::new(Line(0), Column(1))..=Point::new(Line(0), Column(8))
        );
    }

    #[test]
    fn osc_interceptor_extracts_host_integrations() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "before",
            "\x1b]7;file://host/Users/example/My%20Project\x07",
            "\x1b]9;4;1;150\x1b\\",
            "\x1b]9;Build complete\x07",
            "\x1b]777;notify;Grok;Turn complete\x1b\\",
            "\x1b]133;A\x07",
            "\x1b]133;B\x1b\\",
            "\x1b]133;C\x07",
            "\x1b]133;D;0\x1b\\",
            "after"
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert_eq!(output, b"beforeafter");
        assert_eq!(
            events,
            vec![
                OscEvent::WorkingDirectory("host\0/Users/example/My Project".to_owned()),
                OscEvent::Progress {
                    state: 1,
                    percent: Some(100),
                },
                OscEvent::Notification("Build complete".to_owned()),
                OscEvent::Notification("Turn complete".to_owned()),
                OscEvent::ShellPromptStart,
                OscEvent::ShellCommandStart,
                OscEvent::ShellCommandExecuting,
                OscEvent::ShellCommandFinished(Some(0)),
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_osc777_notification_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]777;notify;Grok;Approval required\x07",
            "\x1b]777;notify;Task complete\x1b\\",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert!(output.is_empty());
        assert_eq!(
            events,
            vec![
                OscEvent::Notification("Approval required".to_owned()),
                OscEvent::Notification("Task complete".to_owned()),
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_shell_completion_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]133;D\x07",
            "\x1b]133;D;\x07",
            "\x1b]133;D;17;aid=build\x07",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert!(output.is_empty());
        assert_eq!(
            events,
            vec![
                OscEvent::ShellCommandFinished(None),
                OscEvent::ShellCommandFinished(None),
                OscEvent::ShellCommandFinished(Some(17)),
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_mouse_shape_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]22;pointer\x07",
            "\x1b]22;ns-resize\x1b\\",
            // Empty and control-laden names are dropped, but still consumed so
            // Alacritty never sees a sequence it cannot use.
            "\x1b]22;\x07",
            "\x1b]22;bad\nshape\x07",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert!(output.is_empty());
        assert_eq!(
            events,
            vec![
                OscEvent::MouseShape("pointer".to_owned()),
                OscEvent::MouseShape("ns-resize".to_owned()),
            ]
        );
    }

    #[test]
    fn osc_interceptor_preserves_sequences_owned_by_alacritty() {
        let mut interceptor = OscInterceptor::default();
        let input = b"\x1b]8;;https://example.com\x1b\\Terminal\x1b]8;;\x1b\\";
        let (output, events) = intercept(&mut interceptor, input);

        assert_eq!(
            output,
            b"\x1b]8;;https://example.com\x07Terminal\x1b]8;;\x07"
        );
        assert!(events.is_empty());
    }

    #[test]
    fn osc_interceptor_handles_every_chunk_boundary() {
        let input = b"left\x1b]133;D;17\x1b\\right";
        let expected = (
            b"leftright".to_vec(),
            vec![OscEvent::ShellCommandFinished(Some(17))],
        );

        for split in 0..=input.len() {
            let mut interceptor = OscInterceptor::default();
            let (first_output, mut events) = intercept(&mut interceptor, &input[..split]);
            let (second_output, second_events) = intercept(&mut interceptor, &input[split..]);
            let mut output = first_output;
            output.extend(second_output);
            events.extend(second_events);
            assert_eq!((output, events), expected, "split at {split}");
        }
    }

    #[test]
    fn osc_interceptor_rejects_control_characters_in_host_events() {
        let mut interceptor = OscInterceptor::default();
        let (output, events) = intercept(
            &mut interceptor,
            b"\x1b]7;file://host/tmp/project\nspoof\x07\x1b]9;bad\nmessage\x07",
        );

        assert!(output.is_empty());
        assert!(events.is_empty());
    }

    /// The host is what tells the app whether the reported path is one it can
    /// open. A shell inside ssh reports a path that looks perfectly local, so
    /// dropping the host would send the file panel to the wrong machine.
    #[test]
    fn osc7_keeps_a_host_that_is_not_this_machine() {
        assert_eq!(
            working_directory_from_osc7("file://build-box/srv/app"),
            Some("build-box\0/srv/app".to_owned())
        );
        assert_eq!(
            working_directory_from_osc7("file:///Users/example"),
            Some("/Users/example".to_owned())
        );
        assert_eq!(
            working_directory_from_osc7("/Users/example"),
            Some("/Users/example".to_owned())
        );
        assert_eq!(working_directory_from_osc7("file://host/tmp/a\nb"), None);
        // A host the app cannot read must not decay into "no host at all":
        // that is how a shell on another machine passes for a local one.
        assert_eq!(working_directory_from_osc7("file://ho%00st/tmp/x"), None);
    }

    fn row_text(term: &Term<VoidListener>, line: Line) -> String {
        let row = &term.grid()[line];
        (0..term.columns())
            .map(|column| row[Column(column)].c)
            .collect::<String>()
            .trim_end()
            .to_owned()
    }

    /// The visible grid as plain rows, trailing blanks trimmed — what a
    /// content assertion actually wants to look at.
    fn screen_rows<T: EventListener>(term: &Term<T>) -> Vec<String> {
        let grid = term.grid();
        (0..grid.screen_lines())
            .map(|line| {
                let row: String = (0..grid.columns())
                    .map(|column| grid[Line(line as i32)][Column(column)].c)
                    .collect();
                row.trim_end().to_string()
            })
            .collect()
    }

    fn parse_sized(columns: usize, screen_lines: usize, input: &[u8]) -> Term<VoidListener> {
        let size = TermSize {
            columns,
            screen_lines,
        };
        let mut term = Term::new(Config::default(), &size, VoidListener);
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, input);
        term
    }

    /// Erase-in-display clears what is on screen without disturbing what
    /// scrolled off, which is what makes `clear` keep the scrollback.
    #[test]
    fn erase_in_display_leaves_the_scrollback_alone() {
        let mut term = parse_sized(20, 2, b"first\r\nsecond\r\nthird\r\n");
        assert!(term.grid().history_size() > 0);

        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b[2J\x1b[H");
        assert_eq!(screen_rows(&term), vec!["", ""]);
        assert!(
            term.grid().history_size() > 0,
            "erase-in-display must not take the scrollback with it"
        );
    }

    /// Erase-in-line takes the rest of the row and nothing else — a prompt
    /// redrawing itself does this on every keystroke.
    #[test]
    fn erase_in_line_stops_at_the_end_of_the_row() {
        let term = parse_sized(20, 2, b"keepdrop\r\nnext\x1b[1;5H\x1b[K");
        assert_eq!(screen_rows(&term), vec!["keep", "next"]);
    }

    /// A double-width character occupies two cells, so the text after it lands
    /// one column further along than its character count suggests.
    #[test]
    fn a_wide_character_takes_two_cells() {
        let term = parse_sized(10, 1, "\u{4f60}x".as_bytes());
        let grid = term.grid();
        assert_eq!(grid[Line(0)][Column(0)].c, '\u{4f60}');
        assert_eq!(grid[Line(0)][Column(2)].c, 'x');
    }

    /// Text past the last column wraps to the next row rather than being
    /// dropped, and the row is marked as wrapped so a reflow can rejoin it.
    #[test]
    fn text_past_the_last_column_wraps_to_the_next_row() {
        let term = parse_sized(5, 2, b"abcdefgh");
        assert_eq!(screen_rows(&term), vec!["abcde", "fgh"]);
    }

    /// Narrowing the terminal rejoins a wrapped line and lays it out again, so
    /// the text a user can see survives a window resize.
    #[test]
    fn narrowing_reflows_a_wrapped_line_without_losing_text() {
        let mut term = parse_sized(12, 4, b"abcdefghijklmnop");
        assert_eq!(screen_rows(&term), vec!["abcdefghijkl", "mnop", "", ""]);

        term.resize(TermSize {
            columns: 8,
            screen_lines: 4,
        });
        let rows = screen_rows(&term);
        assert_eq!(
            rows.join("").trim_end(),
            "abcdefghijklmnop",
            "reflow changed the text, not only where it breaks"
        );
        assert_eq!(rows[0], "abcdefgh");
    }

    /// The rows a narrowing adds take up the blank rows below the cursor, so
    /// what was on screen stays where it was and grows downward. Upstream
    /// pushed the top of the screen into the scrollback instead; see
    /// vendor/alacritty_terminal/PATCHES.md.
    #[test]
    fn narrowing_grows_into_blank_rows_before_the_scrollback() {
        let mut term = parse_sized(12, 6, b"top\r\nabcdefghijklmnopqrst\r\n> ");
        assert_eq!(
            screen_rows(&term),
            vec!["top", "abcdefghijkl", "mnopqrst", ">", "", ""]
        );

        term.resize(TermSize {
            columns: 6,
            screen_lines: 6,
        });
        assert_eq!(
            screen_rows(&term),
            vec!["top", "abcdef", "ghijkl", "mnopqr", "st", ">"]
        );
        assert_eq!(term.grid().history_size(), 0);
        assert_eq!(term.grid().cursor.point, Point::new(Line(5), Column(2)));
    }

    /// A cursor saved before a narrowing moves down with the content, so
    /// restoring it writes on the row it was saved on.
    #[test]
    fn a_saved_cursor_follows_the_content_when_narrowing() {
        let mut term = parse_sized(12, 6, b"top\r\nabcdefghijklmnopqrst\r\n> \x1b7");

        term.resize(TermSize {
            columns: 6,
            screen_lines: 6,
        });
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b[H\x1b8x");
        assert_eq!(
            screen_rows(&term),
            vec!["top", "abcdef", "ghijkl", "mnopqr", "st", "> x"]
        );
    }

    /// A cursor saved above the rows a narrowing wraps stays where it was.
    #[test]
    fn a_saved_cursor_above_the_wrapped_rows_stays_put_when_narrowing() {
        let mut term = parse_sized(12, 6, b"top\x1b7\r\nabcdefghijklmnopqrst\r\n> ");

        term.resize(TermSize {
            columns: 6,
            screen_lines: 6,
        });
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b8x");
        assert_eq!(
            screen_rows(&term),
            vec!["topx", "abcdef", "ghijkl", "mnopqr", "st", ">"]
        );
    }

    /// On a full screen, a row wrapped below the saved cursor pushes its row
    /// up a line, and the saved cursor goes up with it.
    #[test]
    fn a_saved_cursor_follows_a_full_screen_narrowing() {
        let mut term = parse_sized(12, 5, b"x\r\nb\x1b7\r\nabcdefghijklm\r\nd");

        term.resize(TermSize {
            columns: 6,
            screen_lines: 5,
        });
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b8x");
        assert_eq!(screen_rows(&term), vec!["bx", "abcdef", "ghijkl", "m", "d"]);
    }

    /// Leaving the alternate screen after a narrowing returns to the prompt
    /// the program was started from, as quitting vim or Codex does. The
    /// primary screen's own cursor carries this, not the saved one.
    #[test]
    fn leaving_the_alternate_screen_after_narrowing_returns_to_the_prompt() {
        let mut term = parse_sized(12, 6, b"top\r\nabcdefghijklmnopqrst\r\n> \x1b[?1049h");

        term.resize(TermSize {
            columns: 6,
            screen_lines: 6,
        });
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, b"\x1b[?1049lx");
        assert_eq!(
            screen_rows(&term),
            vec!["top", "abcdef", "ghijkl", "mnopqr", "st", "> x"]
        );
    }

    /// With no blank rows left below the cursor, a narrowing still pushes the
    /// top of the screen into the scrollback rather than losing it.
    #[test]
    fn narrowing_a_full_screen_pushes_its_top_into_the_scrollback() {
        let mut term = parse_sized(12, 3, b"abcdefghijklmnopqrst\r\n> ");

        term.resize(TermSize {
            columns: 6,
            screen_lines: 3,
        });
        assert_eq!(screen_rows(&term), vec!["mnopqr", "st", ">"]);
        assert_eq!(term.grid().history_size(), 2);
        assert_eq!(term.grid().cursor.point, Point::new(Line(2), Column(2)));
    }

    /// Claude Code answers a resize by erasing every row from the top of the
    /// screen and painting its frame again. Its frame fit on screen, so none
    /// of it may be left in the scrollback once the repaint is done; with the
    /// top of the screen pushed out by the narrowing, every drag of a divider
    /// left another copy of its header there.
    #[test]
    fn an_in_place_repaint_after_narrowing_leaves_no_copy_in_the_scrollback() {
        let frame = |width: usize| {
            let rule = "\u{2500}".repeat(width);
            format!("header\r\n{rule}\r\n> prompt\r\n{rule}\r\nstatus")
        };
        let mut term = parse_sized(20, 8, frame(20).as_bytes());

        term.resize(TermSize {
            columns: 14,
            screen_lines: 8,
        });
        let mut processor: Processor = Processor::new();
        let erase = "\x1b[2K\x1b[1B".repeat(8);
        processor.advance(
            &mut term,
            format!("\x1b[H{erase}\x1b[H{}", frame(14)).as_bytes(),
        );

        let rule = "\u{2500}".repeat(14);
        assert_eq!(
            screen_rows(&term),
            vec!["header", &rule, "> prompt", &rule, "status", "", "", ""]
        );
        assert_eq!(term.grid().history_size(), 0);
    }

    /// Widening puts a line that had been broken back onto one row.
    #[test]
    fn widening_rejoins_a_line_that_had_been_broken() {
        let mut term = parse_sized(8, 4, b"abcdefghijklmnop");
        assert_eq!(screen_rows(&term)[0], "abcdefgh");

        term.resize(TermSize {
            columns: 16,
            screen_lines: 4,
        });
        assert_eq!(screen_rows(&term)[0], "abcdefghijklmnop");
    }

    /// Shrinking the height pushes the top rows into the scrollback rather
    /// than discarding them.
    #[test]
    fn shrinking_the_height_pushes_rows_into_the_scrollback() {
        let mut term = parse_sized(20, 4, b"one\r\ntwo\r\nthree\r\nfour");
        assert_eq!(term.grid().history_size(), 0);

        term.resize(TermSize {
            columns: 20,
            screen_lines: 2,
        });
        assert_eq!(screen_rows(&term), vec!["three", "four"]);
        assert!(term.grid().history_size() > 0);
    }

    // MARK: - Selection

    fn select_text(
        term: &mut Term<VoidListener>,
        ty: SelectionType,
        from: Point,
        to: Point,
    ) -> String {
        let mut selection = Selection::new(ty, from, Side::Left);
        selection.update(to, Side::Right);
        term.selection = Some(selection);
        term.selection_to_string().unwrap_or_default()
    }

    #[test]
    fn a_simple_selection_is_the_cells_it_covers() {
        let mut term = parse_sized(20, 2, b"hello world");
        let text = select_text(
            &mut term,
            SelectionType::Simple,
            Point::new(Line(0), Column(0)),
            Point::new(Line(0), Column(4)),
        );
        assert_eq!(text, "hello");
    }

    /// A shift-click extends the selection to the clicked cell after the view
    /// scrolled, so the anchor has to be resolved at the scroll position it
    /// was clicked at and the extension at its own.
    #[test]
    fn a_selection_extended_after_scrolling_spans_both_clicks() {
        // Six lines into a three-row screen leaves three in the scrollback.
        let mut term = parse_sized(10, 3, b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");

        // Scrolled to the top, the first viewport row is "one".
        term.scroll_display(Scroll::Top);
        let anchor = viewport_point(&mut term, 0, 0);
        term.selection = Some(Selection::new(SelectionType::Simple, anchor, Side::Left));

        // Back at the live bottom, the last viewport row is "six".
        term.scroll_display(Scroll::Bottom);
        let end = viewport_point(&mut term, 2, 2);
        term.selection.as_mut().unwrap().update(end, Side::Right);

        assert_eq!(
            term.selection_to_string().unwrap_or_default(),
            "one\ntwo\nthree\nfour\nfive\nsix"
        );
    }

    /// A bare click leaves an anchor that copies nothing, so "is there text to
    /// copy" is the wrong question to ask before extending one. Shift-clicking
    /// after a plain click has to select the span between them.
    #[test]
    fn an_anchor_that_copies_nothing_can_still_be_extended() {
        let mut term = parse_sized(10, 3, b"one\r\ntwo\r\nthree");

        let anchor = viewport_point(&mut term, 0, 0);
        term.selection = Some(Selection::new(SelectionType::Simple, anchor, Side::Left));

        // What `terminal_alacritty_has_selection` answers: nothing to copy yet.
        assert_eq!(term.selection_to_string().unwrap_or_default(), "");

        // What the extend asks instead: there is an anchor to move.
        let end = viewport_point(&mut term, 1, 2);
        term.selection.as_mut().unwrap().update(end, Side::Right);
        assert_eq!(term.selection_to_string().unwrap_or_default(), "one\ntwo");
    }

    /// A TUI such as Claude Code redraws its frame on every spinner tick by
    /// erasing the rows and writing them again. The selection is a range of
    /// cells, not the text that was in them, so it has to outlive the erase
    /// or ⌘C a moment later finds nothing to copy.
    #[test]
    fn a_selection_survives_the_rows_under_it_being_erased_and_redrawn() {
        let mut term = parse_sized(20, 3, b"status line\r\nhello world\r\n");
        let from = viewport_point(&mut term, 1, 0);
        let to = viewport_point(&mut term, 1, 4);
        assert_eq!(
            select_text(&mut term, SelectionType::Simple, from, to),
            "hello"
        );

        // Ink's redraw: erase the frame upward line by line, then redraw it
        // and clear whatever is left below the new frame.
        let mut processor: Processor = Processor::new();
        processor.advance(
            &mut term,
            b"\x1b[2K\x1b[1A\x1b[2K\x1b[1A\x1b[2K\rstatus line\r\nhello world\r\n\x1b[J",
        );
        assert_eq!(term.selection_to_string().unwrap_or_default(), "hello");
    }

    /// A selection that runs off the end of a row picks up the newline the row
    /// stands for — copying two lines has to paste as two lines.
    #[test]
    fn a_selection_across_rows_carries_the_line_break() {
        let mut term = parse_sized(20, 2, b"one\r\ntwo");
        let text = select_text(
            &mut term,
            SelectionType::Simple,
            Point::new(Line(0), Column(0)),
            Point::new(Line(1), Column(2)),
        );
        assert_eq!(text, "one\ntwo");
    }

    /// A soft-wrapped line is one line: selecting across the break must not
    /// insert a newline that was never typed, or pasting it runs the two
    /// halves as separate commands.
    #[test]
    fn a_soft_wrapped_line_selects_without_a_line_break() {
        let mut term = parse_sized(5, 2, b"abcdefgh");
        let text = select_text(
            &mut term,
            SelectionType::Simple,
            Point::new(Line(0), Column(0)),
            Point::new(Line(1), Column(2)),
        );
        assert_eq!(text, "abcdefgh");
    }

    /// A block selection takes the same columns from every row, which is the
    /// whole reason to have one.
    #[test]
    fn a_block_selection_takes_a_column_range_from_every_row() {
        let mut term = parse_sized(20, 2, b"abcdef\r\nghijkl");
        let text = select_text(
            &mut term,
            SelectionType::Block,
            Point::new(Line(0), Column(1)),
            Point::new(Line(1), Column(3)),
        );
        assert_eq!(text, "bcd\nhij");
    }

    /// A TUI that hides its cursor still has one, and that is where a
    /// composition goes: the snapshot answering -1 here is what made typed
    /// Chinese invisible until it was committed.
    #[test]
    fn a_composition_follows_a_hidden_cursor() {
        let term = parse_sized(20, 3, b"\x1b[?25l\x1b[2;5H");
        assert_eq!(composition_anchor(&term), (1, 4));
    }

    /// Scrolled back, the cursor is below the viewport. The composition stays
    /// visible on the last row rather than drawing off the bottom.
    #[test]
    fn a_composition_stays_in_the_viewport_when_scrolled_back() {
        let mut term = parse(b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
        assert_eq!(composition_anchor(&term), (2, 3));

        term.scroll_display(Scroll::Delta(1));
        assert_eq!(composition_anchor(&term), (2, 3));

        term.scroll_display(Scroll::Delta(2));
        assert_eq!(composition_anchor(&term), (2, 3));
    }

    #[test]
    fn overscan_line_is_the_row_below_the_viewport() {
        // Six lines into a three-row screen leaves three in the scrollback,
        // so the viewport shows four/five/six.
        let mut term = parse(b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");

        // At the live bottom nothing follows the viewport's last row.
        assert!(overscan_line(&term).is_none());

        // Each row scrolled back pushes one more off the bottom, and it is
        // that row — not one still showing — the overscan strip needs.
        for expected in ["six", "five", "four"] {
            term.scroll_display(Scroll::Delta(1));
            let line = overscan_line(&term).expect("a row below the viewport");
            assert_eq!(row_text(&term, line), expected);
        }
    }

    /// What a test's terminal sent its host. Leaked because the PTY thread
    /// can still be emitting events after the caller has seen the one it
    /// waited for and freed the handle.
    #[cfg(target_os = "linux")]
    #[derive(Default)]
    struct HostEvents {
        exits: std::sync::atomic::AtomicUsize,
        wakeups: std::sync::atomic::AtomicUsize,
    }

    /// Spawns `/bin/sh -c script` on the next event loop with `probe` and
    /// returns the handle with a count of the exit and wakeup events it sends.
    #[cfg(target_os = "linux")]
    fn spawn_script(
        script: &str,
        probe: Arc<graphics_event_loop::EventLoopProbe>,
    ) -> (*mut TerminalHandle, &'static HostEvents) {
        use std::ffi::CString;
        use std::sync::atomic::Ordering;

        extern "C" fn count_events(context: *mut c_void, kind: u32, _: *const u8, _: usize) {
            let events = unsafe { &*(context as *const HostEvents) };
            match kind {
                TERMINAL_EVENT_EXIT => events.exits.fetch_add(1, Ordering::SeqCst),
                TERMINAL_EVENT_WAKEUP => events.wakeups.fetch_add(1, Ordering::SeqCst),
                _ => 0,
            };
        }

        let shell = CString::new("/bin/sh").unwrap();
        let flag = CString::new("-c").unwrap();
        let script = CString::new(script).unwrap();
        let directory = CString::new("/").unwrap();
        let args = [flag.as_ptr(), script.as_ptr()];
        let config = TerminalConfig {
            shell: shell.as_ptr(),
            args: args.as_ptr(),
            args_len: args.len(),
            working_directory: directory.as_ptr(),
            env: std::ptr::null(),
            env_len: 0,
            columns: 40,
            rows: 3,
            cell_width: 8,
            cell_height: 16,
            scrollback_lines: 100,
            cursor_shape: 0,
            cursor_blinking: false,
        };
        let theme = AlacrittyPalette {
            palette: [0; 256],
            foreground: 0xffffff,
            background: 0,
            cursor: 0xffffff,
        };

        let events: &'static HostEvents = Box::leak(Box::default());
        let context = events as *const HostEvents as *mut c_void;
        graphics_event_loop::NEXT_EVENT_LOOP_PROBE.with(|next| *next.borrow_mut() = Some(probe));
        let handle = unsafe { terminal_alacritty_new(&config, &theme, count_events, context) };
        assert!(!handle.is_null(), "the shell did not spawn");
        (handle, events)
    }

    /// The screen's rows with their trailing blanks dropped, one per line.
    #[cfg(target_os = "linux")]
    fn screen_text(handle: *mut TerminalHandle) -> String {
        let term = unsafe { &*handle }.term.lock();
        (0..term.screen_lines() as i32)
            .map(|line| {
                let row = &term.grid()[Line(line)];
                let text = (0..term.columns())
                    .map(|column| row[Column(column)].c)
                    .collect::<String>();
                text.trim_end().to_owned()
            })
            .collect::<Vec<_>>()
            .join("\n")
            .trim_end()
            .to_owned()
    }

    /// Polls `condition` for up to five seconds and returns its last answer.
    #[cfg(target_os = "linux")]
    fn wait_until(mut condition: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !condition() {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        true
    }

    /// A command that prints and exits at once must reach the host as both
    /// its output and an exit event. On Linux the slave's hangup arrives as
    /// `EPOLLHUP` beside the buffered output and then as `EIO` from the
    /// master, and the SIGCHLD pipe can be reported ahead of the master or
    /// before it turns readable at all. Which comes first is a race, so the
    /// natural order is repeated, and the order in which the exit wins is
    /// forced by having the loop ignore the master's readiness: the output
    /// then reaches the grid only if the exit path reads it.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_command_that_exits_at_once_reports_its_output_and_its_exit() {
        use std::sync::atomic::Ordering;

        for ignore_pty_readiness in [false, true] {
            for _ in 0..25 {
                let probe = graphics_event_loop::EventLoopProbe {
                    ignore_pty_readiness,
                    ..Default::default()
                };
                let (handle, events) =
                    spawn_script("printf exited-at-once; exit 7", Arc::new(probe));

                wait_until(|| events.exits.load(Ordering::SeqCst) > 0);
                let text = screen_text(handle);
                unsafe { terminal_alacritty_free(handle) };

                assert!(events.exits.load(Ordering::SeqCst) > 0, "no exit event");
                assert_eq!(
                    text, "exited-at-once",
                    "ignoring PTY readiness: {ignore_pty_readiness}"
                );
            }
        }
    }

    /// The state letter `/proc/<pid>/stat` gives, or None once reaped.
    #[cfg(target_os = "linux")]
    fn process_state(pid: i32) -> Option<char> {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        stat[stat.rfind(')')? + 1..].trim_start().chars().next()
    }

    /// Spawns `script`, which ends in a `sleep`, and returns once the sleep
    /// is running, with its pid.
    #[cfg(target_os = "linux")]
    fn spawn_sleeping_shell(script: &str) -> (*mut TerminalHandle, i32) {
        let (handle, _) = spawn_script(
            script,
            Arc::new(graphics_event_loop::EventLoopProbe::default()),
        );
        let pid = unsafe { terminal_alacritty_child_pid(handle) };
        let comm = format!("/proc/{pid}/comm");
        let sleeping = || std::fs::read_to_string(&comm).is_ok_and(|name| name == "sleep\n");
        assert!(wait_until(sleeping));
        (handle, pid)
    }

    /// Ends the shell while the reaps are held, as the host's teardown does
    /// between "is it there?" and a signal to its group, and keeps them held
    /// a moment: what `/proc` says of it then, and whether it is reaped once
    /// they are released. The shell is this process's child and unreaped
    /// while the reaps are held, so its number is still its own to kill.
    #[cfg(target_os = "linux")]
    fn end_with_reaps_held(pid: i32) -> (Option<char>, bool) {
        terminal_alacritty_hold_reaps();
        unsafe { crate::reap_lock_ffi::kill(pid, 9) };
        wait_until(|| process_state(pid) == Some('Z'));
        std::thread::sleep(Duration::from_millis(300));
        let held = process_state(pid);
        terminal_alacritty_release_reaps();
        (held, wait_until(|| process_state(pid).is_none()))
    }

    /// A shell that exits while the host holds the reaps stays a zombie, its
    /// pid still its own, until they are released; then the SIGCHLD's reap
    /// takes it.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_shell_that_exits_is_not_reaped_while_the_reaps_are_held() {
        let (handle, pid) = spawn_sleeping_shell("exec sleep 600");
        let (held, reaped) = end_with_reaps_held(pid);
        unsafe { terminal_alacritty_free(handle) };

        assert_eq!(held, Some('Z'), "reaped while the reaps were held");
        assert!(reaped, "not reaped once they were released");
    }

    /// The last reap, when the handle goes, for a shell that ignores the
    /// hang-up: the wait for its exit holds nothing — the host could not
    /// hold the reaps to kill it otherwise — and the reap after it waits for
    /// them.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_reap_when_the_handle_goes_waits_for_the_reaps_held() {
        let (handle, pid) = spawn_sleeping_shell("trap '' HUP; exec sleep 600");
        unsafe { terminal_alacritty_free(handle) };
        // Time for the loop to drop the PTY and wait on the shell.
        std::thread::sleep(Duration::from_millis(200));
        let (held, reaped) = end_with_reaps_held(pid);

        assert_eq!(held, Some('Z'), "reaped while the reaps were held");
        assert!(reaped, "not reaped once they were released");
    }

    /// A child can close every descriptor on the slave and live on. epoll
    /// then reports the master hung up on every wait whatever was asked for,
    /// and the level-triggered loop spun a core until the child exited, some
    /// hundreds of thousands of wakeups here. It must instead sleep until the
    /// exit, and still hear it. The bound leaves room for the SIGCHLD of every
    /// child other tests spawn meanwhile, which reaches each loop's pipe.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_child_that_closes_the_terminal_does_not_keep_the_loop_awake() {
        use std::sync::atomic::Ordering;

        let probe = Arc::new(graphics_event_loop::EventLoopProbe::default());
        let (handle, events) = spawn_script(
            "printf before-hangup; exec sleep 1 0<&- 1>&- 2>&-",
            probe.clone(),
        );
        std::thread::sleep(Duration::from_millis(500));
        let wakeups = probe.wakeups.load(Ordering::Relaxed);

        wait_until(|| events.exits.load(Ordering::SeqCst) > 0);
        let text = screen_text(handle);
        unsafe { terminal_alacritty_free(handle) };

        assert!(
            wakeups < 1_000,
            "the loop woke {wakeups} times in half a second"
        );
        assert!(events.exits.load(Ordering::SeqCst) > 0, "no exit event");
        assert_eq!(text, "before-hangup");
    }

    /// The same with nothing printed first, so the hangup arrives with no
    /// output buffered behind it: the case the test above, which prints
    /// first and so is usually woken with something to read, can miss.
    /// `polling` reports an epoll hangup as readable whatever else is set,
    /// so the loop reads, meets `EIO`, and records the hangup; were it ever
    /// to pass the event over instead, the level-triggered hangup would wake
    /// it without pause until the child exits.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_child_that_closes_the_terminal_without_printing_does_not_keep_the_loop_awake() {
        use std::sync::atomic::Ordering;

        let probe = Arc::new(graphics_event_loop::EventLoopProbe::default());
        let (handle, events) = spawn_script("exec sleep 1 0<&- 1>&- 2>&-", probe.clone());
        std::thread::sleep(Duration::from_millis(500));
        let wakeups = probe.wakeups.load(Ordering::Relaxed);

        let exited = wait_until(|| events.exits.load(Ordering::SeqCst) > 0);
        let text = screen_text(handle);
        unsafe { terminal_alacritty_free(handle) };

        assert!(
            wakeups < 1_000,
            "the loop woke {wakeups} times in half a second"
        );
        assert!(exited, "no exit event");
        assert_eq!(text, "");
    }

    /// Output read as the slave hangs up must reach the host as a wakeup, or
    /// the pane shows none of it until the child exits, which for this one is
    /// ten minutes on. The tests above read the grid directly, so they never
    /// noticed the read that took `final` and then met `EIO` returned the
    /// error without a wakeup. Holding the terminal while the child prints and
    /// hangs up, as drawing a frame does, makes that order certain, and lost
    /// the output outright: read but not yet parsed when `EIO` came.
    #[cfg(target_os = "linux")]
    #[test]
    fn output_read_as_the_terminal_hangs_up_wakes_the_host() {
        use std::sync::atomic::Ordering;

        for hold_terminal in [true, false] {
            for _ in 0..if hold_terminal { 3 } else { 20 } {
                let (handle, events) = spawn_script(
                    "printf final; exec sleep 600 0<&- 1>&- 2>&-",
                    Default::default(),
                );
                if hold_terminal {
                    let _term = unsafe { &*handle }.term.lock();
                    std::thread::sleep(Duration::from_millis(300));
                }

                let woken = wait_until(|| events.wakeups.load(Ordering::SeqCst) > 0);
                let exits = events.exits.load(Ordering::SeqCst);
                let text = screen_text(handle);
                unsafe { terminal_alacritty_free(handle) };

                assert!(woken, "no wakeup (holding the terminal: {hold_terminal})");
                assert_eq!(exits, 0, "the wakeup came from the exit");
                assert_eq!(text, "final", "holding the terminal: {hold_terminal}");
            }
        }
    }

    /// A program can close every descriptor on the slave, hanging the master
    /// up, and open the terminal again later. Once it has, what the user
    /// types must reach it, whether it prints a prompt first or only reads;
    /// the loop used to discard input for good after the hangup.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_program_that_opens_the_terminal_again_reads_what_is_typed() {
        for prompt in ["printf 'name? '; ", ""] {
            let script = format!(
                "printf start; exec 0<&- 1>&- 2>&-; sleep 0.3; \
                 exec 0</dev/tty 1>/dev/tty 2>&1; {prompt}read line; \
                 printf ' got:%s' \"$line\"; exec sleep 600"
            );
            let (handle, _) = spawn_script(&script, Default::default());
            if prompt.is_empty() {
                // Nothing marks the reopening, so type well after it.
                wait_until(|| screen_text(handle).contains("start"));
                std::thread::sleep(Duration::from_millis(1_000));
            } else {
                wait_until(|| screen_text(handle).contains("name?"));
            }
            let input = b"abc\r";
            unsafe { terminal_alacritty_write(handle, input.as_ptr(), input.len()) };

            let answered = wait_until(|| screen_text(handle).contains("got:abc"));
            let text = screen_text(handle);
            unsafe { terminal_alacritty_free(handle) };

            assert!(answered, "prompt {prompt:?}; the screen shows {text:?}");
        }
    }

    /// When the loop cannot update the master's registration it ends, and the
    /// PTY goes with it, hanging up the child. The host must hear that as an
    /// exit, or the pane stays open with nothing behind it. Both updates are
    /// covered: the one made at a hangup, and the one asking to write input.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_loop_that_cannot_update_its_registration_reports_an_exit() {
        use std::sync::atomic::Ordering;

        for (script, input) in [
            ("printf x; exec sleep 600 0<&- 1>&- 2>&-", &b""[..]),
            ("exec sleep 600", &b"x"[..]),
        ] {
            let probe = graphics_event_loop::EventLoopProbe {
                fail_reregister: true,
                ..Default::default()
            };
            let (handle, events) = spawn_script(script, Arc::new(probe));
            unsafe { terminal_alacritty_write(handle, input.as_ptr(), input.len()) };

            let exited = wait_until(|| events.exits.load(Ordering::SeqCst) > 0);
            unsafe { terminal_alacritty_free(handle) };

            assert!(exited, "no exit event for {script:?}");
        }
    }

    /// The host asks which group is in the foreground through the master's
    /// descriptor. Once the child exits the loop closes the PTY, before the
    /// host has heard of the exit, and the number is free for the next file
    /// opened — likely another terminal's master, whose job a closing pane
    /// would then take for its own and hang up. The query must stop using the
    /// descriptor the moment the PTY lets it go.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_foreground_query_stops_when_the_terminal_closes_its_descriptor() {
        use std::sync::atomic::Ordering;

        let (exited, events) = spawn_script("exit 0", Default::default());
        let heard = wait_until(|| events.exits.load(Ordering::SeqCst) > 0);
        let released = wait_until(|| unsafe { terminal_alacritty_foreground_pid(exited) } == 0);
        // Opened after the first master closed, so very likely on its number.
        let (live, _) = spawn_script("exec sleep 600", Default::default());
        let live_pid = unsafe { terminal_alacritty_child_pid(live) };
        let live_foreground = unsafe { terminal_alacritty_foreground_pid(live) };
        let exited_foreground = unsafe { terminal_alacritty_foreground_pid(exited) };
        unsafe {
            terminal_alacritty_free(live);
            terminal_alacritty_free(exited);
        }

        assert!(heard, "no exit event");
        assert!(
            released,
            "the closed terminal still answers from its descriptor"
        );
        assert_eq!(exited_foreground, 0);
        assert_eq!(live_foreground, live_pid);
    }
}
