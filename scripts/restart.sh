#!/usr/bin/env bash
set -e

# TBD restart script
# Rebuilds, restarts daemon and app. Sessions survive: each runs in its own pty
# holder, which the new daemon re-adopts.
#
# Usage:
#   scripts/restart.sh          # rebuild + restart everything
#   scripts/restart.sh --app    # restart app only (no rebuild, no daemon restart)
#   scripts/restart.sh --daemon # restart daemon only (no rebuild, no app restart)
#   scripts/restart.sh --quick  # skip rebuild, restart everything
#   scripts/restart.sh --dry-run # print install-ready/not-install-ready decision, touch nothing
#   scripts/restart.sh --wip    # force install even if on a WIP branch
#   scripts/restart.sh --release # build/launch optimized (-c release) instead of debug
#   TBD_INSTALL_WIP=1 scripts/restart.sh # same as --wip
#   TBD_KEEP_DSYM=1 scripts/restart.sh   # keep the build's .dSYM bundles (see below)

SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
if [ "$SCRIPT_DIR" = "${BASH_SOURCE[0]}" ]; then
    SCRIPT_DIR="."
fi
SCRIPT_DIR="$(cd "$SCRIPT_DIR" && pwd)"

# The shell that installs this bundle defines the PATH contract for every TBD
# process launched from it. Reject a missing contract before any build or
# installation work begins.
# shellcheck source=/dev/null
source "$SCRIPT_DIR/restart-environment-lib.sh"
require_restart_path "${PATH-}"

# Bundle assembly, signing, installation and app process control. Shared with
# scripts/update.sh so both installers produce the same bundle.
# shellcheck source=/dev/null
source "$SCRIPT_DIR/restart-bundle-lib.sh"

REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

app_only=false
daemon_only=false
skip_build=false
dry_run=false
force_wip=false
build_config=debug

for arg in "$@"; do
    case "$arg" in
        --app) app_only=true ;;
        --daemon) daemon_only=true ;;
        --quick) skip_build=true ;;
        --dry-run) dry_run=true ;;
        --wip) force_wip=true ;;
        --release) build_config=release ;;
    esac
done

# Everything downstream (bundle assembly, daemon launch, pgrep patterns)
# derives from BUILD_DIR, so pointing it at the release layout is the whole
# of --release. Set after arg parsing since the flag decides it.
BUILD_DIR="$REPO_ROOT/.build/$build_config"

# Check TBD_INSTALL_WIP env var as well
if [ -n "${TBD_INSTALL_WIP:-}" ]; then
    force_wip=true
fi

# MARK: - WIP Guard
#
# Install-ready builds (clean install-affecting paths + HEAD on/before main)
# install to /Applications and restart the shared daemon. WIP builds warn and
# launch from .build only. Escape hatch: --wip / TBD_INSTALL_WIP=1. Helpers
# live in a sourceable lib so they can be unit-tested
# (scripts/restart-guard-lib.test.sh).
source "$REPO_ROOT/scripts/restart-guard-lib.sh"

# Determine install strategy and possibly print dry-run summary.
build_is_install_ready=false
install_to_applications=true

if ! is_build_install_ready; then
    build_is_install_ready=false
    if [ "$force_wip" = false ]; then
        install_to_applications=false
    fi
else
    build_is_install_ready=true
fi

if [ "$dry_run" = true ]; then
    if [ "$build_is_install_ready" = true ]; then
        echo "INSTALL-READY: Install-affecting paths are clean and HEAD is on/before main."
        echo "Would install to /Applications and restart daemon."
    else
        echo "NOT INSTALL-READY: WIP branch or dirty install-affecting paths."
        if [ "$force_wip" = true ]; then
            echo "Would install to /Applications and restart daemon (--wip override)."
        else
            echo "Would SKIP /Applications install and daemon restart."
            echo "Would launch app from .build/$build_config/TBD.app instead."
        fi
    fi
    exit 0
fi

# Print warning if not install-ready (unless --wip forces it).
if [ "$build_is_install_ready" = false ] && [ "$force_wip" = false ]; then
    warn_wip_build
