#!/bin/sh
# The Linux app's checks, isolated from the session that runs them, most of
# them on a display of their own: what `make test-linux`,
# `make test-linux-display`, `make test-linux-smoke`, `make test-linux-install`
# and `make e2e` run.
#
#   LINUX_CHECK_MODE=headless  every test target, each in a process of its
#                            own, with no display: a suite that needs one
#                            skips, one that needs `terminal-cli` fails
#   LINUX_CHECK_MODE=tests   every test target, each in a process of its own,
#                            with a display: a suite that skips for want of
#                            one fails here, where the headless run
#                            (`make test-linux`) lets it skip; then the pane
#                            checks, each a program of its own on the same
#                            display (the renderer, the pointer and keyboard
#                            with the pane's own steps, the clipboard, the
#                            sessions)
#   LINUX_CHECK_MODE=smoke   the end-to-end check's `smoke` steps: launch, a
#                            pane's output and typed input, splits, quit and
#                            restore, a second window
#   LINUX_CHECK_MODE=e2e     the whole end-to-end check
#   LINUX_CHECK_MODE=installed  a release installed into a staged PREFIX and
#                            tried there (scripts/test-installed-linux.sh),
#                            then packaged as the .deb, which is checked and
#                            tried unpacked (scripts/test-deb-linux.sh)
#
# Read from the environment, as the Makefile exports them: the test targets
# as LINUX_TEST_TARGETS, the pane checks as LINUX_PANE_CHECKS (each run from
# the package's build directory, as is the end-to-end check,
# `terminal-linux-check --shell-check`), and LINUX_TEST_DISPLAY, `:N` of an
# Xvfb or Xephyr already running. Without it the script starts its own with
# `xvfb-run` (`-a`, the first free number, unless LINUX_XVFB_RUN_FLAGS says
# otherwise); with neither there is no display, and that is a failure, never
# a skip.
#
# Isolation, because it may run beside a desktop: the display must be an
# Xvfb or Xephyr of this user's (never `:0`, never the session's), a private
# D-Bus session with nothing to start on it
# (`dbus-run-session`), software GL, and a throwaway HOME and XDG
# directories, so no user setting, font, GTK configuration, dconf key, ssh
# agent or keyring is read and nothing is left in the user's directories.
# Fonts are the system's alone (the user's are under the real HOME). The
# throwaway directory, and the short runtime directory beside it under /tmp,
# are left behind for a look afterwards, as the tests leave theirs: nothing
# here deletes anything.

set -u

say() { printf 'test-linux-display: %s\n' "$*" >&2; }
fail() { say "$*"; exit 1; }

repository=$(cd "$(dirname "$0")/.." && pwd -P)
package="$repository/TerminalLinux"
mode=${LINUX_CHECK_MODE:-}
stage=${TERMINAL_DISPLAY_STAGE:-}

case $mode in
    headless | tests | smoke | e2e | installed) ;;
    *) fail "LINUX_CHECK_MODE must be headless, tests, smoke, e2e or installed (it is '$mode')" ;;
esac

# --- the display ---------------------------------------------------------

# Whether `:N` is served by an Xvfb or Xephyr: the server holding its lock
# file. Anything else — the desktop's server, a stale lock, a name with a
# host in it — is refused.
is_private_display() {
    case $1 in
        :0 | :0.*) return 1 ;;
        :[0-9]*) ;;
        *) return 1 ;;
    esac
    number=${1#:}
    number=${number%%.*}
    case $number in *[!0-9]*) return 1 ;; esac
    [ -r "/tmp/.X$number-lock" ] || return 1
    pid=$(tr -d ' \n' <"/tmp/.X$number-lock")
    case $pid in '' | *[!0-9]*) return 1 ;; esac
    server=$(cat "/proc/$pid/comm" 2>/dev/null) || return 1
    [ "$server" = Xvfb ] || [ "$server" = Xephyr ] || return 1
    [ -O "/proc/$pid" ]
}

