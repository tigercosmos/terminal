#!/bin/sh
# What a release install ships, tried as installed: `make test-linux-install`
# runs it, through scripts/test-linux-display.sh (LINUX_CHECK_MODE=installed),
# which gives it a private X server and bus and a throwaway HOME and XDG
# directories; it refuses to run without them.
#
#   1. `make install` with the real release binaries (LINUX_RELEASE_BIN_DIR)
#      into a staged PREFIX outside the checkout: the files where
#      `AppResources` looks, the binaries byte for byte the build's, and the
#      desktop entry and icons the installed app wrote.
#   2. The app started from the desktop entry's Exec line, and the installed
#      `terminal` command (PREFIX/bin/terminal) run against it: it answers,
#      runs a command in a pane, splits, and finds the installed skill.
#   3. The installed app's own account of its files — the catalogs, the
#      bundled font, the icon set, the agent files — in English and in
#      Japanese, through `terminal-linux --print-resources`; and no check in
#      the install: no check program, and the app refuses a check's flag.
#   4. `make uninstall`, which leaves nothing in PREFIX, and nothing of its
#      own in the data directory but the one documented exception:
#      `applications/mimeinfo.cache`, update-desktop-database's index of
#      every entry there, which it leaves without Terminal in it (see
#      scripts/install-linux.sh).
#
# Nothing is deleted here but by `make uninstall`; the throwaway directory is
# left for a look afterwards.

set -u

say() { printf 'test-installed-linux: %s\n' "$*"; }
failures=0
check() {
    if eval "$2"; then
        printf '[PASS] %s\n' "$1"
    else
        printf '[FAIL] %s\n' "$1"
        failures=$((failures + 1))
    fi
}
stop() { say "$*"; exit 1; }

repository=$(cd "$(dirname "$0")/.." && pwd -P)
root=${TERMINAL_DISPLAY_ROOT:-}
[ -n "$root" ] && [ "$HOME" = "$root/home" ] && [ "${XDG_DATA_HOME:-}" = "$root/data" ] \
    || stop "run through scripts/test-linux-display.sh (make test-linux-install): it needs a throwaway HOME"
case ${DBUS_SESSION_BUS_ADDRESS:-} in *"${TERMINAL_DISPLAY_RUNTIME:-/nonexistent}/"*) ;; *) stop "not on the private bus" ;; esac
bin_dir=${LINUX_RELEASE_BIN_DIR:-}
[ -x "$bin_dir/terminal-linux" ] && [ -x "$bin_dir/terminal-cli" ] \
    || stop "no release build in '${bin_dir}' (LINUX_RELEASE_BIN_DIR)"

