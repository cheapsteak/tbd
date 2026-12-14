#!/usr/bin/env bash
# TBD update script — move the whole installation to the latest main.
#
# `tbd update` is a thin wrapper that execs this file out of the running
# daemon's source worktree. The procedure itself lives here, in user-land,
# because the policy in it is the part most likely to want changing: how many
# sessions to wake at once, whether to restart the app, which configuration to
# build. See docs/updating.md for the operator's view and
# docs/specs/2026-09-04-automatic-version-updates-design.md for why.
#
# Usage:
#   scripts/update.sh              # build the latest main and hand the fleet over
#   scripts/update.sh --check      # report how far behind the daemon is, then stop
#   scripts/update.sh --dry-run    # fetch and build, install nothing
#   scripts/update.sh --debug      # build the debug configuration
#   scripts/update.sh --no-app     # leave the running app alone
#   scripts/update.sh --no-wake    # install, but wake no parked session
#   scripts/update.sh --wake-only  # wake recovery-parked sessions, update nothing
#   scripts/update.sh --auto       # non-interactive; what the daemon launches
#   scripts/update.sh --remote <url>  # fetch from this URL instead of the default
#   scripts/update.sh --from-release  # install CI's published build instead of compiling

# MARK: - Constants
#
# The theories of this procedure, all in one place. An operator changes any of
# them by editing this file; none needs a rebuild, a migration, or a setting.

# How many `claude --resume` respawns may start at once, and how long to leave
# between batches. Three matches the app's wakeAllBatchSize. N simultaneous
# respawns have taken this machine down twice (#284, #367), which is the whole
# reason the wake is paced rather than a loop.
WAKE_CONCURRENCY=3
WAKE_STAGGER_SECONDS=2

# Where the update clone, the log and the lock live. A dedicated clone, not a
# worktree of anyone's checkout: it must not appear in a `git worktree list`,
# must not be reaped by scripts/reclaim-build.sh, and must be safe to
# `checkout --detach` at any moment.
UPDATE_HOME="${TBD_HOME:-$HOME/tbd}/updates"

# Release, because this is the installation an operator lives in rather than a
# dev loop. `--debug` overrides it.
BUILD_CONFIG=release

# How long the handover gets, in seconds: for the predecessor daemon to exit
# and the successor to report itself, one budget across both. The successor
# gives its predecessor 35 seconds at most before it gives up, and a cold
# start behind a release build has taken tens of seconds; two minutes is
# generously past the two together and still bounded.
HANDOVER_TIMEOUT=120

# How long one `tbd daemon status` may take, in seconds, before it is cut off.
# The CLI has no timeout of its own, so a daemon that accepts a connection and
# never replies would otherwise hold the run, and the handover's budget with
# it, for as long as it pleases.
STATUS_PROBE_TIMEOUT=10

# How long a successor that has to be stopped gets to exit on SIGTERM before
# it is killed, in seconds. It only runs on the failure path, so it is short:
# the process being stopped has already missed a two-minute deadline.
HANDOVER_STOP_GRACE=5

# How long the app gets to exit on SIGTERM before it is killed, in seconds.
# The app is a viewer that holds no session, so it has nothing to finish; the
# grace only spares it a SIGKILL while it tears down its windows.
APP_STOP_GRACE=5

# How long nothing may move the installed app bundle after the app has
# exited, in seconds. When an app quits, macOS 27 reads its bundle at the
# installed path to decide whether it may stay in the background, and a bundle
# that is missing or half-copied at that instant gets every process in the
# app's coalition force-quit, sessions included (see
# stop_app_before_handover). That first check has come within about 160 ms of
# the quit in every run measured, and the force-quit about a second after it,
# so three seconds is a wide margin. Every step that moves the bundle while an
# exit of the app may still be checked waits on it (wait_out_app_exit_checks):
# the rollback after a failed handover, which can fail within milliseconds of
# the app stop, and the install of a run that finds the app still down after
# an earlier run stopped it.
# TBD_UPDATE_APP_EXIT_SETTLE_SECONDS overrides it for one run; the test
# harness sets it to 0.
APP_EXIT_SETTLE_SECONDS=3

# When macOS checks a quit app's bundle a second time, in seconds after the
# app exited. When an app exits and leaves processes in its coalition,
# loginwindow asks Background Task Management whether it may stay in the
# background, and if that first check allows it, asks again about 31 seconds
# after the exit, unless the app has been launched again by then: a relaunch
# ends loginwindow's tracking of the earlier exit. The second check reads the
# bundle at the installed path just as the first does, for up to about 200
# ms, and a failed read there gets the coalition force-quit the same way. So
# nothing renames the installed bundle from two seconds before this mark
# until three seconds after it (app_exit_check_wait), which covers the
# whole-second rounding of the clock, the check landing a few hundred
# milliseconds after the mark, and the length of the read. Two adjacent
# renames shrink the moment the path is empty, but they cannot protect a read
# already in progress. Measured in the field.
# TBD_UPDATE_APP_EXIT_RECHECK_SECONDS overrides it for one run; a value that
# is not a whole number of seconds reads as 31.
APP_EXIT_RECHECK_SECONDS=31

# Where the new binaries come from. `build` compiles them here, as every update
# always has. `release` downloads the build the release workflow published for
# a commit on main, verifies it, and installs that instead, so the update
# spends no local CPU on the compile. Shipped as `build`: installing binaries
# this machine did not compile replaces a load-bearing path, so it soaks
# opt-in first. Graduation is flipping this constant. An operator opts in
# without editing it — the update clone is checked out afresh by every update,
# so an edit here would not survive — with, in order of precedence:
#   --from-release                          this run only
#   TBD_UPDATE_SOURCE=release               this environment
#   echo release > ~/tbd/updates/update-source   every run, `auto` included
# See docs/specs/2026-09-23-release-pipeline-design.md.
UPDATE_SOURCE_DEFAULT=build

# The rolling prerelease the release workflow publishes to. Its tag is moved to
# each newly published commit, so it doubles as the ref the daemon's update
# check compares against while the source is `release`.
RELEASE_TAG=main-builds

# How many commits back along main's first-parent history to look for a
# published build when the head has none yet — a push whose build is still
# running, or one CI cancelled because a newer push superseded it. It must
# stay below the number of commits the release keeps assets for (RELEASE_KEEP,
# 20, in scripts/ci/publish-release.sh), so every commit the walk can reach
# still has its asset. At roughly 140 pushes to main a month, 10 commits is
# about two days of main; a machine further behind than that is better served
# by a local build of the head than by an older binary.
# shellcheck disable=SC2034 # read by scripts/update-release-lib.sh
RELEASE_WALKBACK=10

# The workflow a verified attestation must name as its signer.
# shellcheck disable=SC2034 # read by scripts/update-release-lib.sh
RELEASE_WORKFLOW_PATH=.github/workflows/release.yml

# MARK: - Derived paths

UPDATE_SRC="$UPDATE_HOME/src"
UPDATE_LOG="$UPDATE_HOME/update.log"
# The full compiler output of the latest run's builds, overwritten per run.
# update.log carries only the first errors and a pointer here.
UPDATE_BUILD_LOG="$UPDATE_HOME/build.log"
UPDATE_LOCK="$UPDATE_HOME/update.lock"
# The successor's first `tbd daemon status` answer, read by wait_for_handover
# and removed once read.
HANDOVER_STATUS_FILE="$UPDATE_HOME/handover-status.json"
TBD_HOME_DIR="${TBD_HOME:-$HOME/tbd}"
DAEMON_PID_FILE="$TBD_HOME_DIR/tbdd.pid"
DAEMON_LOG="/tmp/tbdd.log"
APP_LOG="/tmp/tbdapp.log"
INSTALLED_BUNDLE="/Applications/TBD.app"
PREVIOUS_BUNDLE="$UPDATE_HOME/previous/TBD.app"
# Where an existing CLI install is re-linked. Empty means
# default_cli_install_path from restart-bundle-lib.sh, which main sources and
# restart.sh shares; a test points it at a scratch path instead.
CLI_INSTALL_PATH=""
PREBUILT_HOME="$UPDATE_HOME/prebuilt"
UPDATE_SOURCE_FILE="$UPDATE_HOME/update-source"
# The ref the daemon's update check compares against. Written by this script
# from the resolved update source: present and naming the release tag while
# the source is `release`, absent (the daemon then reads main) otherwise.
CHECK_REF_FILE="$UPDATE_HOME/check-ref"
# The exit of an app a run stopped, for as long as macOS may still check it,
# so that a later run that finds the app still down keeps its renames clear
# of that check too. See record_app_exit.
APP_EXIT_FILE="$UPDATE_HOME/app-exit"

UPDATE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# MARK: - Options (set by parse_args)

OPT_CHECK=false
OPT_DRY_RUN=false
OPT_DEBUG=false
OPT_NO_APP=false
OPT_NO_WAKE=false
OPT_WAKE_ONLY=false
OPT_AUTO=false
OPT_REMOTE=""
OPT_FROM_RELEASE=false

usage() {
    cat << 'EOF'
Usage: tbd update [options]

Builds the latest main out of place and hands the running installation over to
it without killing live sessions. Sessions the new daemon's startup reconcile
parks anyway are woken afterwards, a few at a time.

Options:
  --check          Report the running daemon's commit against the latest main
                   and exit. Changes nothing.
  --dry-run        Fetch and build, then stop. Installs nothing, hands nothing
                   over, and leaves the running installation untouched.
  --debug          Build the debug configuration instead of release.
  --no-app         Leave the running TBDApp alone: it is neither stopped for
                   the handover nor restarted. The daemon still hands over.
  --no-wake        Do not wake sessions the new daemon parked.
  --wake-only      Wake recovery-parked sessions against the daemon that is
                   already running. Builds and installs nothing.
  --auto           Non-interactive. Logs to the update log only, and refuses
                   to run while another update holds the lock.
  --from-release   Install the build CI published for the newest commit on
                   main that has one, verified, instead of compiling. Falls
                   back to a local build when none is published.
  --remote <url>   Fetch from this URL instead of the daemon worktree's
                   upstream (else origin) remote.
  --help           Show this message.

Log:   ~/tbd/updates/update.log
Clone: ~/tbd/updates/src
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --check) OPT_CHECK=true ;;
            --dry-run) OPT_DRY_RUN=true ;;
            --debug) OPT_DEBUG=true ;;
            --no-app) OPT_NO_APP=true ;;
            --no-wake) OPT_NO_WAKE=true ;;
            --wake-only) OPT_WAKE_ONLY=true ;;
            --auto) OPT_AUTO=true ;;
            --remote)
                shift
                OPT_REMOTE="${1-}"
                if [ -z "$OPT_REMOTE" ]; then
                    echo "error: --remote needs a URL" >&2
                    return 2
                fi
                ;;
            --remote=*) OPT_REMOTE="${1#--remote=}" ;;
            --from-release) OPT_FROM_RELEASE=true ;;
            --help|-h) usage; return 10 ;;
            *)
                echo "error: unknown option $1" >&2
                usage >&2
                return 2
                ;;
        esac
        shift
    done

    if [ "$OPT_DEBUG" = true ]; then
        BUILD_CONFIG=debug
    fi
    return 0
}

# MARK: - Logging

# Every step is timestamped into the update log. Under --auto the daemon has
# already pointed our stdout at that same file, so printing as well would
# double every line.
log() {
    local ts line
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    line="[$ts] $*"
    mkdir -p "$UPDATE_HOME" 2>/dev/null || true
    printf '%s\n' "$line" >> "$UPDATE_LOG" 2>/dev/null || true
    if [ "$OPT_AUTO" = false ]; then
        printf '%s\n' "$line"
    fi
}

# A failure is a log line plus a non-zero status. Named log_error rather than
# `fail` so a test harness that sources this file can keep its own assertion
# helpers without shadowing it.
#
# Nothing is written to stderr under --auto: the daemon points our stdout and
# stderr at the same log file `log` appends to, so a second copy through that
# inherited descriptor would duplicate the line, and a descriptor opened
# without O_APPEND writes at its own offset rather than the file's end.
log_error() {
    log "ERROR: $*"
    return 1
}

# MARK: - Lock

# True when the lock file exists and names a process that is still running. A
# lock left by a crashed run names a pid that is gone and is taken over.
lock_is_live() {
    local lock_file="${1-}"
    local pid
    [ -f "$lock_file" ] || return 1
    pid="$(lock_holder_pid "$lock_file")"
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null
}

# The pid named in a lock file, or nothing.
lock_holder_pid() {
    head -1 "${1-}" 2>/dev/null | tr -dc '0-9'
}

# The create IS the decision. Under `set -C` bash opens the redirection target
# with O_EXCL, so of any number of runs starting at once — a manual
# `tbd update` racing the daemon's auto-launch — exactly one create succeeds
# and every loser sees a file that is already there. A check followed by a
# separate write would let two callers both pass the check and the second
# clobber the first, and both would then build and install against the same
# clone.
#
# True when a takeover mutex directory is old enough to be suspect and its
# creator is gone. Never true for a young directory, and never true while the
# pid in `owner` is still running.
takeover_mutex_is_abandoned() {
    local dir="${1-}" owner
    [ -d "$dir" ] || return 1
    [ -n "$(find "$dir" -maxdepth 0 -mmin +1 2>/dev/null)" ] || return 1
    owner="$(head -1 "$dir/owner" 2>/dev/null | tr -dc '0-9')"
    [ -z "$owner" ] && return 0
    ! kill -0 "$owner" 2>/dev/null
}

# Taking over a stale lock has two requirements the create alone cannot meet,
# and each gets its own atomic primitive.
#
# The lock path must never be vacant. If a takeover removed the lock, or moved
# it aside and put it back, a third run's noclobber create could land in that
# gap and believe it holds an exclusive lock while somebody else believes the
# same. So the replacement is a rename over the path: the temp file is written
# beside the lock as `<lock>.new.<pid>` and `mv`d onto it, and rename(2)
# replaces the entry atomically — every create attempt in flight either sees
# the old file or the new one, and none of them ever sees nothing there.
#
# Only one run at a time may replace it. Deciding a lock is stale and then
# replacing it is a read followed by a write, and two runs can both read the
# same dead pid. The takeover critical section is guarded by `mkdir` on
# `<lock>.takeover`, which is atomic on every filesystem worth having: whoever
# creates the directory owns the right to replace the lock, and re-reads it
# inside the section, so a lock that turned live in the meantime is refused
# rather than stolen. Runs that lose the mkdir go back to the create.
#
# An abandoned mutex must not deadlock every later run, and a live one must
# never be taken from under its holder. The directory records its creator's
# pid in `owner` the instant it exists, and is reclaimed only when it is older
# than a minute AND that pid is gone (or was never written, which is a run
# that died between the mkdir and the write). The critical section is a read
# and a rename, so a minute is generous — but a holder stalled inside it by a
# suspended machine or a hung filesystem still owns the section for as long
# as its process lives.
# The create itself IS the decision for the ordinary path. Under `set -C` bash
# opens the redirection target with O_EXCL, so of any number of runs starting
# at once — a manual `tbd update` racing the daemon's auto-launch — exactly one
# create succeeds and every loser sees a file that is already there. A check
# followed by a separate write would let two callers both pass the check and
# the second clobber the first, and both would then build and install against
# the same clone.
#
# A lock naming THIS process is one we already hold. `exec` keeps the pid, so
# the self-re-exec in maybe_reexec arrives here still holding it; the
# alternative — releasing before the exec — opens a window in which a second
# update can start against the same clone.
acquire_lock() {
    local holder attempt takeover_dir tmp_lock
    mkdir -p "$UPDATE_HOME" || return 1

    takeover_dir="$UPDATE_LOCK.takeover"
    attempt=0
    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))

        if ( set -C; printf '%s\n' "$$" > "$UPDATE_LOCK" ) 2>/dev/null; then
            UPDATE_LOCK_HELD=true
            return 0
        fi

        holder="$(lock_holder_pid "$UPDATE_LOCK")"
        if [ "$holder" = "$$" ]; then
            UPDATE_LOCK_HELD=true
            return 0
        fi
        if lock_is_live "$UPDATE_LOCK"; then
            log_error "another update is already running (pid $holder). Its log is $UPDATE_LOG"
            return 1
        fi

        # Stale: a dead pid, or garbage with no pid in it at all. Reclaim a
        # mutex left behind by a run that died mid-takeover: old by `find
        # -mmin` (the portable age test; BSD and GNU `stat` disagree on their
        # flags) and with a creator that is no longer running.
        if takeover_mutex_is_abandoned "$takeover_dir"; then
            rm -rf "$takeover_dir" 2>/dev/null || true
        fi
        # Losing the mutex means another run is replacing the lock right now.
        # Give it a moment and go back to the create, which is what decides.
        if ! mkdir "$takeover_dir" 2>/dev/null; then
            sleep 0.1
            continue
        fi
        printf '%s\n' "$$" > "$takeover_dir/owner" 2>/dev/null || true

        # Inside the critical section. Re-read: the lock we judged stale may
        # have been replaced by the run that held the mutex before us.
        holder="$(lock_holder_pid "$UPDATE_LOCK")"
        if [ ! -f "$UPDATE_LOCK" ]; then
            # Released rather than replaced. The create is the way in.
            rm -rf "$takeover_dir" 2>/dev/null || true
            continue
        fi
        if [ "$holder" = "$$" ]; then
            rm -rf "$takeover_dir" 2>/dev/null || true
            UPDATE_LOCK_HELD=true
            return 0
        fi
        if lock_is_live "$UPDATE_LOCK"; then
            rm -rf "$takeover_dir" 2>/dev/null || true
            log_error "another update is already running (pid $holder). Its log is $UPDATE_LOG"
            return 1
        fi

        # Only the mutex holder writes a `.new.<pid>` file, so while we hold
        # it every such file is a stray from a run killed between its write
        # and its rename. Sweep them here rather than name a reconciler for a
        # file that only ever exists inside this critical section.
        for tmp_lock in "$UPDATE_LOCK".new.*; do
            [ -e "$tmp_lock" ] && rm -f "$tmp_lock"
        done
        tmp_lock="$UPDATE_LOCK.new.$$"
        if ! printf '%s\n' "$$" > "$tmp_lock" 2>/dev/null ||
            ! mv "$tmp_lock" "$UPDATE_LOCK" 2>/dev/null; then
            rm -f "$tmp_lock"
            rm -rf "$takeover_dir" 2>/dev/null || true
            continue
        fi
        rm -rf "$takeover_dir" 2>/dev/null || true
        UPDATE_LOCK_HELD=true
        return 0
    done

    log_error "could not take the update lock at $UPDATE_LOCK"
    return 1
}