if [ -z "$stage" ]; then
    root=$(mktemp -d "${TMPDIR:-/tmp}/terminal-display-test.XXXXXX") || fail "could not make a throwaway directory"
    root=$(cd "$root" && pwd -P)
    # Spelled into the bus's configuration below, so nothing to escape.
    case $root in *[!A-Za-z0-9._/-]*) fail "TMPDIR has characters this cannot use: $root" ;; esac
    export TERMINAL_DISPLAY_ROOT="$root"
    say "throwaway directory: $root"

    # --- the throwaway session, before anything is started in it --------
    #
    # Set here, first, so the X server, the bus and whatever either starts
    # see only the throwaway directories too.
    mkdir -p "$root/home" "$root/config" "$root/data" "$root/state" "$root/cache" "$root/logs" "$root/shots" \
        || fail "could not make the throwaway directories in $root"
    # The runtime directory, where the bus and the app's automation socket
    # go, short and under /tmp: a socket's path has a hundred-odd bytes,
    # which TMPDIR's can use up by itself. mktemp makes it 0700.
    runtime=$(mktemp -d /tmp/terminal-run.XXXXXX) || fail "could not make a runtime directory"
    export TERMINAL_DISPLAY_RUNTIME="$runtime"
    # rustup and cargo find their toolchains through HOME unless told; the
    # build (`make install` in the installed smoke) runs them from here.
    [ -n "${RUSTUP_HOME:-}" ] || [ ! -d "${HOME:-/nonexistent}/.rustup" ] || export RUSTUP_HOME="$HOME/.rustup"
    [ -n "${CARGO_HOME:-}" ] || [ ! -d "${HOME:-/nonexistent}/.cargo" ] || export CARGO_HOME="$HOME/.cargo"
    export HOME="$root/home"
    export XDG_CONFIG_HOME="$root/config" XDG_DATA_HOME="$root/data" XDG_STATE_HOME="$root/state"
    export XDG_CACHE_HOME="$root/cache" XDG_RUNTIME_DIR="$runtime"
    # GSettings in memory, so no dconf write reaches the user's database; X11
    # with the simple input method and no accessibility bus, as the check
    # runs; no portal, no gvfs.
    export GSETTINGS_BACKEND=memory GDK_BACKEND=x11 GTK_IM_MODULE=gtk-im-context-simple GTK_A11Y=none NO_AT_BRIDGE=1
    export GTK_USE_PORTAL=0 ADW_DISABLE_PORTAL=1 GIO_USE_VFS=local
    # Software GL, and no shader cache: Mesa puts it under the password
    # database's home, whatever HOME says.
    export LIBGL_ALWAYS_SOFTWARE=1 MESA_SHADER_CACHE_DISABLE=true
    unset SSH_AUTH_SOCK SSH_AGENT_PID SSH_ASKPASS GNOME_KEYRING_CONTROL DEBUGINFOD_URLS WAYLAND_DISPLAY \
        DBUS_SESSION_BUS_ADDRESS TERMINAL_CLI_STATE TERMINAL_CLI_TOKEN TERMINAL_CLI_BUNDLE
    # A session bus with no service directories: nothing — a portal, gvfs,
    # the keyring — is started on it, to mount something or outlive the run.
    # Its socket in the runtime directory, as a session's is.
    cat >"$root/session-bus.conf" <<EOF || fail "could not write $root/session-bus.conf"
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:dir=$runtime</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

    if [ "$mode" = headless ]; then
        unset DISPLAY
        TERMINAL_DISPLAY_STAGE=display exec sh "$0"
    fi
    if [ -n "${LINUX_TEST_DISPLAY:-}" ]; then
        DISPLAY=$LINUX_TEST_DISPLAY TERMINAL_DISPLAY_STAGE=display exec sh "$0"
    fi
    command -v xvfb-run >/dev/null 2>&1 \
        || fail "no display: install xvfb (xvfb-run), or set LINUX_TEST_DISPLAY=:N to an Xvfb already running"
    # `-a` takes the first free display number; the server is xvfb-run's
    # child and goes with it. A screen as large as the check's shots.
    # shellcheck disable=SC2086
    TERMINAL_DISPLAY_STAGE=display exec xvfb-run ${LINUX_XVFB_RUN_FLAGS:--a} -s "-screen 0 1800x1200x24" sh "$0"
fi

root=${TERMINAL_DISPLAY_ROOT:?}

