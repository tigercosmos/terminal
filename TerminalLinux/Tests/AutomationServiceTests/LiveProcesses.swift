//
//  LiveProcesses.swift
//  TerminalLinux
//

import Testing

/// The suites that drive real processes against real time — the built app
/// launched twice on a display (`AppEndToEndTests`), the `terminal` command
/// against the service (`CommandLineTests`), the theme browser in a real
/// pseudo-terminal (`ThemeBrowserCommandTests`) and the theme preview's
/// process monitor (`ThemePreviewTests`) — one suite at a time.
///
/// Side by side on a four-core CI runner they took turns too slowly for
/// their own budgets: the real app rendering in software beside a shell
/// answering `+pane run`, and a command's 5 s wait for the service ran out.
/// Nested here, they keep their own traits and run one after another.
@Suite(.serialized)
struct LiveProcesses {}
