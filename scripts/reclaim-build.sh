#!/usr/bin/env bash
# scripts/reclaim-build.sh — reclaim stale disk from idle TBD & Claude-agent worktrees.
# Dev tooling for the tbd repo; NOT part of the shipped product. See
# docs/superpowers/specs/2026-07-08-reclaim-worktree-build-disk-design.md
#
# Usage:
#   scripts/reclaim-build.sh            # reclaim stale builds + dependency installs
#   scripts/reclaim-build.sh --dry-run  # print the plan; delete nothing
#
# What it reclaims, per worktree (a TBD worktree OR a Claude .claude/worktrees/* one):
#   Tier 1 — SwiftPM .build/index-build idle > T1 (6h). Package.swift-gated.
#   Tier 2 — whole SwiftPM .build idle > T2 (48h), no live session. Package.swift-gated.
#   dsym   — the *.dSYM bundles under .build/<triple>/debug, debug build idle >
#            RECLAIM_ACTIVE_GRACE, when Tier 2 does not already take the whole
#            .build. Package.swift-gated. Skipped with TBD_KEEP_DSYM=1 or CI set.
#            See scripts/dsym-prune-lib.sh.
#   installs — node_modules/.terraform idle > T2, no live session. Agent worktrees only
#              (Claude-managed, one-shot; NOT TBD-managed). NOT gated on Package.swift.
#
# Safety rails applied to every worktree before anything is reaped:
#   - never reap a git-worktree-locked worktree (in-use signal from Claude Code)
#   - never reap a worktree whose .build holds the executable of a live process
#     (a running TBDDaemon/TBDApp/TBDHolder; read from the one ps pass)
#   - never reap a worktree that is the cwd of a live process (one lsof -d cwd pass)
#   - never reap a worktree with uncommitted changes (git status --porcelain)
#   - never reap a target touched within RECLAIM_ACTIVE_GRACE (recency guard)
#   - never reap a worktree with a running swift-* build process
#
# The rails that ask git, ps or the file system fail closed: "could not find
# out" does not count as "no".
#   - A rail that cannot read its answer (git, ps, grep or a path lookup failed,
#     or the shell is out of open files) holds that worktree back and logs one
#     WARNING saying what could not be read. The worktree gets that rail's usual
#     SKIP label. When git fails, a folder passes the git rails without a warning
#     only if neither it nor any folder above it has a .git.
#   - When lsof cannot be resolved, or reports no cwd at all, every worktree
#     counts as live and the run reclaims nothing. Every live process has a cwd,
#     so an empty answer means a broken probe, never an idle machine.
#   - An age that find or stat could not read in full holds the worktree back:
#     it is not planned, and a planned build or install is not reaped.
#   - With RECLAIM_EXCLUDE_PATH set, a worktree whose real path cannot be read
#     is held back (SKIP excluded), since it may be the excluded one.
#
# Test seams (env):
#   RECLAIM_WT_JSON     file with `tbd worktree list --json` output (default: run the CLI)
#   RECLAIM_PS_CMD      command emitting `pid args` lines   (default: ps -axo pid,args)
#   RECLAIM_LSOF_CMD    command emitting `lsof -d cwd -Fn`  (default: lsof -d cwd -Fn,
#                       resolved from PATH and then from RECLAIM_LSOF_CANDIDATES)
#   RECLAIM_WORKTREE_LIST_CMD  command emitting `git worktree list --porcelain` output
#                       (default: git -C WORKTREE worktree list --porcelain)
#   RECLAIM_T1_SECONDS  Tier-1 (index-build) idle threshold (default 21600 = 6h)
#   RECLAIM_T2_SECONDS  Tier-2 (.build + installs) idle threshold (default 172800 = 48h)
#   RECLAIM_NOW         epoch seconds treated as "now"      (default: date +%s)
#   RECLAIM_REPO_ROOTS  newline-separated repo roots to scan for .claude/worktrees/*
#                       (default: derived from the TBD worktree list's git-common-dir)
#   RECLAIM_EXCLUDE_PATH  single worktree path to skip unconditionally (all tiers,
#                       both enumeration sources). Paths are compared as given and
#                       canonicalized, so symlinked/trailing-slash/relative variants
#                       of the same dir still match, and so does the path as given
#                       when its real path cannot be read. Empty/unset = no exclusion.
#                       restart.sh passes its own worktree here so the background
#                       reclaim it fires can never race the swift build it overlaps.
#   RECLAIM_OPTOUT_FILE marker file for per-worktree/repo opt-out (default .tbd-reclaim-optout)

