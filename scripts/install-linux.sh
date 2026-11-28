#!/bin/sh
# `make install` and `make uninstall` on Linux: the app for one user, under
# PREFIX (~/.local by default), with no root and no package manager.
#
#   install-linux.sh install PREFIX BIN_DIR   BIN_DIR is the release build's
#   install-linux.sh uninstall PREFIX
#   install-linux.sh list PREFIX BIN_DIR      what install would copy, and
#                                             writes nothing
#
# `list` prints one tab-separated line per file — `file MODE SOURCE
# DESTINATION` — and one for the symlink — `link TARGET DESTINATION` — from
# the same `put_everything` install copies by, so that the Debian package
# (scripts/build-deb.sh, PREFIX /usr) holds what an install holds without a
# second list of it. It takes no lock and reads no manifest: nothing below
# PREFIX is looked at, let alone changed.
#
# What goes where is what `AppResources` looks for (see its header):
#
#   PREFIX/lib/terminal/terminal-linux       the app
#   PREFIX/lib/terminal/terminal-cli         the `terminal` command, beside it
#                                            as the app expects
#   PREFIX/lib/terminal/<TerminalCore's resource bundle>
#   PREFIX/bin/terminal                      a symlink to terminal-cli
#   PREFIX/share/terminal/                   both String Catalogs, Fonts/,
#                                            AppIcon/, MaterialFileIcons/,
#                                            AgentIntegrations/, Skills/
#
# and then the desktop entry and its icons, which the installed app writes
# itself (`--install-desktop-entry`), into the user's data directory.
#
# Install and uninstall never touch a file they do not own:
#
# - Everything is written through real directories only. Each directory
#   below PREFIX is entered one component at a time from PREFIX's real path,
#   refusing a symlink, and the file is then written relative to that working
#   directory, so a symlink swapped in above it afterwards leads nowhere. The
#   app writes the desktop entry the same way below the data directory.
# - A file is written to a temporary file `mktemp` creates exclusively in
#   that directory, through one descriptor opened on it and checked to be
#   it, and then that descriptor's file is hard-linked to its name, which
#   fails when anything at all is there: no symlink at a destination is ever
#   followed and nothing is ever overwritten. A destination that is there
#   and is not the previous install's, unchanged — the desktop entry's and
#   the icons' included, which the build's app checks (`--dry-run`) — stops
#   the install before anything is written.
# - Every file, symlink, temporary file and directory is listed in
#   PREFIX/share/terminal/install-manifest before it is made, each file with
#   the SHA-256 of what was written, so an install cut short is still
#   uninstalled entry by entry. The manifest is written through the one
#   descriptor it was created on, however its directories change.
# - Uninstalling removes a manifest entry only when it is a path this
#   script's inventory could have written (`is_in_inventory`), reached through
#   no symlink, and still holding exactly what was written. Directories go
#   only when empty. Anything else is left, and said so. The installed app is
#   run to remove its desktop entry only when it is the app this install
#   wrote — by its checksum — and the manifest lists the entry's files.
# - One run at a time on a PREFIX (`take_lock`).
#
# One file is changed outside the inventory, as every package that installs
# a desktop entry changes it: `applications/mimeinfo.cache` in the data
# directory, the index of every entry's MIME types that
# `update-desktop-database` regenerates from all the entries there when the
# app installs or removes its own. It is that tool's, shared with every other
# entry, so uninstall leaves it — without Terminal in it — and with it the
# `applications/` directory it is in.
#
# What is left open, because a shell has no way around it: the moments
# between a check of a name in a directory install has entered and the next
# use of that name — a temporary file's creation and its descriptor's
# opening (checked after), its unlinking, the manifest's own temporary name —
# in which a process that can write in the user's own directories could swap
# something in. A run killed between `mktemp` and its manifest line leaves
# one empty temporary file that no manifest lists.
#
# Nothing here deletes recursively, forcibly or by pattern: one file at a
# time with `unlink`, one empty directory at a time with `rmdir`.

set -eu

fail() {
    printf 'install-linux: %s\n' "$*" >&2
    exit 1
}

# The repository: this script's parent directory.
repository=$(cd "$(dirname "$0")/.." && pwd -P)

