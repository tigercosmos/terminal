#!/bin/sh
# `make deb` on Linux: the Linux app as a Debian package, for Ubuntu 22.04,
# installed with `sudo apt install ./tigercosmos-terminal_<version>_amd64.deb`.
#
#   build-deb.sh BIN_DIR OUT_DIR   BIN_DIR is the release build's
#                                  (`make build-release`); the package is
#                                  written into OUT_DIR
#
# From the environment, as the Makefile exports them: TERMINAL_DEB_VERSION
# (`VERSION=`; the Xcode project's MARKETING_VERSION when empty), and the
# library floors, LINUX_PKG_FLOORS (pkg-config module:floor, the Makefile's
# table) with LINUX_DEB_PACKAGES (module:the Debian package that ships its
# runtime library).
#
# The layout is the one `make install` makes, under /usr, so `AppResources`
# finds everything as it does in any install:
#
#   /usr/lib/terminal/terminal-linux, terminal-cli, TerminalCore's bundle
#   /usr/bin/terminal -> ../lib/terminal/terminal-cli
#   /usr/share/terminal/…                  the catalogs, fonts, icon set,
#                                          file icons, agent files, skill
#   /usr/share/applications/<id>.desktop   the app's own entry
#                                          (`--print-desktop-entry`)
#   /usr/share/icons/hicolor/<n>x<n>/apps/<id>.png
#   /usr/share/doc/tigercosmos-terminal/copyright
#
# What is copied, and from where, is `install-linux.sh list`'s, the list
# `make install` copies by, so the two cannot drift apart; the desktop entry
# is printed by the staged app itself, so it is the text
# `--install-desktop-entry` writes. Only `/usr/bin/terminal` names the
# command: the app is started from its desktop entry, which names
# /usr/lib/terminal/terminal-linux, exactly as a per-user install has it.
#
# No maintainer scripts: on Ubuntu, dpkg's triggers already run
# update-desktop-database for /usr/share/applications (desktop-file-utils)
# and gtk-update-icon-cache for /usr/share/icons/hicolor
# (hicolor-icon-theme) when a package adds or removes files there.
#
# The binaries are copied without their debug information: a package's are
# stripped, and the DWARF is most of their size and holds the build
# machine's paths. Nothing is deleted: the staging directory is a new one
# under TMPDIR, left behind for a look afterwards.

set -eu
# What is staged is read by the staged app, which trusts no directory
# others can write to (`ResourceDirectoryTrust`), and then packaged with
# the modes it has.
umask 022

say() { printf 'build-deb: %s\n' "$*"; }
fail() {
    printf 'build-deb: %s\n' "$*" >&2
    exit 1
}

repository=$(cd "$(dirname "$0")/.." && pwd -P)
bin_dir=${1:-}
out_dir=${2:-}
[ -n "$bin_dir" ] && [ -n "$out_dir" ] || fail "usage: build-deb.sh BIN_DIR OUT_DIR"

package=tigercosmos-terminal
# `AppPaths.applicationID`: the desktop entry's and the icons' name, which
# GNOME Shell matches the running window to.
application_id=com.github.tigercosmos.terminal
maintainer='tigercosmos <phy.tiger@gmail.com>'
homepage=https://github.com/tigercosmos/terminal
tab=$(printf '\t')

for tool in dpkg dpkg-deb dpkg-shlibdeps objcopy; do
    command -v "$tool" >/dev/null 2>&1 \
        || fail "$tool is missing: install dpkg-dev and binutils (sudo apt install dpkg-dev binutils)"
done

# --- the version -------------------------------------------------------------

# MARKETING_VERSION, which every configuration of the project gives the
# same: the tag a release is cut from names it (RELEASING.md).
marketing=$(sed -n 's/^[[:space:]]*MARKETING_VERSION = \([^;]*\);$/\1/p' \
    "$repository/terminal.xcodeproj/project.pbxproj" | sort -u)
case $marketing in
    '' | *"
"*) fail "terminal.xcodeproj does not give one MARKETING_VERSION (found: $(printf '%s ' $marketing))" ;;
esac
version=${TERMINAL_DEB_VERSION:-$marketing}
# The project's version, or that version with a suffix (`0.11.0+local1`,
# `0.11.0~rc1`): a mistyped tag stops here, as the .dmg's `--expect` stops
# it, rather than label the package with a version the app is not.
case $version in
    "$marketing" | "$marketing+"?* | "$marketing~"?*) ;;
    *) fail "VERSION=$version is not the project's MARKETING_VERSION ($marketing), with or without a +suffix or ~suffix" ;;