fi

# MARK: - Opportunistic background disk reclaim
#
# Every restart is a good moment to garbage-collect stale .build directories
# across all worktrees (scripts/reclaim-build.sh) — it's already safe to run
# at any time (skips active builds and anything touched <10 min ago), and
# RECLAIM_EXCLUDE_PATH pins this worktree out of the sweep entirely, so the
# reclaim can never race the swift build it overlaps (a ≥48h-stale .build
# here — a revived dormant worktree — would otherwise be Tier-2 eligible at
# plan time, before the new build has touched it). So kick it off now,
# before the build below, so the two overlap instead of the reclaim adding
# to wall-clock time. Fully async and fire-and-forget: never
# blocks restart.sh, never fails it, and outlives this script (and the
# terminal). nohup alone is sufficient detachment here: this shell is
# non-interactive (job control / monitor mode is off, so the child is never
# tied to a terminal job), nohup makes it immune to SIGHUP, and all three
# fds are redirected away from the terminal. Silent — output appends to
# ~/Library/Logs/tbd-reclaim-build.log, the same file the hourly launchd
# agent writes to. Opt out with TBD_SKIP_RECLAIM=1.
RECLAIM_SCRIPT="$REPO_ROOT/scripts/reclaim-build.sh"
if [ -z "${TBD_SKIP_RECLAIM:-}" ] && [ -x "$RECLAIM_SCRIPT" ]; then
    RECLAIM_EXCLUDE_PATH="$REPO_ROOT" nohup "$RECLAIM_SCRIPT" >> "$HOME/Library/Logs/tbd-reclaim-build.log" 2>&1 < /dev/null &
fi

# MARK: - Opportunistic background scratchpad sweep
#
# Same fire-and-forget contract as the reclaim above: remove orphaned Claude
# Code per-worktree scratchpads under /private/tmp/claude-<uid> whose worktree
# is gone and which have been untouched for days (scripts/sweep-scratchpads.sh).
# Shares the reclaim log file and the TBD_SKIP_RECLAIM opt-out.
SWEEP_SCRIPT="$REPO_ROOT/scripts/sweep-scratchpads.sh"
if [ -z "${TBD_SKIP_RECLAIM:-}" ] && [ -x "$SWEEP_SCRIPT" ]; then
    nohup "$SWEEP_SCRIPT" >> "$HOME/Library/Logs/tbd-reclaim-build.log" 2>&1 < /dev/null &
fi

# MARK: - Build
#
# The shared clang/Swift module cache is NOT selected here. scripts/swift-safe
# points every governed compile at it, so `build`, `test` and `run` all plan
# identically. Passing the flags from here as well is how that agreement was
# lost before: SwiftPM bakes the cache path into .build/debug.yaml at plan
# time, so a tree that alternated between this script and the wrapper fully
# recompiled on every transition, in both directions. See
# docs/specs/2026-08-30-shared-module-cache-design.md.

# Everything below this point ships what is in .build/<config> — it assembles
# the bundle, copies it over /Applications/TBD.app, and restarts the shared
# daemon. So a build that did not succeed must stop the script here, before
# any of that. The status of the governed build is CAPTURED, never read
# through a pipe: `scripts/swift-safe … | tail -3` reports tail's status
# (always 0), so `set -e` never fires and a build that compiled nothing is
# indistinguishable from one that succeeded — which is how an 1800s lock
# timeout (exit 75) once relaunched the app and daemon machine-wide from
# stale binaries. run_governed_build keeps the output trimming and returns
# the real status; see scripts/restart-build-lib.sh (harness:
# scripts/restart-build-lib.test.sh). `--quick`/`--skip-build` is unaffected:
# shipping the existing binaries is the point there, and no build was
# attempted to have a status.
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/restart-build-lib.sh"

# Stamp the build identity BEFORE the compiler runs, so the sidecar beside a
# binary always names the tree that binary came from. A build that skips this
# (a tree with no git HEAD) leaves no sidecar, and the loader falls back to the
# worktree's own HEAD — see docs/updating.md.
if ! write_build_identity "$REPO_ROOT" "$BUILD_DIR" "$build_config"; then
    echo "warning: build identity not stamped — binaries will report a fallback identity" >&2