command=${1:-}
prefix=${2:-}
[ -n "$prefix" ] || fail "usage: install-linux.sh install PREFIX BIN_DIR | uninstall PREFIX | list PREFIX BIN_DIR"
case $prefix in
    /*) ;;
    *) fail "PREFIX must be an absolute path: $prefix" ;;
esac
case $prefix in
    *'
'*) fail "PREFIX must not contain a newline" ;;
esac
# No trailing slash, so that "$prefix/" is one.
while [ "${prefix%/}" != "$prefix" ] && [ "$prefix" != / ]; do prefix=${prefix%/}; done
case $prefix in
    *'/../'* | *'/./'* | *'/..' | *'/.' | *'//'*) fail "PREFIX must not have . or .. in it: $prefix" ;;
esac

# The real path of the directory PATH, or PATH as it is when it is none.
real_path() {
    (cd -P -- "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"
}

# Not the whole file system, and not the home directory itself — neither the
# one HOME names nor the account's own in the password database, which a
# HOME pointed elsewhere would otherwise hide: everything install writes is
# below PREFIX, and an uninstall must never be able to reach all of either.
real_prefix=$(real_path "$prefix")
[ "$prefix" != / ] && [ "$real_prefix" != / ] || fail "PREFIX must be a directory of its own, not $prefix"
refuse_home() {
    refused=$1
    while [ "${refused%/}" != "$refused" ]; do refused=${refused%/}; done
    [ -n "$refused" ] || return 0
    if [ "$prefix" = "$refused" ] || [ "$real_prefix" = "$(real_path "$refused")" ]; then
        fail "PREFIX must be a directory of its own, not $prefix: it is the home directory"
    fi
}
refuse_home "${HOME:-}"
# The account's home fails closed: when the password database gives no one
# entry for this account — no `getent`, a lookup that fails, a line that is
# not `name:password:UID:GID:GECOS:HOME:SHELL` for this UID with an absolute
# HOME — nothing is installed or uninstalled, since PREFIX could then be the
# very home this guard is for and nothing would say so.
uid=$(id -u 2>/dev/null) || uid=
account=
[ -z "$uid" ] || account=$(getent passwd "$uid" 2>/dev/null) || account=
colons=$(printf '%s' "$account" | tr -cd :)
account_uid=${account#*:*:}
account_uid=${account_uid%%:*}
account_home=${account#*:*:*:*:*:}
account_home=${account_home%%:*}
case $account in
    *'
'*) account_home= ;;
esac
if [ -z "$uid" ] || [ "${#colons}" -ne 6 ] || [ "$account_uid" != "$uid" ]; then account_home=; fi
case $account_home in
    /*) ;;
    *) fail "the account's home directory could not be read from the password database (getent passwd ${uid:-UID}), so PREFIX cannot be checked against it; nothing was installed or uninstalled" ;;
esac
refuse_home "$account_home"

lib="$prefix/lib/terminal"
share="$prefix/share/terminal"
manifest="$share/install-manifest"

# The data directory the desktop entry goes in, as the app reads it.
data_home=${XDG_DATA_HOME:-}
case $data_home in
    /*) ;;
    *) data_home="$HOME/.local/share" ;;
esac

application_id=com.github.tigercosmos.terminal
icon_sizes="16 32 128 256 512"
core_bundles="TerminalCore_TerminalCore.bundle TerminalCore_TerminalCore.resources"
# What `PREFIX/bin/terminal` points at; the only symlink install makes.
link_target=../lib/terminal/terminal-cli
temporary_prefix=.terminal-install.
# The SHA-256 of nothing: a temporary file as `mktemp` makes it.
empty_checksum=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

newline='
'
tab=$(printf '\t')

# --- paths -------------------------------------------------------------------

# Whether PATH has no `.`, `..`, empty component or newline in it.
is_plain_path() {
    case $1 in
        /*) ;;
        *) return 1 ;;
    esac
    case $1 in
        *'/../'* | *'/./'* | *'/..' | *'/.' | *'//'* | *"$newline"*) return 1 ;;
    esac
    return 0
}

# Moves this shell into DIRECTORY, which is BASE or below it, one component
# at a time from REAL_BASE (BASE's real path): each must be a real directory,
# not a symlink, and must be where its path says once entered. With `make`
# as the fourth argument a missing component is recorded and then made.
# Returns non-zero, having said nothing, when it cannot. Run it in a subshell
# unless the caller means to stay there.
enter() {
    enter_base=$2 enter_here=$3 enter_make=${4:-}
    cd -P -- "$enter_here" 2>/dev/null || return 1
    [ "$(pwd -P)" = "$enter_here" ] || return 1
    case $1 in
        "$enter_base") return 0 ;;
        "$enter_base"/*) enter_rest=${1#"$enter_base"/} ;;
        *) return 1 ;;
    esac
    enter_path=$enter_base
    while [ -n "$enter_rest" ]; do
        component=${enter_rest%%/*}
        case $enter_rest in
            */*) enter_rest=${enter_rest#*/} ;;
            *) enter_rest= ;;
        esac
        enter_path=$enter_path/$component enter_here=$enter_here/$component
        [ ! -L "./$component" ] || return 1
        if [ ! -e "./$component" ] && [ "$enter_make" = make ]; then
            record d "$enter_path"
            mkdir -- "./$component" 2>/dev/null || return 1
        fi
        [ -d "./$component" ] && [ ! -L "./$component" ] || return 1
        cd -P -- "./$component" 2>/dev/null || return 1
        [ "$(pwd -P)" = "$enter_here" ] || return 1
    done
    return 0
}

# The SHA-256 of the file at PATH, read through no symlink: the caller has
# checked it is a regular file, or PATH is a descriptor's `/dev/fd/N`.
checksum() {
    sum=$(sha256sum <"$1") || return 1
    printf '%s' "${sum%% *}"
}