RECLAIM_T1_SECONDS="${RECLAIM_T1_SECONDS:-21600}"
RECLAIM_T2_SECONDS="${RECLAIM_T2_SECONDS:-172800}"
RECLAIM_ACTIVE_GRACE="${RECLAIM_ACTIVE_GRACE:-600}"
RECLAIM_OPTOUT_FILE="${RECLAIM_OPTOUT_FILE:-.tbd-reclaim-optout}"

# Newline-separated cwds of every live process, populated once by main() before
# the planning loop and consumed by is_live_cwd(). Declared here so it is defined
# when the script is sourced by the test harness.
LIVE_CWDS=""

# 1 once the live-cwd probe has both run and produced data; set by scan_live_cwds().
# While it is 0 the live-cwd rail knows nothing, so main() treats every worktree
# as live.
LIVE_OK=0

# Absolute locations searched for lsof when PATH does not resolve it. launchd
# hands an agent its own PATH, and /usr/sbin — where macOS keeps lsof — is easy
# to leave off it; resolving by PATH alone lets a short PATH silently disable
# the live-cwd rail.
RECLAIM_LSOF_CANDIDATES=(/usr/sbin/lsof /usr/bin/lsof /usr/local/bin/lsof /opt/homebrew/bin/lsof)

# Dependency-install dirs reaped alongside .build at Tier 2. Kept in one place so
# plan/reap/recency-guard all agree on the set.
INSTALL_DIRS=(node_modules .terraform)

log() { printf '%s\n' "$*" >&2; }

# list_debug_dsyms / prune_debug_dsyms / dsym_prune_disabled, shared with
# restart.sh and test.sh.
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/dsym-prune-lib.sh"

# --- test seams --------------------------------------------------------------
_now()           { printf '%s\n' "${RECLAIM_NOW:-$(date +%s)}"; }
_worktree_json() { if [[ -n "${RECLAIM_WT_JSON:-}" ]]; then cat "$RECLAIM_WT_JSON"; else tbd worktree list --json; fi; }
_ps_lines()      { if [[ -n "${RECLAIM_PS_CMD:-}" ]]; then eval "$RECLAIM_PS_CMD"; else ps -axo pid,args; fi; }
# _lsof_bin -> the lsof to run, from PATH first and then RECLAIM_LSOF_CANDIDATES.
# Nonzero exit when the tool is nowhere to be found.
_lsof_bin() {
  local p
  if p="$(command -v lsof 2>/dev/null)" && [[ -n "$p" ]]; then printf '%s\n' "$p"; return 0; fi
  for p in "${RECLAIM_LSOF_CANDIDATES[@]}"; do
    [[ -x "$p" ]] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}
_lsof_lines()    { if [[ -n "${RECLAIM_LSOF_CMD:-}" ]]; then eval "$RECLAIM_LSOF_CMD"; else local b; b="$(_lsof_bin)" || return 1; "$b" -d cwd -Fn 2>/dev/null; fi; }
# _lsof_available -> exit 0 when the live-cwd probe can run at all. An injected
# seam counts as available; otherwise the tool itself has to resolve. Mirrors
# _lsof_available in scripts/sweep-foreign-worktrees.sh.
_lsof_available() { [[ -n "${RECLAIM_LSOF_CMD:-}" ]] || _lsof_bin >/dev/null; }
_worktree_list_lines() { if [[ -n "${RECLAIM_WORKTREE_LIST_CMD:-}" ]]; then eval "$RECLAIM_WORKTREE_LIST_CMD"; else git -C "$1" worktree list --porcelain 2>/dev/null; fi; }

# --- rails fail closed -------------------------------------------------------
# bash 3.2 (macOS /bin/bash) hides a failed read. When it is out of open files,
# `$(cmd)` gives an empty string with exit status 0, and a `<<<` loop whose temp
# file cannot be written never runs. Both look like "nothing found". So the text
# a rail reads ends in the line PROBE_END, and a rail answers "no" only when it
# has seen that line.
PROBE_END="reclaim-probe-end"

# probe CMD [ARG...] -> CMD's output, then PROBE_END if CMD ran and exited 0.
probe() { "$@" && printf '\n%s\n' "$PROBE_END"; }

