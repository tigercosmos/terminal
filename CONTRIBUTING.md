# Contributing to Terminal

For anything larger than a fix, open an issue first —
Terminal says no to features that fit some other tool better, and it's kinder to find
that out before the work.

Terminal supports macOS and Linux. The macOS app is built with Xcode 27
(below); the Linux app, for Ubuntu 22.04 on X11, is built with Swift and GTK
(see [Linux](#linux)). Both share `TerminalCore` and the Alacritty bridge, so
a change there needs a build on both.

## Setup and build

```bash
git clone --recurse-submodules https://github.com/tigercosmos/terminal.git
```

Already cloned? `git submodule update --init --recursive`. Bun is also needed for
`web/` and `scripts/`.

A Rust toolchain ([rustup](https://rustup.rs)) is required: the Alacritty
backend's bridge in `Vendor/alacritty-bridge` is a Rust static library, built
from an Xcode build phase. Building for a second architecture needs its target
installed too — `rustup target add x86_64-apple-darwin`.

**Xcode 27 is required.** The project is saved in a format (`objectVersion`
110) that earlier Xcode versions refuse to open, and the app target needs the
macOS 27 SDK. Xcode 27 is currently a beta, so install it alongside a release
Xcode and point builds at it with
`DEVELOPER_DIR=/Applications/Xcode-27.0.0-Beta.4.app/Contents/Developer` (or
`xcode-select` it).

Open `terminal.xcodeproj` and run the `terminal` scheme, or:

```bash
make build       # or: make run, to build and launch it
```

`make` lists the rest (`test`, `install`, `web`, …). Pass
`DEVELOPER_DIR=...` as above if Xcode 27 is not the selected toolchain:
`make build DEVELOPER_DIR=/Applications/Xcode-27.0.0-Beta.4.app/Contents/Developer`.

The underlying command, if you'd rather run it directly:

```bash
xcodebuild -project terminal.xcodeproj -scheme terminal -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

### Linux

The Linux frontend is the SwiftPM package `TerminalLinux/`: one module per
piece under `Sources`, joined by the host library `Sources/TerminalApp`. It
shares `TerminalCore` and the Alacritty bridge with the Mac app. Install the
libraries and toolchains that [README.md](README.md#linux-ubuntu-2204-x11)
lists, then:

```bash
make                     # build the app and the terminal command (Debug)
make run                 # build and launch it
make linux-requirements  # check the toolchains and libraries against their floors
make deb                 # the release's Debian package, into build/ (see RELEASING.md)
```

The floors and the tested versions are in a table at the top of the
`Makefile`. Ubuntu 22.04 on X11 is the only tested platform. A change in
`TerminalCore/` or `Vendor/alacritty-bridge` reaches the Mac app too, so it
also needs a Mac build.

## Verifying a change

A change is verified when the layer that covers it has run, and most changes
have one that is not "launch it and look":

| What changed | How it is verified |
| --- | --- |
| Logic that needs no window | `make test-swift` — a test in `TerminalCore` |
| Grid content, reflow, selection | `make test-rust` — a test in the bridge |
| A feature flow through the real app | `make e2e` — a check in `scripts/e2e.sh` |
| Rendering, layout, chrome, feel | Build, run, and look |

Build and run the app either way — a green suite says the logic holds, not that
the feature works. But a behavior a suite could cover should arrive with the
test rather than with a description of what was clicked.

```sh
make test        # every suite below
make test-swift  # TerminalCore, headless: no Xcode, no signing, seconds
make test-rust   # cargo test for the Alacritty backend's bridge
make test-web    # the website's type-check
make e2e         # launch a Debug build and drive it over the CLI channel
```

`make e2e` needs a GUI session, so it is not part of `make test`. It arms the
build with `TERMINAL_AUTOMATION=1` and drives the running app through the same
channel the `terminal` CLI uses: input goes in through the backend's own typed
input and state comes back as text, so neither Screen Recording nor
Accessibility is ever requested — which matters because debug builds are
unsigned and lose a TCC grant on every rebuild. The app is launched in the
background and its window is kept off screen, so nothing comes forward and
nothing you type meanwhile lands in the shell under test; keep working while
it runs.

`TERMINAL_AUTOMATION` is not `TERMINAL_AGENT_AUTOMATION`. The first arms this
debug-only test channel; the second is set in every shell of every build and
announces the shipped `terminal +pane` / `terminal +agent` commands, which
talk to the app over their own socket. The suite exercises those too, from
inside the app's shell.

The suite runs once per backend, selecting each in
`~/.config/terminal-dev/config.toml` and restoring your own file afterwards.
Both surfaces implement one protocol separately, so a run that only drove the
default would not see where they disagree. `make e2e E2E_BACKENDS=alacritty`
narrows it while iterating. `E2E_REMOTE_AGENTS_ONLY=1 make e2e` runs only
remote agent checks. They use a private loopback SSH server, temporary keys,
and a temporary home directory; no remote account or provider CLI is needed.
Set `E2E_SSH_AGENTS=0` to skip them. An unavailable local SSH server also skips
these checks without aborting unrelated tests.

`make e2e-remote E2E_HOST=air` builds here and runs the same suite on another
Mac: the bundle and `scripts/e2e.sh` go over rsync, and the checks run through
ssh. The other machine needs a user logged in at the console and nothing from
Xcode, so a laptop with only the Command Line Tools can host the app under test.

Logic that needs no window lives in the `TerminalCore` package and is covered
by `make test-swift`. When a change belongs there, a test is the verification —
and it keeps working after the next person changes something nearby, which
driving the app by hand does not.

### Verifying a change on Linux

On Linux, `make test-swift` and `make test-rust` run as on macOS, and these
targets cover the Linux app. Each one runs in throwaway `HOME` and XDG
directories on a private D-Bus session, so no setting, key or keyring of yours
is read or changed:

| Target | What it runs |
| --- | --- |
| `make test-linux` | Every `TerminalLinux` test target in its own process, with no display, and the installer script's tests |
| `make test-linux-display` | The same test targets on a private X display, then the end-to-end check's smoke steps |
| `make test-linux-smoke` | Only the smoke steps: launch, typed input, splits, quit and restore, a second window |
| `make e2e` | The whole end-to-end check (`Sources/terminal-linux-check`) on a private X display |
| `make test-linux-install` | A Release build installed into a staged prefix, then started and driven there; then the `.deb`, checked and run unpacked |

The display targets use the Xvfb that `LINUX_TEST_DISPLAY=:N` names, or start
their own with `xvfb-run`. They refuse `:0` and any display that is not your
own Xvfb or Xephyr, so no window opens on your desktop. They need these
packages: `xvfb`, `xauth`, `dbus`, `libgl1-mesa-dri`, `desktop-file-utils`,
`x11-utils`, `openssh-client`, `python3`, `fonts-noto-cjk`,
`fonts-noto-color-emoji`, `fonts-dejavu-core` and `librsvg2-common`. The ssh
section of `make e2e` runs only when Python can import `asyncssh`; otherwise
it is skipped rather than failed.

## Website

The site at [tigercosmos.github.io/terminal](https://tigercosmos.github.io/terminal/)
is built from `web/` and deploys on every push to `main` that touches it, and
again after each release so its download button names the new `.dmg`. It is
hand-written, not generated, so it goes stale unless a change updates it.

When a change adds, removes, or renames something a user can see, update
`web/src/routes/index.tsx` in the same pull request:

- `FEATURES` — the feature rows, grouped. Work the fork adds on top of Kero
  goes in the `beyond kero` group, and should match the "Beyond Kero" section
  of [README.md](README.md).
- `SHORTCUTS` — every binding, spelled out (`Cmd+Shift+C`, not `⇧⌘C`; the
  comment above the list says why).
- `FAQ` — when the answer to one of them stops being true.

The changelog page needs nothing: it reads [CHANGELOG.md](CHANGELOG.md) at
build time. `bun run typecheck` in `web/`, or `make test-web`, catches the
mechanical mistakes; [web/README.md](web/README.md) covers running and
deploying the site.

## Code style

[STYLE.md](STYLE.md) is the style guide: naming, comments, Swift concurrency
and localization conventions, the Rust bridge's obligations, and the commit
message format. The rule that outranks all of it — read the code nearby and
follow it.

## Pull requests

Say what a user can now do that they could not before, or what stopped going
wrong — not which files moved. State how you verified it, and call out anything
you could not verify. Never bump the version; see [RELEASING.md](RELEASING.md).

## Localization

Terminal’s development language is English, with Simplified Chinese and Japanese
translations maintained in Xcode String Catalogs. See
[LOCALIZATION.md](LOCALIZATION.md) for translating existing text, adding a
language, testing a localization, and writing localizable Swift.

Translation-only pull requests are welcome. Xcode’s catalog editor and XLIFF
export/import workflow both work; contributors do not need to edit Swift.