is_checksum() {
    case $1 in
        *[!0-9a-f]*) return 1 ;;
    esac
    [ ${#1} -eq 64 ]
}

# Whether descriptor FD is open on the regular file at PATH, which is no
# symlink: the file a temporary name was made for, not one swapped in at it
# before it was opened.
is_open_on() {
    [ -f "$2" ] && [ ! -L "$2" ] || return 1
    [ "$(stat -L -c %d:%i "/dev/fd/$1")" = "$(stat -c %d:%i -- "$2")" ]
}

# --- one run at a time -------------------------------------------------------
#
# Two runs on one PREFIX — two installs, or an install and an uninstall —
# would each act on what the other is changing: one removing, by the
# manifest it read first, files the other has just written. So each run
# holds a lock from before it reads the manifest to its end, on PREFIX's
# parent directory, which is there whenever there is anything to install
# into or uninstall from, as PREFIX itself may not yet be: `flock` on the
# directory itself, which makes nothing and is released when the run ends,
# however it ends. Without `flock`, a directory beside PREFIX that only one
# run can make (`mkdir`), holding an empty one named after its process ID,
# both removed with `rmdir` as the run ends. A run that finds the lock taken
# does nothing, and says by which process when it can. One a killed run left
# is never removed here — nothing can tell it for certain from a run that
# is starting — but said to be, with its process ID, for the user to remove.

lock_directory=

release_lock() {
    [ -n "$lock_directory" ] || return 0
    rmdir -- "$lock_directory/$$" "$lock_directory" 2>/dev/null \
        || printf 'install-linux: could not remove the lock %s; remove it with rmdir once no install is running\n' \
            "$lock_directory" >&2
    lock_directory=
}

take_lock() {
    lock_parent=${prefix%/*}
    real_lock_parent=$(cd -P -- "${lock_parent:-/}" 2>/dev/null && pwd -P) || return 0
    if command -v flock >/dev/null 2>&1; then
        exec 7<"$real_lock_parent" || fail "could not open $real_lock_parent to lock $prefix"
        flock -n 7 || fail "another make install or make uninstall is running on $prefix; nothing was done"
        return 0
    fi
    candidate="$real_lock_parent/.${prefix##*/}.terminal-install.lock"
    if mkdir -- "$candidate" 2>/dev/null; then
        lock_directory=$candidate
        trap release_lock EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        mkdir -- "$candidate/$$" || fail "could not lock $prefix in $candidate"
        return 0
    fi
    holder=
    for entry in "$candidate"/*; do
        [ -d "$entry" ] && [ ! -L "$entry" ] && holder=${entry##*/}
    done
    case $holder in
        '' | *[!0-9]*)
            fail "another make install or make uninstall is starting on $prefix, or was stopped as it started:" \
                "$candidate is there. Nothing was done; if none is running, remove it with rmdir" ;;
    esac
    [ ! -d "/proc/$holder" ] \
        || fail "another make install or make uninstall (process $holder) is running on $prefix; nothing was done"
    fail "a make install or make uninstall that was stopped (process $holder, no longer running) left its lock" \
        "$candidate. Nothing was done; remove the lock with: rmdir '$candidate/$holder' '$candidate'"
}

# --- the manifest ------------------------------------------------------------
#
# One line per entry, made before what it names:
#
#   d PATH          a directory, outermost first
#   t SHA256 PATH   a temporary file, and the checksum of what it holds: the
#                   empty file's as it is made, and again once written
#   f SHA256 PATH   a file, and the checksum of what was written
#   l TARGET PATH   the symlink, and what it points at
#   h PATH          the data directory the desktop entry went into, the only
#                   place outside PREFIX a path may be
#
# Written through a descriptor opened once, on the file the manifest is, so
# every line lands in that file however its directories change.

pending=
manifest_open=

record() {
    line=$1
    shift
    for field in "$@"; do line="$line $field"; done
    if [ -n "$manifest_open" ]; then
        printf '%s\n' "$line" >&9
    else
        pending="$pending$line$newline"
    fi
}

# --- what install writes -----------------------------------------------------

# Whether PATH is one this script's install writes: the fixed names and the
# directories whose every file is install's. The app's own data — with the
# default PREFIX, `share/terminal` is also `$XDG_DATA_HOME/terminal`, where
# the browser keeps its cookies — is in none of them.
is_in_inventory() {
    case $1 in
        "$manifest" | "$share/Localizable.xcstrings" | "$share/LocalizableLinux.xcstrings" \
            | "$lib/terminal-linux" | "$lib/terminal-cli" | "$prefix/bin/terminal") return 0 ;;
        "$share/Fonts/"?* | "$share/MaterialFileIcons/"?* | "$share/AgentIntegrations/"?* | "$share/Skills/"?*) return 0 ;;
    esac
    for bundle in $core_bundles; do
        case $1 in
            "$lib/$bundle/"?*) return 0 ;;
        esac
    done
    for size in $icon_sizes; do
        [ "$1" = "$share/AppIcon/icon_${size}x${size}.png" ] && return 0
    done
    is_desktop_file "$1"
}

