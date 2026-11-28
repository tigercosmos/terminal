#!/bin/sh
# Tests scripts/install-linux.sh with stand-in binaries, so it needs no build
# and runs in seconds: `make test-linux` runs it. The installed-release
# smoke (`make test-linux-install`) runs the same script with the real ones.
#
# Everything happens under one new directory below TMPDIR, with HOME pointed
# into it; nothing outside it is read or written but the repository's own
# resources, which are only copied, and the root Makefile, which is copied
# and run there. The caller's home and the account's real one are only
# looked up, to keep every path handed to the installer out of them
# (`confined`); the home guard is tried on throwaway stand-ins for both.
# The directory is left in place afterwards for a look at
# what went wrong: this deletes nothing itself but the stale lock it makes
# for one case, two empty directories, with `rmdir`; every other removal it
# causes is install-linux.sh's. The only processes it stops are the ones it
# started, by their PIDs.

set -eu

repository=$(cd "$(dirname "$0")/.." && pwd -P)
script="$repository/scripts/install-linux.sh"
root=$(mktemp -d "${TMPDIR:-/tmp}/terminal-install-test.XXXXXX")
root=$(cd "$root" && pwd -P)
failures=0
checks=0

# The caller's home and the account's own from the password database, read
# here only to keep them out: no case may hand install-linux.sh a path in
# either — as PREFIX, as the build, or as HOME — but one in this test's own
# directory, however TMPDIR places it. The home guard is tried below on
# throwaway directories standing in for both, so that a regression in it, or
# in this test, reaches nothing of the caller's. `confined` stops the whole
# test, before the installer runs, at the first path that would.
caller_home=${HOME:-}
real_account_home=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6) || real_account_home=