fi

if [ "$skip_build" = false ]; then
    echo "Building..."
    t0=$SECONDS
    # Build the runtime PRODUCTS rather than the whole package.
    #
    # A whole-package build compiles the test targets too, and
    # Tests/DaemonTestSupport does `@testable import TBDDaemonLib`, which needs
    # testability enabled. Debug builds enable it by default; release builds
    # do NOT, so `swift build -c release` always fails with
    # ModuleNotTestable — after having already linked both products. That
    # made --release look like it worked (correct binaries on disk) while
    # reporting failure, and it is why the exit code below could not be
    # checked before this change.
    #
    # SwiftPM honors only the LAST --product, so each is its own invocation.
    # The list is RUNTIME_PRODUCTS in restart-bundle-lib.sh, shared with
    # scripts/update.sh: the daemon, the app, and every helper the daemon
    # looks for beside its own binary (see the list for what each one does
    # when it is missing). The test targets are scripts/test.sh's job, not
    # the restart path's.
    #
    # run_governed_build captures scripts/swift-safe's real status, trims the
    # output to its last few lines, and explains a non-zero status in
    # swift-safe's own vocabulary. Piping the build straight into `tail` would
    # make the pipeline's status `tail`'s (always 0) — the very
    # status-discarding bug the lib exists to prevent. The status is kept
    # rather than flattened to 1, so a caller can still tell "nothing was
    # compiled, retry later" (75/76) from "the compiler said no".
    build_status=0
    for product in "${RUNTIME_PRODUCTS[@]}"; do
        run_governed_build "$REPO_ROOT" \
            -c "$build_config" --product "$product" || build_status=$?
        # The rest would build behind the same machine-global lock and scroll
        # the failure off the screen, and the restart below is abandoned
        # either way.
        [ "$build_status" -eq 0 ] || break
    done
    echo "  Build: $((SECONDS - t0))s"

    # Stop on a failed build. Previously the build was piped straight to
    # `tail`, discarding its status, so a broken build fell through to the
    # bundle assembly and daemon restart and silently relaunched the STALE
    # binary — a failed build that looked like a successful restart.
    # run_governed_build has already said what went wrong and that nothing was
    # shipped, so this only has to stop.
    [ "$build_status" -eq 0 ] || exit "$build_status"

    # Drop the debug .dSYM bundles in .build (up to ~900 MB, most of it the
    # test bundle's, which test.sh's link writes): lldb reads the same DWARF
    # from the .o files through the binary's debug map, and nothing ships them.
    # Never fails the restart; skipped under CI, with TBD_KEEP_DSYM=1, and
    # while another build in this worktree is still running. See
    # scripts/dsym-prune-lib.sh.
    # shellcheck source=/dev/null
    source "$REPO_ROOT/scripts/dsym-prune-lib.sh"
    prune_debug_dsyms "$REPO_ROOT" || true
fi

# MARK: - Assemble TBD.app bundle
#
# The assembly, signing and installation live in scripts/restart-bundle-lib.sh
# so scripts/update.sh produces the same bundle from the update clone. See
# that file for why the bundle exists (LaunchServices needs a real .app to
# deliver tbd:// URLs), why its binary is a hard link, and why installing to
# /Applications is what makes notification permissions stick.

# The build may have created .build/<config> for the first time, in which case
# the stamp above deferred. Stamp now, before the bundle copies the sidecar in.
if [ ! -f "$BUILD_DIR/TBDBuildIdentity.json" ]; then
    write_build_identity "$REPO_ROOT" "$BUILD_DIR" "$build_config" || true
fi

BUNDLE_DIR="$(bundle_dir_for_build "$BUILD_DIR")"
assemble_app_bundle "$REPO_ROOT" "$BUILD_DIR" "$PATH"