# Whether PATH is a directory install makes: PREFIX and the directories
# leading to the inventory, the inventory's own, and the desktop entry's.
is_inventory_directory() {
    case $1 in
        "$prefix" | "$prefix/bin" | "$prefix/lib" | "$prefix/share" | "$lib" | "$share" | "$share/AppIcon" \
            | "$share/Fonts" | "$share/Fonts/"* | "$share/MaterialFileIcons" | "$share/MaterialFileIcons/"* \
            | "$share/AgentIntegrations" | "$share/AgentIntegrations/"* | "$share/Skills" | "$share/Skills/"*) return 0 ;;
    esac
    for bundle in $core_bundles; do
        case $1 in
            "$lib/$bundle" | "$lib/$bundle/"*) return 0 ;;
        esac
    done
    is_desktop_directory "$1"
}

# Whether PATH is one of install's temporary files: its own prefix and
# eight random characters, in a directory install writes into.
is_temporary() {
    name=${1##*/}
    case $name in
        "$temporary_prefix"????????) ;;
        *) return 1 ;;
    esac
    parent=${1%/*}
    [ "$parent" != "$prefix" ] && [ "$parent" != "$prefix/lib" ] && [ "$parent" != "$prefix/share" ] \
        && is_inventory_directory "$parent" && ! is_desktop_directory "$parent"
}

# The files of the desktop entry, as `DesktopEntry` names them.
desktop_files() {
    printf '%s\n' "$recorded_data_home/applications/$application_id.desktop"
    for size in $icon_sizes; do
        printf '%s\n' "$recorded_data_home/icons/hicolor/${size}x${size}/apps/$application_id.png"
    done
}

is_desktop_file() {
    [ -n "$recorded_data_home" ] || return 1
    [ "$1" = "$recorded_data_home/applications/$application_id.desktop" ] && return 0
    for size in $icon_sizes; do
        [ "$1" = "$recorded_data_home/icons/hicolor/${size}x${size}/apps/$application_id.png" ] && return 0
    done
    return 1
}

# The directories the desktop entry may have needed made.
is_desktop_directory() {
    [ -n "$recorded_data_home" ] || return 1
    case $1 in
        "$recorded_data_home" | "$recorded_data_home/applications" | "$recorded_data_home/icons" \
            | "$recorded_data_home/icons/hicolor") return 0 ;;
    esac
    for size in $icon_sizes; do
        case $1 in
            "$recorded_data_home/icons/hicolor/${size}x${size}" \
                | "$recorded_data_home/icons/hicolor/${size}x${size}/apps") return 0 ;;
        esac
    done
    return 1
}

# The base an inventory PATH is below, and that base's real path, for
# `enter`: PREFIX, or the recorded data directory for the desktop entry.
base_of() {
    if is_desktop_file "$1" || is_desktop_directory "$1"; then
        base=$recorded_data_home real_base=$real_data_home
    else
        base=$prefix real_base=$real_prefix
    fi
}

# Prints the checksum of the file at PATH, an inventory path, reached through
# real directories only; non-zero when it is not a regular file there.
installed_checksum() {
    base_of "$1"
    (
        enter "${1%/*}" "$base" "$real_base" || exit 1
        name=${1##*/}
        [ -f "./$name" ] && [ ! -L "./$name" ] || exit 1
        checksum "./$name"
    )
}

# The checksum the manifest's lines in `entries` last recorded for the file
# PATH; non-zero when they record none.
recorded_checksum() {
    recorded=
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            'f '*)
                value=${line#f }
                [ "${value#* }" = "$1" ] && is_checksum "${value%% *}" && recorded=${value%% *} ;;
        esac
    done <<EOF
$entries
EOF
    [ -n "$recorded" ] && printf '%s' "$recorded"
}

# Runs the installed app with ARGUMENTS, if it is the one install wrote:
# opened once, that open file checked against CHECKSUM, and then that file
# run — through its descriptor, so another program put at its path between
# the check and the run is not what runs. Status 3, having run nothing, when
# it is not there through real directories or is not that file.
run_installed_app() {
    want=$1
    shift
    (
        enter "$lib" "$prefix" "$real_prefix" || exit 3
        [ -f ./terminal-linux ] && [ ! -L ./terminal-linux ] || exit 3
        exec 8<./terminal-linux || exit 3
        is_open_on 8 ./terminal-linux && [ -x /dev/fd/8 ] || exit 3
        [ "$(checksum /dev/fd/8)" = "$want" ] || exit 3
        XDG_DATA_HOME=$recorded_data_home exec /dev/fd/8 "$@"
    )
}

# --- uninstall ---------------------------------------------------------------

# Whether the manifest entry KIND VALUE PATH names something that is still
# exactly what install made there, so that removing it loses nothing; run in
# PATH's directory (`enter`), which it checks it is in.
is_unchanged_here() {
    name=${3##*/}
    case $1 in
        f | t) [ -f "./$name" ] && [ ! -L "./$name" ] && [ "$(checksum "./$name")" = "$2" ] ;;
        l) [ "$3" = "$prefix/bin/terminal" ] && [ "$2" = "$link_target" ] && [ -L "./$name" ] \
            && [ "$(readlink -- "./$name")" = "$link_target" ] ;;
        *) return 1 ;;
    esac
}