# PATH as it really is: its longest part that is a directory, resolved, and
# the rest as it is written.
resolved() {
    at=$1 rest=
    while [ -n "$at" ] && [ ! -d "$at" ]; do rest="/${at##*/}$rest"; at=${at%/*}; done
    base=$(cd -P -- "${at:-/}" 2>/dev/null && pwd -P) || base=${at:-/}
    if [ "$base" = / ] && [ -n "$rest" ]; then base=; fi
    printf '%s%s' "$base" "$rest"
}

confined() {
    for path in "$@"; do
        case $path in
            /*) ;;
            *) continue ;;
        esac
        case $path in
            *'/../'* | *'/..')
                printf 'test-install-linux: refusing to hand %s to install-linux.sh: it has .. in it\n' "$path" >&2
                exit 2 ;;
        esac
        for candidate in "$path" "$(resolved "$path")"; do
            case $candidate in
                "$root" | "$root"/*) continue ;;
            esac
            for forbidden in "$caller_home" "$real_account_home"; do
                while [ "${forbidden%/}" != "$forbidden" ]; do forbidden=${forbidden%/}; done
                [ -n "$forbidden" ] || continue
                case $candidate in
                    "$forbidden" | "$forbidden"/*)
                        printf 'test-install-linux: refusing to hand %s to install-linux.sh: it is in the real home %s\n' \
                            "$path" "$forbidden" >&2
                        exit 2 ;;
                esac
            done
        done
    done
}

check() {
    checks=$((checks + 1))
    if eval "$2"; then
        printf '[PASS] %s\n' "$1"
    else
        printf '[FAIL] %s\n' "$1"
        failures=$((failures + 1))
    fi
}

# Every path below DIRECTORY, with its type, size and mode, to compare before
# and after.
listing() {
    (cd "$1" && find . -printf '%y %s %m %p -> %l\n' | sort)
}

# A release build's directory, with an app that writes its desktop entry the
# way `DesktopEntry` does: making the directories it needs, saying so, and
# saying what it wrote; refusing, with `--dry-run` or without, an entry that
# is not its own. Its uninstall does nothing, like an app that cannot check
# the entry, so the manifest's own rules are what is tested. Every run of it
# is written down in `$root/app-runs`.
new_build() {
    made="$root/$1"
    mkdir -p "$made/TerminalCore_TerminalCore.bundle"
    printf 'plist\n' >"$made/TerminalCore_TerminalCore.bundle/Info.plist"
    printf '#!/bin/sh\necho terminal-cli "$@"\n' >"$made/terminal-cli"
    # The app's checks, which a build directory holds beside the app and
    # an install never copies.
    printf '#!/bin/sh\nexit 1\n' >"$made/terminal-linux-check"
    chmod 755 "$made/terminal-linux-check"
    cat >"$made/terminal-linux" <<'APP'
#!/bin/sh
printf '%s\n' "$*" >>"${TERMINAL_STAND_IN_RUNS:-/dev/null}"
[ "${1:-}" = --install-desktop-entry ] || exit 0
data=${XDG_DATA_HOME:-$HOME/.local/share}
entry="$data/applications/com.github.tigercosmos.terminal.desktop"
if [ -e "$entry" ] && ! grep -qx 'X-Stand-In=yes' "$entry"; then
    echo "terminal-linux: refusing to overwrite $entry: it was not written by --install-desktop-entry" >&2
    exit 1
fi
[ "${2:-}" = --dry-run ] && exit 0
for directory in "$data" "$data/applications" "$data/icons" "$data/icons/hicolor" \
    "$data/icons/hicolor/16x16" "$data/icons/hicolor/16x16/apps"; do
    [ -d "$directory" ] && continue
    mkdir "$directory"
    echo "created $directory"
done
printf 'icon\n' >"$data/icons/hicolor/16x16/apps/com.github.tigercosmos.terminal.png"
echo "wrote $data/icons/hicolor/16x16/apps/com.github.tigercosmos.terminal.png"
printf '[Desktop Entry]\nX-Stand-In=yes\n' >"$entry"
echo "wrote $entry"
APP
    chmod 755 "$made/terminal-cli" "$made/terminal-linux"
}
new_build build
build="$root/build"
runs="$root/app-runs"
: >"$runs"

# A home of its own for each case, with the default PREFIX and data
# directory below it, as `make install` has them.
new_home() {
    home="$root/$1"
    mkdir -p "$home/.local/bin"
    printf 'not ours\n' >"$home/.local/bin/other-tool"
    prefix="$home/.local"
    share="$prefix/share/terminal"
    manifest="$share/install-manifest"
}

run() {
    confined "$home" "$@"
    env -u XDG_DATA_HOME HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" "$@" >>"$root/log" 2>&1
}

# `run`, with what it says in `$root/said` as well as in the log.
run_saying() {
    confined "$home" "$@"
    env -u XDG_DATA_HOME HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" "$@" >"$root/said" 2>&1
    status=$?
    cat "$root/said" >>"$root/log"
    return $status
}

sha() {
    sum=$(sha256sum <"$1")
    printf '%s' "${sum%% *}"
}

# The process PID and every process below it, deepest first.
descendants() {
    for child in $(ps -o pid= --ppid "$1" 2>/dev/null); do
        descendants "$child"
    done
    printf '%s\n' "$1"
}

# Waits, at most 30 seconds, until an install into the case's PREFIX is
# stalled copying the FIFO in its build's resource bundle (`waits`, after
# `Info.plist`): its manifest lists the bundle's `Info.plist`, and its last
# line is the next temporary file, made and still empty.
await_stall() {
    for _ in $(seq 1 300); do
        if grep -q " $prefix/lib/terminal/TerminalCore_TerminalCore.bundle/Info.plist\$" "$manifest" 2>/dev/null \
            && tail -n 1 "$manifest" | grep -q "^t e3b0c442"; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# Feeds the FIFO a stalled install reads, once; bounded, so an install that
# never reads cannot hang the test.
feed() { timeout 60 sh -c 'printf "fed\n" >"$1"' sh "$1" || true; }

# Should the checks stop early, every install still waiting on one of the
# cases' FIFOs is fed, so that it finishes rather than waits for ever.
fifos=
finished=
unblock() {
    [ -z "$finished" ] || return 0
    for fifo in $fifos; do
        timeout 2 sh -c 'printf "fed\n" >"$1"; printf "fed\n" >"$1"' sh "$fifo" || true
    done
}
trap unblock EXIT

# --- install, then uninstall, leaves the home as it was ----------------------

new_home fresh
before=$(listing "$home")
run install "$prefix" "$build"
check "install puts the app, the command and the resources where AppResources looks" \
    '[ -x "$prefix/lib/terminal/terminal-linux" ] && [ -L "$prefix/bin/terminal" ] \
        && [ -f "$share/Localizable.xcstrings" ] && [ -f "$share/AppIcon/icon_512x512.png" ] \
        && [ -f "$share/Skills/terminal-automation/SKILL.md" ] \
        && [ -f "$prefix/lib/terminal/TerminalCore_TerminalCore.bundle/Info.plist" ]'
check "install leaves the check program out" \
    '[ ! -e "$prefix/lib/terminal/terminal-linux-check" ] && [ -z "$(find "$prefix" -name "*-check*")" ]'
check "install copies every Material file icon and the theme's licence, as AppResources looks for them" \
    '[ "$(cd "$share/MaterialFileIcons" && ls | sort)" = "$(cd "$repository/terminal/MaterialFileIcons" && ls | sort)" ] \
        && [ -f "$share/MaterialFileIcons/material-file-icon-file.svg" ] \
        && [ -f "$share/MaterialFileIcons/LICENSE-material-icon-theme.txt" ]'
check "the copies are the sources, with their modes" \
    'cmp -s "$share/Localizable.xcstrings" "$repository/terminal/Localizable.xcstrings" \
        && [ "$(stat -c %a "$prefix/lib/terminal/terminal-linux")" = 755 ] && [ "$(stat -c %a "$share/Localizable.xcstrings")" = 644 ]'
check "the manifest lists each file with the checksum of what was written" \
    'grep -qx "f $(sha "$share/Localizable.xcstrings") $share/Localizable.xcstrings" "$manifest" \
        && grep -qx "l ../lib/terminal/terminal-cli $prefix/bin/terminal" "$manifest"'
check "the manifest lists the desktop entry the app wrote, with its checksum" \
    'grep -qx "f $(sha "$prefix/share/applications/com.github.tigercosmos.terminal.desktop") $prefix/share/applications/com.github.tigercosmos.terminal.desktop" "$manifest"'
check "no temporary file is left" '[ -z "$(find "$prefix" -name ".terminal-install.*")" ]'
check "the build's app checked the desktop entry before anything was written" \
    'grep -qx -- "--install-desktop-entry --dry-run" "$runs"'

# `list` names what install copies, from the same list — the Debian package
# is staged from it (scripts/build-deb.sh) — and changes nothing, runs no
# app and takes no lock.
tab=$(printf '\t')
installed=$(listing "$home")
: >"$runs"
confined "$home" "$prefix" "$build"
listed_status=0
env -u XDG_DATA_HOME HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" list "$prefix" "$build" \
    >"$root/list" 2>>"$root/log" || listed_status=$?
listed_files=$(awk -F "$tab" '$1 == "file" {print $4}' "$root/list" | sort)
installed_files=$(find "$prefix/lib/terminal" "$share" -type f ! -name install-manifest | sort)
unlike=$(awk -F "$tab" '$1 == "file"' "$root/list" | while IFS="$tab" read -r kind mode source destination; do
    { cmp -s "$source" "$destination" && [ "$(stat -c %a "$destination")" = "$mode" ]; } || printf '%s ' "$destination"
done)
check "list names every file install wrote in PREFIX, and only those" \
    '[ $listed_status -eq 0 ] && [ -n "$listed_files" ] && [ "$listed_files" = "$installed_files" ]'
check "each with the source it was copied from and its mode${unlike:+ (not: $unlike)}" '[ -z "$unlike" ]'
check "and the symlink, last" \
    '[ "$(tail -n 1 "$root/list")" = "link${tab}../lib/terminal/terminal-cli${tab}$prefix/bin/terminal" ] \
        && [ "$(grep -vc "^file$tab" "$root/list")" = 1 ]'
check "list writes nothing and runs no app" '[ "$(listing "$home")" = "$installed" ] && [ ! -s "$runs" ]'

: >"$runs"
run uninstall "$prefix"
check "uninstall runs the installed app, the one it wrote, to remove the desktop entry" \
    '[ "$(cat "$runs")" = --uninstall-desktop-entry ]'
check "uninstall leaves exactly what was there before" '[ "$(listing "$home")" = "$before" ]'

# A manifest whose last line has no newline, as a run cut short would leave
# it: that entry is uninstalled too.
new_home unterminated
before=$(listing "$home")
run install "$prefix" "$build"
last=$(tail -n 1 "$manifest")
check "the manifest's last line names a file install wrote ($last)" '[ "${last#f }" != "$last" ]'
head -c -1 "$manifest" >"$root/unterminated-manifest" && cat "$root/unterminated-manifest" >"$manifest"
check "and has lost its newline" '[ "$(tail -c 1 "$manifest" | od -An -c | tr -d " ")" != "\\n" ]'
run uninstall "$prefix" || true
check "uninstall removes the file on a last line with no newline too" '[ "$(listing "$home")" = "$before" ]'

# --- installing over an earlier install --------------------------------------

new_home again
before=$(listing "$home")
run install "$prefix" "$build"
# A file only the earlier version had, as its manifest lists it.
printf 'old\n' >"$share/Skills/retired.md"
printf 'f %s %s\n' "$(sha "$share/Skills/retired.md")" "$share/Skills/retired.md" >>"$manifest"
run install "$prefix" "$build"
check "reinstalling removes a file the earlier install had and this one has not" \
    '[ ! -e "$share/Skills/retired.md" ] && ! grep -q retired "$manifest"'
run uninstall "$prefix"
check "and its uninstall still leaves the home as it was" '[ "$(listing "$home")" = "$before" ]'

# --- a path that is someone else's -------------------------------------------

new_home taken
printf 'another terminal\n' >"$prefix/bin/terminal"
before=$(listing "$home")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "install refuses a bin/terminal that is not its own, and writes nothing" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ]'

# --- symlinks under PREFIX: install writes through none of them -------------

# Each case: a home whose PREFIX has a symlink where install would write,
# leading to a directory (or file) that must come through untouched.
symlink_case() {
    new_home "$1"
    mkdir -p "$root/$1-elsewhere"
    printf 'keep\n' >"$root/$1-elsewhere/victim"
}

symlink_case linked-share
mkdir -p "$prefix/share"
ln -s "$root/linked-share-elsewhere" "$share"
before=$(listing "$home"); outside=$(listing "$root/linked-share-elsewhere")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "a symlinked share/terminal is refused, and nothing is written through it" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ] && [ "$(listing "$root/linked-share-elsewhere")" = "$outside" ]'

symlink_case linked-parent
ln -s "$root/linked-parent-elsewhere" "$prefix/share"
before=$(listing "$home"); outside=$(listing "$root/linked-parent-elsewhere")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "a symlinked parent of share/terminal is refused, and nothing is written through it" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ] && [ "$(listing "$root/linked-parent-elsewhere")" = "$outside" ]'

symlink_case linked-bin
mv "$prefix/bin" "$root/linked-bin-elsewhere/bin"
ln -s "$root/linked-bin-elsewhere/bin" "$prefix/bin"
before=$(listing "$home"); outside=$(listing "$root/linked-bin-elsewhere")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "a symlinked bin is refused, and nothing is written through it" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ] && [ "$(listing "$root/linked-bin-elsewhere")" = "$outside" ]'

symlink_case linked-file
mkdir -p "$share"
ln -s "$root/linked-file-elsewhere/victim" "$share/Localizable.xcstrings"
ln -s "$root/linked-file-elsewhere/absent" "$share/LocalizableLinux.xcstrings"
before=$(listing "$home")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "a symlink at a destination file, to a file or to nothing, is refused and never followed" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ] && [ "$(cat "$root/linked-file-elsewhere/victim")" = keep ] \
        && [ ! -e "$root/linked-file-elsewhere/absent" ]'

# A symlink planted at a destination after the check has passed, while the
# install is busy: a source in the resource bundle is a FIFO, so the copy
# waits on it, and the symlink goes in before it is fed. The binaries are
# copied after the bundle.
symlink_case planted
new_build planted-build
mkfifo "$root/planted-build/fifo"
fifos="$fifos $root/planted-build/fifo"
ln -s "$root/planted-build/fifo" "$root/planted-build/TerminalCore_TerminalCore.bundle/waits"
before=$(listing "$home")
run install "$prefix" "$root/planted-build" &
installing=$!
# Fed twice: once copied, once read back for its checksum. Each write
# returns once the install has the FIFO open, so the symlink is planted
# while it is still mid-copy.
feed "$root/planted-build/fifo"
ln -s "$root/planted-elsewhere/victim" "$prefix/lib/terminal/terminal-cli" || true
feed "$root/planted-build/fifo"
if wait "$installing"; then refused=no; else refused=yes; fi
check "a symlink planted at a destination during the install stops it, and is never followed" \
    '[ $refused = yes ] && [ "$(cat "$root/planted-elsewhere/victim")" = keep ] && [ -L "$prefix/lib/terminal/terminal-cli" ]'
mv "$prefix/lib/terminal/terminal-cli" "$root/planted-elsewhere/moved-aside"
run uninstall "$prefix"
check "and uninstall then removes exactly what that install wrote" '[ "$(listing "$home")" = "$before" ]'

# The temporary file swapped for a symlink once it has been written, while
# the install reads its source again: what is linked to the destination is
# the file install wrote, through the descriptor it wrote it through — not
# the symlink now at its name — and the install stops rather than unlink
# what it did not make.
symlink_case swapped
new_build swapped-build
mkfifo "$root/swapped-build/fifo"
fifos="$fifos $root/swapped-build/fifo"
ln -s "$root/swapped-build/fifo" "$root/swapped-build/TerminalCore_TerminalCore.bundle/waits"
before=$(listing "$home")
run install "$prefix" "$root/swapped-build" &
installing=$!
bundle="$prefix/lib/terminal/TerminalCore_TerminalCore.bundle"
feed "$root/swapped-build/fifo"
temporary=$(find "$bundle" -name ".terminal-install.*" 2>/dev/null | head -n 1)
if [ -n "$temporary" ]; then
    mv "$temporary" "$root/swapped-elsewhere/written"
    ln -s "$root/swapped-elsewhere/victim" "$temporary"
fi
feed "$root/swapped-build/fifo"
if wait "$installing"; then refused=no; else refused=yes; fi
check "a temporary file swapped for a symlink stops the install, and the destination is the file it wrote" \
    '[ -n "$temporary" ] && [ $refused = yes ] && [ -f "$bundle/waits" ] && [ ! -L "$bundle/waits" ] \
        && [ "$(cat "$bundle/waits")" = fed ] && [ "$(cat "$root/swapped-elsewhere/victim")" = keep ] && [ -L "$temporary" ]'
[ -z "$temporary" ] || mv "$temporary" "$root/swapped-elsewhere/planted" 2>/dev/null || true
run uninstall "$prefix" || true
check "and uninstall then removes what that install wrote, leaving the victim" \
    '[ "$(listing "$home")" = "$before" ] && [ "$(cat "$root/swapped-elsewhere/victim")" = keep ]'

# --- one run at a time ----------------------------------------------------------

# An install stalled on a FIFO holds the lock: a second install, and an
# uninstall, on the same PREFIX meanwhile do nothing and say why; the first
# then finishes as if they had never run.
concurrent_case() {
    new_home "$1"
    new_build "$1-build"
    mkfifo "$root/$1-build/fifo"
    fifos="$fifos $root/$1-build/fifo"
    ln -s "$root/$1-build/fifo" "$root/$1-build/TerminalCore_TerminalCore.bundle/waits"
    before=$(listing "$home")
}
concurrent_case concurrent
run install "$prefix" "$root/concurrent-build" &
installing=$!
await_stall || true
during=$(listing "$home")
if run_saying install "$prefix" "$build"; then second=ran; else second=refused; fi
check "a second install while one runs on the same PREFIX is refused, and says so" \
    '[ $second = refused ] && grep -q "another make install or make uninstall is running on $prefix" "$root/said"'
if run_saying uninstall "$prefix"; then second=ran; else second=refused; fi
check "and so is an uninstall, which changes nothing" \
    '[ $second = refused ] && [ "$(listing "$home")" = "$during" ]'
feed "$root/concurrent-build/fifo"
feed "$root/concurrent-build/fifo"
if wait "$installing"; then first=installed; else first=failed; fi
check "the first install then finishes" '[ $first = installed ] && [ -x "$prefix/lib/terminal/terminal-linux" ]'
run uninstall "$prefix" || true
check "and its uninstall leaves the home as it was" '[ "$(listing "$home")" = "$before" ]'

# Without `flock`: a lock directory beside PREFIX, naming the process that
# holds it — and one a killed run left is said to be, and left in place.
no_flock="$root/no-flock-bin"
mkdir -p "$no_flock"
for tool in /usr/bin/* /bin/*; do
    [ "${tool##*/}" = flock ] || [ -e "$no_flock/${tool##*/}" ] || ln -s "$tool" "$no_flock/${tool##*/}"
done
run_without_flock() {
    confined "$home" "$@"
    env -u XDG_DATA_HOME PATH="$no_flock" HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" "$@" >"$root/said" 2>&1
    status=$?
    cat "$root/said" >>"$root/log"
    return $status
}
concurrent_case concurrent-mkdir
lock_directory="$home/..local.terminal-install.lock"
run_without_flock install "$prefix" "$root/concurrent-mkdir-build" &
installing=$!
await_stall || true
holder=$(ls "$lock_directory" 2>/dev/null) || holder=
if run_without_flock install "$prefix" "$build"; then second=ran; else second=refused; fi
check "without flock, a second install is refused, naming the process that holds the lock ($holder)" \
    '[ $second = refused ] && [ -n "$holder" ] && grep -q "(process $holder) is running on $prefix" "$root/said"'
feed "$root/concurrent-mkdir-build/fifo"
feed "$root/concurrent-mkdir-build/fifo"
if wait "$installing"; then first=installed; else first=failed; fi
check "the first install then finishes, and takes its lock away" \
    '[ $first = installed ] && [ ! -e "$lock_directory" ]'
mkdir "$lock_directory" "$lock_directory/99999999"
if run_without_flock uninstall "$prefix"; then stale=ran; else stale=refused; fi
check "a lock a killed run left stops the next, which says so and leaves it" \
    '[ $stale = refused ] && grep -q "process 99999999, no longer running" "$root/said" && [ -d "$lock_directory/99999999" ] \
        && [ -x "$prefix/lib/terminal/terminal-linux" ]'
rmdir "$lock_directory/99999999" "$lock_directory"
run_without_flock uninstall "$prefix" || true
check "and once it is gone, uninstall leaves the home as it was" '[ "$(listing "$home")" = "$before" ]'

# --- an install cut short -----------------------------------------------------

# Failing part-way: a resource that cannot be read.
new_home failing
new_build failing-build
printf 'secret\n' >"$root/failing-build/TerminalCore_TerminalCore.bundle/unreadable"
chmod 000 "$root/failing-build/TerminalCore_TerminalCore.bundle/unreadable"
before=$(listing "$home")
if run install "$prefix" "$root/failing-build"; then refused=no; else refused=yes; fi
check "an install that fails part-way says so, with what it wrote listed" \
    '[ $refused = yes ] && [ -f "$share/Localizable.xcstrings" ] && [ ! -e "$prefix/lib/terminal/terminal-linux" ] \
        && grep -q "^t " "$manifest"'
run uninstall "$prefix"
check "and uninstall removes exactly what it wrote, the temporary file too" '[ "$(listing "$home")" = "$before" ]'

# Killed mid-copy, with everything it started: waiting on a FIFO no one
# feeds, so the kill lands while a temporary file is open. Each process the
# install started is killed too, by its PID — a `cat` left waiting on the
# FIFO would hold the lock, and write into the temporary file once fed.
concurrent_case killed
confined "$home" "$prefix" "$root/killed-build"
env -u XDG_DATA_HOME HOME="$home" "$script" install "$prefix" "$root/killed-build" >>"$root/log" 2>&1 &
installing=$!
if await_stall; then stalled=yes; else stalled=no; fi
kill -KILL $(descendants "$installing") 2>/dev/null || true
if wait "$installing" 2>/dev/null; then killed=no; else killed=yes; fi
check "an install killed mid-copy has its temporary file listed, with the checksum of what it holds" \
    '[ $stalled = yes ] && [ $killed = yes ] && [ -n "$(find "$prefix/lib/terminal" -name ".terminal-install.*")" ] \
        && grep -q "^t e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 .*/lib/terminal/TerminalCore" "$manifest"'
run uninstall "$prefix" || true
check "and uninstall removes exactly what it wrote" '[ "$(listing "$home")" = "$before" ]'

# --- what uninstall leaves -----------------------------------------------------

# A file install wrote and the user changed since, and a desktop entry
# edited, with the app gone so that only the manifest's rules decide.
new_home changed
before=$(listing "$home")
run install "$prefix" "$build"
desktop="$prefix/share/applications/com.github.tigercosmos.terminal.desktop"
printf 'my own notes\n' >>"$share/Skills/terminal-automation/SKILL.md"
printf 'Name=Mine\n' >>"$desktop"
mv "$prefix/lib/terminal/terminal-linux" "$root/changed-app-aside"
run uninstall "$prefix"
check "uninstall leaves a file changed after install" \
    'grep -q "my own notes" "$share/Skills/terminal-automation/SKILL.md"'
check "and an edited desktop entry, with the app gone" 'grep -q "Name=Mine" "$desktop"'
check "and removes the rest" \
    '[ ! -e "$share/Localizable.xcstrings" ] && [ ! -e "$prefix/lib/terminal/terminal-cli" ] && [ ! -e "$manifest" ] \
        && [ ! -e "$prefix/share/icons/hicolor/16x16/apps/com.github.tigercosmos.terminal.png" ]'

# Reinstalling over a manifest whose file was changed: refused up front.
new_home changed-again
run install "$prefix" "$build"
printf 'my own notes\n' >>"$share/Skills/terminal-automation/SKILL.md"
before=$(listing "$home")
if run install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "reinstalling over a changed file is refused before anything is removed or written" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ]'

# --- a PREFIX that is too much -----------------------------------------------

# The whole file system: tried with uninstall only, which is refused before
# it reads anything, and below which an unprivileged run could neither find
# a manifest nor remove what one lists.
new_home wide
if run uninstall /; then refused=no; else refused=yes; fi
check "PREFIX / is refused" '[ $refused = yes ]'

# Whether install and uninstall, each run by RUNNER (`run_saying`,
# `run_as_account` or `run_without_getent`), refuse PREFIX — as the home
# directory, or for the reason REASON says — and leave the directory WATCHED
# as it was.
home_refused() {
    runner=$1 wide=$2 watched=$3 reason=${4:-"it is the home directory"}
    unchanged=$(listing "$watched")
    for command in install uninstall; do
        if [ $command = install ]; then set -- "$build"; else set --; fi
        if $runner $command "$wide" "$@"; then return 1; fi
        grep -qF "$reason" "$root/said" || return 1
        [ "$(listing "$watched")" = "$unchanged" ] || return 1
    done
}

# The home HOME names — a throwaway one, as every case's is, never the
# caller's — however PREFIX spells it.
ln -s "$home" "$root/wide-home-link"
for wide in "$home" "$home/" "$root/wide-home-link"; do
    check "PREFIX $wide, the home HOME names, is refused by install and uninstall, which write nothing" \
        'home_refused run_saying "$wide" "$home"'
done

# The account's own home, from the password database, with HOME pointed
# elsewhere: a stand-in `getent`, first on PATH, reports a throwaway
# directory as this account's home — install-linux.sh looks it up as
# `getent passwd UID`, and in no other way — and writes down each lookup.
# Its directory holds nothing else, so every other command is the system's.
# What it answers is set by the word in its `mode` file: an entry for this
# account by default, or one of the ways a lookup goes wrong.
account_bin="$root/account-bin"
mkdir -p "$account_bin"
cat >"$account_bin/getent" <<'GETENT'
#!/bin/sh
here=$(dirname "$0")
printf '%s\n' "$*" >>"$here/lookups"
[ "${1:-}" = passwd ] && [ "${2:-}" = "$(id -u)" ] || exit 2
uid=$(id -u) gid=$(id -g) home=$(cat "$here/home")
mode=$(cat "$here/mode" 2>/dev/null) || mode=
case $mode in
    fails) exit 2 ;;
    malformed) printf 'not a passwd line\n' ;;
    short) printf 'stand-in:x:%s:%s:%s:/bin/sh\n' "$uid" "$gid" "$home" ;;
    long) printf 'stand-in:x:%s:%s:Stand-in:%s:/bin/sh:extra\n' "$uid" "$gid" "$home" ;;
    empty-home) printf 'stand-in:x:%s:%s:Stand-in::/bin/sh\n' "$uid" "$gid" ;;
    relative-home) printf 'stand-in:x:%s:%s:Stand-in:relative/home:/bin/sh\n' "$uid" "$gid" ;;
    other-uid) printf 'stand-in:x:%s:%s:Stand-in:%s:/bin/sh\n' "$((uid + 1))" "$gid" "$home" ;;
    two-lines) printf 'stand-in:x:%s:%s:Stand-in:%s:/bin/sh\n' "$uid" "$gid" "$home" "$uid" "$gid" "$home" ;;
    *) printf 'stand-in:x:%s:%s:Stand-in:%s:/bin/sh\n' "$uid" "$gid" "$home" ;;