prefix="$root/prefix"
case $prefix/ in
    "$repository"/*) stop "the staged PREFIX $prefix is inside the checkout" ;;
esac
lib="$prefix/lib/terminal"
share="$prefix/share/terminal"
desktop="$XDG_DATA_HOME/applications/com.github.tigercosmos.terminal.desktop"
log="$root/logs/installed.log"
: >"$log"

# --- 1. make install -------------------------------------------------------

# What the data directory holds before, to tell what install left in it.
data_before="$root/logs/data-before"
(cd "$XDG_DATA_HOME" && find . -mindepth 1 | sort) >"$data_before"

say "make install PREFIX=$prefix"
if make -C "$repository" --no-print-directory install PREFIX="$prefix" >>"$log" 2>&1; then installed=yes; else installed=no; fi
check "make install into a staged PREFIX succeeds (log: $log)" '[ $installed = yes ]'
[ $installed = yes ] || { cat "$log"; stop "nothing to try"; }

check "the app and the command are the release build's, byte for byte" \
    'cmp -s "$lib/terminal-linux" "$bin_dir/terminal-linux" && cmp -s "$lib/terminal-cli" "$bin_dir/terminal-cli"'
check "PREFIX/bin/terminal leads to the installed command" \
    '[ -L "$prefix/bin/terminal" ] && [ "$(readlink -f "$prefix/bin/terminal")" = "$lib/terminal-cli" ]'
check "both String Catalogs are installed as they are in the checkout" \
    'cmp -s "$share/Localizable.xcstrings" "$repository/terminal/Localizable.xcstrings" \
        && cmp -s "$share/LocalizableLinux.xcstrings" "$repository/TerminalLinux/Resources/LocalizableLinux.xcstrings"'
check "the fonts, the icon set, the file icons, the agent files and the skill are installed" \
    '[ -f "$share/Fonts/JetBrainsMono-Regular.ttf" ] && [ -f "$share/AppIcon/icon_256x256.png" ] \
        && [ -f "$share/MaterialFileIcons/material-file-icon-file.svg" ] && [ -d "$share/AgentIntegrations" ] \
        && [ -f "$share/Skills/terminal-automation/SKILL.md" ]'
check "TerminalCore's resource bundle is beside the binaries" \
    '[ -d "$lib/TerminalCore_TerminalCore.bundle" ] || [ -d "$lib/TerminalCore_TerminalCore.resources" ]'
check "the desktop entry is in the data directory" '[ -f "$desktop" ]'
if command -v desktop-file-validate >/dev/null 2>&1; then
    check "and desktop-file-validate accepts it" 'desktop-file-validate "$desktop" >>"$log" 2>&1'
fi

# The Exec line, as GLib reads it: the key file's escapes undone, then the
# command line split by its quoting rules, field codes dropped. Printed one
# argument per line; the staged paths have no newline in them.
exec_arguments=$(python3 -I - "$desktop" <<'PY'
import shlex, sys
entry = None
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.rstrip("\n")
    if line.startswith("[") and entry is not None:
        break
    if line == "[Desktop Entry]":
        entry = {}
    elif entry is not None and "=" in line and not line.startswith("#"):
        key, value = line.split("=", 1)
        entry.setdefault(key.strip(), value)
value = entry["Exec"]
unescaped, i = "", 0
while i < len(value):
    c = value[i]
    if c == "\\" and i + 1 < len(value):
        unescaped += {"s": " ", "n": "\n", "t": "\t", "r": "\r", "\\": "\\"}.get(value[i + 1], "\\" + value[i + 1])
        i += 2
    else:
        unescaped += c
        i += 1
for argument in shlex.split(unescaped):
    if argument.startswith("%"):
        continue
    print(argument.replace("%%", "%"))
PY
) || exec_arguments=
exec_program=$(printf '%s\n' "$exec_arguments" | head -n 1)
check "its Exec line names the installed app ($exec_program)" '[ "$exec_program" = "$lib/terminal-linux" ]'
icon=$(sed -n 's/^Icon=//p' "$desktop" | head -n 1)
check "its icon is installed from the installed icon set, at every size" \
    'for size in 16 32 128 256 512; do
         cmp -s "$XDG_DATA_HOME/icons/hicolor/${size}x${size}/apps/$icon.png" "$share/AppIcon/icon_${size}x${size}.png" || exit 1
     done'

# --- 2. the app from its Exec line, and the installed command --------------

terminal="$prefix/bin/terminal"
json() { python3 -I -c 'import json, sys; data = json.load(sys.stdin); print(eval(sys.argv[1], {"d": data}))' "$1"; }

# A release build answers the `terminal` command only from inside one of its
# panes (the driver bridge for callers outside is a debug build's), so the
# command is run where a user runs it: in the first pane, by its shell — the
# user's, from the password database, as the app starts it. Every shell's
# startup file in the throwaway HOME runs the hook below, which acts once,
# in the first pane to start, and writes what each command answered for the
# checks after it.
pane="$root/pane"
mkdir -p "$pane" "$root/work"
cat >"$root/pane-hook" <<EOF
# The installed release's first pane: the installed \`terminal\` command
# against the app that started this shell. Sourced by the shell's startup
# file; leaves the shell as it was.
if (set -C && : >"$pane/started") 2>/dev/null; then
    (
        terminal="$terminal"
        command -v terminal >"$pane/which"
        "\$terminal" +pane current >"$pane/current.json"
        id=\$(python3 -I -c 'import json, sys; print(json.load(sys.stdin)["pane_id"])' <"$pane/current.json")
        "\$terminal" +pane split --pane "\$id" --right >"$pane/split.json"
        split=\$(python3 -I -c 'import json, sys; print(json.load(sys.stdin)["pane_id"])' <"$pane/split.json")
        "\$terminal" +pane send --pane "\$split" --text 'echo split-\$((6*7))' --enter
        "\$terminal" +pane wait-output --pane "\$split" --contains split-42 --timeout 20000 >"$pane/wait.json"
        "\$terminal" +agent skill path >"$pane/skill"
    ) >"$pane/log" 2>&1
    : >"$pane/done"
fi
EOF
# sh and bash as a login shell, bash and zsh interactive, and sh interactive
# through ENV.
for startup in .profile .bash_profile .bashrc .zshrc; do
    printf '. "%s"\n' "$root/pane-hook" >"$HOME/$startup"
done

# Started as the desktop entry's Exec line says, from a directory of no
# importance.
(
    cd "$root/work" || exit 1
    ENV="$root/pane-hook" exec "$exec_program"
) >"$root/logs/installed-app.log" 2>&1 &
app=$!
say "started the installed app, pid $app"

answered=no
for _ in $(seq 1 300); do
    [ -e "$pane/done" ] && { answered=yes; break; }
    kill -0 "$app" 2>/dev/null || break
    sleep 0.2
done
check "the installed app starts a pane whose shell runs the installed terminal command" '[ $answered = yes ]'
check "the pane's PATH leads \`terminal\` to the installed command ($(cat "$pane/which" 2>/dev/null))" \
    '[ "$(readlink -f "$(cat "$pane/which")")" = "$lib/terminal-cli" ]'
check "the command answers in the pane, naming it as the caller" \
    'json "d[\"is_caller\"]" <"$pane/current.json" 2>>"$log" | grep -qx True'
check "a split it asks for runs a shell that echoes what it sends" \
    'json "\"split-42\" in d[\"text\"]" <"$pane/wait.json" 2>>"$log" | grep -qx True'
check "the installed command finds the installed skill ($(cat "$pane/skill" 2>/dev/null))" \
    '[ "$(cat "$pane/skill")" = "$share/Skills/terminal-automation/SKILL.md" ]'
[ $failures -eq 0 ] || { cat "$pane/log" 2>/dev/null; tail -n 20 "$root/logs/installed-app.log"; }

# A quit as the window manager's close or a logout asks for it: SIGTERM,
# which the app takes as its Quit command. Only the app, by its PID.
kill -TERM "$app" 2>/dev/null
quit=no
for _ in $(seq 1 75); do
    kill -0 "$app" 2>/dev/null || { quit=yes; break; }
    sleep 0.2
done
check "the app quits on SIGTERM" '[ $quit = yes ]'
if [ $quit = no ]; then
    say "the app (pid $app) did not quit; killing it"
    kill -KILL "$app" 2>/dev/null
fi
wait "$app" 2>/dev/null

# --- 3. the installed app's own account of its files -----------------------

# What the installed binary found, as it reports it (`--print-resources`,
# which starts nothing and opens no window), against where `make install`
# put each: the installed layout, both catalogs read, the bundled font
# registered, the icon set at every size, the agent files and the skill, and
# text read through each catalog — in English, then in Japanese.
for language in en ja; do
    if [ $language = ja ]; then set -- LANGUAGE=ja LANG=ja_JP.UTF-8; else set -- LANGUAGE= LANG=C.UTF-8; fi
    report="$root/logs/installed-resources-$language.log"
    env "$@" timeout 60 "$lib/terminal-linux" --print-resources >"$report" 2>&1
    status=$?
    line() { grep -qxF -- "$1" "$report"; }
    check "the installed app finds its catalogs, font, icons and agent files ($language; $report)" \
        '[ $status -eq 0 ] && line "layout: installed" && line "shared directory: $share" \
            && line "catalogs: Localizable.xcstrings LocalizableLinux.xcstrings" \
            && line "fonts: $share/Fonts" && line "bundled font: JetBrains Mono" \
            && line "icon set: $share/AppIcon (16 32 128 256 512)" \
            && line "agent integrations: $share/AgentIntegrations" \
            && line "skill: $share/Skills/terminal-automation/SKILL.md" \
            && ! line "bundle skill: none"'
    if [ $language = ja ]; then
        check "and reads the Japanese of the macOS catalog" 'line "text: ステージ済みファイル2件をコミット"'
    else
        check "and reads a plural from each catalog" \
            'line "text: Commit 2 Staged Files" && line "linux text: 2 lines added, 1 line removed"'
    fi
done

# The checks are a program of their own that is never installed, and the
# app takes a check's flag for what it is to it: a flag it does not know.
check "no check program is installed" \
    '[ -z "$(find "$prefix" -name "*-check*" 2>/dev/null)" ] && [ ! -e "$lib/terminal-linux-check" ]'
refused="$root/logs/installed-shell-check.log"
# In English, to read the message.
env LANGUAGE= LANG=C.UTF-8 timeout 60 "$lib/terminal-linux" --shell-check --nested-display "$DISPLAY" >"$refused" 2>&1
status=$?
check "the installed app refuses --shell-check, starting nothing (exit $status)" \
    '[ $status -eq 1 ] && grep -qF "Unknown option" "$refused"'

# --- 4. make uninstall ---------------------------------------------------

if make -C "$repository" --no-print-directory uninstall PREFIX="$prefix" >>"$log" 2>&1; then removed=yes; else removed=no; fi
check "make uninstall removes the staged install, the desktop entry and its icons" \
    '[ $removed = yes ] && [ ! -e "$prefix" ] && [ ! -e "$desktop" ] \
        && [ -z "$(find "$XDG_DATA_HOME" -name "com.github.tigercosmos.terminal*" 2>/dev/null)" ]'
# Everything in the two places install writes in the data directory,
# `applications/` and `icons/`, that was not there before it — what the app's
# own run above made elsewhere in it is the app's — but the one file install
# changes outside its inventory: update-desktop-database's
# `applications/mimeinfo.cache`, with the directory it is in, left as every
# package's uninstall leaves it, but no longer naming Terminal.
cache="$XDG_DATA_HOME/applications/mimeinfo.cache"
left=$( (cd "$XDG_DATA_HOME" && find . -mindepth 1 | sort) | comm -13 "$data_before" - \
    | grep -x -e './applications' -e './applications/.*' -e './icons' -e './icons/.*' \
    | grep -v -x -e './applications' -e './applications/mimeinfo\.cache')
check "and leaves nothing of its own in the data directory but applications/mimeinfo.cache, the documented exception (left: $(printf '%s ' $left))" \
    '[ -z "$left" ] && { [ ! -e "$cache" ] || ! grep -q "com.github.tigercosmos.terminal" "$cache"; }'

[ $failures -eq 0 ] || { say "$failures check(s) failed; the logs are in $root/logs"; exit 1; }
say "the installed release works"