# hold_back WORKTREE WHAT -> logs that WHAT could not be read. Always exits 0,
# which is a rail's "yes, skip this one": callers only ask `if rail; then skip`,
# so any other status would let the worktree through.
hold_back() { log "WARNING: holding back $1: could not read $2"; return 0; }

# _git_status_lines WORKTREE -> porcelain status with git's own warnings mixed
# in. git exits 0 after "could not open directory", with that folder's files
# missing from its answer, so the warning is the only sign of the gap.
_git_status_lines() { git -C "$1" status --porcelain 2>&1; }

# --- helpers -----------------------------------------------------------------

# canon_path PATH -> physical path (symlinks resolved, trailing slash dropped);
# falls back to the input verbatim if the directory doesn't exist, so two
# references to a vanished dir still compare equal textually.
canon_path() {
  (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
}

# newest_mtime DIR -> epoch of newest regular file under DIR (empty if none, or
# if DIR is missing). Exit 1 when find or stat failed anywhere under DIR: find
# skips a folder it cannot open and prints the rest, so the newest file may be
# the one it missed. Read it through read_clock.
newest_mtime() {
  local dir="$1"
  [[ -d "$dir" ]] || return 0
  find "$dir" -type f -exec stat -f '%m' {} + 2>/dev/null | sort -rn | head -1
  [[ "${PIPESTATUS[0]}" == 0 ]]
}

# read_clock VAR CLOCK DIR -> sets VAR to what `CLOCK DIR` prints: an epoch, or
# empty when no file was found. Exit 1, with VAR empty, when the clock could not
# be read. Uses probe, so a `$(...)` that never ran does not pass for "no file".
read_clock() {
  local answer; answer="$(probe "$2" "$3")" || true
  if [[ "$answer" != *"$PROBE_END" ]]; then printf -v "$1" '%s' ""; return 1; fi
  printf -v "$1" '%s' "${answer%%$'\n'*}"
}

# dir_mtime DIR -> mtime of DIR itself (empty if missing). Cheap single stat —
# used for install dirs so we never deep-scan a 100k-file node_modules. npm/uv/
# terraform rewrite the top-level dir on install, so its mtime tracks "last
# installed" well enough for a >48h staleness gate. Also used as a recency guard
# over eligible installs (an in-flight install bumps the top-level dir mtime).
dir_mtime() { stat -f '%m' "$1" 2>/dev/null || true; }

# _any_match GLOB -> exit 0 if at least one path matches (literal when none match).
# Used to test for the existence of shell-glob patterns in a safe, literal way.
_any_match() {
  local g
  # shellcheck disable=SC2086 # deliberate glob expansion of the pattern arg
  for g in $1; do [[ -e "$g" ]] && return 0; done
  return 1
}

# install_regenerable WORKTREE NAME -> exit 0 if the install dir NAME under
# WORKTREE is regenerable (has a manifest/lockfile that can re-create it).
# Never reap an install dir without its regenerating lockfile.
install_regenerable() {
  local wt="$1" name="$2"
  case "$name" in
    node_modules) [[ -f "$wt/package.json" ]] ;;
    .terraform)   _any_match "$wt/"'*.tf' ;;
    *) return 1 ;;
  esac
}

# eligible_install_dirs WORKTREE -> newline list of INSTALL_DIRS present AND
# regenerable under the worktree. Directories without a regenerating manifest
# are excluded (e.g. a .venv with no uv.lock or requirements*.txt).
eligible_install_dirs() {
  local wt="$1" d
  for d in "${INSTALL_DIRS[@]}"; do
    [[ -d "$wt/$d" ]] || continue
    install_regenerable "$wt" "$d" || continue
    printf '%s\n' "$d"
  done
}

# worktree_newest_mtime WORKTREE -> epoch of the newest regular file under WT,
# EXCLUDING heavy regenerable / VCS dirs (node_modules/.venv/.terraform/.build/
# .git). Tracks real USE (source edits, test output, logs) instead of the install
# dir's own mtime, which only moves on install and reads an actively developed
# worktree as idle. Empty if no non-pruned file exists. Exit 1 when find or stat
# failed on any part it searched, as newest_mtime does.
worktree_newest_mtime() {
  local wt="$1"
  [[ -d "$wt" ]] || return 0
  find "$wt" \( -name node_modules -o -name .venv -o -name .terraform -o -name .build -o -name .git \) -prune \
      -o -type f -exec stat -f '%m' {} + 2>/dev/null | sort -rn | head -1
  [[ "${PIPESTATUS[0]}" == 0 ]]
}