esac
GETENT
chmod 755 "$account_bin/getent"
run_as_account() {
    confined "$home" "$@"
    env -u XDG_DATA_HOME PATH="$account_bin:$PATH" HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" "$@" \
        >"$root/said" 2>&1
    status=$?
    cat "$root/said" >>"$root/log"
    return $status
}
new_home account-elsewhere
account_home="$root/account-home"
mkdir -p "$account_home/.local/bin"
printf 'not ours\n' >"$account_home/.local/bin/other-tool"
ln -s "$account_home" "$root/account-home-link"
case $account_home in
    *:*) printf '[SKIP] the password database cases: %s has a colon in it, which a passwd line cannot hold\n' "$account_home" ;;
    *)
        for recorded in "$account_home" "$account_home/"; do
            printf '%s\n' "$recorded" >"$account_bin/home"
            for wide in "$account_home" "$account_home/" "$root/account-home-link"; do
                check "PREFIX $wide, the account's home ($recorded in the password database), is refused by install and uninstall with HOME elsewhere" \
                    'home_refused run_as_account "$wide" "$account_home"'
            done
        done
        check "the installer looked the account's home up as getent passwd UID" \
            'grep -qx "passwd $(id -u)" "$account_bin/lookups"'
        # What the password database says adds to HOME's refusal, and takes
        # nothing from it: with the stand-in on PATH, and with it reporting
        # no account at all, the home HOME names is still refused.
        check "with the stand-in getent on PATH, the home HOME names is still refused" \
            'home_refused run_as_account "$home" "$home"'
        printf 'fails\n' >"$account_bin/mode"
        check "and with it finding no account, too" 'home_refused run_as_account "$home" "$home"'
        # A lookup that gives no one entry for this account, with an
        # absolute home, fails closed: the account's home — here the
        # stand-in's, as PREFIX — could be any directory, so install and
        # uninstall each refuse whatever PREFIX is, and say why.
        unknown="the account's home directory could not be read from the password database"
        for mode in fails malformed short long empty-home relative-home other-uid two-lines; do
            printf '%s\n' "$mode" >"$account_bin/mode"
            check "a password database lookup with no usable entry ($mode) stops install and uninstall into PREFIX $account_home, the account's home" \
                'home_refused run_as_account "$account_home" "$account_home" "$unknown"'
        done
        printf 'fails\n' >"$account_bin/mode"
        new_home account-unknown
        check "and stops them into any other PREFIX too" \
            'home_refused run_as_account "$prefix" "$home" "$unknown"'
        : >"$account_bin/mode"
        # With no `getent` on PATH at all: every other command, as the
        # system has it.
        no_getent="$root/no-getent-bin"
        mkdir -p "$no_getent"
        for tool in /usr/bin/* /bin/*; do
            [ "${tool##*/}" = getent ] || [ -e "$no_getent/${tool##*/}" ] || ln -s "$tool" "$no_getent/${tool##*/}"
        done
        run_without_getent() {
            confined "$home" "$@"
            env -u XDG_DATA_HOME PATH="$no_getent" HOME="$home" TERMINAL_STAND_IN_RUNS="$runs" "$script" "$@" \
                >"$root/said" 2>&1
            status=$?
            cat "$root/said" >>"$root/log"
            return $status
        }
        check "with no getent on PATH, install and uninstall into PREFIX $account_home, the account's home, are refused" \
            'home_refused run_without_getent "$account_home" "$account_home" "$unknown"'
        # Without the stand-in that directory is no one's home, and installs
        # and uninstalls as any PREFIX: the refusals above are the password
        # database's, as the installer read it, and nothing else's.
        before=$(listing "$account_home")
        if run install "$account_home" "$build"; then installed=yes; else installed=no; fi
        check "without the stand-in, the same directory installs as any PREFIX" \
            '[ $installed = yes ] && [ -x "$account_home/lib/terminal/terminal-linux" ]'
        run uninstall "$account_home" || true
        check "and uninstalls, leaving it as it was" '[ "$(listing "$account_home")" = "$before" ]' ;;
esac
# And without the stand-in, the lookup install-linux.sh makes finds this
# account's real home on this system: the guard the cases above prove is the
# one a real install has. Only read here, never handed to the installer.
check "getent passwd UID, as the installer runs it, finds this account's home" \
    '[ -n "$real_account_home" ] && [ -d "$real_account_home" ]'

# --- the desktop entry --------------------------------------------------------

# A file at the desktop entry's path that is not the app's: found by the
# build's app before anything is written, so the install stops with nothing
# written at all.
new_home foreign-entry
mkdir -p "$prefix/share/applications"
printf '[Desktop Entry]\nName=Another\n' >"$prefix/share/applications/com.github.tigercosmos.terminal.desktop"
before=$(listing "$home")
if run_saying install "$prefix" "$build"; then refused=no; else refused=yes; fi
check "a desktop entry that is not the app's stops the install before anything is written" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ] && grep -q "refusing to overwrite" "$root/said"'