if [ "$stage" = display ]; then
    [ "$mode" = headless ] || is_private_display "${DISPLAY:-}" \
        || fail "no private display: ${DISPLAY:-none} is not an Xvfb or Xephyr this user started (and :0 never is)"
    command -v dbus-run-session >/dev/null 2>&1 \
        || fail "dbus-run-session is missing (the dbus package): the app must not reach the session's bus"
    TERMINAL_DISPLAY_STAGE=bus exec dbus-run-session --config-file="$root/session-bus.conf" -- sh "$0"
fi

[ "$stage" = bus ] || fail "unknown stage $stage"
case ${DBUS_SESSION_BUS_ADDRESS:-} in
    *"${TERMINAL_DISPLAY_RUNTIME:?}/"*) ;;
    *) fail "not on the private bus (${DBUS_SESSION_BUS_ADDRESS:-none})" ;;
esac
say "display ${DISPLAY:-none}, private bus, HOME=$HOME"

# --- the checks -----------------------------------------------------------

# The skips a display does not lift: suites and tests that are opt-in by
# design, each asking for something of its own (a load run, a screenshot
# directory, a large fixture) and naming, in its reason, the variable that
# turns it on. Any other skip on a display — one for want of a display, of a
# font the glyph tests measure, of anything — fails.
# A reason names its variable in the environment's shape, with an underscore
# — every opt-in variable has one — so "DISPLAY is not set" or "GTK could
# not open a display" is no opt-in. The name may end the reason ("needs
# PALETTE_TIMING_FILES"), so the closing quote ends it as a space would.
opt_in_skips='skipped: "(set |needs )?[A-Z][A-Z0-9]*_[A-Z0-9_]+[ =,"]'

# One target's `swift test`, bounded from outside like every other check
# here. A target takes seconds (under twenty on CI); one that hangs once held
# CI for its whole six hours with nothing to show, since its log is printed
# only when it ends. So at the bound the log gets the processes under the
# test run, thread by thread with what each waits in, before they are
# stopped: the log, printed then, names the test that started and never
# ended, and what it was waiting on.
# LINUX_TARGET_BOUND, in seconds, moves it (to see the snapshot, say).
target_bound=${LINUX_TARGET_BOUND:-600}
case $target_bound in '' | *[!0-9]*) fail "LINUX_TARGET_BOUND must be a number of seconds" ;; esac
run_target() {
    swift test --package-path "$package" --skip-build --filter "^$1\." >"$2" 2>&1 &
    test_pid=$!
    waited=0
    while kill -0 "$test_pid" 2>/dev/null && [ $waited -lt $target_bound ]; do
        sleep 1
        waited=$((waited + 1))
    done
    if kill -0 "$test_pid" 2>/dev/null; then
        {
            echo "test-linux-display: $1 still running after ${target_bound}s; the processes under it:"
            # The descendants of the run, found from every process's parent,
            # then listed a thread to a line. Not the user's whole list: a
            # desktop's is a thousand lines of other programs.
            ps -u "$(id -u)" -o pid=,ppid= | awk -v root="$test_pid" '
                { parent[$1] = $2 }
                END {
                    for (pid in parent) {
                        for (up = pid; up != "" && up != 0 && up != 1; up = parent[up])
                            if (up == root) { print pid; break }
                    }
                }' >"$2.pids"
            ps -Lo pid,lwp,ppid,stat,etime,wchan:28,args -p "$(paste -sd, "$2.pids")"
        } >>"$2" 2>&1
        # SwiftPM passes the signal on to the test process it started.
        kill -TERM "$test_pid" 2>/dev/null
        sleep 10
        kill -KILL "$test_pid" 2>/dev/null
    fi
    wait "$test_pid"
}