esac
# A Debian version with no revision: a digit first, then only these.
case $version in
    [0-9]*) ;;
    *) fail "VERSION=$version must start with a digit" ;;
esac
case $version in
    *[!A-Za-z0-9.+~]*) fail "VERSION=$version may hold only letters, digits, '.', '+' and '~'" ;;
esac
architecture=$(dpkg --print-architecture)

# --- the files `make install` copies -----------------------------------------

stage=$(mktemp -d "${TMPDIR:-/tmp}/terminal-deb.XXXXXX") || fail "could not make a staging directory"
stage=$(cd "$stage" && pwd -P)
root="$stage/root"
mkdir "$root" "$root/DEBIAN"
say "staging in $root"

sh "$repository/scripts/install-linux.sh" list /usr "$bin_dir" >"$stage/files" \
    || fail "install-linux.sh could not list the release build in $bin_dir"

# Makes the directory DIRECTORY below the root, as far down as needed.
make_directory() {
    mkdir -p -- "$root$1"
}

icons=
while IFS="$tab" read -r kind first second third; do
    case $kind in
        file)
            mode=$first source=$second destination=$third
            case $destination in
                /usr/?*) ;;
                *) fail "install-linux.sh listed a file outside /usr: $destination" ;;
            esac
            make_directory "${destination%/*}"
            if [ "$mode" = 755 ]; then
                # The two programs, the only executables install copies.
                objcopy --strip-debug -- "$source" "$root$destination" || fail "could not copy $source"
            else
                # Through a symlink to what it leads to, as install copies.
                cat -- "$source" >"$root$destination" || fail "could not copy $source"
            fi
            chmod "$mode" "$root$destination"
            # The icon set's single-scale images are the hicolor icons too.
            case $destination in
                /usr/share/terminal/AppIcon/icon_*x*.png)
                    size=${destination##*/icon_}
                    size=${size%.png}
                    icons="$icons $size" ;;
            esac ;;
        link)
            target=$first destination=$second
            make_directory "${destination%/*}"
            ln -s -- "$target" "$root$destination" ;;
        *) fail "install-linux.sh listed something it should not: $kind" ;;
    esac
done <"$stage/files"
[ -x "$root/usr/lib/terminal/terminal-linux" ] && [ -L "$root/usr/bin/terminal" ] \
    || fail "the list from install-linux.sh lacks the app or the terminal command"
[ -n "$icons" ] || fail "the list from install-linux.sh has no icon set"

# --- the desktop entry and its icons -----------------------------------------

for size in $icons; do
    make_directory "/usr/share/icons/hicolor/$size/apps"
    cat -- "$root/usr/share/terminal/AppIcon/icon_$size.png" >"$root/usr/share/icons/hicolor/$size/apps/$application_id.png"
    chmod 644 "$root/usr/share/icons/hicolor/$size/apps/$application_id.png"
done

# By the staged app, which reads its catalogs from the staged
# /usr/share/terminal, as the installed one will; it needs no display.
entry="/usr/share/applications/$application_id.desktop"
make_directory /usr/share/applications
env -u DISPLAY -u WAYLAND_DISPLAY "$root/usr/lib/terminal/terminal-linux" --print-desktop-entry \
    --exec /usr/lib/terminal/terminal-linux --icon "$application_id" >"$root$entry" \
    || fail "the staged app could not print its desktop entry"
chmod 644 "$root$entry"
# Translated only when the staged app found the staged catalogs.
grep -q '^GenericName\[ja\]=' "$root$entry" \
    || fail "the desktop entry has no translations: the staged app did not find /usr/share/terminal in $root"
if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$root$entry" || fail "desktop-file-validate refuses $entry"
fi

# --- the copyright file --------------------------------------------------------

doc="/usr/share/doc/$package"
make_directory "$doc"
{
    printf 'Terminal\n%s\n\n' "$homepage"
    printf 'Terminal is forked from Kero (https://kero.sh/); the copyright on the\n'
    printf 'inherited work remains with EGOIST. It is distributed under the GNU\n'
    printf 'General Public License, version 3, below. The fonts in\n'
    printf '/usr/share/terminal/Fonts and the file icons in\n'
    printf '/usr/share/terminal/MaterialFileIcons carry their own licences beside\n'
    printf 'them.\n\n'
    cat -- "$repository/LICENSE"
} >"$root$doc/copyright"
chmod 644 "$root$doc/copyright"