# The installed app, replaced by another program since: uninstall does not
# run it, and removes the rest by the manifest, leaving the replacement.
new_home replaced-app
before=$(listing "$home")
run install "$prefix" "$build"
printf '#!/bin/sh\n: >"%s"\n' "$root/replacement-ran" >"$root/replacement"
chmod 755 "$root/replacement"
mv "$root/replacement" "$prefix/lib/terminal/terminal-linux"
: >"$runs"
run uninstall "$prefix" || true
check "uninstall does not run an app that is not the one it installed" \
    '[ ! -e "$root/replacement-ran" ] && [ ! -s "$runs" ]'
check "and removes the rest by the manifest, leaving the replacement" \
    '[ -x "$prefix/lib/terminal/terminal-linux" ] && [ ! -e "$prefix/share/applications/com.github.tigercosmos.terminal.desktop" ] \
        && [ ! -e "$manifest" ] && [ ! -e "$share/Localizable.xcstrings" ]'

# A manifest that does not list the desktop entry — edited, or stale, with
# the entry put there by a `--install-desktop-entry` of the user's own: the
# app, which would remove its own entry whoever installed it, is not run,
# and the entry stays.
new_home unlisted-entry
run install "$prefix" "$build"
grep -v -e "/applications/" -e "/icons/" "$manifest" >"$root/unlisted-manifest"
cat "$root/unlisted-manifest" >"$manifest"
: >"$runs"
run uninstall "$prefix" || true
check "uninstall does not run the app for a desktop entry its manifest does not list" \
    '[ ! -s "$runs" ] && [ -f "$prefix/share/applications/com.github.tigercosmos.terminal.desktop" ] \
        && [ -f "$prefix/share/icons/hicolor/16x16/apps/com.github.tigercosmos.terminal.png" ] && [ ! -e "$manifest" ]'

