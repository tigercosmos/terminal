#!/bin/sh
# The Debian package a release attaches, built and tried without installing
# it: `make test-linux-install` runs it after the installed release
# (scripts/test-installed-linux.sh), through scripts/test-linux-display.sh,
# which gives it a private X server and bus and a throwaway HOME and XDG
# directories; it refuses to run without them.
#
#   1. `make deb` into the throwaway directory, with the real release
#      binaries (LINUX_RELEASE_BIN_DIR).
#   2. What the package says and holds (`dpkg-deb --info`, `--contents`):
#      its name, version and Depends with the Makefile's floors, no
#      maintainer script, every file `make install` copies at its place
#      under /usr with its mode, owned by root, nothing outside /usr, the
#      `terminal` link, the desktop entry the app prints and its icons, the
#      licence; and no path of the build machine's in any file but the
#      third-party strings compiled into the binaries.
#   3. The package unpacked (`dpkg-deb -x`, never installed) into a fresh
#      root: its app finds its files there and nowhere else, its `terminal`
#      command runs, and the app opens a window carrying its icon, which the
#      icon theme finds in the package's hicolor directory.
#
# Nothing is installed system-wide and nothing is deleted; the throwaway
# directory is left for a look afterwards. The only process stopped is the
# app this started, by its PID.

set -u

say() { printf 'test-deb-linux: %s\n' "$*"; }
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
for tool in dpkg-deb objcopy readelf xwininfo xprop; do
    command -v "$tool" >/dev/null 2>&1 || stop "$tool is missing (dpkg-dev, binutils, x11-utils)"
done

application_id=com.github.tigercosmos.terminal
package=tigercosmos-terminal
log="$root/logs/deb.log"
: >"$log"
out="$root/deb"
mkdir -p "$out" "$root/logs"

# --- 1. make deb -----------------------------------------------------------

say "make deb DEB_DIR=$out"
if make -C "$repository" --no-print-directory deb DEB_DIR="$out" >>"$log" 2>&1; then built=yes; else built=no; fi
version=$(sed -n 's/^[[:space:]]*MARKETING_VERSION = \([^;]*\);$/\1/p' "$repository/terminal.xcodeproj/project.pbxproj" | sort -u)
architecture=$(dpkg --print-architecture)
deb="$out/${package}_${version}_${architecture}.deb"
check "make deb builds ${deb##*/}, labelled with MARKETING_VERSION (log: $log)" '[ $built = yes ] && [ -f "$deb" ]'
[ -f "$deb" ] || { tail -n 30 "$log"; stop "no package to try"; }

# A VERSION that is not the project's is refused, writing nothing.
if make -C "$repository" --no-print-directory deb VERSION=9.9.9 DEB_DIR="$root/deb-refused" >>"$log" 2>&1; then
    mislabelled=built
else
    mislabelled=refused
fi
check "make deb refuses a VERSION that is not MARKETING_VERSION, and builds nothing" \
    '[ $mislabelled = refused ] && [ -z "$(ls -A "$root/deb-refused" 2>/dev/null)" ]'

# --- 2. what the package says and holds ------------------------------------

info="$root/logs/deb-info"
dpkg-deb --info "$deb" >"$info" 2>&1
field() { dpkg-deb --field "$deb" "$1" 2>/dev/null; }
check "its control file names the package, the version and the architecture" \
    '[ "$(field Package)" = $package ] && [ "$(field Version)" = "$version" ] && [ "$(field Architecture)" = "$architecture" ]'