# Conditionally sign + install to /Applications (only if install-ready or --wip).
# For WIP builds not install-ready, we'll skip this and launch from .build/debug instead.
INSTALLED_BUNDLE="/Applications/TBD.app"
BUNDLED_EXEC_PATH="$INSTALLED_BUNDLE/Contents/MacOS/TBDApp"
APP_EXEC_PATTERN=""
# The unescaped path APP_EXEC_PATTERN matches, for the lines that report a stop.
APP_EXEC_PATH=""

# THIS worktree's bundle binary, resolved and escaped for end-anchored
# pgrep/pkill. Needed on both paths: it's the launch target on the WIP path,
# and on the install path it identifies a leftover WIP instance launched from
# this worktree's .build bundle before the install. Never matches sibling
# worktrees — their bundles live under their own paths.
WORKTREE_EXEC_PATH="$(resolve_exec_path "$BUNDLE_DIR/Contents/MacOS/TBDApp")"
WORKTREE_EXEC_PATTERN="$(escape_exec_pattern "$WORKTREE_EXEC_PATH")"

if [ "$install_to_applications" = true ]; then
    sign_app_bundle "$BUNDLE_DIR"
    install_app_bundle "$BUNDLE_DIR" "$INSTALLED_BUNDLE"

    # The running TBDApp's command line is the installed bundle's binary, since
    # we launch from /Applications below. Match against that for pgrep/pkill so
    # we only ever affect THIS worktree's running TBDApp (it's the one that most
    # recently won /Applications). Sibling worktrees launched from their own
    # .build/.../TBD.app would not match.
    APP_EXEC_PATTERN="$(escape_exec_pattern "$BUNDLED_EXEC_PATH")"
    APP_EXEC_PATH="$BUNDLED_EXEC_PATH"
else
    # WIP build: skip /Applications install, launch from .build/debug instead.
    # We launch via `open "$BUNDLE_DIR"` below, so the running process's
    # command line is the bundle binary (.../TBD.app/Contents/MacOS/TBDApp),
    # not the unwrapped swift-build output. Match pgrep/pkill against the
    # resolved bundle path so the end-anchored pattern actually hits.
    APP_EXEC_PATTERN="$WORKTREE_EXEC_PATTERN"
    APP_EXEC_PATH="$WORKTREE_EXEC_PATH"
fi

# MARK: - Seed the tmux fallback

# Record this shell's tmux for the leftover-tmux probe, which reads the saved
# path only for the binary's name, unless a usable one is already saved. Runs
# on every path, --daemon-only included: the daemon reads the file whatever
# this run restarts.
seed_tmux_fallback "${TBD_HOME:-$HOME/tbd}"

# MARK: - Stopping the app

# How long the app gets to exit on SIGTERM before it is killed, in seconds.
# The app is a viewer that holds no session, so it has nothing to finish; the
# grace only spares it a SIGKILL while it tears down its windows.
APP_STOP_GRACE=5

# How the last stop_app_and_report call ended: one of stop_app_process's
# outcome words.
last_stop_outcome=none

# True once the stop of the app at APP_EXEC_PATTERN found one: anything but
# `none`, so an app that was, or (`unknown`) may have been, running there. The
# EXIT trap goes by it, and only by it, because that is the app the trap
# launches. The leftover WIP instance stop_apps also stops does not count:
# with only that one running, a relaunch would open $INSTALLED_BUNDLE, which
# nobody had open.
app_was_stopped=false

# Stop the app whose command line is exactly <pattern>, wait for it to exit,
# and say how that went, naming <exec_path> where the line needs to say which
# app. Never fails the restart: an app that survives SIGKILL, or that pgrep
# cannot say is gone, is reported and the restart goes on. Nothing running
# gets no line, because it is the usual answer for the leftover-WIP stop below
# and would print on every restart.
#
#   stop_app_and_report <pattern> <exec_path>
stop_app_and_report() {
    last_stop_outcome="$(stop_app_process "$1" "$APP_STOP_GRACE")" || true
    if [ "$last_stop_outcome" = none ]; then
        return 0
    fi
    echo "  $(describe_app_stop "$last_stop_outcome" "$APP_STOP_GRACE" "$2")"
}