release_lock() {
    if [ "${UPDATE_LOCK_HELD:-false}" = true ]; then
        rm -f "$UPDATE_LOCK"
        UPDATE_LOCK_HELD=false
    fi
}

# Set once main knows where the clone's .build/release is; the exit trap
# reconciles ~/tbd/updates/prebuilt only after that point, under the lock.
PREBUILT_RECONCILE_LINK=""
PREBUILT_START_LIVE=""

# Every exit from a run that took the lock: relaunch an app the run stopped
# and never brought back, reconcile the prebuilt trees, remove the copy of the
# running scripts, then drop the lock. Whatever branch the run left by — a dry
# run, a failed build, a failed handover, a verification failure, a completed
# install — nothing it downloaded outlives it unless it is now what
# .build/release points at.
on_update_exit() {
    # Main relaunches the app itself on every return it expects. This catches
    # the ones it does not — an exit from inside a step, or a signal — so no
    # run ends with the app stopped for a handover and never started again.
    # Except while the installation is moving: an exit then can leave the
    # installed bundle and the daemon on different builds, and launching an
    # app into that could pair a new app with an old daemon. That exit is
    # reported instead.
    if [ "$INSTALL_IN_FLIGHT" = true ]; then
        report_interrupted_install
    else
        relaunch_stopped_app || true
    fi
    if [ -n "$PREBUILT_RECONCILE_LINK" ]; then
        reconcile_prebuilt "$PREBUILT_HOME" "$PREBUILT_RECONCILE_LINK" "$PREBUILT_START_LIVE" \
            || log "WARNING: could not reconcile $PREBUILT_HOME"
    fi
    remove_running_snapshot
    release_lock
}

# MARK: - Reading the running daemon

# One field out of a JSON object, by dotted path. Empty output and a non-zero
# status when the path is absent or the input is not JSON, so a caller can tell
# "no daemon" from "daemon with no build identity".
json_field() {
    local path="${2-}"
    printf '%s' "${1-}" | python3 -c '
import json, sys
path = sys.argv[1].split(".")
try:
    value = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for key in path:
    if not isinstance(value, dict) or key not in value:
        sys.exit(1)
    value = value[key]
if value is None:
    sys.exit(1)
if isinstance(value, bool):
    print("true" if value else "false")
else:
    print(value)
' "$path" 2>/dev/null
}

# Cut off after STATUS_PROBE_TIMEOUT seconds (run_with_time_limit, from
# scripts/restart-bundle-lib.sh, which main sources first).
daemon_status_json() {
    run_with_time_limit "$STATUS_PROBE_TIMEOUT" tbd daemon status --json 2>/dev/null
}