# Whether the entry may go: a plain path install writes, by its kind.
is_ours_to_remove() {
    is_plain_path "$3" || return 1
    case $1 in
        f) is_checksum "$2" && is_in_inventory "$3" ;;
        l) [ "$3" = "$prefix/bin/terminal" ] ;;
        t) is_checksum "$2" && is_temporary "$3" ;;
        *) return 1 ;;
    esac
}

# Removes the entry KIND VALUE PATH if it is ours and unchanged; says why not
# otherwise. Missing is not an error: an install cut short, or removed by the
# app's own `--uninstall-desktop-entry`.
remove_entry() {
    if ! is_ours_to_remove "$@"; then
        printf 'install-linux: left %s: not a file install writes\n' "$3" >&2
        return 0
    fi
    base_of "$3"
    # shellcheck disable=SC2015
    outcome=$(
        enter "${3%/*}" "$base" "$real_base" || { echo moved; exit 0; }
        name=${3##*/}
        if [ ! -e "./$name" ] && [ ! -L "./$name" ]; then echo gone; exit 0; fi
        if ! is_unchanged_here "$@"; then echo changed; exit 0; fi
        unlink -- "./$name" && echo removed || echo failed
    ) || outcome=moved
    case $outcome in
        removed | gone) ;;
        changed) printf 'install-linux: left %s: it was changed after it was installed\n' "$3" >&2 ;;
        *) printf 'install-linux: left %s: not where its path says (a symlink, or moved)\n' "$3" >&2 ;;
    esac
}

# Removes the directory at PATH if install makes it and it is empty.
remove_directory() {
    is_plain_path "$1" && is_inventory_directory "$1" || {
        printf 'install-linux: left %s: not a directory install makes\n' "$1" >&2
        return 0
    }
    base_of "$1"
    [ "$1" != "$base" ] || {
        # PREFIX or the data directory itself: entered from its parent,
        # which may be anything of the user's, so only checked not a symlink.
        if [ -d "$1" ] && [ ! -L "$1" ] && ! rmdir -- "$1" 2>/dev/null; then
            printf 'Left %s: something else is in it.\n' "$1"
        fi
        return 0
    }
    outcome=$(
        enter "${1%/*}" "$base" "$real_base" || { echo moved; exit 0; }
        name=${1##*/}
        if [ ! -d "./$name" ] || [ -L "./$name" ]; then echo gone; exit 0; fi
        rmdir -- "./$name" 2>/dev/null && echo removed || echo full
    ) || outcome=moved
    case $outcome in
        full) printf 'Left %s: something else is in it.\n' "$1" ;;
        moved) printf 'install-linux: left %s: not where its path says (a symlink, or moved)\n' "$1" >&2 ;;
    esac
}

# The manifest's lines, read through real directories only; empty, and
# non-zero, when there is none to read.
read_manifest() {
    (
        enter "$share" "$prefix" "$real_prefix" || exit 1
        [ -f ./install-manifest ] && [ ! -L ./install-manifest ] || exit 1
        cat ./install-manifest
    )
}

# Reads the recorded data directory from the manifest's lines in `entries`.
read_data_home() {
    recorded_data_home=$(printf '%s\n' "$entries" | sed -n 's/^h //p' | head -n 1)
    if [ -n "$recorded_data_home" ] && ! is_plain_path "$recorded_data_home"; then
        printf 'install-linux: ignored the data directory %s: not a plain absolute path\n' "$recorded_data_home" >&2
        recorded_data_home=
    fi
    real_data_home=$(cd -P -- "${recorded_data_home:-/nonexistent}" 2>/dev/null && pwd -P || printf '%s' "$recorded_data_home")
}

# Whether every file of the desktop entry that is there is listed in the
# manifest with what is there now — so that the app, which removes an entry
# of its own whoever installed it, removes nothing this install did not
# write — and at least one is there.
desktop_files_are_listed() {
    there=
    while IFS= read -r file; do
        sum=$(installed_checksum "$file") || {
            # Not there, or not a file reached through real directories:
            # the app would refuse that, and the manifest leaves it.
            [ ! -e "$file" ] && [ ! -L "$file" ] && continue
            return 1
        }
        [ "$(recorded_checksum "$file")" = "$sum" ] || return 1
        there=yes
    done <<EOF
$(desktop_files)
EOF
    [ -n "$there" ]
}