# --- a manifest that lists what install never wrote --------------------------

new_home tampered
run install "$prefix" "$build"
printf 'keep\n' >"$prefix/keep-me"
printf 'keep\n' >"$home/outside"
mkdir -p "$root/elsewhere/directory" "$root/elsewhere/empty" "$share/Skills/full" "$prefix/empty" "$share/browser"
printf 'keep\n' >"$root/elsewhere/victim"
printf 'keep\n' >"$share/Skills/full/inside"
printf 'cookies\n' >"$share/browser/cookies.sqlite"
printf 'unlisted\n' >"$share/Fonts/unlisted.ttf"
printf 'legacy\n' >"$share/Fonts/legacy.ttf"
ln -s "$root/elsewhere" "$share/Fonts/linked"
ln -s "$root/elsewhere" "$prefix/lib/terminal/linked"
ln -s "$root/elsewhere/victim" "$share/Skills/victim-link"
{
    # Each with the right checksum: only the path rules may stop them.
    printf 'f %s %s\n' "$(sha "$prefix/keep-me")" "$prefix/keep-me"
    printf 'f %s %s\n' "$(sha "$home/outside")" "$prefix/../outside"
    printf 'f %s %s\n' "$(sha "$root/elsewhere/victim")" "$share/Fonts/linked/victim"
    printf 'f %s %s\n' "$(sha "$root/elsewhere/victim")" "$share/Skills/victim-link"
    printf 'f %s %s\n' "$(sha "$share/browser/cookies.sqlite")" "$share/browser/cookies.sqlite"
    printf 'f %s %s\n' "$(sha "$share/Skills/full/inside")" "$share/Skills/full"
    printf 'f %s %s\n' "0000000000000000000000000000000000000000000000000000000000000000" "$share/Fonts/unlisted.ttf"
    printf 'f %s\n' "$share/Fonts/legacy.ttf"
    printf 'l %s %s\n' "../lib/terminal/terminal-cli" "$share/Skills/full/inside"
    printf 't %s\n' "$prefix/keep-me"
    # Named as install's temporary files are, holding what install never
    # wrote: listed the older way, with no checksum, and with the checksum
    # of the empty file install's start as.
    printf 't %s\n' "$share/Skills/.terminal-install.12345678"
    printf 't %s %s\n' "$(sha /dev/null)" "$share/Fonts/.terminal-install.abcdefgh"
    printf 'f %s %s\n' "$(sha "$home/outside")" "$prefix/share/applications/someone-else.desktop"
    printf 'd %s\n' "$prefix/lib/terminal/linked/empty"
    printf 'd %s\n' "$root/elsewhere/empty"
    printf 'd %s\n' "$prefix/empty"
} >>"$manifest"
printf 'keep\n' >"$prefix/share/applications/someone-else.desktop"
printf 'mine\n' >"$share/Skills/.terminal-install.12345678"
printf 'mine\n' >"$share/Fonts/.terminal-install.abcdefgh"
run uninstall "$prefix"
check "a file named like a temporary file, holding what install never wrote, stays" \
    '[ -f "$share/Skills/.terminal-install.12345678" ] && [ -f "$share/Fonts/.terminal-install.abcdefgh" ]'