# has_active_build WORKTREE_PATH -> exit 0 if a swift build process references it
# (or a dsymutil step). The matcher lives in dsym-prune-lib.sh, which also uses
# it to hold the dSYM prune off a link in progress. Only its exit 1 means "no
# build": anything higher is grep failing, or failing to start.
has_active_build() {
  local lines rc=0
  lines="$(probe _ps_lines)" || true
  [[ "$lines" == *"$PROBE_END" ]] || { hold_back "$1" "the process list"; return 0; }
  printf '%s\n' "$lines" | build_procs_name "$1" || rc="${PIPESTATUS[1]}"
  (( rc <= 1 )) && return "$rc"
  hold_back "$1" "the process list (grep exit $rc)"
}

# live_cwds -> newline-separated, deduped absolute cwds of every live process,
# each canonicalized (symlinks resolved) so a process cwd like /var/tmp/... that
# actually is /private/var/tmp/... matches when compared against symlink-resolved
# worktree paths. The `|| true` keeps a no-match `grep` (no live cwds at all)
# from tripping the caller's `set -euo pipefail` when the result is captured.
live_cwds() {
  { _lsof_lines | grep '^n/' | sed 's|^n||' | while IFS= read -r p; do canon_path "$p"; done | sort -u; } || true
}

# is_live_cwd WORKTREE -> exit 0 if any live process cwd is at or below WORKTREE.
# Canonicalizes the worktree path before comparing (symlinks resolved, trailing
# slash dropped) so a symlinked worktree is recognized even when LIVE_CWDS entries
# are already canonical from lsof. Uses the LIVE_CWDS global (populated by main)
# and pure glob matching so paths with regex metacharacters can't misfire.
is_live_cwd() {
  local wt line
  wt="$(canon_path "${1%/}")"
  [[ -n "$wt" ]] || { hold_back "$1" "its real path"; return 0; }
  [[ -n "${LIVE_CWDS:-}" ]] || return 1
  while IFS= read -r line; do
    [[ "$line" == "$PROBE_END" ]] && return 1
    [[ -n "$line" ]] || continue
    [[ "$line" == "$wt" || "$line" == "$wt"/* ]] && return 0
  done <<< "$LIVE_CWDS"$'\n'"$PROBE_END"
  hold_back "$1" "the list of live cwds"
}

# scan_live_cwds -> sets LIVE_CWDS, and LIVE_OK=1 only when the answer can be
# trusted. Fails closed: an lsof that cannot be resolved, or a probe that runs
# and reports no cwd at all, both leave LIVE_OK=0 and main() then treats every
# worktree as live. The empty result is itself the failure signal, because a
# working probe always reports at least this script's own cwd. Mirrors
# scan_live() in scripts/sweep-foreign-worktrees.sh.
scan_live_cwds() {
  LIVE_OK=0; LIVE_CWDS=""
  _lsof_available || return 0
  LIVE_CWDS="$(live_cwds)"
  [[ -n "$LIVE_CWDS" ]] || return 0
  LIVE_OK=1
}

# has_live_binary WORKTREE -> exit 0 if a live process is executing a binary
# under <WORKTREE>/.build. A running TBDDaemon/TBDApp/TBDHolder matches no other
# rail: it is not a build process, and a daemon's own cwd is /, so the live-cwd
# rail cannot see it either — yet deleting the .build it was launched from
# leaves a process that can no longer spawn its own helpers. Reads the same
# `ps` seam as has_active_build rather than lsof, so no missing external tool
# can switch this rail off. Matching is pure glob against the command's first
# field, anchored at "<wt>/.build/": a worktree path may contain regex
# metacharacters, and a sibling worktree whose path merely shares a prefix must
# never protect this one.
has_live_binary() {
  local wt raw lines pid cmd
  raw="${1%/}"
  [[ -n "$raw" ]] || return 1
  wt="$(canon_path "$raw")"
  [[ -n "$wt" ]] || { hold_back "$1" "its real path"; return 0; }
  lines="$(probe _ps_lines)" || true
  while read -r pid cmd; do
    [[ "$pid" == "$PROBE_END" ]] && return 1
    [[ -n "$cmd" ]] || continue
    # Both spellings: a process's argv carries whatever path it was launched
    # with, which need not be the canonical one when the worktree is listed
    # through a symlink or an unnormalized path.
    [[ "$cmd" == "$wt"/.build/* || "$cmd" == "$raw"/.build/* ]] && return 0
  done <<< "$lines"
  hold_back "$1" "the process list"
}

# in_a_repo PATH -> exit 0 if PATH or a folder above it has a .git, so git would
# answer for PATH from that repo. Used when git fails: git also says "not a git
# repository" when it cannot read the repo's .git, so its own answer cannot
# clear a folder. Checks the path as given and its real path, which is the one
# git walks up. Exit 0 when the real path is unknown.
in_a_repo() {
  local p real
  real="$(canon_path "${1%/}")"
  [[ -n "$real" ]] || return 0
  for p in "${1%/}" "$real"; do
    while [[ -n "$p" ]]; do
      [[ -e "$p/.git" ]] && return 0
      [[ "$p" == */* ]] || break
      p="${p%/*}"
    done
  done
  [[ -e /.git ]]
}