run_tests() {
    targets=${LINUX_TEST_TARGETS:-}
    [ -n "$targets" ] || fail "LINUX_TEST_TARGETS is empty"
    if [ "$mode" = headless ]; then
        # Only a skip for want of `terminal-cli` fails: the build before
        # this made it, so a skip means the tests could not find it.
        not_allowed='skipped: "build terminal-cli first"'
    else
        # The real app — the product's own entry point, driven through the
        # `terminal` command and launched a second time onto the first
        # (AppEndToEndTests) — is opt-in; here there is a display for it, so
        # it runs.
        export TERMINAL_E2E_APP="$package/.build/debug/terminal-linux" TERMINAL_E2E_DISPLAY="$DISPLAY"
    fi
    failed=
    for target in $targets; do
        log="$root/logs/$target.log"
        echo "== $target"
        run_target "$target" "$log"
        status=$?
        cat "$log"
        [ $status -eq 0 ] || failed="$failed $target"
        # A filter that matches nothing — a target renamed in Package.swift
        # but not on disk — exits 0 having run nothing, and says only
        # "No matching test cases were run". A target passes only with a
        # test run of at least one test.
        if ! grep -qE 'Test run with [1-9][0-9]* tests?' "$log"; then
            say "$target ran no test"
            failed="$failed $target(no-tests)"
        fi
        if [ "$mode" = headless ]; then
            skips=$(grep -F "$not_allowed" "$log")
        else
            # The app's end-to-end suite is opt-in, but turned on above.
            skips=$(grep -E '(Suite|Test) .* skipped' "$log" | grep -vE "$opt_in_skips"
                grep -F 'skipped: "set TERMINAL_E2E_APP and TERMINAL_E2E_DISPLAY"' "$log")
        fi
        if [ -n "$skips" ]; then
            say "$target skipped what it must not, with display ${DISPLAY:-none}:"
            printf '%s\n' "$skips" >&2
            failed="$failed $target(skipped)"
        fi
    done
}

# The pane checks: the pieces below the app driven in real windows on this
# display, each a program of its own that proves the display is a private
# server of this user's before it opens anything. After the test targets,
# in the same run, so they share its display, bus and throwaway directories,
# and run whether or not a suite failed. Each is bounded twice, by itself
# (`--quit-after`, or the renderer's own 30 s) and from outside, and passes
# only on exit status 0 with its summary's verdict line `PASSED`.
run_pane_checks() {
    checks=${LINUX_PANE_CHECKS:-}
    [ -n "$checks" ] || fail "LINUX_PANE_CHECKS is empty"
    for check in $checks; do
        program="$package/.build/debug/$check"
        log="$root/logs/$check.log"
        echo "== $check"
        case $check in
            pane-gl-renderer-check) set -- ;;
            pane-pointer-check) set -- --nested-display "$DISPLAY" --quit-after 240 ;;
            pane-clipboard-check) set -- --display "$DISPLAY" --quit-after 180 ;;
            shell-sessions-check) set -- --display "$DISPLAY" --quit-after 120 ;;
            *) fail "no way to run the pane check $check" ;;
        esac
        if [ ! -x "$program" ]; then
            say "no $check at $program: build it first"
            failed="$failed $check(missing)"
            continue
        fi
        timeout 300 "$program" "$@" >"$log" 2>&1
        status=$?
        cat "$log"
        if [ $status -ne 0 ] || ! grep -qx PASSED "$log"; then
            say "$check failed (exit $status); its log is $log"
            failed="$failed $check"
        fi
    done
}

run_check() {
    program="$package/.build/debug/terminal-linux-check"
    [ -x "$program" ] || fail "no check program at '$program': build it first"
    # Bounded twice: by the check itself, which then reports what it was
    # waiting on, and from outside, should it hang before it can.
    if [ "$mode" = smoke ]; then
        export SHELL_CHECK_ONLY=smoke
        bound=300
    else
        bound=3600
    fi
    log="$root/logs/check-$mode.log"
    timeout $((bound + 60)) "$program" --shell-check --nested-display "$DISPLAY" \
        --shots-dir "$root/shots" --quit-after $bound >"$log" 2>&1
    status=$?
    cat "$log"
    [ $status -eq 0 ] && grep -qx PASSED "$log" || fail "the $mode check failed (exit $status); its log is $log"
}

case $mode in
    headless)
        run_tests
        [ -z "$failed" ] || fail "failed:$failed"
        ;;
    tests)
        run_tests
        run_pane_checks
        [ -z "$failed" ] || fail "failed:$failed"
        ;;
    installed)
        # Both, whether or not the first passed: the package is the same
        # release, shipped another way.
        failed=
        sh "$repository/scripts/test-installed-linux.sh" || failed="$failed installed"
        sh "$repository/scripts/test-deb-linux.sh" || failed="$failed deb"
        [ -z "$failed" ] || fail "the installed release failed:$failed"
        ;;
    *) run_check ;;
esac
say "$mode passed; its files are in $root"