check "a file in PREFIX that install never writes stays" '[ -f "$prefix/keep-me" ]'
check "a path out of PREFIX through .. stays" '[ -f "$home/outside" ]'
check "a path through a symlinked directory stays" '[ -f "$root/elsewhere/victim" ] && [ -L "$share/Fonts/linked" ]'
check "a symlink listed as a file stays, and so does its target" '[ -L "$share/Skills/victim-link" ]'
check "the app's own data in share/terminal stays, checksum and all" '[ -f "$share/browser/cookies.sqlite" ]'
check "a directory listed as a file stays, with what is in it" '[ -f "$share/Skills/full/inside" ]'
check "a file whose checksum is not what install wrote stays" '[ -f "$share/Fonts/unlisted.ttf" ]'
check "an entry with no checksum, from an older install, stays" '[ -f "$share/Fonts/legacy.ttf" ]'
check "another desktop entry stays" '[ -f "$prefix/share/applications/someone-else.desktop" ]'
check "an empty directory through a symlink stays" '[ -d "$root/elsewhere/empty" ]'
check "an empty directory install never makes stays" '[ -d "$prefix/empty" ]'
check "while install's own files go" \
    '[ ! -e "$prefix/lib/terminal/terminal-linux" ] && [ ! -e "$prefix/bin/terminal" ] && [ ! -e "$manifest" ] \
        && [ ! -e "$share/Fonts/JetBrainsMono-Regular.ttf" ]'