# Every app this restart replaces: the running TBDApp, and on a full install
# also a leftover WIP instance launched from THIS worktree's own .build bundle
# before the install, or two TBDApp processes survive. Matched end-anchored
# against resolved exec paths, so this never touches swift build subprocesses,
# editors, or sibling worktrees whose command line contains "TBDApp". On the
# WIP path the two patterns are identical, so the second stop is skipped.
stop_apps() {
    stop_app_and_report "$APP_EXEC_PATTERN" "$APP_EXEC_PATH"
    if [ "$last_stop_outcome" != none ]; then
        app_was_stopped=true
    fi
    if [ "$install_to_applications" = true ] && [ -n "$WORKTREE_EXEC_PATTERN" ] \
        && [ "$WORKTREE_EXEC_PATTERN" != "$APP_EXEC_PATTERN" ]; then
        stop_app_and_report "$WORKTREE_EXEC_PATTERN" "$WORKTREE_EXEC_PATH"
    fi
}

# When this run restarts both, the app goes before the daemon. An app still
# running when the daemon restarts reconnects to the new daemon and
# re-attaches the session it has on screen; the app restart below then kills
# it, and the new daemon keeps that dead viewer's claim on the session's
# terminal, refusing the relaunched app's attach.
#
# The EXIT trap is what keeps that from costing the app: if anything between
# here and the launch below stops the script (set -e is on), the trap launches
# it anyway, so a restart never ends with an app it stopped not started again.
# It owes that only when the stop found the app the trap launches, the one at
# $INSTALLED_BUNDLE (app_was_stopped). With none running there, the launch
# below still starts one, as a full restart always has, but an exit before it
# leaves the machine as the run found it rather than opening an app nobody
# had open.
app_relaunch_pending=false
relaunch_app_on_exit() {
    [ "$app_relaunch_pending" = true ] || return 0
    app_relaunch_pending=false
    echo "Relaunching the app stopped before the daemon restart..."
    launch_app_bundle "$INSTALLED_BUNDLE" "$PATH" /tmp/tbdapp.log \
        || echo "  ERROR: could not launch $INSTALLED_BUNDLE" >&2
}
app_stopped_early=false
if [ "$app_only" = false ] && [ "$daemon_only" = false ] && [ "$install_to_applications" = true ]; then
    trap relaunch_app_on_exit EXIT
    echo "Stopping app before the daemon..."
    stop_apps
    app_stopped_early=true
    if [ "$app_was_stopped" = true ]; then
        app_relaunch_pending=true
    fi
fi

# MARK: - Restart Daemon

# How long the restart waits, in seconds, for the old daemon to exit and the
# new one to answer, one budget across both. The new daemon gives the old one
# 35 seconds at most (DaemonHandover.termBudget and killBudget) and then has
# its own startup to finish.
DAEMON_HANDOVER_TIMEOUT=60

# How long one `daemon status` probe of the new daemon may take, in seconds,
# before it is cut off. The CLI has no timeout of its own, and a daemon that
# accepts a connection and never replies would otherwise hold the restart.
DAEMON_PROBE_TIMEOUT=5