# is_dirty WORKTREE -> exit 0 if the worktree has uncommitted changes, or if git
# could not read all of it. When git cannot answer for a path that is in no
# repo, the path counts as clean.
is_dirty() {
  local wt="$1" out
  out="$(probe _git_status_lines "$wt")" || true
  [[ "$out" == $'\n'"$PROBE_END" ]] && return 1
  # "XY path" is a change. Anything else is git saying what went wrong.
  [[ "$out" == ??" "* ]] && return 0
  in_a_repo "$wt" || return 1
  hold_back "$wt" "git status${out:+ (${out%%$'\n'*})}"
}

# is_worktree_locked WORKTREE -> exit 0 if git reports this worktree as locked.
# Parses --porcelain output: each block starts with "worktree <path>", and a locked
# worktree's block contains a line that is exactly "locked" or starts with "locked ".
# Paths are canonicalized before comparing. When git cannot answer for a path
# that is in no repo, the path counts as not locked.
#
# The list is read into a variable, never from `< <(...)`: bash 3.2 closes the
# descriptor behind a process substitution only when control is back outside
# every function. main() calls this once per worktree, so each call would leave
# one open until the run has none left.
is_worktree_locked() {
  local target lines line cur=""
  target="$(canon_path "${1%/}")"
  [[ -n "$target" ]] || { hold_back "$1" "its real path"; return 0; }
  lines="$(probe _worktree_list_lines "$1")" || true
  while IFS= read -r line; do
    case "$line" in
      "$PROBE_END") return 1 ;;
      "worktree "*) cur="${line#worktree }" ;;
      "locked"|"locked "*)
        cur="$(canon_path "$cur")"
        [[ -n "$cur" ]] || break
        [[ "$cur" == "$target" ]] && return 0 ;;
    esac
  done <<< "$lines"
  in_a_repo "$1" || return 1
  hold_back "$1" "its git worktree lock"
}

# has_reclaimable WORKTREE -> exit 0 if the reaper can act on this worktree at
# all: a SwiftPM .build (Package.swift-gated, so a stray non-Swift `.build` is
# left alone) or any eligible dependency-install dir (one with a regenerating
# manifest/lockfile).
has_reclaimable() {
  local wt="$1"
  [[ -f "$wt/Package.swift" && -d "$wt/.build" ]] && return 0
  [[ -n "$(eligible_install_dirs "$wt")" ]]
}

# reclaim_opted_out WORKTREE -> exit 0 if opted out via marker file.
# Per-worktree or per-repo opt-out marker makes the reaper skip it on EVERY
# invocation path (launchd, restart.sh, manual), unlike TBD_SKIP_RECLAIM which
# only gates restart.sh's background launch. A path that is in no repo has no
# repo marker to look for.
reclaim_opted_out() {
  local wt="$1" root
  [[ -e "$wt/$RECLAIM_OPTOUT_FILE" ]] && return 0
  root="$(probe repo_root_for_worktree "$wt")" || true
  if [[ "$root" != *"$PROBE_END" ]]; then
    in_a_repo "$wt" || return 1
    hold_back "$wt" "its repo root"
    return 0
  fi
  [[ -e "${root%%$'\n'*}/$RECLAIM_OPTOUT_FILE" ]]
}