# The worktree a daemon executable was built from: the parent of its `.build`
# directory. Used when the daemon reports no build identity, which is every
# daemon built before the sidecar existed.
worktree_from_executable() {
    local exec_path="${1-}"
    case "$exec_path" in
        */.build/*) printf '%s\n' "${exec_path%%/.build/*}" ;;
        *) return 1 ;;
    esac
}

# Where the running daemon came from. The build identity is authoritative; the
# executable path is the fallback.
resolve_source_worktree() {
    local status_json="${1-}"
    local worktree exec_path
    worktree="$(json_field "$status_json" buildIdentity.sourceWorktree)"
    if [ -n "$worktree" ]; then
        printf '%s\n' "$worktree"
        return 0
    fi
    exec_path="$(json_field "$status_json" executablePath)"
    [ -n "$exec_path" ] || return 1
    worktree_from_executable "$exec_path"
}

# --remote wins, then the source worktree's `upstream`, then its `origin`. An
# update clone that already exists keeps its own origin, so a machine whose
# daemon worktree has gone away still updates.
resolve_remote_url() {
    local worktree="${1-}"
    local override="${2-}"
    local url
    if [ -n "$override" ]; then
        printf '%s\n' "$override"
        return 0
    fi
    for remote in upstream origin; do
        if [ -n "$worktree" ] \
            && url="$(git -C "$worktree" remote get-url "$remote" 2>/dev/null)" \
            && [ -n "$url" ]; then
            printf '%s\n' "$url"
            return 0
        fi
    done
    if [ -d "$UPDATE_SRC/.git" ] \
        && url="$(git -C "$UPDATE_SRC" remote get-url origin 2>/dev/null)" \
        && [ -n "$url" ]; then
        printf '%s\n' "$url"
        return 0
    fi
    return 1
}

# MARK: - The update clone

ensure_clone() {
    local remote_url="${1-}"
    [ -n "$remote_url" ] || return 1
    mkdir -p "$UPDATE_HOME" || return 1

    if [ ! -d "$UPDATE_SRC/.git" ]; then
        log "cloning $remote_url into $UPDATE_SRC"
        git clone --no-checkout "$remote_url" "$UPDATE_SRC" >/dev/null 2>&1 \
            || { log_error "could not clone $remote_url"; return 1; }
    else
        # Repoint an existing clone if the resolved remote moved.
        local current
        current="$(git -C "$UPDATE_SRC" remote get-url origin 2>/dev/null || true)"
        if [ -n "$current" ] && [ "$current" != "$remote_url" ]; then
            log "update clone origin moves from $current to $remote_url"
            git -C "$UPDATE_SRC" remote set-url origin "$remote_url" || return 1
        fi
    fi
}

fetch_latest() {
    log "fetching origin/main"
    git -C "$UPDATE_SRC" fetch --quiet origin main \
        || { log_error "could not fetch origin main"; return 1; }
    git -C "$UPDATE_SRC" checkout --quiet --detach origin/main \
        || { log_error "could not check out origin/main"; return 1; }
}

# MARK: - Self re-exec

# This script and the libraries it sources, directly or through another
# library: the files whose fetched copy, differing from the running one, hands
# the run over to the fetched script.
REEXEC_SCRIPTS=(update.sh restart-bundle-lib.sh restart-environment-lib.sh restart-build-lib.sh update-release-lib.sh)

# A private copy of REEXEC_SCRIPTS as this run loaded them. Empty until
# snapshot_running_scripts makes it.
RUNNING_SNAPSHOT=""

# Copy REEXEC_SCRIPTS out of the tree this run loaded them from, before the
# fetch can rewrite them. On any installation that has updated before, that
# tree is the update clone itself — the running daemon was built there — and
# fetch_latest checks the clone out in place: from then on the files there are
# the fetched ones, and comparing against them compares the fetched copy with
# itself.
#
# Under $TMPDIR, never ~/tbd, and removed on every way out: by on_update_exit,
# or by maybe_reexec on its way into the fetched script, which clears that trap.
snapshot_running_scripts() {
    local name
    RUNNING_SNAPSHOT="$(mktemp -d "${TMPDIR:-/tmp}/tbd-update-running.XXXXXX")" \
        || { log_error "could not make a directory for a copy of the running scripts"; return 1; }
    for name in "${REEXEC_SCRIPTS[@]}"; do
        # A file this tree lacks stays absent, which should_reexec reads as
        # nothing to compare.
        [ -f "$UPDATE_SCRIPT_DIR/$name" ] || continue
        cp "$UPDATE_SCRIPT_DIR/$name" "$RUNNING_SNAPSHOT/$name" \
            || { log_error "could not copy the running $name"; return 1; }
    done
}

remove_running_snapshot() {
    if [ -n "$RUNNING_SNAPSHOT" ]; then
        rm -rf "$RUNNING_SNAPSHOT"
        RUNNING_SNAPSHOT=""
    fi
}

# The procedure updates itself: when the fetched copy of this script differs
# from the one running, hand over to the fetched one. The env marker keeps it
# to a single hop, so a script that keeps differing (a checkout the fetch
# cannot reach, a filesystem that rewrites bytes) cannot loop.
should_reexec() {
    local fetched="${1-}"
    local running="${2-}"
    [ "${TBD_UPDATE_REEXEC:-}" != "1" ] || return 1
    [ -f "$fetched" ] || return 1
    [ -f "$running" ] || return 1
    ! cmp -s "$fetched" "$running"
}

maybe_reexec() {
    # The libraries this script sources count as much as the script: main
    # read them before the fetch, so a change that lands only in one of them —
    # the product list in restart-bundle-lib.sh, say — would otherwise run the
    # old copy against the new sources with nothing to trigger the hop. Each
    # fetched file is compared with the copy of what was running, not with the
    # file it was loaded from, which the fetch may have just rewritten.
    local name
    for name in "${REEXEC_SCRIPTS[@]}"; do
        if should_reexec "$UPDATE_SRC/scripts/$name" "$RUNNING_SNAPSHOT/$name"; then
            log "re-exec: the fetched $name differs from the running one"
            # Carry the lock across. `exec` replaces the image but keeps the
            # pid, so the file already names the process that is about to run;
            # clearing the trap stops the outgoing image from deleting it on
            # the way out. With the trap gone, removing the copy of the running
            # scripts falls to this image; the fetched script makes its own.
            trap - EXIT
            remove_running_snapshot
            TBD_UPDATE_REEXEC=1 exec bash "$UPDATE_SRC/scripts/update.sh" "$@"
        fi
    done
}

# MARK: - Build

# Explain a failed build in update.log (and on stderr when a person is
# watching), then point at the full output in $UPDATE_BUILD_LOG. The compiler's
# first `error:` lines are the part a reader needs; the last lines of SwiftPM's
# output rarely are. Status 75 is scripts/swift-safe's "never got the
# machine-wide build slot" — nothing was compiled, so it is reported as a wait
# that ran out, not as a compile failure.
report_build_failure() {
    local product="$1" status="$2" build_out="$3"
    local excerpt line
    if [ "$status" -eq 75 ]; then
        excerpt="$(printf '%s\n' "$build_out" | tail -3)"
        log_error "build of $product timed out waiting for the build slot (scripts/swift-safe exited 75): nothing was compiled; another build held the slot. Retry once it is free"
    else
        excerpt="$(printf '%s\n' "$build_out" | grep -m 10 'error:')"
        [ -n "$excerpt" ] || excerpt="$(printf '%s\n' "$build_out" | tail -20)"
        log_error "build of $product failed (exit $status)"
    fi
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        # Into update.log only; a watching person gets the line on stderr.
        OPT_AUTO=true log "  $line"
        if [ "$OPT_AUTO" = false ]; then
            printf '  %s\n' "$line" >&2
        fi
    done <<< "$excerpt"
    log "full build output: $UPDATE_BUILD_LOG"
    log_error "the running installation is untouched"
    return 0
}

build_products() {
    local repo_root="${1-}"
    shift
    local product build_out
    # The products to build: the arguments, else every runtime product. A
    # release install passes only the ones the download does not carry.
    local products=("$@")
    [ "${#products[@]}" -gt 0 ] || products=("${RUNTIME_PRODUCTS[@]}")

    # The shared clang/Swift module cache is NOT selected here.
    # scripts/swift-safe points every governed compile at it, so this script,
    # scripts/restart.sh and scripts/test.sh all plan identically. Naming it a
    # second time is how that agreement gets lost: SwiftPM bakes the path into
    # the build plan, so two callers that spell it differently make every
    # transition between them a full recompile. See
    # docs/specs/2026-08-30-shared-module-cache-design.md.

    # SwiftPM honors only the last --product, so these are separate
    # invocations. The list is RUNTIME_PRODUCTS in restart-bundle-lib.sh, shared
    # with scripts/restart.sh; it includes TBDCLI because `tbd update` is run
    # through that binary, and an update that leaves the CLI behind reports a
    # version it is not.
    local status
    mkdir -p "$UPDATE_HOME" 2>/dev/null || true
    : > "$UPDATE_BUILD_LOG" 2>/dev/null || true
    for product in "${products[@]}"; do
        log "building $product ($BUILD_CONFIG)"
        # Capture the status, THEN print. Piping the build into `tail` would
        # make the pipeline's status tail's, which is always zero.
        status=0
        build_out="$( (cd "$repo_root" && scripts/swift-safe build \
                -c "$BUILD_CONFIG" --product "$product") 2>&1 )" || status=$?
        {
            printf '=== %s (%s) ===\n' "$product" "$BUILD_CONFIG"
            printf '%s\n' "$build_out"
        } >> "$UPDATE_BUILD_LOG" 2>/dev/null || true
        if [ "$status" -ne 0 ]; then
            report_build_failure "$product" "$status" "$build_out"
            return 1
        fi
        printf '%s\n' "$build_out" | tail -2 | while IFS= read -r line; do
            [ -n "$line" ] && log "  $line"
        done
    done
}

# MARK: - Keeping the previous app bundle

# Put the bundle an earlier update kept back at $PREVIOUS_BUNDLE from the
# discard sibling, where a keep cut short between its two renames leaves it:
# it renames the earlier kept bundle to the discard sibling, then the whole
# new copy from the partial sibling into its place. Only that state is put
# back — nothing at $PREVIOUS_BUNDLE, the partial sibling still there, and a
# discard tree that looks whole (app_bundle_looks_whole, the check
# put_back_outgoing_app_bundle makes) — because a discard tree with no
# partial beside it is one a delete was
# working through. Called at the start of every keep, before the siblings
# are cleared, and by the report of an interrupted run. Non-zero, with a
# warning naming where the bundle is, when the rename back fails.
put_back_discarded_kept_bundle() {
    local keep_dir discard
    keep_dir="$(dirname "$PREVIOUS_BUNDLE")"
    discard="$keep_dir/.TBD.app.discard"
    if [ -e "$PREVIOUS_BUNDLE" ] || [ ! -d "$keep_dir/.TBD.app.partial" ] ||
        ! app_bundle_looks_whole "$discard"; then
        return 0
    fi
    if ! mv "$discard" "$PREVIOUS_BUNDLE"; then
        log "WARNING: the bundle an earlier update kept is at $discard, and could not be moved back to $PREVIOUS_BUNDLE"
        return 1
    fi
    log "put back $PREVIOUS_BUNDLE from $discard, where an interrupted keep had left it"
}

# The fields of a build identity that tell one build from another, as
# `<commit>|<sourceWorktree>|<dirty>`, read from <json>, or from the object at
# <field> in it. A clean tree builds the same thing every time, so builtAt is
# left out for one. A dirty tree's changes are not in the identity, so two
# builds of it can differ in anything: <dirty> is then `true@<builtAt>`, and
# `true@` when the identity names no build time, which matches no build
# (same_build, is_daemons_build). Non-zero, with nothing printed, when it
# names no commit.
#
#   build_key_of <json> [<field>]
build_key_of() {
    local json="${1-}" at="${2:+$2.}" commit dirty
    commit="$(json_field "$json" "${at}commit")" && [ -n "$commit" ] || return 1
    dirty="$(json_field "$json" "${at}dirty")"
    [ "$dirty" != true ] || dirty="true@$(json_field "$json" "${at}builtAt")"
    printf '%s|%s|%s\n' "$commit" "$(json_field "$json" "${at}sourceWorktree")" "$dirty"
}

# The build key (build_key_of) of a bundle's Contents/TBDBuildIdentity.json,
# or of <sidecar>.
#
#   bundle_build_key <dir> [<sidecar>]
bundle_build_key() {
    build_key_of "$(cat "${2:-${1-}/Contents/TBDBuildIdentity.json}" 2>/dev/null)"
}

# The build configuration (release or debug) a bundle's identity records.
# Non-zero, with nothing printed, when it records none, as a stamp written
# before the configuration was recorded does.
#
#   bundle_configuration <dir>
bundle_configuration() {
    local configuration
    configuration="$(json_field "$(cat "${1-}/Contents/TBDBuildIdentity.json" 2>/dev/null)" configuration)" &&
        [ -n "$configuration" ] && printf '%s\n' "$configuration"
}

# True when two bundles are the same build (bundle_build_key) in the same
# build configuration (bundle_configuration): same commit, source worktree,
# dirty flag and configuration, and for a dirty build the same build time,
# so a restart.sh build of the same commit, another build of a dirty tree,
# or a debug build of a release one, is another build. False when either
# names no commit or no configuration, so a bundle stamped before the
# configuration was recorded is kept rather than taken for this run's build,
# and false for a dirty build that names no build time.
same_build() {
    local key configuration
    key="$(bundle_build_key "${1-}")" && [ "${key%|true@}" = "$key" ] &&
        configuration="$(bundle_configuration "${1-}")" &&
        [ "$key" = "$(bundle_build_key "${2-}")" ] &&
        [ "$configuration" = "$(bundle_configuration "${2-}")" ]
}

# True when <dir> holds the build the daemon reported when the run began
# (RUNNING_BUILD): the same commit, source worktree and dirty flag, and for
# a dirty build the same build time, or the same commit when the daemon did
# not report the worktree or the dirty flag. False when its build is unknown
# (RUNNING_BUILD empty), or is a dirty one with no build time.
#
#   is_daemons_build <dir> [<sidecar>]
is_daemons_build() {
    local key
    key="$(bundle_build_key "$@")" || return 1
    case "$RUNNING_BUILD" in
        "" | *"|true@") return 1 ;;
        *"||"* | *"|") [ "${key%%|*}" = "${RUNNING_BUILD%%|*}" ] ;;
        *) [ "$key" = "$RUNNING_BUILD" ] ;;
    esac
}

# A build key as the report prints it: the commit, then the worktree it was
# built from and whether that was dirty, with the build time of a dirty
# build, when the key says.
build_text() {
    local commit="${1%%|*}" rest="${1#*|}" worktree dirty="" built
    worktree="${rest%|*}"
    built="${rest##*|}"
    case "$built" in
        true@?*) dirty=", dirty, built ${built#true@}" ;;
        true*) dirty=", dirty" ;;
    esac
    printf '%s%s%s\n' "$commit" "${worktree:+ from $worktree}" "$dirty"
}

# The build at <dir> as the report prints it (build_text): `none` when
# nothing is there, `unreadable` when its identity names no commit.
#
#   describe_build <dir> [<sidecar>]
describe_build() {
    local key
    [ -e "${1-}" ] || { echo none; return 0; }
    key="$(bundle_build_key "$@")" || { echo unreadable; return 0; }
    build_text "$key"
}

# Keep a copy of the installed bundle at $UPDATE_HOME/previous/TBD.app. Two
# jobs: it is what a failed handover puts back, and it is the fastest route to
# the previous build afterwards — a reinstall with no rebuild (see
# docs/updating.md).
#
# A copy of the bundle while it is still installed, not a move of the bundle
# once the install has replaced it: a keep that fails then fails before
# anything in /Applications has moved, and the kept bundle is never left
# half-moved across volumes. Where both paths share a volume the copy is an
# APFS clone and costs nothing. main runs it while the app is still running,
# and the app is unaffected.
#
# Nothing is kept, and a bundle an earlier update kept is left where it is,
# in three cases:
#
#   - nothing is installed;
#   - the installed bundle already is the build in <new_bundle>
#     (same_build): a copy of the build being installed is no way back, and
#     kept in place of the earlier bundle it would erase what may be the way
#     back to the build the daemon runs. A run cut short after its swap
#     leaves that, and so does a re-run over a completed update;
#   - the installed bundle is not the daemon's build and the kept one is
#     (is_daemons_build, by RUNNING_BUILD, which main sets before the
#     install). A run cut short after its swap leaves that too, when a newer
#     commit has landed before the retry: copied over the kept bundle, the
#     build it cut short would erase the one bundle that matches the daemon
#     still running. A failed handover would then put that build back in
#     front of the daemon, and a successor would read it at the kept path,
#     where it looks for the build it replaced.
#
# Whether a failed handover then puts anything back is roll_back_bundle's to
# decide, by which bundle matches the daemon.
#
#   keep_installed_bundle [<installed_bundle>] [<new_bundle>]
keep_installed_bundle() {
    local installed_bundle="${1:-$INSTALLED_BUNDLE}"
    local new_bundle="${2-}"
    local keep_dir partial discard moved_aside=false
    BUNDLE_STASHED=false
    # First, whatever happens next, the earlier kept bundle a keep cut short
    # between its two renames left at the discard sibling goes back to its
    # name, before anything below clears that sibling. When it cannot, that
    # sibling holds the only copy, which the clearing below would delete, so
    # the run installs nothing.
    if ! put_back_discarded_kept_bundle; then
        log_error "could not keep a copy of $installed_bundle at $PREVIOUS_BUNDLE without deleting the bundle an earlier update kept — installing nothing"
        return 1
    fi
    if [ ! -d "$installed_bundle" ]; then
        log "nothing installed at $installed_bundle — keeping no previous bundle"
        return 0
    fi
    if same_build "$installed_bundle" "$new_bundle"; then
        log "$installed_bundle is already the build this run installs — keeping no copy of it"
        return 0
    fi
    if ! is_daemons_build "$installed_bundle" && is_daemons_build "$PREVIOUS_BUNDLE"; then
        log "$installed_bundle is build $(describe_build "$installed_bundle"), not build $(build_text "$RUNNING_BUILD"), which the daemon runs and $PREVIOUS_BUNDLE holds — keeping no copy of it, so the kept bundle stays the daemon's build"
        return 0
    fi
    keep_dir="$(dirname "$PREVIOUS_BUNDLE")"
    if ! mkdir -p "$keep_dir"; then
        log_error "could not make $keep_dir — installing nothing"
        return 1
    fi
    # A half-copied previous is worse than none: the recovery steps and
    # docs/updating.md send the operator to it. So the copy goes to a sibling
    # and is renamed into place only once whole, and the bundle it replaces
    # is renamed away before it is deleted, so that a run cut short anywhere
    # here leaves at $PREVIOUS_BUNDLE the earlier kept bundle, whole, or
    # nothing. Nothing only between the two renames, with the earlier kept
    # bundle whole at the discard sibling, which the report of the
    # interruption or the next keep puts back first
    # (put_back_discarded_kept_bundle). The next keep then clears whatever
    # either sibling still holds, which makes it their reclaimer.
    partial="$keep_dir/.TBD.app.partial"
    discard="$keep_dir/.TBD.app.discard"
    rm -rf "$partial" "$discard"
    # A leftover the rm could not remove would make cp copy into it, or mv
    # move into it.
    if [ -e "$partial" ] || [ -e "$discard" ] ||
        ! copy_app_bundle "$installed_bundle" "$partial"; then
        rm -rf "$partial"
        log_error "could not keep a copy of $installed_bundle at $PREVIOUS_BUNDLE — installing nothing"
        return 1
    fi
    if [ -e "$PREVIOUS_BUNDLE" ]; then
        if ! mv "$PREVIOUS_BUNDLE" "$discard"; then
            rm -rf "$partial"
            log_error "could not keep a copy of $installed_bundle at $PREVIOUS_BUNDLE — installing nothing"
            return 1
        fi
        moved_aside=true
    fi
    if ! mv "$partial" "$PREVIOUS_BUNDLE"; then
        # The earlier kept bundle goes back to its own name. The run installs
        # nothing, so it is still the operator's route back, and left at the
        # discard name the next keep would delete it. The partial goes only
        # after: until then an exit here leaves the state
        # put_back_discarded_kept_bundle recognises, and a rename back that
        # fails leaves it for the next keep to try again.
        if [ "$moved_aside" = true ] && [ ! -e "$PREVIOUS_BUNDLE" ] &&
            ! mv "$discard" "$PREVIOUS_BUNDLE"; then
            log "WARNING: the bundle an earlier update kept is at $discard, and could not be moved back to $PREVIOUS_BUNDLE"
        else
            rm -rf "$partial"
        fi
        log_error "could not keep a copy of $installed_bundle at $PREVIOUS_BUNDLE — installing nothing"
        return 1
    fi
    rm -rf "$discard"
    BUNDLE_STASHED=true
    log "kept the previous app bundle at $PREVIOUS_BUNDLE"
}

# True once keep_installed_bundle has copied the installed bundle to
# $PREVIOUS_BUNDLE in this run, so the bundle there is the one this run
# replaced. roll_back_bundle puts that bundle back by it when neither bundle
# is the daemon's build, and put_back_after_failed_swap says by it who kept
# the bundle it points at.
BUNDLE_STASHED=false

# Put the kept bundle back in place of the new one, by the same staged swap an
# install makes (install_app_bundle), which also tells LaunchServices, and
# spend the kept copy. roll_back_bundle calls it when the kept bundle is the
# one that matches the daemon still running, or is the bundle this run
# replaced.
#
# It waits out macOS's checks of the app's exit before anything moves
# (wait_out_app_exit_checks). The app this run stopped is still down: a
# handover can fail within milliseconds of the stop, while macOS reads the
# installed bundle for the exit, and anywhere in its two-minute budget,
# including about APP_EXIT_RECHECK_SECONDS after the stop, when macOS reads
# it again.
#
# The spent copy is removed as keep_installed_bundle removes the one it
# replaces: renamed to the discard sibling first and deleted there, so a
# delete cut short leaves nothing partial at $PREVIOUS_BUNDLE, where the
# recovery steps send the operator. The next keep clears the discard sibling.
# A rename that fails leaves the copy whole where it is. A swap that leaves
# nothing installed gets the second try and the warning an install's does
# (put_back_after_failed_swap).
#
# A registration with LaunchServices that fails is no failed restore: the
# bundle is back, and only its tbd:// routing and icon may lag. But the line
# that reports the restore says so (APP_BUNDLE_REGISTERED).
restore_previous_bundle() {
    local installed_bundle="${1:-$INSTALLED_BUNDLE}"
    local discard status=0
    if [ ! -d "$PREVIOUS_BUNDLE" ]; then
        log_error "no previous app bundle to restore at $PREVIOUS_BUNDLE"
        return 1
    fi
    wait_out_app_exit_checks "putting the previous app bundle back at $installed_bundle"
    install_app_bundle "$PREVIOUS_BUNDLE" "$installed_bundle" || status=$?
    if [ "$status" -ne 0 ]; then
        [ "$status" -ne 2 ] || put_back_after_failed_swap "$installed_bundle"
        log_error "could not put the previous app bundle back from $PREVIOUS_BUNDLE"
        return 1
    fi
    discard="$(dirname "$PREVIOUS_BUNDLE")/.TBD.app.discard"
    rm -rf "$discard"
    # A discard the rm could not remove would make mv move the copy into it.
    if [ ! -e "$discard" ] && mv "$PREVIOUS_BUNDLE" "$discard"; then
        rm -rf "$discard"
    fi
    if [ "$APP_BUNDLE_REGISTERED" = true ]; then
        log "restored previous app bundle"
    else
        log "restored previous app bundle, but LaunchServices could not register it, so tbd:// links may not reach it and its icon may be stale"
    fi
}

# True once a failed install (install_new_bundle) or handover
# (roll_back_bundle) has left at $INSTALLED_BUNDLE no bundle that matches the
# daemon: the new build, because no bundle of the daemon's build could be put
# back, or nothing at all. main reads it before relaunching the app it
# stopped: launched from there, that app would drive the old daemon, or start
# the new one if none is running, which is the mismatch the rollback exists
# to prevent.
BUNDLE_RESTORE_FAILED=false

# The rollback of the bundle after a failed handover. It puts back the bundle
# of the build the daemon reported when the run began (RUNNING_BUILD), which
# is still the daemon running unless the handover failed after the
# predecessor had exited. It reads each candidate's build identity
# (is_daemons_build):
#
#   - the installed bundle is that build (a re-run over the build the daemon
#     runs): nothing to put back;
#   - the kept bundle is: restore_previous_bundle puts it back;
#   - neither is, but this run kept the bundle (BUNDLE_STASHED): it goes
#     back all the same, with a line saying it does not match, since it is
#     the bundle that was installed when the run began. A daemon that
#     reported no build, a kept bundle that names none, and a daemon whose
#     build was read from its worktree rather than its stamp all land here;
#   - otherwise this run kept nothing, and no bundle of the daemon's build is
#     at hand.
#
# Anything short of a bundle back in front of the daemon is recorded in
# BUNDLE_RESTORE_FAILED, and main leaves the app stopped with the recovery
# steps. What this run installed then stays installed rather than being
# removed: the stopped app already keeps this run from launching it, and
# removing it takes away the bundle the recovery steps tell the operator to
# open once it and the daemon are the same build.
roll_back_bundle() {
    local installed_bundle="${1:-$INSTALLED_BUNDLE}"
    local mismatch="the daemon's build is unknown"
    [ -z "$RUNNING_BUILD" ] ||
        mismatch="neither $installed_bundle nor $PREVIOUS_BUNDLE is build $(build_text "$RUNNING_BUILD"), which the daemon runs"
    if is_daemons_build "$installed_bundle"; then
        log "$installed_bundle is already build $(build_text "$RUNNING_BUILD"), which the daemon runs — nothing to put back"
        return 0
    fi
    if ! is_daemons_build "$PREVIOUS_BUNDLE"; then
        if [ "$BUNDLE_STASHED" != true ]; then
            BUNDLE_RESTORE_FAILED=true
            log_error "no previous app bundle to restore — $mismatch, and this run kept none"
            return 0
        fi
        # A kept copy gone since gets its own error from the restore.
        [ ! -d "$PREVIOUS_BUNDLE" ] ||
            log "$mismatch; putting back the bundle this run replaced, build $(describe_build "$PREVIOUS_BUNDLE")"
    fi
    restore_previous_bundle "$installed_bundle" || BUNDLE_RESTORE_FAILED=true
}

# What a swap that left nothing installed (install_app_bundle's status 2)
# still owes, for the install and the rollback alike. Neither bundle could be
# renamed into place, and an app still running, or just quitting, is in
# front of the empty path: if it quits now, every session can go with it (see
# stop_app_before_handover). Nothing later in the run puts a bundle back, so
# the rename back gets one more try here. When that fails too, it sets
# BUNDLE_RESTORE_FAILED and warns not to quit TBD until a bundle is back,
# naming the quickest whole bundle to put there (app_bundle_looks_whole, the
# test the put-back makes): the one that was installed, renamed back; else
# the one the swap staged, renamed into place, with its build and whether
# the daemon runs it, since during an install it is the new build; else the
# kept bundle, by the documented way, which runs only once the outgoing name
# is free, with its build and whether this run kept it; else, with no whole
# one kept, a build of a TBD checkout.
#
#   put_back_after_failed_swap <installed_bundle>
put_back_after_failed_swap() {
    local installed_bundle="${1-}"
    local outgoing incoming note warning staged kept_by="this run"
    outgoing="$(app_bundle_sibling "$installed_bundle" outgoing)"
    incoming="$(app_bundle_sibling "$installed_bundle" incoming)"
    note="$(put_back_outgoing_app_bundle "$installed_bundle" 2>&1)" || true
    if [ -d "$installed_bundle" ]; then
        discard_app_bundle_sibling "$installed_bundle" incoming || true
        log_error "could not install to $installed_bundle; the bundle that was installed there is back in place, renamed back from $outgoing on a second try"
        return 0
    fi
    [ -z "$note" ] || log "$note"
    BUNDLE_RESTORE_FAILED=true
    log_error "could not install to $installed_bundle, and nothing is installed there now; the bundle that was is at $outgoing — put a bundle back before TBD quits"
    warning="WARNING: nothing is installed at $installed_bundle. Do not quit TBD until a whole bundle is back there: an app that quits in front of a missing bundle can have every agent session force-quit with it."
    if app_bundle_looks_whole "$outgoing"; then
        log "$warning Put back the bundle that was installed with: mv \"$outgoing\" \"$installed_bundle\""
    elif app_bundle_looks_whole "$incoming"; then
        staged="build $(describe_build "$incoming")"
        [ -z "$INSTALLING_BUILD" ] || [ "$(bundle_build_key "$incoming")" != "$INSTALLING_BUILD" ] ||
            staged="the new build, $(build_text "$INSTALLING_BUILD")"
        if is_daemons_build "$incoming"; then
            staged="$staged, which the daemon runs"
        elif [ -n "$RUNNING_BUILD" ]; then
            staged="$staged, not build $(build_text "$RUNNING_BUILD"), which the daemon runs"
        fi
        log "$warning The bundle that was installed, at $outgoing, is not whole, but the one this run staged is ($staged): put it in place with: mv \"$incoming\" \"$installed_bundle\""
    elif ! app_bundle_looks_whole "$PREVIOUS_BUNDLE"; then
        log "$warning Neither the bundle that was installed, at $outgoing, nor the one this run staged, at $incoming, is whole, and no whole bundle is kept at $PREVIOUS_BUNDLE: install one from a TBD checkout with scripts/restart.sh"
    else
        [ "$BUNDLE_STASHED" = true ] || kept_by="an earlier update, not this run"
        log "$warning Neither the bundle that was installed, at $outgoing, nor the one this run staged, at $incoming, is whole, so put back the bundle kept at $PREVIOUS_BUNDLE (build $(describe_build "$PREVIOUS_BUNDLE"), kept by $kept_by) instead: rename the tree at $outgoing away (mv \"$outgoing\" \"$(app_bundle_sibling "$installed_bundle" discard)\"), then follow 'Going back to the previous build' in docs/updating.md"
    fi
}

# Put the new bundle in place, keeping a copy of the one it replaces.
#
#   install_new_bundle <bundle_dir> <installed_bundle>
#
# The first of the three steps that move the installation; main stops the app
# after it and then calls hand_over_to_new_daemon. It runs while the app is
# still running, and it never leaves the installed path without a whole
# bundle, so the app quits in front of one whenever it quits (see
# stop_app_before_handover). When the app is down instead, because an
# earlier run stopped it and never launched it again, the swap first waits
# out macOS's checks of that exit (wait_out_app_exit_checks), which are still
# pending for up to about half a minute after it. A failure leaves the
# installed bundle as it was, so there is nothing to roll back. Clears
# BUNDLE_RESTORE_FAILED, which the one failure that does not leave the
# installed bundle as it was sets: a swap that could put back neither the new
# bundle nor, after a second try, the old one (put_back_after_failed_swap).
install_new_bundle() {
    local bundle_dir="${1-}"
    local installed_bundle="${2-}"
    local note status=0
    BUNDLE_RESTORE_FAILED=false

    # What an interrupted install left beside the installed bundle goes
    # first, so that a bundle one left outgoing, with nothing installed in its
    # place, is back before the keep below looks for what is installed.
    if ! note="$(reclaim_app_bundle_siblings "$installed_bundle")"; then
        log_error "could not clear what an earlier install left beside $installed_bundle — installing nothing"
        return 1
    fi
    [ -z "$note" ] || log "$note"

    # Keeping the previous bundle: a copy, so a failure here has moved
    # nothing.
    keep_installed_bundle "$installed_bundle" "$bundle_dir" || return 1

    # Installing: the new bundle is staged beside the installed one and
    # swapped in by two renames (install_app_bundle). The RUNNING app is
    # untouched — it holds its executable by inode, and the stop that follows
    # finds it by its command line, which still names this path — so this is
    # still reversible until something launches from the new path.
    #
    # It happens BEFORE the handover on purpose. During the socket gap an app
    # may decide the daemon is missing and spawn one (main stops the installed
    # app before the handover, but not under --no-app), and the daemon it
    # spawns is the one named by the bundle's SourceWorktreePath. That must
    # already be the update clone, or a rescue spawn in that window reinstates
    # the old binary underneath the new install.
    #
    # With the app running, or no exit of it recorded, the wait below returns
    # at once; it waits only for a run that finds the app still down after
    # an earlier run stopped it.
    wait_out_app_exit_checks "installing the new app bundle at $installed_bundle"
    install_app_bundle "$bundle_dir" "$installed_bundle" || status=$?
    case "$status" in
        0) return 0 ;;
        2) put_back_after_failed_swap "$installed_bundle" ;;
        *)
            log_error "could not install to $installed_bundle — what was installed there is untouched"
            ;;
    esac
    return 1
}

# Move the fleet onto the new build, putting the previous bundle back if the
# successor daemon never arrives.
#
#   hand_over_to_new_daemon <installed_bundle> <new_daemon>
#
# Sets HANDOVER_STARTED to the moment the handover began, which is the cutoff
# the wake sweep filters parked sessions against, and BUNDLE_RESTORE_FAILED
# when a failure could not be rolled back.
hand_over_to_new_daemon() {
    local installed_bundle="${1-}"
    local new_daemon="${2-}"

    # The handover is the one step with no undo: the predecessor daemon is
    # gone. Everything before it can still be put back, and a handover that
    # never completes does exactly that with the bundle, leaving the operator
    # on the build they started the day with rather than a new app driving an
    # old daemon. The caller relaunches the app it stopped once that worked,
    # and leaves it stopped when it did not (BUNDLE_RESTORE_FAILED).
    HANDOVER_STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if ! handover "$new_daemon"; then
        roll_back_bundle "$installed_bundle"
        return 1
    fi
}

# MARK: - Handover

# True when two paths name the same file after symlink resolution. The daemon
# reports the path it was executed from; ours came out of the build directory,
# which is itself a symlink.
paths_match() {
    local a b
    a="$(/usr/bin/readlink -f "${1-}" 2>/dev/null || printf '%s' "${1-}")"
    b="$(/usr/bin/readlink -f "${2-}" 2>/dev/null || printf '%s' "${2-}")"
    [ -n "$a" ] && [ "$a" = "$b" ]
}

# Wait until the daemon that answers is the successor: the predecessor has
# exited, and `tbd daemon status` then reports the executable just installed.
#
#   wait_for_handover <old_pid> <new_pid> <expected_executable> [timeout] [defer]
#
# The status answer alone cannot say which daemon gave it. A local build runs
# the old and the new daemon from the same file, the update clone's
# .build/release/TBDDaemon, so the predecessor reports the expected path, and
# it goes on answering on its socket for the whole of its shutdown, after it
# has already let go of every session. An app launched on that answer attaches
# to a daemon that refuses it, and the wake stage reads the fleet off a daemon
# on its way out. The successor binds only once its predecessor is gone —
# Daemon.start() retires it before opening the database, let alone the socket
# — so from the predecessor's exit on, the daemon that answers is the
# successor, and the path confirms it serves the build just installed. The
# status reports no pid, which is why the exit is what tells the two apart.
#
# The two phases are wait_for_predecessor_exit and wait_until_daemon_ready
# (scripts/restart-bundle-lib.sh), under one deadline. They are called one at
# a time rather than through the library's wait_for_daemon_handover so that
# each line logged here lands as its phase ends, and update.log times the
# predecessor's exit and the successor's first answer separately. A successor
# that dies ends the wait at once, in either phase: it would never retire the
# predecessor, and the run would otherwise sit out the whole budget with the
# app stopped. Every failure is logged as an error naming what went wrong.
#
# The second phase waits for `tbd daemon status` to answer, each try cut off
# after STATUS_PROBE_TIMEOUT seconds, and reads the path from the answer that
# ended the wait, so one call decides: a second call could fail on its own and
# roll back a successor that is serving. The try that is cut off has to be the
# `tbd` process itself, which is why the probe is a `sh` that execs it with
# its output in HANDOVER_STATUS_FILE, not a shell function whose `tbd` would
# outlive the cut. That file is one fixed path, overwritten by every handover
# and removed once read, so nothing accumulates there.
wait_for_handover() {
    local old_pid="${1:-0}"
    local new_pid="${2-}"
    local expected="${3-}"
    local timeout="${4:-$HANDOVER_TIMEOUT}"
    local defer_exit="${5-}"
    local deadline outcome reported

    if ! _is_whole_number "$timeout"; then
        log_error "the handover budget is not a whole number of seconds: [$timeout]"
        return 1
    fi
    deadline=$((SECONDS + timeout))

    outcome="$(wait_for_predecessor_exit "$old_pid" "$new_pid" "$deadline")"
    case "$outcome" in
        exited)
            log "the previous daemon (pid $old_pid) has exited"
            ;;
        none)
            # handover() has already said whether there was one to wait for.
            ;;
        successor-exited)
            HANDOVER_SUCCESSOR_EXIT_MESSAGE="the new daemon (pid $new_pid) exited while the previous daemon (pid $old_pid) was still running"
            # The caller may find this exit is a fallback refused because
            # another daemon won; with "defer" it decides what to log.
            [ "$defer_exit" = "defer" ] || log_error "$HANDOVER_SUCCESSOR_EXIT_MESSAGE"
            return 1
            ;;
        timeout)
            log_error "the previous daemon (pid $old_pid) is still running after ${timeout}s"
            return 1
            ;;
        *)
            log_error "waiting for the previous daemon ended in an unrecognised way: [$outcome]"
            return 1
            ;;
    esac

    mkdir -p "$(dirname "$HANDOVER_STATUS_FILE")" 2>/dev/null || true
    rm -f "$HANDOVER_STATUS_FILE"
    # shellcheck disable=SC2016 # $1 is for the inner sh
    outcome="$(wait_until_daemon_ready "$new_pid" "$deadline" 1 "$STATUS_PROBE_TIMEOUT" \
        sh -c 'exec tbd daemon status --json > "$1" 2>/dev/null' _ "$HANDOVER_STATUS_FILE")"
    reported="$(json_field "$(cat "$HANDOVER_STATUS_FILE" 2>/dev/null)" executablePath)"
    rm -f "$HANDOVER_STATUS_FILE"
    case "$outcome" in
        ready)
            if [ -n "$reported" ] && paths_match "$reported" "$expected"; then
                return 0
            fi
            log_error "the new daemon reports [${reported:-no executable}] as its executable, not $expected"
            return 1
            ;;
        successor-exited)
            log_error "the new daemon (pid $new_pid) exited before it answered"
            return 1
            ;;
        timeout)
            log_error "the new daemon (pid $new_pid) did not answer \`tbd daemon status\` within ${timeout}s"
            return 1
            ;;
        *)
            log_error "waiting for the new daemon ended in an unrecognised way: [$outcome]"
            return 1
            ;;
    esac
}

# Start the successor with TBD_HANDOVER_FROM_PID set. It claims the pid file
# before it signals its predecessor, so the app's respawn watchdog finds a
# live daemon in that file from the first instant and starts no daemon of its
# own to race us.
#
# It is launched as it says to for TBD_HOME_DIR (launch_daemon_for_handover,
# shared with scripts/restart.sh): directly, as a background job of this
# shell, or through TBD Server when daemon_launch_helper_enabled is on, so
# that it runs outside the coalition of whatever started this run. A launch
# TBD Server cannot make falls back to the direct one, and the log says why.
# Either way the waits after the launch watch the successor by its pid, never
# by `wait`.
#
# It returns once the successor is the daemon that answers
# (wait_for_handover), never while the predecessor is still shutting down:
# the app relaunch and the wake stage that follow must reach the new daemon.
#
# A handover that times out has not necessarily started a dead daemon: a
# successor that is merely slow is still running, already holds the pid file,
# and would go on to bind and serve from the new build long after the caller
# rolled the installed bundle back to the previous one. Installed bundle and
# running daemon would then disagree about which build is live. So the
# successor's pid is captured at the moment it is launched — the background
# job's, or the one TBD Server prints — and a handover that fails stops it
# before it returns — see stop_handover_successor.
#
# After a fallback from TBD Server the successor may instead be a daemon TBD
# Server started after all, which took the pid file and left the direct
# launch to exit at the pid gate (helper_launched_successor). The handover is
# then that daemon's: it is waited on with a budget of its own, and it is the
# one stopped if the handover still fails.
handover() {
    local new_daemon="${1-}"
    local old_pid new_pid adopted

    if [ ! -x "$new_daemon" ]; then
        log_error "no daemon binary at $new_daemon"
        return 1
    fi

    # The pid file under TBD_HOME, where the daemon and the CLI look too
    # (handover_from_pid, shared with scripts/restart.sh).
    old_pid="$(handover_from_pid "$TBD_HOME_DIR")"
    if [ "$old_pid" = 0 ]; then
        log "no running daemon in $DAEMON_PID_FILE — starting the new one cold"
    elif daemon_process_is_running "$old_pid"; then
        log "handing over from daemon pid $old_pid"
    else
        log "$DAEMON_PID_FILE names pid $old_pid, which is not a running daemon — starting the new one cold"
    fi

    # Preserve the predecessor's log. The daemon does not persist os.Logger
    # output, so this file is the only record of a crash before the handover.
    [ -f "$DAEMON_LOG" ] && mv "$DAEMON_LOG" "$DAEMON_LOG.1"
    launch_daemon_for_handover "$new_daemon" "$DAEMON_LOG" "$old_pid" "$TBD_HOME_DIR"
    [ -z "$DAEMON_LAUNCH_REPORT" ] || log "$DAEMON_LAUNCH_REPORT"
    new_pid="$LAUNCHED_DAEMON_PID"

    HANDOVER_SUCCESSOR_EXIT_MESSAGE=""
    if wait_for_handover "$old_pid" "$new_pid" "$new_daemon" "$HANDOVER_TIMEOUT" defer; then
        log "daemon is serving from $new_daemon"
        return 0
    fi
    if adopted="$(helper_launched_successor "$TBD_HOME_DIR" "$old_pid" "$new_pid")"; then
        log "the direct launch (pid $new_pid) was refused because the TBD Server daemon had won; the handover continues with daemon pid $adopted, which TBD Server started after all; waiting on it"
        HANDOVER_SUCCESSOR_EXIT_MESSAGE=""
        new_pid="$adopted"
        if wait_for_handover "$old_pid" "$new_pid" "$new_daemon" "$HANDOVER_TIMEOUT"; then
            log "daemon is serving from $new_daemon"
            return 0
        fi
    fi
    # wait_for_handover has logged what went wrong, except a deferred exit.
    [ -z "$HANDOVER_SUCCESSOR_EXIT_MESSAGE" ] || log_error "$HANDOVER_SUCCESSOR_EXIT_MESSAGE"
    log "the new daemon's output is in $DAEMON_LOG"
    stop_handover_successor "$new_pid" || true
    return 1
}

# Stop the successor a failed handover started, so that after the caller puts
# the previous bundle back no daemon from the new build is left running.
#
#   stop_handover_successor <pid>
#
# stop_daemon_process does the work: SIGTERM, HANDOVER_STOP_GRACE seconds,
# then SIGKILL and three more, signalling only a pid that is a running daemon.
# Its outcome word is logged, including the one this cannot fix: a process
# that survives SIGKILL, where the operator has to be told which pid to look
# at. A pid that is already gone is the ordinary case for a successor that
# crashed rather than stalled.
stop_handover_successor() {
    local pid="${1-}"
    local outcome status=0

    [ -n "$pid" ] || return 0
    outcome="$(stop_daemon_process "$pid" "$HANDOVER_STOP_GRACE" 3)" || status=$?
    case "$outcome" in
        none)
            log "the new daemon (pid $pid) is not running; nothing to stop"
            ;;
        stopped | killed)
            log "stopped the new daemon (pid $pid) so the rollback leaves no daemon from the new build: $outcome"
            ;;
        *)
            log "WARNING: could not stop the new daemon (pid $pid): $outcome"
            ;;
    esac
    return "$status"
}

# MARK: - The app

# True from the moment this run stops the app ahead of the handover until it
# launches the app again. Every way out of the run that finds it still true
# relaunches the app — see relaunch_stopped_app and on_update_exit — except
# two that leave it stopped and say so (leave_app_stopped_for_recovery): an
# exit while the installation is moving, and a failed handover whose rollback
# did not complete.
APP_RELAUNCH_PENDING=false

# True from just before the stop before the handover signals the app, and
# cleared again when that stop finds no app running. APP_RELAUNCH_PENDING
# goes up only once the stop has returned, which can take seconds, so an exit
# in between reads this to know the app may already have exited.
APP_STOP_BEGUN=false

# True while main is moving the installation — install_new_bundle, the app
# stop, hand_over_to_new_daemon: from just before the install begins until
# main knows where the run stands again. Read by on_update_exit, which must
# not relaunch the app into an installation whose bundle and daemon may be
# different builds.
INSTALL_IN_FLIGHT=false

# The new bundle's build key (bundle_build_key), set by main once the bundle
# is signed, before anything outside the update clone moves, for the report
# of an interruption (report_interrupted_install, report_installation_facts)
# and the warning of a swap that leaves nothing installed
# (put_back_after_failed_swap). main installs nothing from a bundle that names
# no build, so it is never empty once the installation moves.
INSTALLING_BUILD=""

# The build key (build_key_of) of the daemon that was running when the run
# started, from the status main read then, or empty when none answered, it
# named no commit, or its identity was read from its worktree's HEAD
# (origin worktreeHead) rather than a stamp: that HEAD can have moved since
# the daemon started, so it says nothing sure of the build. Empty is a
# daemon whose build is unknown. main sets it just before the install; the
# rollback (roll_back_bundle), the recovery report and the warning of a swap
# that leaves nothing installed go by it (is_daemons_build).
RUNNING_BUILD=""

# The update clone's .build/release as main finds and moves it: the link
# itself, what it named when the run started, and whether the run pointed it
# at a downloaded build (only a release install does). Globals rather than
# main's locals, because the exit trap puts the link back too
# (report_interrupted_install).
RELEASE_LINK=""
PREVIOUS_RELEASE_TARGET=""
RELEASE_LINK_MOVED=false

# Put .build/release back where it was when this run started. After the link
# was pointed at the download it goes back to exactly what it named; before
# that (and on the local-build path) only a download it was taken from needs
# putting back, since SwiftPM's own directory is SwiftPM's.
#
# Non-zero, with the failure logged, when the link could not be put back. It
# then still names the new build, and an app that finds no daemon starts one
# from it, so the failed-handover path relaunches nothing.
put_release_link_back() {
    if [ "$RELEASE_LINK_MOVED" = true ]; then
        if [ -n "$PREVIOUS_RELEASE_TARGET" ]; then
            if ! point_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"; then
                log_error "could not point $RELEASE_LINK back at $PREVIOUS_RELEASE_TARGET"
                return 1
            fi
            log "pointed $RELEASE_LINK back at $PREVIOUS_RELEASE_TARGET"
        elif ! rm -f "$RELEASE_LINK"; then
            log_error "could not remove $RELEASE_LINK, which names the new build"
            return 1
        fi
    elif ! restore_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"; then
        log_error "could not point $RELEASE_LINK back at $PREVIOUS_RELEASE_TARGET"
        return 1
    fi
}

# After a rollback has put back both the bundle and .build/release, true
# unless they name different builds where it matters: the installed bundle
# was built in the update clone, so an app launched from it starts a daemon
# from the clone's .build/release, and that link names a downloaded tree of
# another build than the bundle's, a dirty build that names no build time
# being no build's match (same_build). Logs both builds when they differ. Only a
# release run is checked, as the report reads its own configuration's
# directory: a --debug app starts from .build/debug, which names no download.
installed_bundle_matches_release_link() {
    local target key
    [ "$BUILD_CONFIG" = release ] || return 0
    target="$(link_target "$RELEASE_LINK")" || return 0
    case "$target" in
        "$PREBUILT_HOME"/*) ;;
        *) return 0 ;;
    esac
    [ "$(json_field "$(cat "$INSTALLED_BUNDLE/Contents/TBDBuildIdentity.json" 2>/dev/null)" sourceWorktree)" = "$UPDATE_SRC" ] ||
        return 0
    key="$(bundle_build_key "$INSTALLED_BUNDLE")" && [ "${key%|true@}" = "$key" ] &&
        [ "$key" = "$(bundle_build_key "$target" "$target/TBDBuildIdentity.json")" ] && return 0
    log_error "$INSTALLED_BUNDLE holds build $(describe_build "$INSTALLED_BUNDLE"), but $RELEASE_LINK, from which an app launched from it starts a daemon, names $target, build $(describe_build "$target" "$target/TBDBuildIdentity.json")"
    return 1
}

# How the stop before the handover ended: none, stopped, killed, survived or
# unknown. The second stop in restart_app keeps its outcome to itself, so this stays
# the answer to whether an app was running when the run began to move things.
APP_STOP_OUTCOME=none

# How the latest stop_app_recording_its_exit ended, in the same words. Each
# caller reads it straight after its own stop, and only the stop before the
# handover copies it into APP_STOP_OUTCOME.
APP_STOP_RESULT=none

# The exit record in memory: the kind (exited or stopping) and the epoch
# second of the line APP_EXIT_FILE mirrors, or both empty when no exit of the
# app is known to be still under macOS's checks. See "The app's exit" below.
APP_EXIT_KIND=""
APP_EXIT_AT=""

# Stop the app running from the installed bundle and wait until it has exited.
# Prints how that ended — none, stopped, killed, survived or unknown — and logs
# nothing, so each caller decides which outcomes earn a line. Non-zero when it
# may still be running: still there after SIGKILL, or pgrep could not say.
stop_installed_app() {
    local pattern
    pattern="$(escape_exec_pattern "$INSTALLED_BUNDLE/Contents/MacOS/TBDApp")"
    stop_app_process "$pattern" "$APP_STOP_GRACE"
}

# Log how a stop_installed_app ended, in the wording restart.sh shares.
log_app_stop() {
    log "$(describe_app_stop "${1-}" "$APP_STOP_GRACE" "$INSTALLED_BUNDLE")"
}

# MARK: - The app's exit
#
# When an app exits and leaves processes in its coalition, as TBD's app does
# (the daemon, every pty holder and every agent session can be in it), macOS
# checks the app's bundle at its installed path twice: just after the exit,
# and again about APP_EXIT_RECHECK_SECONDS later, unless the app has been
# launched again by then. A rename of the installed bundle during either
# check can get the whole coalition force-quit (see APP_EXIT_SETTLE_SECONDS,
# APP_EXIT_RECHECK_SECONDS and stop_app_before_handover). So every step that
# swaps the installed bundle while the app may be down first waits out both
# checks of the app's latest exit (wait_out_app_exit_checks): the rollback
# after a failed handover (restore_previous_bundle) and the install
# (install_new_bundle).
#
# That exit can be an earlier run's. A run that stops the app and is then
# killed, or ends any other way that leaves the app stopped, leaves the second
# check of that exit pending, and nothing relaunches the app to end it. A
# retry within half a minute installs before it stops anything, and its own
# stop then finds no app and waits for nothing. So each stop
# (stop_app_recording_its_exit) records the exit in APP_EXIT_FILE as well as
# in memory (APP_EXIT_KIND, APP_EXIT_AT), and main reads the file back once,
# under the lock that guards it (load_app_exit_record). The file holds one
# line:
#
#   exited <epoch>     an exit the stop saw, at that second;
#   stopping <epoch>   a stop that began at that second and did not see the
#                      exit: the run was killed mid-stop, or the stop ended
#                      survived or unknown.
#
# The record is forgotten, its memory cleared and the file removed
# (forget_app_exit), once the app is seen running from the installed bundle
# again, which ends macOS's tracking of the exit (launch_installed_app,
# wait_out_app_exit_checks), and once both checks of the exit are over
# (wait_out_app_exit_checks).
#
# Reclaim: the record is one fixed path, so at most one exists. Every stop
# overwrites it, and a relaunch or its expiry removes it. Its write goes
# through one fixed temp path beside it, which the next write overwrites and
# every removal of the record removes too, so neither can accumulate.

# Record the app's exit, in memory and in APP_EXIT_FILE. The line is written
# to the temp path and renamed over the file, so a reader never sees half of
# it. A write that fails is logged and leaves the record in memory, so this
# run's own rollback still waits on it; only a later run goes without it.
#
# An <epoch> that is not a whole number of seconds, as a clock that could not
# be read gives, is never written, and the file keeps what it held. It is
# logged, and the record in memory keeps it, so the wait point takes its
# conservative branch and waits out a whole second check rather than reading
# the exit as one long past (wait_out_app_exit_checks).
#
#   record_app_exit exited|stopping <epoch>
record_app_exit() {
    local kind="${1-}" at="${2-}" tmp="$APP_EXIT_FILE.tmp"
    APP_EXIT_KIND="$kind"
    APP_EXIT_AT="$at"
    if ! _is_whole_number "$at"; then
        log "WARNING: the app's exit has no usable time [$at], so $APP_EXIT_FILE is left as it was; this run waits out macOS's checks of the exit in full before the installed bundle moves"
        return 0
    fi
    if [ ! -d "$APP_EXIT_FILE" ] && mkdir -p "$(dirname "$APP_EXIT_FILE")" 2>/dev/null &&
        printf '%s %s\n' "$kind" "$at" 2>/dev/null > "$tmp" &&
        mv -f "$tmp" "$APP_EXIT_FILE" 2>/dev/null; then
        return 0
    fi
    rm -f "$tmp" 2>/dev/null
    log "WARNING: could not record the app's exit in $APP_EXIT_FILE, so a later update that finds the app still down will not know to wait for macOS's checks of it"
}

# Forget the app's exit: clear the record in memory and remove APP_EXIT_FILE
# and its temp path. A file that cannot be removed is logged; a later run
# that reads it waits out a check that is no longer pending, at most once,
# and forgets it then.
forget_app_exit() {
    APP_EXIT_KIND=""
    APP_EXIT_AT=""
    rm -f "$APP_EXIT_FILE" "$APP_EXIT_FILE.tmp" 2>/dev/null
    [ ! -e "$APP_EXIT_FILE" ] ||
        log "WARNING: could not remove $APP_EXIT_FILE, an app exit macOS no longer checks"
}

# Read APP_EXIT_FILE into memory. main calls it once, just after taking the
# lock, which guards the file. A line that does not parse is logged and
# removed: it names no exit this run can wait on.
load_app_exit_record() {
    local kind="" at="" rest=""
    APP_EXIT_KIND=""
    APP_EXIT_AT=""
    [ -e "$APP_EXIT_FILE" ] || return 0
    read -r kind at rest 2>/dev/null < "$APP_EXIT_FILE" || true
    case "$kind" in
        exited | stopping)
            if _is_whole_number "$at" && [ -z "$rest" ]; then
                APP_EXIT_KIND="$kind"
                APP_EXIT_AT="$at"
                return 0
            fi
            ;;
    esac
    log "note: $APP_EXIT_FILE does not hold an app exit this run can read: [$kind${at:+ $at}${rest:+ $rest}]; removing it"
    forget_app_exit
}

# The whole epoch seconds the recorded exit lies between at <now>, printed as
# `<from> <to>`:
#
#   - exited t: [t, t];
#   - stopping t: [t, now]. The exit came after the stop began and no later
#     than now, and nothing narrows it further: an app slow to quit after its
#     run was killed mid-stop can exit long after any stop's own budget. So,
#     with the app down, such a record holds a rename for the settle from
#     now, and once that settle runs into t + APP_EXIT_RECHECK_SECONDS - 2,
#     for the whole second check from now (app_exit_check_wait). It costs
#     that whole wait at most once: the wait point forgets the record after
#     it.
#
# Neither end lies after <now>: a record ahead of the clock, which was set
# back since, reads as an exit at <now>.
#
#   app_exit_interval <now>
app_exit_interval() {
    local now="${1-}" from="$APP_EXIT_AT" to="$APP_EXIT_AT"
    [ "$APP_EXIT_KIND" != stopping ] || to="$now"
    [ "$to" -le "$now" ] || to="$now"
    [ "$from" -le "$to" ] || from="$to"
    printf '%s %s\n' "$from" "$to"
}

# The settle for this run, APP_EXIT_SETTLE_SECONDS or
# TBD_UPDATE_APP_EXIT_SETTLE_SECONDS, and the second check's mark,
# APP_EXIT_RECHECK_SECONDS or TBD_UPDATE_APP_EXIT_RECHECK_SECONDS. An override
# that is not a whole number of seconds is logged and falls back. The warning
# goes to stderr, so a caller reading the number from stdout reads only the
# number.
app_exit_settle_seconds() {
    local settle="${TBD_UPDATE_APP_EXIT_SETTLE_SECONDS:-$APP_EXIT_SETTLE_SECONDS}"
    if ! _is_whole_number "$settle"; then
        log "WARNING: TBD_UPDATE_APP_EXIT_SETTLE_SECONDS is not a whole number of seconds: [$settle] — waiting ${APP_EXIT_SETTLE_SECONDS}s" >&2
        settle="$APP_EXIT_SETTLE_SECONDS"
    fi
    printf '%s\n' "$settle"
}

app_exit_recheck_seconds() {
    local recheck="${TBD_UPDATE_APP_EXIT_RECHECK_SECONDS:-$APP_EXIT_RECHECK_SECONDS}"
    if ! _is_whole_number "$recheck"; then
        log "WARNING: TBD_UPDATE_APP_EXIT_RECHECK_SECONDS is not a whole number of seconds: [$recheck] — using 31s" >&2
        recheck=31
    fi
    printf '%s\n' "$recheck"
}

# How many seconds to wait at <now> so that a rename at the installed path
# lands clear of both of macOS's checks of an app exit known to lie somewhere
# in [<from>, <to>]. All three are whole epoch seconds; S is the settle
# (app_exit_settle_seconds) and R the second check's mark
# (app_exit_recheck_seconds). Starting from <now>:
#
#   1. the first check, only when S > 0: not before <to> + S + 1. Epoch
#      seconds are whole, so a difference of n can be just over n - 1
#      seconds, and the one makes sure the whole settle has passed;
#   2. the second check: nothing from <from> + R - 2 until <to> + R + 3, so a
#      rename that would land in there waits until <to> + R + 3.
#
# Prints the seconds from <now> to the first moment clear of both, 0 when
# that is <now>. Non-zero, printing nothing, when an argument is not a whole
# number.
#
#   app_exit_check_wait <now> <from> <to>
app_exit_check_wait() {
    local now="${1-}" from="${2-}" to="${3-}" settle recheck t
    if ! _is_whole_number "$now" || ! _is_whole_number "$from" || ! _is_whole_number "$to"; then
        return 1
    fi
    settle="$(app_exit_settle_seconds)"
    recheck="$(app_exit_recheck_seconds)"
    t="$now"
    if [ "$settle" -gt 0 ] && [ "$t" -lt $((to + settle + 1)) ]; then
        t=$((to + settle + 1))
    fi
    if [ "$t" -ge $((from + recheck - 2)) ] && [ "$t" -lt $((to + recheck + 3)) ]; then
        t=$((to + recheck + 3))
    fi
    printf '%s\n' "$((t - now))"
}

# Before <what>, a step that swaps the installed bundle, wait until a rename
# there is clear of macOS's checks of the app's latest exit, this run's or an
# earlier one's (app_exit_check_wait over app_exit_interval):
#
#   - with no exit recorded, it returns at once;
#   - with the app running from the installed bundle (app_process_pid, on
#     the pattern stop_installed_app stops), it forgets the record and
#     returns: the app was launched again since that exit, or never exited,
#     so no check of it is pending;
#   - with no usable time for the clock or for the recorded exit, it logs
#     why and waits out a whole second check from now, and keeps the
#     record, since nothing says that check is over. An exit with no time
#     read as one at the epoch's start would wait for nothing;
#   - otherwise it logs what waits, for how long and why, and sleeps; then it
#     forgets the record once the second check is over.
#
# It goes right before each install_app_bundle that can swap the installed
# path, and nowhere else. The put-back of a bundle stranded at the outgoing
# name (put_back_outgoing_app_bundle) does not wait: it only fills an empty
# path, and an empty path is what a check must not find.
#
#   wait_out_app_exit_checks <what>
wait_out_app_exit_checks() {
    local what="${1-}" pattern now interval from to seconds recheck why
    [ -n "$APP_EXIT_KIND" ] || return 0
    pattern="$(escape_exec_pattern "$INSTALLED_BUNDLE/Contents/MacOS/TBDApp")"
    if app_process_pid "$pattern" >/dev/null; then
        forget_app_exit
        return 0
    fi
    now="$(date +%s)"
    recheck="$(app_exit_recheck_seconds)"
    if ! _is_whole_number "$now" || ! _is_whole_number "$APP_EXIT_AT"; then
        why="could not read the clock"
        ! _is_whole_number "$now" || why="the recorded exit has no usable time [$APP_EXIT_AT]"
        log "WARNING: $why; waiting $((recheck + 3))s before $what, the longest macOS's checks of the app's exit can still take"
        sleep $((recheck + 3))
        return 0
    fi
    interval="$(app_exit_interval "$now")"
    from="${interval% *}"
    to="${interval#* }"
    seconds="$(app_exit_check_wait "$now" "$from" "$to")"
    if [ "$seconds" -gt 0 ]; then
        if [ "$APP_EXIT_KIND" = exited ]; then
            why="the app exited $((now - from))s ago"
        else
            why="the app was being stopped $((now - from))s ago and was not seen to exit, so it exited no earlier than that"
        fi
        log "waiting ${seconds}s before $what: $why, and macOS checks a quit app's bundle just after it quits and again about ${recheck}s later, unless the app is launched again first"
        sleep "$seconds"
        now="$(date +%s)"
    fi
    if _is_whole_number "$now" && [ "$now" -ge $((to + recheck + 3)) ]; then
        forget_app_exit
    fi
}

# Stop the app running from the installed bundle (stop_installed_app) and keep
# the exit record true to what the stop saw. Sets APP_STOP_RESULT to how the
# stop ended and returns its status. It runs in the caller's shell, never in a
# command substitution, because the record in memory has to survive it.
#
#   1. Before anything is signalled, `stopping <now>`, so that a run killed
#      mid-stop leaves the exit's earliest moment behind.
#   2. Then by how the stop ended:
#      - none: the record from before the stop goes back exactly, or is
#        forgotten when there was none. An earlier run's pending exit
#        survives a stop that finds no app;
#      - stopped or killed: `exited <now>`;
#      - survived or unknown: it stays at `stopping`.
stop_app_recording_its_exit() {
    local prior_kind="$APP_EXIT_KIND" prior_at="$APP_EXIT_AT" status=0
    record_app_exit stopping "$(date +%s)"
    APP_STOP_RESULT="$(stop_installed_app)" || status=$?
    case "$APP_STOP_RESULT" in
        none)
            if [ -n "$prior_kind" ]; then
                record_app_exit "$prior_kind" "$prior_at"
            else
                forget_app_exit
            fi
            ;;
        stopped | killed) record_app_exit exited "$(date +%s)" ;;
    esac
    return "$status"
}

# Stop the app before the daemon is handed over, unless --no-app. main calls
# it after install_new_bundle and before hand_over_to_new_daemon, and each
# neighbour is there for its own reason.
#
# Before the handover: an app left running through the handover sees its
# daemon go, reconnects to the successor, and re-attaches the session it has
# on screen. The restart after the handover then kills it, and the successor
# goes on holding that dead viewer's claim on the session's terminal, refusing
# the attach of the app that replaces it. Stopped here, the app is gone before
# the successor exists.
#
# After the install: the bundle at $INSTALLED_BUNDLE has to be whole when the
# app quits. On macOS 27, when an app quits, LaunchServices asks Background
# Task Management whether it may keep running in the background. BTM answers
# from its record for the app's bundle identifier, and builds that identifier
# by reading the bundle at its installed path. A path that is missing or
# half-copied fails the read, LaunchServices takes the failure for "not
# allowed", and about a second later it force-quits every process in the
# app's coalition. The daemon, every pty holder and every agent session under
# them can be in that coalition, so that one answer ends every session. TBD is
# allowed in the background, and a whole bundle with that identifier passes,
# the new build as well as the old. Field measurement with the stop placed
# before the install: BTM read the path 12 ms after the app quit, 1 ms after
# the old bundle had been moved aside and 14 ms before the new one began
# copying, found nothing, and LaunchServices killed 31 holders and their
# sessions. On other runs the read happened to land after the copy, saw the
# new bundle, and passed. The install never leaves the path without a whole
# bundle, save for the moment between two renames (install_app_bundle), and
# it finishes before the stop, so the app quits in front of the new bundle.
# macOS checks that exit twice, just after it and again about
# APP_EXIT_RECHECK_SECONDS later unless the app is launched again first, and
# nothing moves the bundle during either check: a handover that completes
# leaves it alone, and the rollback after one that fails waits them out first
# (wait_out_app_exit_checks). The stop records the exit
# (stop_app_recording_its_exit), so that a later run that finds the app still
# down, after this one was killed, waits them out before its install too.
#
# Under --no-app the app is left alone: an app that stays alive owns its
# claims legitimately, and an app that does not quit faces no check.
stop_app_before_handover() {
    if [ "$OPT_NO_APP" = true ]; then
        log "--no-app: the running app stays up through the handover"
        return 0
    fi
    log "stopping the app before the handover"
    local status=0
    APP_STOP_BEGUN=true
    stop_app_recording_its_exit || status=$?
    APP_STOP_OUTCOME="$APP_STOP_RESULT"
    [ "$APP_STOP_OUTCOME" != none ] || APP_STOP_BEGUN=false
    log_app_stop "$APP_STOP_OUTCOME"
    if [ "$status" -ne 0 ]; then
        log "WARNING: handing over anyway — an app still running may re-attach to the new daemon"
    fi
    # Anything but `none` means an app was running, or (`unknown`) may have
    # been, and the run owes the operator one again however it ends. A
    # relaunch of an app that is in fact still running only brings it forward.
    if [ "$APP_STOP_OUTCOME" != none ]; then
        APP_RELAUNCH_PENDING=true
    fi
}

# Launch the installed bundle and report whether it came up. A failed launch
# is logged, not fatal: the app is a viewer the operator can open by hand.
launch_installed_app() {
    local pattern pid
    pattern="$(escape_exec_pattern "$INSTALLED_BUNDLE/Contents/MacOS/TBDApp")"
    launch_app_bundle "$INSTALLED_BUNDLE" "$PATH" "$APP_LOG" || {
        log_error "could not launch $INSTALLED_BUNDLE"
        return 1
    }
    sleep 0.5
    if pid="$(app_process_pid "$pattern")"; then
        log "app running as pid $pid — logs: $APP_LOG"
        # Launched again, which ends macOS's tracking of the app's earlier
        # exit: no check of it is pending any more.
        forget_app_exit
    else
        log "WARNING: the app did not come back up — see $APP_LOG"
    fi
}

# Bring back an app this run stopped for a handover that did not complete. It
# launches whatever is at $INSTALLED_BUNDLE, so it is right only once the
# rollback has put the previous build back there.
#
# The relaunch matters for more than the window on screen. A failed handover
# can leave no daemon running at all — the successor stops its predecessor
# before it reports itself, and is then stopped in turn — and an app that
# finds no daemon socket starts one from its bundle's source worktree. That is
# why main calls this only once both halves of the rollback have worked — the
# previous bundle is back, and .build/release names the build that was
# running before the update — and why on_update_exit never calls it while
# INSTALL_IN_FLIGHT is set.
relaunch_stopped_app() {
    [ "$APP_RELAUNCH_PENDING" = true ] || return 0
    APP_RELAUNCH_PENDING=false
    log "relaunching the app this run stopped before the handover"
    launch_installed_app
}

# Leave the app this run stopped where it is, and say where the installation
# stands. For a run that ends with an installation it cannot vouch for: an
# exit while the installation is moving (report_interrupted_install), and a
# failed install or handover whose rollback did not complete (main). Each
# logs its own error before calling this. An app this run never stopped — the
# install failed, or the exit came before the stop — is still running, and
# is left that way. An exit while the stop was under way (APP_STOP_BEGUN,
# with no relaunch pending yet) may have stopped it, and the line says so.
#
# APP_RELAUNCH_PENDING comes down before INSTALL_IN_FLIGHT, so an exit between
# the two still finds nothing to relaunch.
leave_app_stopped_for_recovery() {
    local was_stopped="$APP_RELAUNCH_PENDING"
    APP_RELAUNCH_PENDING=false
    INSTALL_IN_FLIGHT=false
    if [ "$was_stopped" = true ]; then
        log "the app was stopped for the handover and is not running; this run does not relaunch it"
    elif [ "$APP_STOP_BEGUN" = true ]; then
        log "the run ended while stopping the app for the handover, so the app may have been stopped and may not be running; this run does not relaunch it"
    fi
    report_installation_facts
}

# Say where the installation stands, from what can be read now rather than
# from which steps the run took, then one verdict drawn from those facts:
#
#   - the build being installed;
#   - the bundle at $INSTALLED_BUNDLE and its build (describe_build);
#   - the daemon's build: the one it reported when the run started
#     (RUNNING_BUILD), and unknown once the handover has begun, since from
#     then on the daemon may be the predecessor, the successor or neither;
#   - the kept bundle and its build: at $PREVIOUS_BUNDLE, or at the discard
#     name where a keep cut short left it and the rename back failed
#     (put_back_discarded_kept_bundle's case);
#   - the update clone's build directory for this run's configuration
#     (.build/release, or .build/debug under --debug), from which an app of
#     that configuration that finds no daemon starts one, and the build its
#     sidecar names.
#
# Nothing needs recovering only when the installed bundle and that build
# directory are both known to hold the daemon's build (is_daemons_build).
# Otherwise the recovery steps follow, naming the kept bundle where it is.
report_installation_facts() {
    local daemon=unknown keep_dir kept="" dir="" target
    [ -n "${HANDOVER_STARTED:-}" ] || [ -z "$RUNNING_BUILD" ] || daemon="$(build_text "$RUNNING_BUILD")"
    keep_dir="$(dirname "$PREVIOUS_BUNDLE")"
    if [ -d "$PREVIOUS_BUNDLE" ]; then
        kept="$PREVIOUS_BUNDLE"
    elif [ -d "$keep_dir/.TBD.app.partial" ] && app_bundle_looks_whole "$keep_dir/.TBD.app.discard"; then
        kept="$keep_dir/.TBD.app.discard"
    fi
    log "new build: $(build_text "$INSTALLING_BUILD")"
    log "installed bundle at $INSTALLED_BUNDLE: build $(describe_build "$INSTALLED_BUNDLE")"
    log "daemon: build $daemon${HANDOVER_STARTED:+ — the handover had begun}"
    if [ -n "$kept" ]; then
        log "kept bundle at $kept: build $(describe_build "$kept")"
    else
        log "kept bundle: none"
    fi
    if [ -n "$RELEASE_LINK" ]; then
        dir="$(dirname "$RELEASE_LINK")/$BUILD_CONFIG"
        target="$(link_target "$dir" || true)"
        log "build directory $dir${target:+, a link to $target}: build $(describe_build "$dir" "$dir/TBDBuildIdentity.json")"
    fi
    if [ -z "${HANDOVER_STARTED:-}" ] && is_daemons_build "$INSTALLED_BUNDLE" &&
        { [ -z "$dir" ] || is_daemons_build "$dir" "$dir/TBDBuildIdentity.json"; }; then
        log "the installed app and the daemon are the same build, so nothing needs recovering; if the app is not running, open $INSTALLED_BUNDLE"
        return 0
    fi
    log "to recover: run 'tbd version' to see which build the daemon is running, then run 'tbd update' again"
    log "or open $INSTALLED_BUNDLE yourself once it and the daemon are the same build"
    [ -z "$kept" ] || log "or put back the bundle kept at $kept: see 'Going back to the previous build' in docs/updating.md"
}

# Report a run that ended while main was moving the installation
# (INSTALL_IN_FLIGHT), and leave the app this run stopped where it is.
#
# Rolling back from here is no safer than relaunching: once the handover has
# begun, the daemon may be the predecessor, the successor or neither, and
# putting the old bundle back could put the old app in front of the new
# daemon, the mirror image of the mismatch the rollback exists to prevent.
# So the report does what is safe whatever happened, then says where the
# installation stands (report_installation_facts), and the operator chooses.
# What is safe:
#
#   - a bundle an install left at the outgoing name with nothing installed
#     goes back (put_back_outgoing_app_bundle). An install and a rollback
#     both swap whole bundles, so only an exit between the swap's two
#     renames leaves the installed path empty;
#   - a kept bundle a keep cut short left at the discard name goes back to
#     $PREVIOUS_BUNDLE, where the recovery steps send the operator
#     (put_back_discarded_kept_bundle);
#   - .build/release goes back as after a failed install
#     (put_release_link_back) unless, read after the put-back above, the
#     installed bundle is the build being installed (INSTALLING_BUILD): main
#     pointed the link at the new build before the install began, and an
#     app's next daemon start reads it, so it stays on the new build only
#     beside the new bundle.
#
# What else such an exit leaves beside the installed bundle or the kept one,
# the next install clears.
report_interrupted_install() {
    local note
    log_error "the run was interrupted while installing"
    note="$(put_back_outgoing_app_bundle "$INSTALLED_BUNDLE" 2>&1)" || true
    [ -z "$note" ] || log "$note"
    put_back_discarded_kept_bundle || true
    [ "$(bundle_build_key "$INSTALLED_BUNDLE")" = "$INSTALLING_BUILD" ] || put_release_link_back || true
    leave_app_stopped_for_recovery
}

# The app restart, with its opt-out. Separate from restart_app so both branches
# are reachable from a test. A failed relaunch is logged, not fatal: the daemon
# has already handed over and the app is only a viewer.
run_app_stage() {
    # Before the opt-out: the leftover-tmux probe reads the saved tmux path
    # whether or not this run relaunches the app. Only a run from the user's
    # shell seeds: an --auto run's PATH is the daemon's plus
    # UpdateLauncher.pathFallbacks, so its tmux is a guess.
    if [ "$OPT_AUTO" = false ]; then
        seed_tmux_fallback "$TBD_HOME_DIR"
    fi
    if [ "$OPT_NO_APP" = true ]; then
        log "--no-app: leaving the running app alone"
        return 0
    fi
    restart_app || true
}

restart_app() {
    log "restarting the app"
    # Normally there is nothing left to stop: stop_app_before_handover already
    # did, and logged how. This catches an app launched since and waits for it
    # to exit. Only a stop that found one is worth a line; "no app running"
    # here is the expected answer, and logged it reads as if the stop before
    # the handover had found nothing either. The stop records the exit as the
    # first one does, so a launch below that fails leaves it for a later run
    # (stop_app_recording_its_exit); finding no app keeps the earlier record.
    stop_app_recording_its_exit || true
    [ "$APP_STOP_RESULT" = none ] || log_app_stop "$APP_STOP_RESULT"
    APP_RELAUNCH_PENDING=false
    launch_installed_app
}

# Re-point an existing ~/.local/bin/tbd at the CLI this run built. The rule —
# only an existing regular file, never created, never destructive, never a
# failure — is relink_installed_cli in restart-bundle-lib.sh, which restart.sh
# runs too; this stage picks the install path and writes the outcome to the
# update log. Its own name, not the library's, so main sourcing the library
# cannot replace a stand-in a test defines for this stage.
refresh_installed_cli() {
    local outcome
    outcome="$(relink_installed_cli "${CLI_INSTALL_PATH:-$(default_cli_install_path)}" "${1-}")"
    [ -z "$outcome" ] || log "$outcome"
    return 0
}

# MARK: - Waking what the reconcile parked

# Every terminal row the daemon knows about, as one JSON array. There is no CLI
# that lists terminals across worktrees — `tbd terminal list` takes a worktree
# — so this walks the worktrees and concatenates.
all_terminals_json() {
    local worktrees ids id rows
    worktrees="$(tbd worktree list --status active --json 2>/dev/null)" || return 1
    ids="$(printf '%s' "$worktrees" | python3 -c '
import json, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for row in rows:
    if isinstance(row, dict) and row.get("id"):
        print(row["id"])
' 2>/dev/null)" || return 1

    # One document per worktree, separated by ASCII record separator (0x1e).
    # JSON forbids an unescaped control character inside a string, so the
    # separator cannot occur in a document, whatever a label contains; each
    # document is then parsed whole. Counting brackets line by line would let
    # one `[` in a tab label swallow every row after it, silently.
    rows=""
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        local one
        one="$(tbd terminal list "$id" --json 2>/dev/null)" || continue
        rows="$rows$one"$'\x1e'
    done <<< "$ids"

    printf '%s' "$rows" | python3 -c '
import json, sys
out = []
for document in sys.stdin.read().split("\x1e"):
    if not document.strip():
        continue
    try:
        rows = json.loads(document)
    except Exception:
        print("update: skipping a terminal list that did not parse as JSON", file=sys.stderr)
        continue
    if isinstance(rows, list):
        out.extend(row for row in rows if isinstance(row, dict))
print(json.dumps(out))
'
}

# The rows this update is responsible for: parked by a startup reconcile
# (hibernateReason "recovery") at or after the moment the handover began. An
# empty <since> means every recovery-parked row, which is what --wake-only
# does — it runs against a daemon whose start it did not witness.
#
# Only rows on the pty holder. A row on tmux cannot be woken where it is, and
# the daemon reads a `tbd terminal wake` as a person's, which moves the row to
# the holder first. Moving a session is its owner's choice, not an update's, so
# such a row stays parked for its owner to wake. Anything but "holder" reads as
# tmux, as it does for the app's decoder: an absent or unrecognized transport
# is tmux.
select_wake_candidates() {
    local since="${1-}"
    python3 -c '
import json, sys

since = sys.argv[1] if len(sys.argv) > 1 else ""

def normalize(stamp):
    # Swift encodes dates as ISO-8601 UTC. Compare as strings after dropping
    # any fractional seconds, which sort the same way instants do.
    if not stamp:
        return ""
    stamp = stamp.replace("+00:00", "Z")
    if "." in stamp:
        head, _, tail = stamp.partition(".")
        stamp = head + "Z" if tail.endswith("Z") else head
    return stamp

try:
    rows = json.load(sys.stdin)
except Exception:
    sys.exit(1)

for row in rows:
    if not isinstance(row, dict):
        continue
    if row.get("hibernateReason") != "recovery":
        continue
    if row.get("transport") != "holder":
        continue
    parked = normalize(row.get("hibernatedAt"))
    if not parked:
        continue
    if since and parked < normalize(since):
        continue
    if row.get("id"):
        print(row["id"])
' "$since" 2>/dev/null
}

# Wake the given terminal ids, WAKE_CONCURRENCY at a time with
# WAKE_STAGGER_SECONDS between batches. Sets WAKE_WOKEN and WAKE_FAILED.
wake_terminals() {
    local ids=("$@")
    local total=${#ids[@]}
    local index=0 batch=0 first_batch=true
    local batch_ids batch_pids id result_dir

    WAKE_WOKEN=0
    WAKE_FAILED=0
    [ "$total" -gt 0 ] || return 0

    # A fixed path under the update home rather than a per-invocation mktemp:
    # one directory, emptied at the start of every wake and removed at the end,
    # so a run killed mid-wait leaves nothing a reconciler would have to find.
    result_dir="$UPDATE_HOME/wake"
    rm -rf "$result_dir"
    mkdir -p "$result_dir" || return 1

    while [ "$index" -lt "$total" ]; do
        batch_ids=("${ids[@]:index:WAKE_CONCURRENCY}")
        batch=$((batch + 1))
        if [ "$first_batch" = false ] && [ "$WAKE_STAGGER_SECONDS" -gt 0 ]; then
            sleep "$WAKE_STAGGER_SECONDS"
        fi
        first_batch=false
        log "waking batch $batch (${#batch_ids[@]} of $total): ${batch_ids[*]}"

        batch_pids=()
        for id in "${batch_ids[@]}"; do
            (
                if out="$(tbd terminal wake --terminal "$id" --json 2>&1)"; then
                    printf 'ok %s\n' "$id" > "$result_dir/$id"
                else
                    printf 'fail %s %s\n' "$id" "$(printf '%s' "$out" | tr '\n' ' ')" \
                        > "$result_dir/$id"
                fi
            ) &
            batch_pids+=("$!")
        done
        # This batch's wakes only. A bare `wait` also waits for every other
        # background child of this shell, and the handover starts the new
        # daemon as one: it runs until the machine stops, so the run would
        # never finish and would hold the update lock until then.
        wait "${batch_pids[@]}"
        index=$((index + WAKE_CONCURRENCY))
    done

    local line
    for id in "${ids[@]}"; do
        line="$(cat "$result_dir/$id" 2>/dev/null || printf 'fail %s no result\n' "$id")"
        case "$line" in
            ok\ *) WAKE_WOKEN=$((WAKE_WOKEN + 1)) ;;
            *)
                WAKE_FAILED=$((WAKE_FAILED + 1))
                log "  wake failed: ${line#fail }"
                ;;
        esac
    done
    rm -rf "$result_dir"
}

# The wake step, with its opt-out. Separate from wake_sweep so both branches
# are reachable from a test without a live daemon.
run_wake_stage() {
    local since="${1-}"
    if [ "$OPT_NO_WAKE" = true ]; then
        log "--no-wake: leaving parked sessions alone"
        WAKE_CANDIDATES=0
        WAKE_WOKEN=0
        WAKE_FAILED=0
        return 0
    fi
    wake_sweep "$since"
}

wake_sweep() {
    local since="${1-}"
    local candidates ids=()

    candidates="$(all_terminals_json | select_wake_candidates "$since")"
    while IFS= read -r id; do
        [ -n "$id" ] && ids+=("$id")
    done <<< "$candidates"

    WAKE_CANDIDATES=${#ids[@]}
    if [ "$WAKE_CANDIDATES" -eq 0 ]; then
        log "no session on the pty holder was left parked by the reconcile"
        WAKE_WOKEN=0
        WAKE_FAILED=0
        return 0
    fi
    log "$WAKE_CANDIDATES holder session(s) parked with reason recovery — waking $WAKE_CONCURRENCY at a time"
    wake_terminals "${ids[@]}"
}

# MARK: - Reporting

short_commit() {
    printf '%s\n' "${1:0:7}"
}

# How many commits the clone advanced. Empty when either end is unknown or the
# range is not in the clone's history.
commits_advanced() {
    local old="${1-}"
    local new="${2-}"
    [ -n "$old" ] && [ -n "$new" ] || return 1
    git -C "$UPDATE_SRC" rev-list --count "$old..$new" 2>/dev/null
}

print_summary() {
    local old="${1-}" new="${2-}" advanced="${3-}" candidates="${4-}" woken="${5-}" failed="${6-}"
    log "Update summary"
    log "  Previous commit:  ${old:-unknown}"
    log "  New commit:       ${new:-unknown}"
    log "  Commits advanced: ${advanced:-unknown}"
    log "  Sessions parked by the reconcile: ${candidates:-0}"
    log "  Sessions woken:   ${woken:-0}"
    log "  Wake failures:    ${failed:-0}"
    log "  Log:              $UPDATE_LOG"
}

# MARK: - --check

run_check() {
    local status_json relation latest running behind
    status_json="$(daemon_status_json)"
    running="$(json_field "$status_json" buildIdentity.commit)"
    relation="$(json_field "$status_json" update.relation)"
    latest="$(json_field "$status_json" update.latestCommit)"
    behind="$(json_field "$status_json" update.behindBy)"

    if [ -z "$relation" ] || [ "$relation" = "unknown" ]; then
        # The daemon has not checked, or is too old to. Ask the remote directly.
        local worktree remote_url head
        worktree="$(resolve_source_worktree "$status_json" || true)"
        remote_url="$(resolve_remote_url "$worktree" "$OPT_REMOTE" || true)"
        if [ -n "$remote_url" ]; then
            head="$(git ls-remote "$remote_url" "$(check_ref_for_source "$(resolve_update_source)")" 2>/dev/null | awk '{print $1}')"
            if [ -n "$head" ]; then
                latest="$head"
                relation="$(local_relation "$worktree" "$running" "$head")"
            fi
        fi
    fi

    log "Running commit: ${running:-unknown}"
    log "Latest main:    ${latest:-unknown}"
    case "$relation" in
        upToDate) log "Up to date." ;;
        behind)
            if [ -n "$behind" ]; then
                log "Update available: $(short_commit "$running") to $(short_commit "$latest") ($behind commits behind). Run: tbd update"
            else
                log "Update available: $(short_commit "$running") to $(short_commit "$latest"). Run: tbd update"
            fi
            ;;
        *)
            if [ -n "$latest" ]; then
                log "Unknown — could not decide how ${running:-this build} relates to main from here. Run tbd version --check, or tbd update from a checkout that has both commits."
            else
                log "Unknown — the daemon has not compared itself to main yet."
            fi
            ;;
    esac
}

# How the running commit relates to main's head, decided in the source
# worktree. Mirrors `UpdateRelation.compute` in TBDShared, and for the same
# reason: equality is not the only way to be up to date. A build ahead of or
# diverged from main holds commits main does not, and telling it to update
# would replace those with plain main. So:
#
#   running == head                      upToDate
#   running is an ancestor of head       behind
#   running is not an ancestor           upToDate (ahead or diverged)
#   git could not decide, head unknown   behind   (never fetched = do not have)
#   git could not decide otherwise       unknown  (a bad ref or a broken
#                                                 store is evidence of nothing)
#
# Prints one of upToDate, behind, unknown.
local_relation() {
    local worktree="${1-}" running="${2-}" head="${3-}" rc
    if [ -z "$running" ] || [ -z "$head" ]; then
        printf 'unknown\n'
        return 0
    fi
    if [ "$running" = "$head" ]; then
        printf 'upToDate\n'
        return 0
    fi
    if [ -z "$worktree" ] || [ ! -d "$worktree" ]; then
        printf 'unknown\n'
        return 0
    fi
    rc=0
    git -C "$worktree" merge-base --is-ancestor "$running" "$head" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) printf 'behind\n'; return 0 ;;
        1) printf 'upToDate\n'; return 0 ;;
    esac
    # `rev-parse --verify --quiet` exits 1 for a commit this store does not
    # hold and 128 for a store that cannot answer; `cat-file -e` uses 128 for
    # both and cannot draw the line.
    rc=0
    git -C "$worktree" rev-parse --verify --quiet "$head^{commit}" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 1 ]; then
        printf 'behind\n'
    else
        printf 'unknown\n'
    fi
}

# MARK: - Update source

# `build` or `release`: the --from-release flag, else TBD_UPDATE_SOURCE, else
# the update-source file, else the shipped default. Anything unrecognized
# reads as `build`, the path that installs nothing it did not compile.
resolve_update_source() {
    local value=""
    if [ "$OPT_FROM_RELEASE" = true ]; then
        value=release
    elif [ -n "${TBD_UPDATE_SOURCE:-}" ]; then
        value="$TBD_UPDATE_SOURCE"
    elif [ -f "$UPDATE_SOURCE_FILE" ]; then
        value="$(tr -d '[:space:]' < "$UPDATE_SOURCE_FILE" 2>/dev/null || true)"
    else
        value="$UPDATE_SOURCE_DEFAULT"
    fi
    case "$value" in
        release|build) printf '%s\n' "$value" ;;
        *)
            log "WARNING: unknown update source '$value' — building locally" >&2
            printf 'build\n'
            ;;
    esac
}

# The ref "latest" means for a given source. While the source is `release`,
# only a published build is installable, so the check compares against the
# tag the release workflow moves after each publish.
check_ref_for_source() {
    if [ "${1-}" = release ]; then
        printf 'refs/tags/%s\n' "$RELEASE_TAG"
    else
        printf 'refs/heads/main\n'
    fi
}

# Tell the daemon's update check which ref to compare against. The file is
# the whole interface: present means "this ref", absent means main. A
# one-off --from-release leaves it alone — the check follows the standing
# choice, not a single run's flag.
sync_check_ref() {
    local standing
    standing="$(OPT_FROM_RELEASE=false resolve_update_source)"
    if [ "$standing" = release ]; then
        mkdir -p "$UPDATE_HOME" 2>/dev/null || return 0
        check_ref_for_source release > "$CHECK_REF_FILE" 2>/dev/null || true
    else
        rm -f "$CHECK_REF_FILE"
    fi
}

# MARK: - main

main() {
    local rc=0
    parse_args "$@" || { rc=$?; [ "$rc" -eq 10 ] && return 0; return "$rc"; }

    # shellcheck source=/dev/null
    source "$UPDATE_SCRIPT_DIR/restart-bundle-lib.sh"
    # shellcheck source=/dev/null
    source "$UPDATE_SCRIPT_DIR/restart-build-lib.sh"
    # shellcheck source=/dev/null
    source "$UPDATE_SCRIPT_DIR/update-release-lib.sh"

    # Run from inside another project's dev shell (nix/direnv, say), this
    # process inherits that shell's SDK and header overrides. They point the
    # compiler at an SDK that lacks what TBD's dependencies need, and
    # DEVELOPER_DIR also breaks the xcode-select git shim; see
    # restart-build-lib.sh. Clear them for the whole run rather than only
    # around the build, so the fetch, the build and the daemon this hands over
    # to all see the system toolchain. Only this process is affected.
    local sdk_note
    sdk_note="$(describe_sdk_overrides)"
    [ -z "$sdk_note" ] || log "note: $sdk_note"
    clear_sdk_overrides

    if [ "$OPT_CHECK" = true ]; then
        sync_check_ref
        run_check
        return 0
    fi

    acquire_lock || return 1
    trap on_update_exit EXIT
    # The exit of an app an earlier run stopped, if macOS may still be
    # checking it; the lock guards the file it is read from.
    load_app_exit_record

    local status_json source_worktree old_commit
    status_json="$(daemon_status_json)"
    old_commit="$(json_field "$status_json" buildIdentity.commit || true)"
    source_worktree="$(resolve_source_worktree "$status_json" || true)"

    if [ "$OPT_WAKE_ONLY" = true ]; then
        log "wake-only: waking every recovery-parked session against the running daemon"
        run_wake_stage ""
        print_summary "$old_commit" "$old_commit" 0 \
            "${WAKE_CANDIDATES:-0}" "${WAKE_WOKEN:-0}" "${WAKE_FAILED:-0}"
        [ "${WAKE_FAILED:-0}" -eq 0 ] || return 1
        return 0
    fi

    local remote_url
    if ! remote_url="$(resolve_remote_url "$source_worktree" "$OPT_REMOTE")"; then
        log_error "could not resolve an update remote. Pass --remote <url>."
        return 1
    fi
    log "update remote: $remote_url"

    ensure_clone "$remote_url" || return 1
    # Copied here, just before the fetch, rather than where main sources the
    # scripts: from here on on_update_exit is armed to remove the copy, and
    # nothing in between rewrites those files. This run's first checkout of
    # the clone is fetch_latest's, and another run checks it out only under
    # the lock, which this run took a moment after sourcing.
    snapshot_running_scripts || return 1
    fetch_latest || return 1
    maybe_reexec "$@"

    local new_commit build_dir update_source
    PREVIOUS_RELEASE_TARGET=""
    RELEASE_LINK_MOVED=false
    new_commit="$(git -C "$UPDATE_SRC" rev-parse HEAD 2>/dev/null || true)"
    log "latest main is ${new_commit:-unknown}"
    build_dir="$UPDATE_SRC/.build/$BUILD_CONFIG"
    RELEASE_LINK="$UPDATE_SRC/.build/release"

    # Reconcile the prebuilt trees before anything is downloaded, and arm the
    # same reconcile for every exit (on_update_exit). The tree live now is
    # kept on the way out even when the link no longer names it, because
    # until an install completes it is still what the daemon runs from.
    PREBUILT_START_LIVE="$(link_target "$RELEASE_LINK" || true)"
    PREBUILT_RECONCILE_LINK="$RELEASE_LINK"
    reconcile_prebuilt "$PREBUILT_HOME" "$RELEASE_LINK"

    update_source="$(resolve_update_source)"
    sync_check_ref

    # MARK: Where the binaries come from
    #
    # `release` tries the published build first. What happens when there is
    # none depends on who asked: a person running `tbd update` gets the local
    # build they would have had anyway, while an unattended `--auto` run skips,
    # because the whole point of the download is that nothing unattended
    # compiles here, and the next check tries again. A machine the workflow
    # does not publish for builds locally in both cases — "try again later"
    # would mean never. A download that fails verification is neither: it
    # stops the run, loudly, and nothing is built or installed.
    local use_release=false release_status
    if [ "$update_source" = release ] && [ "$BUILD_CONFIG" != release ]; then
        log "--debug always builds locally: the release workflow publishes release builds only"
    elif [ "$update_source" = release ]; then
        release_status=0
        acquire_release_build "$UPDATE_SRC" "$remote_url" "$old_commit" \
            "$PREBUILT_HOME" "$OPT_AUTO" || release_status=$?
        case "$release_status" in
            "$RELEASE_OK")
                use_release=true
                new_commit="$RELEASE_COMMIT"
                ;;
            "$RELEASE_ALREADY_CURRENT")
                log "the running build ${old_commit:-unknown} is already at or past the newest published build — nothing to install"
                print_summary "$old_commit" "$old_commit" 0 0 0 0
                return 0
                ;;
            "$RELEASE_UNSUPPORTED_ARCH")
                log "building locally instead"
                ;;
            "$RELEASE_UNAVAILABLE")
                if [ "$OPT_AUTO" = true ]; then
                    log "no published build to install — skipping this unattended update; the next check tries again"
                    return 0
                fi
                log "building locally instead"
                ;;
            *)
                log_error "the published build failed verification — nothing was installed, and nothing will be built in its place"
                return 1
                ;;
        esac
    fi

    if [ "$use_release" = true ]; then
        # The download is the build. Stamp its identity from the clone, which
        # acquire_release_build left detached at the commit being installed,
        # then record where it came from. The install goes by that identity
        # (the keep, the rollback and the report compare builds by it), so a
        # stamp that fails installs nothing.
        if ! write_build_identity "$UPDATE_SRC" "$RELEASE_TREE" "$BUILD_CONFIG"; then
            log_error "could not stamp the build identity of $RELEASE_TREE — installing nothing"
            return 1
        fi
        stamp_release_provenance "$RELEASE_TREE/TBDBuildIdentity.json" \
            "$(manifest_field "$RELEASE_TREE" runUrl || true)" \
            "$(manifest_field "$RELEASE_TREE" builtAt || true)" \
            || log "WARNING: could not record the release provenance"
        # The products the download does not carry are built here, into
        # SwiftPM's own directory, and copied into the tree. The link is
        # handed to SwiftPM for the build and put back on failure, so a
        # failed compile leaves a reboot respawning what is running now.
        PREVIOUS_RELEASE_TARGET="$(link_target "$RELEASE_LINK" || true)"
        release_link_yield_to_swiftpm "$RELEASE_LINK" "$PREBUILT_HOME"
        local local_build_dir
        if ! build_products "$UPDATE_SRC" "${RELEASE_LOCAL_PRODUCTS[@]}" ||
            ! local_build_dir="$(swiftpm_build_dir "$UPDATE_SRC" "$BUILD_CONFIG")" ||
            ! merge_local_products "$local_build_dir" "$RELEASE_TREE"; then
            restore_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"
            log_error "could not build ${RELEASE_LOCAL_PRODUCTS[*]} to go with the download — the running installation is untouched"
            return 1
        fi
        if [ "$OPT_DRY_RUN" = true ]; then
            restore_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"
            log "dry run: downloaded and verified ${new_commit:-unknown} into $RELEASE_TREE, installing nothing"
            print_summary "$old_commit" "$new_commit" \
                "$(commits_advanced "$old_commit" "$new_commit" || true)" 0 0 0
            return 0
        fi
        # Installing the download on disk is pointing .build/release at it:
        # the handover, the app's reboot respawn and the CLI link all look
        # there already. What it pointed at before is kept above, so a failed
        # link or a failed handover can put it back.
        if ! point_release_link "$RELEASE_LINK" "$RELEASE_TREE"; then
            restore_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"
            log_error "could not point $RELEASE_LINK at $RELEASE_TREE (a real directory there, or a failed rename) — the running installation is untouched"
            return 1
        fi
        RELEASE_LINK_MOVED=true
        log "pointed $RELEASE_LINK at $RELEASE_TREE"
    else
        # A local build owns .build/release: hand it back to SwiftPM if a
        # download holds it. What it named is kept, and every exit short of a
        # completed install puts it back, so a failed compile or handover
        # leaves a reboot respawning the downloaded tree that is running now
        # rather than a partial or missing TBDDaemon.
        PREVIOUS_RELEASE_TARGET="$(link_target "$RELEASE_LINK" || true)"
        release_link_yield_to_swiftpm "$RELEASE_LINK" "$PREBUILT_HOME"
        if ! build_products "$UPDATE_SRC"; then
            restore_release_link "$RELEASE_LINK" "$PREVIOUS_RELEASE_TARGET"
            return 1
        fi

        # Stamp only now that the build actually succeeded. This used to run
        # BEFORE build_products, on the theory that the sidecar should always
        # name the same commit as the binaries beside it — but a build that then
        # FAILED left the opposite: a sidecar naming the commit that was
        # attempted, sitting next to binaries that were never touched, with
        # nothing to ever put it right, since the only later write in this same
        # clone is the next update's — success or failure. `$UPDATE_SRC` is one
        # long-lived clone every update reuses (see docs/updating.md), so that
        # wrong sidecar persists until this clone next builds successfully: any
        # `tbd version` or manual inspection pointed at it in the meantime learns
        # about a commit whose fix, or whose bug, was never actually built.
        # Moving the write here removes the premature half entirely — there is
        # now one write site, sequenced after success, so there is nothing to
        # roll back on failure and no separate temp file to manage.
        #
        # The sidecar there describes the build before this one until the
        # stamp replaces it, and the binaries beside it are this build's now,
        # so it goes first: a stamp that fails then leaves nothing to be read
        # as this build's identity. Not before the build, which would strip
        # the identity from the binaries a failed build leaves in place. The
        # install goes by that identity, so a stamp that fails installs
        # nothing.
        rm -f "$build_dir/TBDBuildIdentity.json"
        if ! write_build_identity "$UPDATE_SRC" "$build_dir" "$BUILD_CONFIG"; then
            put_release_link_back
            log_error "could not stamp the build identity of $build_dir — installing nothing"
            return 1
        fi
    fi

    local advanced
    advanced="$(commits_advanced "$old_commit" "$new_commit" || true)"

    if [ "$OPT_DRY_RUN" = true ]; then
        put_release_link_back
        log "dry run: built $BUILD_CONFIG at ${new_commit:-unknown}, installing nothing"
        print_summary "$old_commit" "$new_commit" "$advanced" 0 0 0
        return 0
    fi

    log "assembling and installing the app bundle"
    assemble_app_bundle "$UPDATE_SRC" "$build_dir" "$PATH" || {
        put_release_link_back
        log_error "could not assemble the app bundle"
        return 1
    }
    local bundle_dir
    bundle_dir="$(bundle_dir_for_build "$build_dir")"
    sign_app_bundle "$bundle_dir" || {
        put_release_link_back
        log_error "could not sign the app bundle"
        return 1
    }
    # The bundle carries the identity stamped above; one that names no build
    # would leave the keep, the rollback and the report nothing to compare.
    if ! INSTALLING_BUILD="$(bundle_build_key "$bundle_dir")"; then
        put_release_link_back
        log_error "the app bundle at $bundle_dir names no build — installing nothing"
        return 1
    fi

    # Up to here nothing outside the update clone has changed: walking away
    # costs a wasted build and nothing else. From here the running
    # installation moves, in three steps whose order is load-bearing:
    #
    #   1. install_new_bundle keeps a copy of the installed bundle and swaps
    #      the new one into /Applications while the app is still running.
    #   2. stop_app_before_handover stops the app, so that no viewer is
    #      attached when the daemon changes hands.
    #   3. hand_over_to_new_daemon moves the fleet onto the new build.
    #
    # The installed bundle has to be whole whenever the app quits: on macOS
    # 27, a bundle missing or half-copied at that moment gets everything in
    # the app's coalition force-quit — the daemon, every holder and every
    # agent session (see stop_app_before_handover). So the install stages the
    # new bundle beside the old one and swaps them by two renames, and it
    # finishes before the stop. macOS checks the bundle twice for that exit,
    # just after it and about half a minute later unless the app is launched
    # again first, so after the stop nothing moves the bundle until the
    # handover has finished, or has failed and its rollback has waited out
    # both checks. A run killed after its stop leaves the app down with the
    # second check still to come; the stop recorded the exit, so the next
    # run's install, which then finds the app down, waits it out as well
    # (wait_out_app_exit_checks).
    #
    # A failed install never reaches the stop and leaves the installed bundle
    # as it was, so the app keeps running in front of it. From the stop on,
    # every way out of the run launches the app again, save an interruption
    # while the installation is moving and a failed handover whose rollback
    # did not complete.
    #
    # install_new_bundle and hand_over_to_new_daemon say at each line what
    # undoing that line costs. INSTALL_IN_FLIGHT covers the stretch where an
    # exit main never returns from (a signal, or an `exit` inside a step)
    # can leave the installed bundle and the daemon on different builds:
    # on_update_exit then reports which build is installed and leaves the app
    # stopped, if it was stopped, rather than relaunching into it. It goes up
    # before the first thing moves and comes down once the run knows where it
    # stands again.
    RUNNING_BUILD=""
    [ "$(json_field "$status_json" buildIdentity.origin)" = worktreeHead ] ||
        RUNNING_BUILD="$(build_key_of "$status_json" buildIdentity || true)"
    local handed_over=false kept_key tree
    # TBD Server, from the build being installed, goes in first, so that the
    # handover's launch can go through it when daemon_launch_helper_enabled
    # is on. Its version is installed once and left alone after that
    # (install_launch_helper). It moves nothing the app or the daemon runs
    # from, so it comes before INSTALL_IN_FLIGHT goes up, and it never fails
    # the run: without it every launch is direct.
    log "helper: $(install_launch_helper "$TBD_HOME_DIR" "$build_dir/TBDServer" \
        "$UPDATE_SRC/Sources/TBDServer/Info.plist" 2>&1)" || true
    INSTALL_IN_FLIGHT=true
    if install_new_bundle "$bundle_dir" "$INSTALLED_BUNDLE"; then
        stop_app_before_handover
        hand_over_to_new_daemon "$INSTALLED_BUNDLE" "$build_dir/TBDDaemon" && handed_over=true
    fi
    if [ "$handed_over" = false ]; then
        # The install or the handover failed. A failed install has left the
        # installed bundle as it was, and a failed handover has put in front
        # of the daemon the bundle that matches it (roll_back_bundle); either
        # sets BUNDLE_RESTORE_FAILED when it could not. Put the daemon path
        # back with it, so a reboot respawns the
        # build that is still running. Then the app, in that order: an app
        # that finds no daemon starts one from that path. After a failed
        # install the app was never stopped, so there is nothing to relaunch.
        # The flag stays up until both halves are known to have worked, so an
        # exit before then still leaves the app stopped rather than launching
        # it against a bundle or a path that may name the new build.
        #
        # Each half puts back what the run found, and the two can still
        # disagree: an earlier run interrupted after its swap leaves the new
        # build installed and linked, and the rollback then puts back the
        # kept bundle of the daemon's build while the link goes back to the
        # new build's tree. installed_bundle_matches_release_link checks the
        # pair before the app is launched from it.
        local link_restored=true
        put_release_link_back || link_restored=false
        if [ "$BUNDLE_RESTORE_FAILED" = false ] && [ "$link_restored" = true ] &&
            installed_bundle_matches_release_link; then
            INSTALL_IN_FLIGHT=false
            relaunch_stopped_app
        else
            # Half a rollback leaves what an interruption does: an app
            # launched now could drive, or start, a daemon from another
            # build. install_new_bundle or roll_back_bundle,
            # put_release_link_back and installed_bundle_matches_release_link
            # have each logged what failed.
            log_error "the rollback of the failed install did not complete"
            leave_app_stopped_for_recovery
        fi
        return 1
    fi
    INSTALL_IN_FLIGHT=false

    # The install completed. When the keep kept the bundle the install
    # replaced (BUNDLE_STASHED), the tree that was live when this run started
    # is now the rollback, paired with ~/tbd/updates/previous/TBD.app, which
    # holds that bundle; the exit reconcile keeps it and the new live tree and
    # removes everything older. Not so when the keep kept nothing
    # (keep_installed_bundle): the build was installed already, nothing was,
    # a build the daemon does not run was in front of a kept bundle of the
    # daemon's build, or the install first put back a bundle an interrupted
    # install had left beside the installed path and found it this build.
    # Whatever is at ~/tbd/updates/previous/TBD.app is then an earlier
    # update's, so the record names a prebuilt tree of that bundle's build if
    # one is still here, and otherwise stays as it was. It is decided by what
    # the keep did, not by what was installed before the install began, which
    # the put-back can change.
    if [ "$BUNDLE_STASHED" = true ]; then
        record_prebuilt_rollback "$PREBUILT_HOME" "$PREBUILT_START_LIVE"
    elif kept_key="$(bundle_build_key "$PREVIOUS_BUNDLE")"; then
        for tree in "$PREBUILT_HOME"/*; do
            [ "$(bundle_build_key "$tree" "$tree/TBDBuildIdentity.json")" = "$kept_key" ] || continue
            record_prebuilt_rollback "$PREBUILT_HOME" "$tree"
            break
        done
    fi

    refresh_installed_cli "$build_dir/TBDCLI"

    run_app_stage

    run_wake_stage "${HANDOVER_STARTED:-}"

    print_summary "$old_commit" "$new_commit" "$advanced" \
        "${WAKE_CANDIDATES:-0}" "${WAKE_WOKEN:-0}" "${WAKE_FAILED:-0}"
    return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -uo pipefail
    main "$@"
    exit $?
fi