depends=$(field Depends)
# Each library the Makefile pins, at its floor or later.
floors_met=yes
for pair in $LINUX_DEB_PACKAGES; do
    module=${pair%%:*} name=${pair#*:} least=
    for floor in $LINUX_PKG_FLOORS; do [ "${floor%%:*}" = "$module" ] && least=${floor#*:}; done
    given=$(printf '%s\n' "$depends" | tr ',' '\n' | sed -n "s/^ *$name (>= \\([^)]*\\))\$/\\1/p")
    if [ -z "$least" ] || [ -z "$given" ] || ! dpkg --compare-versions "$given" ge "$least"; then
        say "Depends gives $name '${given:-nothing}', below the floor ${least:-unknown} of $module"
        floors_met=no
    fi
done
check "its Depends holds every pinned library at the Makefile's floor ($depends)" '[ $floors_met = yes ]'
check "it recommends git and openssh-client" '[ "$(field Recommends)" = "git, openssh-client" ]'
check "it has a homepage, a section, a priority, a maintainer and a description" \
    '[ "$(field Homepage)" = https://github.com/tigercosmos/terminal ] && [ -n "$(field Section)" ] \
        && [ "$(field Priority)" = optional ] && [ -n "$(field Maintainer)" ] && [ "$(field Description | wc -l)" -ge 2 ]'
check "it has no maintainer script: the control archive is the control file and md5sums" \
    '[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr "\n" " ")" = "./ ./control ./md5sums " ]'

contents="$root/logs/deb-contents"
dpkg-deb --contents "$deb" >"$contents"
# `MODE OWNER SIZE DATE TIME PATH [-> TARGET]`, one per entry; no
# resource's name has a space in it.
outside=$(awk '$6 != "./" && $6 !~ /^\.\/usr\// {print $6}' "$contents")
not_root=$(awk '$2 != "root/root" {print $6}' "$contents")
check "every entry is below /usr${outside:+ (outside: $outside)}, and owned by root${not_root:+ (not: $not_root)}" \
    '[ -z "$outside" ] && [ -z "$not_root" ]'
odd_directories=$(awk '$1 ~ /^d/ && $1 != "drwxr-xr-x" {print $6}' "$contents")
check "every directory is drwxr-xr-x${odd_directories:+ (not: $odd_directories)}" '[ -z "$odd_directories" ]'
links=$(awk '$1 ~ /^l/ {print $6, $7, $8}' "$contents")
check "/usr/bin/terminal is the one symlink, to the installed command ($links)" \
    '[ "$links" = "./usr/bin/terminal -> ../lib/terminal/terminal-cli" ]'

# Every file `make install` copies, from the same list, at its place with
# its mode.
listed="$root/logs/deb-listed"
sh "$repository/scripts/install-linux.sh" list /usr "$bin_dir" >"$listed"
missing=
count=0
while IFS="$(printf '\t')" read -r kind mode source destination; do
    [ "$kind" = file ] || continue
    count=$((count + 1))
    case $mode in 755) want=-rwxr-xr-x ;; *) want=-rw-r--r-- ;; esac
    awk -v path=".$destination" -v want="$want" '$6 == path && $1 == want {found = 1} END {exit !found}' "$contents" \
        || missing="$missing $destination"
done <"$listed"
check "it holds each of the $count files make install copies, at its place under /usr with its mode${missing:+ (missing:$missing)}" \
    '[ $count -gt 100 ] && [ -z "$missing" ]'
for path in "/usr/share/applications/$application_id.desktop" "/usr/share/doc/$package/copyright"; do
    check "it holds $path" 'grep -q " \.$path\$" "$contents"'
done

unpacked="$root/deb-root"
mkdir -p "$unpacked"
chmod 755 "$unpacked"
dpkg-deb -x "$deb" "$unpacked" || stop "dpkg-deb could not unpack $deb"
u="$unpacked/usr"
entry="$u/share/applications/$application_id.desktop"

if command -v desktop-file-validate >/dev/null 2>&1; then
    check "desktop-file-validate accepts its desktop entry" 'desktop-file-validate "$entry" >>"$log" 2>&1'
fi
printed="$root/logs/deb-printed.desktop"
env -u DISPLAY "$bin_dir/terminal-linux" --print-desktop-entry --exec /usr/lib/terminal/terminal-linux \
    --icon "$application_id" >"$printed" 2>>"$log"
check "the entry is the one the build's app prints, translations and marker included" \
    'cmp -s "$entry" "$printed" && grep -qx "GenericName\[ja\]=ターミナル" "$entry" && grep -q "^X-Terminal-Generated=" "$entry"'
check "its Exec names the packaged app and its Icon the application ID" \
    'grep -qx "Exec=/usr/lib/terminal/terminal-linux %F" "$entry" && grep -qx "Icon=$application_id" "$entry"'
check "its icons are the icon set's, at every size" \
    'for size in 16 32 128 256 512; do
         cmp -s "$u/share/icons/hicolor/${size}x${size}/apps/$application_id.png" \
             "$repository/terminal/Assets.xcassets/AppIcon.appiconset/icon_${size}x${size}.png" || exit 1
     done'
check "the copyright file holds the repository's licence" 'grep -qF "$(head -n 1 "$repository/LICENSE")" "$u/share/doc/$package/copyright"'

# The binaries: the build's, without their debug information.
stripped="$root/deb-stripped"
mkdir -p "$stripped"
same=yes
for program in terminal-linux terminal-cli; do
    objcopy --strip-debug "$bin_dir/$program" "$stripped/$program" && cmp -s "$stripped/$program" "$u/lib/terminal/$program" \
        || same=no
    ! readelf -S "$u/lib/terminal/$program" 2>/dev/null | grep -q '\.debug_info' || same=no
done
check "the programs are the release build's with no debug information" '[ $same = yes ]'

# No path of the build machine's: the checkout, or the account's home, in
# any file but the programs; in the programs, none into the repository's
# own sources. What is left in them are the
# third-party libraries' own source paths compiled into their assertion
# and panic messages (SwiftPM's checkouts, cargo's registry), which only a
# remapped build of every dependency would drop.
account_home=$(getent passwd "$(id -u)" | cut -d: -f6)
leaks=
for path in "$repository" "$account_home"; do
    [ -n "$path" ] && [ "$path" != / ] || continue
    if grep -rlF --exclude=terminal-linux --exclude=terminal-cli -- "$path" "$unpacked" >>"$log" 2>&1; then
        leaks="$leaks $path"
    fi
    # The control file and md5sums too.
    if dpkg-deb --ctrl-tarfile "$deb" | tar -xO | grep -qF -- "$path"; then leaks="$leaks control:$path"; fi