# Every directory as a package's are, whatever the umask made them.
find "$root" -type d -exec chmod 755 {} +

# --- the control file ----------------------------------------------------------

# The libraries the binaries link, by the symbols each uses
# (dpkg-shlibdeps), with the Makefile's floors raised over them: a symbol's
# first version is often older than what the app needs of the library.
shlibs="$stage/shlibs"
mkdir -p "$shlibs/debian"
printf 'Source: %s\n\nPackage: %s\nArchitecture: any\n' "$package" "$package" >"$shlibs/debian/control"
depends=$(cd "$shlibs" && dpkg-shlibdeps -O -e"$root/usr/lib/terminal/terminal-linux" \
    -e"$root/usr/lib/terminal/terminal-cli" 2>"$stage/shlibdeps.log") \
    || { cat "$stage/shlibdeps.log" >&2; fail "dpkg-shlibdeps failed"; }
depends=${depends#shlibs:Depends=}
[ -n "$depends" ] || fail "dpkg-shlibdeps found no libraries"

# The floor of the Debian package PACKAGE from the Makefile's table, or
# nothing when it has none.
floor_of() {
    for pair in ${LINUX_DEB_PACKAGES:-}; do
        [ "${pair#*:}" = "$1" ] || continue
        for floor in ${LINUX_PKG_FLOORS:-}; do
            [ "${floor%%:*}" = "${pair%%:*}" ] && printf '%s' "${floor#*:}" && return 0
        done
    done
    return 0
}
[ -n "${LINUX_DEB_PACKAGES:-}" ] && [ -n "${LINUX_PKG_FLOORS:-}" ] \
    || fail "LINUX_DEB_PACKAGES and LINUX_PKG_FLOORS are not set: run make deb"

pinned=
result=
remaining=$depends
while [ -n "$remaining" ]; do
    item=${remaining%%, *}
    case $remaining in
        *', '*) remaining=${remaining#*, } ;;
        *) remaining= ;;
    esac
    name=${item%% *}
    least=$(floor_of "$name")
    if [ -n "$least" ]; then
        case $item in
            "$name") ;;
            "$name (>= "*")")
                found=${item#"$name (>= "}
                found=${found%)}
                if dpkg --compare-versions "$found" gt "$least"; then least=$found; fi ;;
            *) fail "cannot raise the floor of '$item'" ;;
        esac
        item="$name (>= $least)"
        pinned="$pinned $name"
    fi
    result="$result${result:+, }$item"
done
for pair in $LINUX_DEB_PACKAGES; do
    case " $pinned " in
        *" ${pair#*:} "*) ;;
        *) fail "the binaries link no library from ${pair#*:}, which LINUX_DEB_PACKAGES names for ${pair%%:*}: is the name right?" ;;
    esac
done
depends=$result

installed_size=$(du -sk "$root/usr" | cut -f1)
cat >"$root/DEBIAN/control" <<EOF
Package: $package
Version: $version
Architecture: $architecture
Maintainer: $maintainer
Installed-Size: $installed_size
Depends: $depends
Recommends: git, openssh-client
Section: x11
Priority: optional
Homepage: $homepage
Description: terminal workspace with projects, tabs and split panes
 Terminals in projects, tabs and split panes, beside a file tree, a Git panel,
 an editor and a diff viewer.
EOF
# dpkg --verify reads these.
(cd "$root" && find usr -type f -exec md5sum -- {} + | sort -k 2) >"$root/DEBIAN/md5sums"
chmod 644 "$root/DEBIAN/control" "$root/DEBIAN/md5sums"

# --- the package -------------------------------------------------------------

mkdir -p -- "$out_dir"
deb="$out_dir/${package}_${version}_${architecture}.deb"
# Written where it is named, never through a symlink there.
[ ! -L "$deb" ] || fail "$deb is a symlink; move it aside"
dpkg-deb --root-owner-group -Zxz --build "$root" "$deb" >/dev/null || fail "dpkg-deb could not build $deb"
say "Depends: $depends"
say "built $deb"
