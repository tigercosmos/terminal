# Terminal

A native terminal workspace for macOS and Linux, designed for AI-driven
development. You run your coding agents in the shell exactly as you already
do — Claude Code, Codex, Cursor, whatever you have — and the workspace gives
you what agent work actually needs around it: the files they touched, the Git
state they left, and a full diff and compare view, all one pane away from the
shell that made them.

Terminal is a fork of [Kero](https://kero.sh/). It supports two platforms:

- **macOS** 15.6 or later — download the `.dmg` from
  [Releases](https://github.com/tigercosmos/terminal/releases/latest).
- **Linux** — Ubuntu 22.04 with X11 — download the `.deb` from the same page.
  See [Linux](#linux-ubuntu-2204-x11).

Both can also be built from source. There is no `brew install` or tap for this
fork.

**[tigercosmos.github.io/terminal](https://tigercosmos.github.io/terminal/)** —
the full feature list, every keyboard shortcut, and the changelog.

![preview](web/public/terminal-screenshot.png)

## Features

- **Your agents, in your shell** — Terminal hosts the shell you already run,
  so any agent CLI works unchanged, with your prompt, aliases, and dotfiles
  intact. Nothing is wrapped, proxied, or rewritten on its way through.
- **Read what the agent wrote** — working-tree status, per-file diffs, and
  per-line blame in the sidebar, with the recent commits and the files each one
  touched behind them, so a change gets reviewed where it was made instead of
  in a Git GUI or a second app. An optional toolbar under the tabs keeps the
  branch and the lines pending in view.
- **Compare before you trust it** — ⇧⌘C puts any branch or commit beside your
  working tree, editable on your side, with blame and per-file revert.
- **Run several at once** — each repository is a project with its own tabs and
  split panes, so parallel agent runs stay separated and come back on
  relaunch, with Claude Code and Codex picking their conversations back up. An
  agent can split a pane, start another agent in it, prompt it, and wait for
  its answer with `terminal +pane` and `terminal +agent`. A badge on each pane,
  tab, and project shows which agents are working, blocked, or done, and an
  Agents section in the sidebar lists every running agent across projects,
  with the subagents Claude Code or Codex runs under it. Agents in SSH panes
  also appear with their host name on Linux and macOS hosts with Python 3.8 or later.
  Terminal automatically installs remote Claude/Codex hooks to report working,
  blocked, done, and subagents. Existing sessions can need a restart; Codex
  can ask you to approve its hooks. See [remote agent setup](docs/remote-agents.md).
- **Watch what they started** — the focused shell's working directory, the
  processes running under it, and the ports they are listening on; long
  commands and bells reach Notification Center when the pane is unfocused.
- **Terminal first** — the Alacritty emulator core by default, with libghostty
  a switch away, a command palette, and a file tree and editor in panes beside
  the shell rather than in a separate window. Command-click a path a command
  printed to reveal it in Finder, or open it as a pane.
- **Yours to shape** — pick the cursor (block, bar, or underline, blinking or
  steady), paste multi-line commands with ⌘V and no confirmation sheet unless
  you ask for one, and type through any macOS input method or dictation.
- **Stays out of your protected folders** — one setting keeps Terminal's own
  file, Git, and search panels away from Desktop, Documents, Downloads, and
  iCloud Drive, so macOS stops asking for access on their behalf whenever a
  shell cd's into one.
- **Native and localized** — macOS appearance and keyboard conventions, in
  English, Simplified Chinese, and Japanese.

## Beyond Kero

What this fork adds on top of [Kero](https://github.com/egoist/kero):

- **Compare against any branch or commit** — ⇧⌘C opens a Compare panel: pick a
  target by searching branches and recent commits, or type any revision Git
  understands, and every file that differs is listed. Opening one gives the
  target on the left, read-only, and your live file on the right, still
  editable and saveable. Each line shows who last changed it, and any file can
  be reverted to the target.
- **One diff view, everywhere** — the Git panel's diffs open in that same
  side-by-side view rather than a separate web-rendered one, so an unstaged
  change sits beside your live file and can be fixed and saved right there,
  with blame, and following a terminal over ssh like the panels do. Commits in
  the history open the same way, against their parent.
- **The panels follow you over ssh** — connect to another machine in a terminal
  and Files, Git, and Compare all describe *that* machine rather than a stale
  local tree. Folders expand, files open, Git reads the branch, tracking,
  history and changed files, and Compare puts any revision beside that host's
  working tree — all over the connection you already have, multiplexed onto it
  so browsing costs a round trip rather than a second login; a host that would
  need a password says so instead of hanging. They follow you as you `cd`
  around that host with nothing to install or configure there — Terminal asks
  the host which of its processes your connection is talking to. A remote
  repository is read-only, so committing, staging, discarding and reverting
  stay with the checkout on your Mac.
- **Faster files** — switching back to an already-open file is instant and
  keeps its undo history, instead of rebuilding and reparsing the editor. Large
  files no longer stall while scrolled away from the top: the gutter numbers
  what is on screen rather than walking the whole document on every scroll tick.
- **Scrollback that glides** — a trackpad scrolls the scrollback by the pixel
  instead of a row at a time, tracking your fingers and coming to rest wherever
  you let go. This is why Alacritty is the default backend: Terminal draws that
  grid itself, so it can scroll between rows, which libghostty's fused emulator
  and renderer give a host no way to ask for. Switch backends in Settings →
  Terminal if you would rather have Ghostty's.
- **A native Linux build** — a second frontend in `TerminalLinux/`, written in
  Swift on GTK 4 and libadwaita, runs the same `TerminalCore` logic and
  Alacritty bridge as the Mac app. It has projects and splits, the file tree,
  Git, Compare and diffs, the editor, the browser pane, the `terminal` command
  and agent badges. It targets Ubuntu 22.04 on X11 and is
  built from source; Wayland and other distributions are untested.
- **Hardened against untrusted input** — opening a folder no longer lets that
  repository's own Git configuration run commands on your machine. Terminal
  links that would leave your browser and launch an application ask first,
  showing where the link really leads. Editing a symlinked file writes through
  the link, saving a file that changed on disk offers to overwrite or reload
  rather than silently discarding the other change, the CLI bridge signs its
  requests, and saved terminal history is readable only by your user account.
- **Build from source without ceremony** — a Makefile covers the common tasks
  (`make build`, `run`, `test`, `install`), and installs are unsigned by
  default so the app launches without a Developer ID.
- **Written-down conventions** — [STYLE.md](STYLE.md) for how the code is
  written, and `.claude/` skills and hooks shared by Claude Code, Codex, and
  Cursor.

## Install

### macOS (15.6 or later)

Grab the `.dmg` from the
[latest release](https://github.com/tigercosmos/terminal/releases/latest) and
drag Terminal to Applications. This fork has no Developer ID, so the build is
unsigned and macOS quarantines it — clear the flag once and it opens normally:

```sh
xattr -dr com.apple.quarantine /Applications/Terminal.app
```

There is no Homebrew tap and no in-app updater; new versions come from the same
releases page. Or build it from source:

```sh
git clone --recurse-submodules https://github.com/tigercosmos/terminal.git
cd terminal
make run
```

Building needs **Xcode 27** — the project uses the macOS 27 SDK and a file
format earlier versions refuse to open — plus a Rust toolchain for the
Alacritty backend's bridge. The built app itself runs on macOS 15.6 or later.
`make install` puts a Release build in `/Applications`, and `make` on its own
lists the rest. [CONTRIBUTING.md](CONTRIBUTING.md) covers the details,
including how to point builds at a beta Xcode.

### Linux (Ubuntu 22.04, X11)

The Linux build is tested on Ubuntu 22.04 on X11 only. Other distributions and
Wayland are untested.

**From the release.** Download `tigercosmos-terminal_<version>_amd64.deb` from
the [latest release](https://github.com/tigercosmos/terminal/releases/latest)
and install it with apt, which also installs the libraries it needs.
WebKitGTK 6.0 comes from `jammy-updates`, which Ubuntu enables by default.

```sh
sudo apt install ./tigercosmos-terminal_<version>_amd64.deb
```

Terminal then appears in the launcher, and the `terminal` command is on `PATH`.
`sudo apt remove tigercosmos-terminal` removes it.

**For one user, without root.** With the build requirements below in place,
`make install` puts a Release build under `~/.local`, with a desktop entry and
the `terminal` command; pass `PREFIX=` for another directory. `make uninstall`
removes only the files that the install recorded.

**From source.**

1. Install the system libraries. WebKitGTK 6.0 comes from `jammy-updates`.

   ```sh
   sudo apt install build-essential pkg-config git libgtk-4-dev libadwaita-1-dev \
     libgtksourceview-5-dev libwebkitgtk-6.0-dev libepoxy-dev
   ```

2. Install Swift 6.4 or later with [swiftly](https://www.swift.org/install/linux/)
   and Rust 1.88 or later with [rustup](https://rustup.rs). The Makefile finds
   both in their default per-user locations, so neither has to be on `PATH`.
3. Build and launch the app:

   ```sh
   git clone --recurse-submodules https://github.com/tigercosmos/terminal.git
   cd terminal
   make run
   ```

The shortcuts are the macOS app's, with Alt for Cmd and Ctrl for Opt: Alt+T
opens a session, Alt+D and Shift+Alt+D split right and down, Alt+C and Alt+V
copy and paste. The app menu shows each one. The Ctrl+Shift keys of Linux
terminals work beside them: Ctrl+Shift+C and Ctrl+Shift+V copy and paste,
Ctrl+Shift+T opens a session, Ctrl+Shift+W closes a pane. An Alt key the app uses is no
longer the shell's Meta key; other Alt keys still reach the shell. GNOME
switches workspaces with Ctrl+Alt+arrows, so free those keys in its keyboard
settings to move between panes with them.
Alacritty is the only terminal backend, and there is no updater.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPLv3 — see [LICENSE](LICENSE). Terminal is forked from
[Kero](https://kero.sh/), and the copyright on the inherited work remains with
EGOIST.