# --- `make install` and `make uninstall` take PREFIX as data -------------------

# The root Makefile, copied with a stand-in for the script that only writes
# down the PREFIX it was given, and a stand-in for the release build. A
# PREFIX with every kind of shell syntax in it must arrive as it was typed.
makedir="$root/make"
mkdir -p "$makedir/scripts" "$makedir/TerminalLinux/Sources/AlacrittyHost" "$makedir/TerminalLinux/.build"
cp "$repository/Makefile" "$makedir/Makefile"
cat >"$makedir/scripts/install-linux.sh" <<'STUB'
#!/bin/sh
printf '%s\n' "$2" >>"$(dirname "$0")/prefixes"
STUB
chmod 755 "$makedir/scripts/install-linux.sh"
odd_prefix="$root/odd \`touch $root/owned-by-backtick\` \$(touch $root/owned-by-dollar) \" ' end"
confined "$home" "$odd_prefix"
for target in install uninstall; do
    (cd "$makedir" && HOME="$home" make -s -o bridge-linux "$target" PREFIX="$odd_prefix" LINUX_RELEASE=true \
        >>"$root/log" 2>&1) || true
done
check "make install and uninstall hand PREFIX over as it was typed, running none of it" \
    '[ ! -e "$root/owned-by-backtick" ] && [ ! -e "$root/owned-by-dollar" ] \
        && [ "$(cat "$makedir/scripts/prefixes")" = "$(printf "%s\n%s" "$odd_prefix" "$odd_prefix")" ]'