# list_worktrees_tsv -> "<path>\t<liveSessions>\t<source>" for each active worktree
# Source is "tbd" for TBD-managed worktrees.
list_worktrees_tsv() {
  _worktree_json | jq -r '.[] | select(.status == "active") | [.path, (.liveClaudeSessionCount // 0), "tbd"] | @tsv'
}

# repo_root_for_worktree WORKTREE_PATH -> absolute repo root (parent of the
# common .git dir), or nonzero exit if the worktree is gone / not a git dir.
# A TBD worktree may have been deleted between listing and probing; callers
# guard with `|| continue`.
repo_root_for_worktree() {
  local wt="$1" common_git
  common_git="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  [[ -n "$common_git" ]] || return 1
  dirname "$common_git"
}

# repo_roots -> unique repo roots to scan for Claude agent worktrees.
# RECLAIM_REPO_ROOTS (newline-separated), when set, is used INSTEAD of
# deriving roots from the TBD worktree list — the test injection seam.
repo_roots() {
  if [[ -n "${RECLAIM_REPO_ROOTS:-}" ]]; then
    printf '%s\n' "$RECLAIM_REPO_ROOTS"
  else
    local wt sessions root
    while IFS=$'\t' read -r wt sessions; do
      [[ -n "$wt" ]] || continue
      root="$(repo_root_for_worktree "$wt")" || continue
      [[ -n "$root" ]] || continue
      printf '%s\n' "$root"
    done < <(list_worktrees_tsv)
  fi | grep -v '^[[:space:]]*$' | sort -u
}