if [ "$app_only" = false ] && [ "$install_to_applications" = true ]; then
    # The app checks the installed CLI (~/.local/bin/tbd) against the TBDCLI
    # beside the daemon it talks to. Re-link an existing hard link there to
    # this build's TBDCLI, which is already in $BUILD_DIR, BEFORE the handover:
    # the app records the install whenever a new daemon first answers it, and
    # a re-link made after that answer would leave the record on the old file.
    # If the handover then fails, the CLI is a build ahead of the daemon and
    # the app asks about it at its next check. Only in this branch, which
    # starts a daemon from $BUILD_DIR — --daemon and --quick included, the
    # latter from the binaries already there. --app starts no daemon, and a WIP
    # build that skips the daemon restart leaves the shared daemon on another
    # build's CLI. Only for the default TBD_HOME, too: a sandboxed instance
    # (TBD_HOME pointing anywhere else) must not re-point the developer's
    # global `tbd`. Never fails the restart (relink_installed_cli,
    # restart-bundle-lib.sh).
    if is_default_tbd_home "${TBD_HOME:-}" "$HOME"; then
        cli_outcome="$(relink_installed_cli "$(default_cli_install_path)" "$BUILD_DIR/TBDCLI")"
        [ -z "$cli_outcome" ] || echo "  CLI: $cli_outcome"
    else
        echo "  CLI: not re-linked; TBD_HOME is not the default home"
    fi

    # The daemon is replaced by a handover, as `tbd update` replaces it: the
    # new daemon starts with TBD_HANDOVER_FROM_PID naming the old one, writes
    # its own pid over the pid file, retires the old daemon, and binds its
    # sockets only once the old one has exited. Nothing here signals the old
    # daemon or removes its files. The pid file names a live daemon
    # throughout, so the app's watchdog, which starts a daemon of its own
    # when the socket is missing and the pid file names none, never runs a
    # second daemon beside the new one; and the old daemon's teardown is over
    # before the new one binds anything it could unlink.
    #
    # restart_daemon_by_handover (scripts/restart-bundle-lib.sh) is the whole
    # step: it reads the pid file under TBD_HOME, where the daemon and the CLI
    # look, waits for the old daemon's exit and then for `daemon status`, and
    # returns non-zero, having stopped the new daemon, when the app must not
    # go on.
    #
    # It launches the daemon through TBD Server when the new daemon says
    # daemon_launch_helper_enabled is on, so install this build's helper
    # first, under TBD_HOME/helper/<version>, when that version is missing.
    # Never fails the restart (install_launch_helper): without the helper the
    # daemon launches directly.
    helper_outcome="$(install_launch_helper "${TBD_HOME:-$HOME/tbd}" "$BUILD_DIR/TBDServer" \
        "$REPO_ROOT/Sources/TBDServer/Info.plist")" || true
    echo "  Helper: $helper_outcome"
    restart_daemon_by_handover "${TBD_HOME:-$HOME/tbd}" "$BUILD_DIR/TBDDaemon" /tmp/tbdd.log \
        "$DAEMON_HANDOVER_TIMEOUT" "$DAEMON_PROBE_TIMEOUT" "$BUILD_DIR/TBDCLI" daemon status --json \
        || exit 1
elif [ "$app_only" = false ] && [ "$install_to_applications" = false ]; then
    echo "(Skipping daemon restart for WIP worktree)"
fi

# MARK: - Restart App

if [ "$daemon_only" = false ]; then
    # Already stopped above when this run restarted the daemon too.
    if [ "$app_stopped_early" = false ]; then
        echo "Stopping app..."
        stop_apps
    fi

    # The launch below is the relaunch the EXIT trap was holding in reserve.
    app_relaunch_pending=false
    echo "Starting app..."
    if [ "$install_to_applications" = true ]; then
        # Launch from /Applications (install-ready or --wip override)
        launch_app_bundle "$INSTALLED_BUNDLE" "$PATH" /tmp/tbdapp.log
    else
        # Launch from .build/<config> (WIP worktree, no install to /Applications)
        launch_app_bundle "$BUNDLE_DIR" "$PATH" /tmp/tbdapp.log
    fi

    # `open` returns immediately after asking LaunchServices to spawn the app.
    # Give it a moment, then verify the process is alive.
    sleep 0.5
    if APP_PID="$(app_process_pid "$APP_EXEC_PATTERN")"; then
        if [ "$install_to_applications" = true ]; then
            echo "  App launched from /Applications (PID $APP_PID) — logs: /tmp/tbdapp.log"
        else
            echo "  App launched from .build/$build_config (PID $APP_PID) — logs: /tmp/tbdapp.log"
        fi
    else
        echo "  ERROR: App failed to launch. Last lines of /tmp/tbdapp.log:"
        tail -20 /tmp/tbdapp.log
    fi
fi

if [ "$install_to_applications" = false ] && [ "$daemon_only" = false ]; then
    echo ""
    echo "Note: Deep links (tbd://) will NOT route to this app. Restart the"
    echo "intended worktree to make it the handler for tbd:// URLs."
fi

echo "Done. Sessions kept running in their pty holders."