# The bridge's relink stamp moves only once the source it touches has its new
# time — here that source's directory is missing, so the touch fails — and
# the build stops there rather than run against the old archive.
relinkdir="$root/make-relink"
mkdir -p "$relinkdir/Vendor/alacritty-bridge/target/release"
cp "$repository/Makefile" "$relinkdir/Makefile"
: >"$relinkdir/Vendor/alacritty-bridge/target/release/libterminal_alacritty.a"
if (cd "$relinkdir" && HOME="$home" make -s -o bridge-linux build-release LINUX_RELEASE=true >>"$root/log" 2>&1); then
    relinked=yes
else
    relinked=no
fi
check "a relink whose touch fails stops the build, and leaves the bridge stamp where it was" \
    '[ $relinked = no ] && [ ! -e "$relinkdir/TerminalLinux/.build/bridge-archive.stamp" ]'

# `make test-linux` runs every step whatever an earlier one did: with a Rust
# toolchain whose build fails, the bridge is one step that failed, and the
# installer test still runs. Stand-ins for the tools and the scripts.
stepsdir="$root/make-steps"
mkdir -p "$stepsdir/scripts" "$stepsdir/tools" "$stepsdir/TerminalLinux/Sources/AlacrittyHost"
cp "$repository/Makefile" "$stepsdir/Makefile"
printf '#!/bin/sh\n: >"$(dirname "$0")/install-test-ran"\n' >"$stepsdir/scripts/test-install-linux.sh"
printf '#!/bin/sh\nexit 0\n' >"$stepsdir/scripts/test-linux-display.sh"
printf '#!/bin/sh\n[ "$1" = --version ] && echo "cargo 99.0.0"\n[ "$1" = --version ]\n' >"$stepsdir/tools/cargo"
printf '#!/bin/sh\n[ "$1" = --version ] && echo "Swift version 99.0 (stand-in)"\nexit 0\n' >"$stepsdir/tools/swift"
printf '#!/bin/sh\nexit 0\n' >"$stepsdir/tools/pkg-config"
chmod 755 "$stepsdir/tools/cargo" "$stepsdir/tools/swift" "$stepsdir/tools/pkg-config"
if (cd "$stepsdir" && HOME="$home" PATH="$stepsdir/tools:$PATH" make -s test-linux >"$root/steps-log" 2>&1); then
    steps=passed
else
    steps=failed
fi
cat "$root/steps-log" >>"$root/log"
check "make test-linux runs the installer test though the bridge does not build, and fails naming the bridge" \
    '[ -e "$stepsdir/scripts/install-test-ran" ] && [ $steps = failed ] && grep -q "test-linux: failed: bridge-linux\$" "$root/steps-log"'

# And the real script, with that PREFIX: installed on that literal path, and
# uninstalled from it.
new_home odd-prefix
odd_prefix="$home/odd \`touch $root/owned-by-backtick\` \$(touch $root/owned-by-dollar) \" ' end"
before=$(listing "$home")
# Its `/`s make it a path several directories deep, which install does not
# make: none would be in the manifest, so uninstall would leave them.
if run install "$odd_prefix" "$build"; then refused=no; else refused=yes; fi
check "a PREFIX whose parent is not there is refused, and nothing is made" \
    '[ $refused = yes ] && [ "$(listing "$home")" = "$before" ]'
mkdir -p "${odd_prefix%/*}"
before=$(listing "$home")
run install "$odd_prefix" "$build"
check "a PREFIX with shell syntax in it is installed into literally" \
    '[ -f "$odd_prefix/share/terminal/Localizable.xcstrings" ] && [ -L "$odd_prefix/bin/terminal" ] \
        && [ ! -e "$root/owned-by-backtick" ] && [ ! -e "$root/owned-by-dollar" ]'
run uninstall "$odd_prefix"
check "and uninstalled from it, leaving the home as it was" '[ "$(listing "$home")" = "$before" ]'

finished=yes
printf '%s\n' "log: $root/log"
[ $failures -eq 0 ] || { printf '%s of %s check(s) failed\n' "$failures" "$checks"; exit 1; }
printf 'install-linux.sh: all %s checks passed\n' "$checks"