done
for program in terminal-linux terminal-cli; do
    for own in TerminalLinux/Sources TerminalCore/Sources Vendor/alacritty-bridge/src; do
        if grep -qaF -- "$repository/$own" "$u/lib/terminal/$program"; then leaks="$leaks $program:$own"; fi
    done
done
check "no build path or home directory in the package but the third-party strings in the programs${leaks:+ (found:$leaks)}" \
    '[ -z "$leaks" ]'

# --- 3. the package unpacked -------------------------------------------------

# Its app's own account of its files: the unpacked /usr, not the checkout.
report="$root/logs/deb-resources.log"
env LANGUAGE= LANG=C.UTF-8 timeout 60 "$u/lib/terminal/terminal-linux" --print-resources >"$report" 2>&1
status=$?
line() { grep -qxF -- "$1" "$report"; }
check "the unpacked app finds its files in the unpacked /usr ($report)" \
    '[ $status -eq 0 ] && line "layout: installed" && line "shared directory: $u/share/terminal" \
        && line "catalogs: Localizable.xcstrings LocalizableLinux.xcstrings" && line "bundled font: JetBrains Mono" \
        && line "icon set: $u/share/terminal/AppIcon (16 32 128 256 512)" \
        && line "skill: $u/share/terminal/Skills/terminal-automation/SKILL.md" && ! grep -qF "$repository" "$report"'

help="$root/logs/deb-terminal-help.log"
timeout 60 "$u/bin/terminal" +help >"$help" 2>&1
status=$?
check "the unpacked terminal command runs: +help (exit $status)" '[ $status -eq 0 ] && grep -q "^Usage:" "$help"'

# The app, started as a system install starts it: its data in the system
# data directories (XDG_DATA_DIRS, here the unpacked /usr/share first), and
# nothing of the user's — fresh data, config, state and cache directories,
# so no icon an earlier run installed or linked is there to be found.
fresh="$root/deb-session"
mkdir -p "$fresh/data" "$fresh/config" "$fresh/state" "$fresh/cache" "$root/work"
(
    cd "$root/work" || exit 1
    XDG_DATA_DIRS="$u/share:/usr/share" XDG_DATA_HOME="$fresh/data" XDG_CONFIG_HOME="$fresh/config" \
        XDG_STATE_HOME="$fresh/state" XDG_CACHE_HOME="$fresh/cache" exec "$u/lib/terminal/terminal-linux"
) >"$root/logs/deb-app.log" 2>&1 &
app=$!
say "started the unpacked app, pid $app"

window=
for _ in $(seq 1 150); do
    kill -0 "$app" 2>/dev/null || break
    for id in $(xwininfo -root -tree 2>/dev/null | grep -F "(\"$application_id\" " | awk '{print $1}'); do
        if xwininfo -id "$id" 2>/dev/null | grep -q "Map State: IsViewable"; then window=$id; break; fi
    done
    [ -n "$window" ] && break
    sleep 0.2
done
check "the unpacked app opens a window ($window)" '[ -n "$window" ]'
icons=0
if [ -n "$window" ]; then
    # The window's icon is set once the theme has resolved it.
    for _ in $(seq 1 50); do
        icons=$(xprop -id "$window" _NET_WM_ICON 2>/dev/null | grep -o "Icon (" | wc -l)
        [ "$icons" -gt 0 ] && break
        sleep 0.2
    done
fi
check "the window carries the app's icon ($icons in _NET_WM_ICON)" '[ "$icons" -gt 0 ]'
# `AppIcon` links the icon set into the cache only when the theme lacks the
# icon; here it must have found the package's.
check "the icon theme found the icon in the package's hicolor directory, with no fallback of the app's" \
    '[ ! -e "$fresh/cache/terminal/icon-theme" ]'

kill -TERM "$app" 2>/dev/null
quit=no
for _ in $(seq 1 75); do
    kill -0 "$app" 2>/dev/null || { quit=yes; break; }
    sleep 0.2
done
check "the unpacked app quits on SIGTERM" '[ $quit = yes ]'
if [ $quit = no ]; then
    say "the app (pid $app) did not quit; killing it"
    kill -KILL "$app" 2>/dev/null
fi
wait "$app" 2>/dev/null
[ $failures -eq 0 ] || tail -n 20 "$root/logs/deb-app.log"

[ $failures -eq 0 ] || { say "$failures check(s) failed; the logs are in $root/logs"; exit 1; }
say "the Debian package works"