uninstall() {
    if ! entries=$(read_manifest); then
        if [ -e "$manifest" ] || [ -L "$manifest" ]; then
            fail "$manifest is not a manifest install wrote (a symlink, or below one); nothing was uninstalled"
        fi
        printf 'Nothing to uninstall: %s is not there.\n' "$manifest"
        return 0
    fi
    read_data_home

    # The desktop entry first, by the app that wrote it: it refuses, and so
    # stops everything here, when the entry or an icon has been edited since or
    # is not its own; and it brings the MIME cache up to date once its entry
    # is gone. Only the app this install wrote, by the checksum the manifest
    # lists for it, run from the file that was checked; and only when the
    # manifest lists every file of the entry that is there, as it is now:
    # the app removes an entry of its own whoever installed it. Otherwise the
    # entry's files are removed below as any other, when listed and unchanged.
    if [ -n "$recorded_data_home" ] && desktop_files_are_listed; then
        status=0
        if app_checksum=$(recorded_checksum "$lib/terminal-linux"); then
            run_installed_app "$app_checksum" --uninstall-desktop-entry || status=$?
        else
            status=3
        fi
        case $status in
            0) ;;
            3 | 126 | 127)
                printf 'install-linux: did not run %s to remove the desktop entry: it is not there, or not the app this install wrote\n' \
                    "$lib/terminal-linux" >&2 ;;
            *) fail "the desktop entry was left in place, so nothing was uninstalled" ;;
        esac
    fi

    # Files, newest first, each by its own name; then the manifest, and the
    # directories, innermost first, only when nothing is left in them.
    # Split by hand rather than by `read`, which would fold a run of spaces
    # in a path into one.
    while IFS= read -r line; do
        kind=${line%% *} rest=${line#* }
        case $kind in
            f | l)
                value=${rest%% *} path=${rest#* }
                if [ "$kind" = f ] && ! is_checksum "$value"; then
                    printf 'install-linux: left %s: listed with no checksum, by an older install; remove it yourself if it is Terminal'"'"'s\n' "$rest" >&2
                else
                    remove_entry "$kind" "$value" "$path"
                fi ;;
            t)
                # An older install's `t PATH`, with no checksum: removed only
                # while it is empty, as it was made.
                value=${rest%% *} path=${rest#* }
                is_checksum "$value" || value=$empty_checksum path=$rest
                remove_entry t "$value" "$path" ;;
            d | h | '') ;;
            *) printf 'install-linux: ignored a manifest line it does not know: %s\n' "$line" >&2 ;;
        esac
    done <<EOF
$(printf '%s\n' "$entries" | tac)
EOF
    ( enter "$share" "$prefix" "$real_prefix" && [ -f ./install-manifest ] && [ ! -L ./install-manifest ] \
        && unlink -- ./install-manifest ) || printf 'install-linux: left %s\n' "$manifest" >&2
    while IFS= read -r line; do
        case $line in
            'd '?*) remove_directory "${line#d }" ;;
        esac
    done <<EOF
$(printf '%s\n' "$entries" | tac)
EOF
    printf 'Uninstalled Terminal from %s.\n' "$prefix"
}

# --- install -----------------------------------------------------------------