# claude_agent_worktrees_tsv -> "<path>\t0\t<source>" for each .claude/worktrees/*/ dir
# under every repo root. These have no TBD session concept, so they're always
# reported with 0 live sessions (Tier-2 eligible on idleness alone). The
# live-cwd / dirty gates in main() are what protect a busy agent worktree.
# Source is "agent" for Claude-managed agent worktrees.
claude_agent_worktrees_tsv() {
  local root d
  while IFS= read -r root; do
    [[ -n "$root" ]] || continue
    for d in "$root"/.claude/worktrees/*/; do
      [[ -d "$d" ]] || continue
      printf '%s\t0\tagent\n' "${d%/}"
    done
  done < <(repo_roots)
}

# list_all_worktrees_tsv -> combined TBD + Claude-agent worktrees, deduped by
# path (first occurrence wins, so a TBD-list session count beats the
# Claude-agent default of 0 if the same path somehow appears in both).
list_all_worktrees_tsv() {
  { list_worktrees_tsv; claude_agent_worktrees_tsv; } | awk -F'\t' '!seen[$1]++'
}

# plan_worktree WORKTREE_PATH LIVE_SESSIONS SOURCE -> decision line(s):
#   PLAN tier1 <wt>     rm .build/index-build
#   PLAN tier2 <wt>     rm whole .build
#   PLAN dsym <wt>      rm .build/<triple>/debug/**/*.dSYM
#   PLAN installs <wt>  rm node_modules/.terraform (agent worktrees only)
#   SKIP active-build|fresh <wt>
# Tier 1/2 apply to all worktrees. Installs apply only to agent worktrees.
# A SwiftPM worktree may emit both a .build tier line AND an installs line.
plan_worktree() {
  local wt="$1" sessions="$2" source="$3"
  local now t1 t2
  now="$(_now)"; t1="$RECLAIM_T1_SECONDS"; t2="$RECLAIM_T2_SECONDS"

  local has_swift_build=false
  [[ -f "$wt/Package.swift" && -d "$wt/.build" ]] && has_swift_build=true

  # An in-flight swift build means an active worktree — leave it entirely alone.
  if [[ "$has_swift_build" == true ]] && has_active_build "$wt"; then
    echo "SKIP active-build $wt"
    return 0
  fi

  local emitted=false

  if [[ "$has_swift_build" == true ]]; then
    local build="$wt/.build" dbg_m idx_m dbg_dir
    # Tier 2 first (deleting the whole .build subsumes Tier 1). Measured on the
    # debug build, which Tier 1 never touches, so the clock is independent.
    # Derive the build-triple dir by glob so this fires on Intel
    # (x86_64-apple-macosx) as well as Apple Silicon (arm64-apple-macosx).
    # A clock that cannot be read holds back the whole worktree, installs too.
    dbg_dir="$(find "$build" -maxdepth 1 -type d -name '*-apple-macosx' 2>/dev/null | head -1)"
    read_clock dbg_m newest_mtime "$dbg_dir" || { hold_back "$wt" "the age of its build"; return 0; }
    if [[ -n "$dbg_m" ]] && (( now - dbg_m >= t2 )) && (( sessions == 0 )); then
      echo "PLAN tier2 $wt"; emitted=true
    else
      read_clock idx_m newest_mtime "$build/index-build" || { hold_back "$wt" "the age of its index"; return 0; }
      if [[ -n "$idx_m" ]] && (( now - idx_m >= t1 )); then
        echo "PLAN tier1 $wt"; emitted=true
      fi
      # The debug build's dSYMs are dead weight from the moment the link
      # finishes (scripts/dsym-prune-lib.sh), so the only clock is the grace
      # that keeps this off a link still writing one.
      if ! dsym_prune_disabled && [[ -n "$dbg_m" ]] \
          && (( now - dbg_m >= RECLAIM_ACTIVE_GRACE )) \
          && [[ -n "$(list_debug_dsyms "$wt")" ]]; then
        echo "PLAN dsym $wt"; emitted=true
      fi
    fi
  fi

  # Dependency installs: reap only for agent worktrees when the WORKTREE has been
  # idle (no real use) for T2 and there's no live session — independent of
  # Package.swift so node/python/terraform worktrees are covered. Idleness is the
  # worktree's newest non-pruned file mtime (tracks use), NOT the install dir's own
  # mtime. Installs on TBD-managed worktrees are never reaped (they're never
  # orphaned, only idle, and idle-clock reaping would footgun daily-driver worktrees).
  if [[ "$source" == "agent" ]] && (( sessions == 0 )) && [[ -n "$(eligible_install_dirs "$wt")" ]]; then
    # An eligible install has a manifest beside it, which is a file this clock
    # counts, so an empty answer means the files could not be read.
    local act
    if ! read_clock act worktree_newest_mtime "$wt" || [[ -z "$act" ]]; then
      hold_back "$wt" "when it was last used"
    elif (( now - act >= t2 )); then
      echo "PLAN installs $wt"; emitted=true
    fi
  fi

  # Preserve the original "SKIP fresh" signal for a SwiftPM worktree that had a
  # .build but nothing aged out. Install-only / non-Swift worktrees stay silent
  # when nothing qualifies (they never emitted a line before this feature).
  if [[ "$has_swift_build" == true && "$emitted" == false ]]; then
    echo "SKIP fresh $wt"
  fi
}

_avail_kb() { df -k /System/Volumes/Data 2>/dev/null | awk 'NR==2 {print $4}' || true; }

main() {
  local dry=false
  [[ "${1:-}" == "--dry-run" ]] && dry=true

  local avail_before=""
  if [[ "$dry" != "true" ]]; then avail_before="$(_avail_kb)"; fi
  local plan_file; plan_file="$(mktemp)"

  # One lsof pass for the whole run — the live-cwd gate for every worktree.
  # It fails closed: a probe that could not run, or ran and found no cwd at
  # all, leaves LIVE_OK at 0 and every worktree is then treated as live.
  scan_live_cwds
  if (( LIVE_OK == 0 )); then
    log "WARNING: live-process probe produced no cwds (lsof unavailable or unreadable) — treating EVERY worktree as live; nothing will be reclaimed this run"
  fi

  # Canonicalize the exclusion once up front; per-worktree paths are
  # canonicalized in the loop so symlink/trailing-slash/relative variants of
  # the same dir can't defeat the match (restart.sh derives its REPO_ROOT
  # from dirname "$0", which need not be textually identical to what the
  # TBD list or the .claude/worktrees glob reports). The paths are compared as
  # given too, which still works when a real path cannot be read. A worktree
  # whose own real path cannot be read may be the excluded one, so it is held
  # back.
  local exclude="${RECLAIM_EXCLUDE_PATH:-}" exclude_canon="" wt_canon
  if [[ -n "$exclude" ]]; then
    exclude="${exclude%/}"
    exclude_canon="$(canon_path "$exclude")"
  fi

  local wt sessions source
  while IFS=$'\t' read -r wt sessions source; do
    [[ -n "$wt" ]] || continue
    if [[ -n "$exclude" ]]; then
      if [[ "${wt%/}" == "$exclude" ]]; then
        echo "SKIP excluded $wt"; continue
      fi
      wt_canon="$(canon_path "${wt%/}")"
      if [[ -z "$wt_canon" ]]; then
        hold_back "$wt" "its real path"; echo "SKIP excluded $wt"; continue
      fi
      if [[ "$wt_canon" == "$exclude" || "$wt_canon" == "$exclude_canon" ]]; then
        echo "SKIP excluded $wt"; continue
      fi
    fi
    if reclaim_opted_out "$wt"; then echo "SKIP opted-out $wt"; continue; fi
    if is_worktree_locked "$wt"; then echo "SKIP locked $wt"; continue; fi
    if has_live_binary "$wt"; then echo "SKIP live-binary $wt"; continue; fi
    if (( LIVE_OK == 0 )); then echo "SKIP live-unknown $wt"; continue; fi
    if is_live_cwd "$wt"; then echo "SKIP live-cwd $wt"; continue; fi
    if is_dirty "$wt"; then echo "SKIP dirty $wt"; continue; fi
    has_reclaimable "$wt" || continue
    plan_worktree "$wt" "$sessions" "$source"
  done < <(list_all_worktrees_tsv) | tee "$plan_file" >&2

  if [[ "$dry" != "true" ]]; then
    local action tier path
    while read -r action tier path; do
      [[ "$action" == "PLAN" ]] || continue
      case "$tier" in
        tier1|tier2|dsym)
          if has_active_build "$path"; then log "skip (now active): $path"; continue; fi
          # A daemon or holder can be started from this .build in the window
          # between the plan and the reap, so the rail is re-read here too.
          if has_live_binary "$path"; then log "skip (live binary): $path"; continue; fi
          # Defense-in-depth: has_active_build's ps allowlist misses the dependency
          # fetch phase (top-level swift-build carries no worktree path; its git
          # children do the writing). A live fetch/build/index touches .build
          # continuously, so skip if anything under .build was written very recently.
          # The plan saw files here, so a .build that shows none was not read.
          local newest
          if ! read_clock newest newest_mtime "$path/.build" || [[ -z "$newest" && -d "$path/.build" ]]; then
            hold_back "$path" "the age of its build"; continue
          fi
          if [[ -n "$newest" ]] && (( $(_now) - newest < RECLAIM_ACTIVE_GRACE )); then
            log "skip (recently active): $path"; continue
          fi
          if [[ "$tier" == "tier1" ]]; then
            if rm -rf "$path/.build/index-build"; then log "reclaimed index-build: $path"; else log "rm failed: $path"; fi
          elif [[ "$tier" == "dsym" ]]; then
            log "reclaiming dSYMs: $path"; DSYM_PRUNE_PS_CMD="${RECLAIM_PS_CMD:-}" prune_debug_dsyms "$path" >&2
          else
            if rm -rf "$path/.build"; then log "reclaimed .build: $path"; else log "rm failed: $path"; fi
          fi
          ;;
        installs)
          local elig; elig="$(eligible_install_dirs "$path")"
          [[ -n "$elig" ]] || continue
          # Recency guard: an in-flight install bumps the top-level dir mtime.
          local d newest_dir="" m
          while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            m="$(dir_mtime "$path/$d")"
            [[ -n "$m" ]] || { newest_dir=""; break; }
            if [[ -z "$newest_dir" ]] || (( m > newest_dir )); then newest_dir="$m"; fi
          done <<< "$elig"
          if [[ -z "$newest_dir" ]]; then hold_back "$path" "the age of its installs"; continue; fi
          if (( $(_now) - newest_dir < RECLAIM_ACTIVE_GRACE )); then
            log "skip (recently active installs): $path"; continue
          fi
          while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            # ${path:?} guards against an empty path ever expanding rm -rf to /$d.
            if rm -rf "${path:?}/$d"; then log "reclaimed $d: $path"; else log "rm failed ($d): $path"; fi
          done <<< "$elig"
          ;;
      esac
    done < "$plan_file"
  fi

  rm -f "$plan_file"
  if [[ "$dry" != "true" ]]; then
    local avail_after; avail_after="$(_avail_kb)"
    if [[ -n "${avail_before:-}" && -n "${avail_after:-}" ]]; then
      log "df delta: $(( (avail_after - avail_before) / 1024 )) MiB freed on /System/Volumes/Data"
    fi
  fi
}

# --- entrypoint (strict mode only when executed, not when sourced) -----------
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  main "$@"
fi