# Whether DESTINATION, which is there, is the previous install's and
# unchanged, so that uninstalling it first makes room: listed in its
# manifest with what is there now.
was_installed() {
    [ -n "$entries" ] || return 1
    is_plain_path "$1" && is_in_inventory "$1" || return 1
    base_of "$1"
    (
        enter "${1%/*}" "$base" "$real_base" || exit 1
        name=${1##*/}
        if [ -L "./$name" ]; then
            [ "$(readlink -- "./$name")" = "$link_target" ] \
                && printf '%s\n' "$entries" | grep -qxF -e "l $link_target $1"
        else
            [ -f "./$name" ] && printf '%s\n' "$entries" | grep -qxF -e "f $(checksum "./$name") $1"
        fi
    )
}

problems=
checked_directory=

# The checking pass's `put`: DESTINATION's directories must be real ones
# below PREFIX, and DESTINATION must be free, or the previous install's.
check_destination() {
    directory=${1%/*}
    if [ "$directory" != "$checked_directory" ]; then
        # Each component that is there, from PREFIX down.
        partial=$prefix
        rest=${directory#"$prefix"}
        while [ -n "$rest" ]; do
            rest=${rest#/}
            partial=$partial/${rest%%/*}
            case $rest in */*) rest=/${rest#*/} ;; *) rest= ;; esac
            if [ -L "$partial" ]; then
                problems="${problems}a symlink, where install writes only into real directories: $partial$newline"
                break
            elif [ -e "$partial" ] && [ ! -d "$partial" ]; then
                problems="${problems}in the way of a directory: $partial$newline"
                break
            fi
        done
        checked_directory=$directory
    fi
    if [ -e "$1" ] || [ -L "$1" ]; then
        was_installed "$1" || problems="${problems}already there, and not an earlier make install's: $1$newline"
    fi
}

# The writing pass's `put`: SOURCE copied to DESTINATION with MODE, in
# DESTINATION's directory entered through real directories (made as
# needed), into a temporary file `mktemp` makes there and one descriptor
# holds; recorded before each step. What is linked to DESTINATION is that
# descriptor's file, whatever the temporary name holds by then.
write_file() {
    (
        enter "${2%/*}" "$prefix" "$real_prefix" make \
            || fail "${2%/*} is not a real directory below $prefix (a symlink, or in the way); stopped"
        name=${2##*/}
        temporary=$(mktemp "./$temporary_prefix"XXXXXXXX) || fail "could not create a temporary file in ${2%/*}"
        temporary=${temporary#./}
        record t "$empty_checksum" "${2%/*}/$temporary"
        exec 4<>"./$temporary" || fail "could not open ${2%/*}/$temporary"
        is_open_on 4 "./$temporary" || fail "${2%/*}/$temporary was replaced while installing"
        cat -- "$1" >&4 || fail "could not write ${2%/*}/$temporary"
        chmod "$3" /dev/fd/4 || fail "could not set the mode of ${2%/*}/$temporary"
        sum=$(checksum /dev/fd/4) || fail "could not read ${2%/*}/$temporary back"
        record t "$sum" "${2%/*}/$temporary"
        [ "$sum" = "$(checksum "$1")" ] || fail "$1 changed while it was copied"
        record f "$sum" "$2"
        ln -L -T -- /dev/fd/4 "./$name" 2>/dev/null \
            || fail "$2 appeared while installing; nothing was put over it"
        is_open_on 4 "./$temporary" && unlink -- "./$temporary" \
            || fail "could not remove ${2%/*}/$temporary: it is not the temporary file install made"
    ) || exit 1
}

# The listing pass's `put`: the line `list` prints for SOURCE, DESTINATION
# and MODE. A tab or a newline in either would split the line where a
# reader would not expect it, so such a path stops the listing instead.
list_file() {
    case $1$2 in
        *"$tab"* | *"$newline"*) fail "cannot list a path with a tab or a newline in it: $1" ;;
    esac
    printf 'file\t%s\t%s\t%s\n' "$3" "$1" "$2"
}

put() {
    if [ -n "$listing" ]; then
        list_file "$@"
    elif [ -n "$checking" ]; then
        check_destination "$2"
    else
        write_file "$@"
    fi
}

# Copies the files below SOURCE into DESTINATION, keeping their layout. A
# symlink is copied as the file it leads to.
put_tree() {
    while IFS= read -r relative; do
        [ -n "$relative" ] || continue
        relative=${relative#./}
        put "$1/$relative" "$2/$relative" 644
    done <<EOF
$(cd "$1" && find . -type f -o -type l | sort)
EOF
}

# Everything install copies, in order: run once to check, once to write.
put_everything() {
    shared="$repository/terminal"
    put "$shared/Localizable.xcstrings" "$share/Localizable.xcstrings" 644
    put "$repository/TerminalLinux/Resources/LocalizableLinux.xcstrings" "$share/LocalizableLinux.xcstrings" 644
    put_tree "$shared/Fonts" "$share/Fonts"
    put_tree "$shared/MaterialFileIcons" "$share/MaterialFileIcons"
    put_tree "$shared/AgentIntegrations" "$share/AgentIntegrations"
    put_tree "$shared/Skills" "$share/Skills"
    # The asset catalog's single-scale images, which are the sizes the
    # desktop entry installs (`DesktopEntry.iconSizes`).
    for size in $icon_sizes; do
        put "$shared/Assets.xcassets/AppIcon.appiconset/icon_${size}x${size}.png" \
            "$share/AppIcon/icon_${size}x${size}.png" 644
    done

    put_tree "$bin_dir/$core_bundle" "$lib/$core_bundle"
    put "$bin_dir/terminal-cli" "$lib/terminal-cli" 755
    put "$bin_dir/terminal-linux" "$lib/terminal-linux" 755
}

# Sets `bin_dir` to BIN_DIR, the release build, as an absolute path, and
# `core_bundle` to the name of TerminalCore's resource bundle in it.
find_build() {
    bin_dir=$1
    [ -x "$bin_dir/terminal-linux" ] && [ -x "$bin_dir/terminal-cli" ] \
        || fail "no release build in ${bin_dir:-BIN_DIR}: run \`make install\`"
    # Absolute, as every path must be once directories are entered.
    bin_dir=$(cd -P -- "$bin_dir" && pwd -P)

    # TerminalCore's own resources (its String Catalog and the remote agent
    # scripts) are a SwiftPM bundle the binaries look for beside themselves:
    # `.bundle` from swift-build, `.resources` from the native build system.
    core_bundle=
    for name in $core_bundles; do
        [ -d "$bin_dir/$name" ] && core_bundle=$name && break
    done
    [ -n "$core_bundle" ] || fail "TerminalCore's resource bundle is not in $bin_dir"
}

# What install would copy into PREFIX, and the symlink it makes, as the
# header describes; nothing is written, and the destinations are not looked
# at.
list() {
    find_build "${3:-}"
    listing=yes
    put_everything
    listing=
    printf 'link\t%s\t%s\n' "$link_target" "$prefix/bin/terminal"
}

install() {
    find_build "${3:-}"
    is_plain_path "$data_home" || fail "the data directory must be a plain absolute path: $data_home"

    # The previous install's manifest, if any, which says what may be made
    # room for.
    entries=
    if [ -e "$manifest" ] || [ -L "$manifest" ]; then
        entries=$(read_manifest) || fail "$manifest is not a manifest install wrote (a symlink, or below one); nothing was installed"
        read_data_home
    fi

    # Every destination and every directory leading to one, before anything
    # is written — and `$share` itself may well be there: with the default
    # PREFIX it is also the app's own data directory, `$XDG_DATA_HOME/terminal`.
    checking=yes
    if [ -L "$prefix" ] && [ ! -d "$prefix" ] || [ -e "$prefix" ] && [ ! -d "$prefix" ]; then
        problems="${problems}in the way of PREFIX, not a directory: $prefix$newline"
    fi
    # PREFIX is made when missing, but not the directories above it: those
    # would be in no manifest (uninstall removes nothing above PREFIX), and
    # so be left behind by it.
    prefix_parent=${prefix%/*}
    if [ ! -d "${prefix_parent:-/}" ]; then
        problems="${problems}not there, so PREFIX cannot be made in it: ${prefix_parent:-/}$newline"
    fi
    put_everything
    check_destination "$prefix/bin/terminal"
    # The desktop entry and its icons, as the build's app would write them
    # (`--dry-run` writes nothing): a file there that is not its own, or a
    # symlinked directory on the way, stops the install here too.
    if ! desktop_check=$(XDG_DATA_HOME=$data_home "$bin_dir/terminal-linux" --install-desktop-entry --dry-run 2>&1); then
        problems="$problems$(printf '%s\n' "$desktop_check" | sed 's/^terminal-linux: //')$newline"
    fi
    checking=
    if [ -n "$problems" ]; then
        printf '%s' "$problems" | sed 's/^/install-linux: /' >&2
        fail "nothing was installed; move those aside and run again"
    fi

    [ -z "$entries" ] || uninstall
    recorded_data_home=

    # PREFIX itself, in a directory that is there (checked above): the
    # user's choice of place, so a symlink up there is theirs to have.
    if [ ! -d "$prefix" ]; then
        [ ! -e "$prefix" ] && [ ! -L "$prefix" ] || fail "$prefix is in the way: it is not a directory"
        record d "$prefix"
        mkdir -- "$prefix" || fail "could not make $prefix"
    fi
    real_prefix=$(cd -P -- "$prefix" && pwd -P)

    # The manifest's directory, then the manifest: a temporary file `mktemp`
    # makes there, opened once on descriptor 9 — every line from here on is
    # written through it — and that file linked to the manifest's name,
    # which fails when anything is there. The directories made for it are
    # added once it exists.
    # In this shell, not a subshell, so the directories it records are kept;
    # every path from here on is absolute, or relative to a directory
    # entered in a subshell.
    enter "$share" "$prefix" "$real_prefix" make \
        || fail "could not make $share: something is in the way, or a directory is a symlink"
    manifest_temporary=$(mktemp "./$temporary_prefix"XXXXXXXX) || fail "could not create a temporary file in $share"
    exec 9<>"$manifest_temporary" || fail "could not open $share/${manifest_temporary#./}"
    is_open_on 9 "$manifest_temporary" || fail "$share/${manifest_temporary#./} was replaced while installing"
    chmod 644 /dev/fd/9 || fail "could not set the mode of $manifest"
    ln -L -T -- /dev/fd/9 ./install-manifest 2>/dev/null || fail "could not create $manifest: something is in the way"
    is_open_on 9 "$manifest_temporary" && unlink -- "$manifest_temporary" \
        || fail "could not remove $share/${manifest_temporary#./}: it is not the temporary file install made"
    pending_lines=$pending
    pending=
    manifest_open=yes
    cd /
    record h "$data_home"
    while IFS= read -r line; do
        [ -z "$line" ] || printf '%s\n' "$line" >&9
    done <<EOF
$pending_lines
EOF

    put_everything

    (
        enter "$prefix/bin" "$prefix" "$real_prefix" make || fail "$prefix/bin is not a real directory; stopped"
        record l "$link_target" "$prefix/bin/terminal"
        ln -s -T -- "$link_target" ./terminal 2>/dev/null \
            || fail "$prefix/bin/terminal appeared while installing; nothing was put over it"
    ) || exit 1

    # The installed app writes its own entry, so `Exec` names it where it now
    # is — the app just installed, run from the file checked to be it. It
    # lists what it wrote and each directory it had to make.
    recorded_data_home=$data_home
    real_data_home=$(real_path "$data_home")
    entry_log=$(run_installed_app "$(checksum "$bin_dir/terminal-linux")" --install-desktop-entry) \
        || fail "the desktop entry could not be installed; the rest is in place, and \`make uninstall\` removes it"
    while IFS= read -r line; do
        case $line in
            'created '*) record d "${line#created }" ;;
            'wrote '*)
                file=${line#wrote }
                if is_desktop_file "$file" && sum=$(installed_checksum "$file"); then
                    record f "$sum" "$file"
                fi ;;
        esac
    done <<EOF
$entry_log
EOF
    printf '%s\n' "$entry_log"

    printf 'Installed Terminal into %s.\n' "$prefix"
    case ":$PATH:" in
        *":$prefix/bin:"*) ;;
        *) printf 'Add %s to PATH to run `terminal` from a shell.\n' "$prefix/bin" ;;
    esac
}

recorded_data_home=
real_data_home=
entries=
checking=
listing=
case $command in
    install | uninstall) take_lock ;;
esac
case $command in
    install) install "$@" ;;
    uninstall) uninstall ;;
    list) list "$@" ;;
    *) fail "usage: install-linux.sh install PREFIX BIN_DIR | uninstall PREFIX | list PREFIX BIN_DIR" ;;
esac
