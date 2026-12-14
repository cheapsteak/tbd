#!/usr/bin/env bash
# Tests for scripts/restart-bundle-lib.sh — run: bash scripts/restart-bundle-lib.test.sh
#
# Every case runs against a temp directory. The three functions that reach for
# system tools (codesign/security, open, pkill/pgrep) get stubs on a temp PATH
# that record their arguments, and the library's `TBD_LSREGISTER` and
# `TBD_OPENSSL` seams point at stubs that do the same, with
# `TBD_SIGNING_KEYCHAIN` inside the temp directory, so nothing here signs,
# creates a keychain or a key, launches, registers, or kills anything real. The daemon process cases start copies of `sleep` of
# their own and signal only those. macOS-only: the assembly reads `plutil` and
# the install uses `/bin/cp -cR`. The install cases that watch the installed
# path while a copy runs point the `TBD_BUNDLE_CP` seam at a stub that records
# it and copies with `/bin/cp`.
# shellcheck disable=SC2329 # test_* helpers are dispatched dynamically below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
HELPER="$HERE/restart-bundle-lib.sh"
SOURCE_PLIST="$REPO_ROOT/Resources/TBDApp.Info.plist"
SCHEMA_EPOCH_FILE="$REPO_ROOT/Sources/TBDShared/SchemaEpoch.swift"

if [ ! -f "$HELPER" ]; then
    echo "FAIL - bundle helper is missing: $HELPER"
    exit 1
fi

FAIL=0
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/restart-bundle-test.XXXXXX")"
# Only this shell may delete TEST_TMP. A child bash forks for `sleep 30 &` keeps
# a copy of this trap until it execs, and runs it if a signal lands first, on
# bash 3.2 as well as bash 5.
HARNESS_PID="$$"
# True only in the harness's own shell. `$$` names the harness in every child it
# forks too, and bash 3.2 has no BASHPID, so ask a process this shell execs for
# its parent pid.
in_harness_shell() { [ "$(exec /bin/sh -c 'echo "$PPID"')" = "$HARNESS_PID" ]; }
trap 'in_harness_shell && rm -rf "$TEST_TMP"' EXIT

# The library reaches LaunchServices by absolute path, so PATH cannot shadow
# it. Point its seam at a stub that records the call instead, or the install
# cases would register their fixture bundles — which carry the real bundle
# identifier and tbd:// scheme — with the developer's LaunchServices, and the
# last one registered would take tbd:// URLs. Set before the library is
# sourced, since it reads the seam then, and exported so the cases that source
# it again in a `bash -c` get the stub too.
export TBD_LSREGISTER="$TEST_TMP/stub-lsregister"
cat > "$TBD_LSREGISTER" << 'EOF'
#!/bin/sh
printf 'lsregister %s\n' "$*" >> "${FAKE_LSREGISTER_LOG:-/dev/null}"
EOF
chmod +x "$TBD_LSREGISTER"

# Signing creates its identity with openssl, also reached by absolute path, in
# a keychain under ~/Library/Keychains. Point both seams into TEST_TMP before
# the library is sourced, so that no case, even one that forgets the stubs,
# can run the real /usr/bin/openssl or touch the developer's keychains; the
# signing cases name a keychain of their own besides. And never wait on a
# provisioning lock: a case that wants a wait asks for one.
#
# The openssl stub records its arguments to STUB_LOG and writes each file it
# is asked for (-out, -keyout). Like /usr/bin/openssl, which is LibreSSL, it
# rejects `pkcs12 -legacy` unless STUB_OPENSSL_LEGACY is set, the way an
# OpenSSL 3 would accept it. STUB_OPENSSL_FAILS fails every call.
export TBD_SIGNING_KEYCHAIN="$TEST_TMP/keychains-unused/tbd-signing.keychain-db"
export TBD_SIGNING_LOCK_WAIT_SECONDS=0
export TBD_OPENSSL="$TEST_TMP/stub-openssl"
cat > "$TBD_OPENSSL" << 'EOF'
#!/bin/sh
printf 'openssl %s\n' "$*" >> "${STUB_LOG:-/dev/null}"
[ -z "${STUB_OPENSSL_FAILS:-}" ] || exit 1
for arg in "$@"; do
    if [ "$arg" = -legacy ] && [ -z "${STUB_OPENSSL_LEGACY:-}" ]; then
        echo "unknown option '-legacy'" >&2
        exit 1
    fi
done
want=""
for arg in "$@"; do
    if [ -n "$want" ]; then
        printf 'stub %s\n' "$want" > "$arg" || exit 1
        want=""
        continue
    fi
    case "$arg" in
        -out | -keyout) want="$arg" ;;
    esac
done
exit 0
EOF
chmod +x "$TBD_OPENSSL"

# shellcheck source=/dev/null
source "$HELPER"

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAIL=1; }

assert_ok() {
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d: expected success"; fi
}

assert_fail() {
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then fail "$d: expected failure"; else pass "$d"; fi
}

assert_eq() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: expected [$2] got [$3]"; fi
}

assert_file() {
    if [ -f "$2" ]; then pass "$1"; else fail "$1: missing $2"; fi
}

assert_no_file() {
    if [ -f "$2" ]; then fail "$1: unexpected $2"; else pass "$1"; fi
}

# A resource bundle is a directory, so "it is gone" has to be asserted on the
# directory itself — an emptied-but-surviving bundle is still an orphan the
# next person debugging a resource lookup has to rule out.
assert_no_dir() {
    if [ -d "$2" ]; then fail "$1: unexpected $2"; else pass "$1"; fi
}

# Pass when <output> contains <text>, matched literally: the expected lines
# here are full of parentheses, brackets and dots that a regex would misread.
# A here-string rather than a pipe, so that grep -q leaving early cannot turn
# into a SIGPIPE that pipefail reports as no match.
#
#   assert_contains <description> <text> <output>
assert_contains() {
    if grep -qF -- "$2" <<< "$3"; then
        pass "$1"
    else
        fail "$1: [$2] not found in output"
    fi
}

assert_not_contains() {
    if grep -qF -- "$2" <<< "$3"; then
        fail "$1: [$2] unexpectedly present"
    else
        pass "$1"
    fi
}

# Read one top-level field out of the sidecar without assuming jq is installed.
sidecar_field() {
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"
}

# A throwaway git repo shaped like the parts of TBD the bundle path reads:
# a source plist, an icon, a Sources/ tree the dirty check looks at, and the
# real SchemaEpoch.swift the build identity reads its epoch from.
mkrepo() {
    local d
    d="$(mktemp -d "$TEST_TMP/repo.XXXXXX")"
    git -C "$d" init -q -b main
    git -C "$d" config user.email t@t.t
    git -C "$d" config user.name t
    mkdir -p "$d/Sources/TBDShared" "$d/Resources"
    echo "// seed" > "$d/Sources/Seed.swift"
    cp "$SCHEMA_EPOCH_FILE" "$d/Sources/TBDShared/SchemaEpoch.swift"
    cp "$SOURCE_PLIST" "$d/Resources/TBDApp.Info.plist"
    printf 'icns' > "$d/Resources/AppIcon.icns"
    echo "// package" > "$d/Package.swift"
    git -C "$d" add -A
    git -C "$d" commit -q -m seed
    printf '%s\n' "$d"
}

# A build directory with the outputs the assembly copies from.
mkbuild() {
    local d="$1"
    mkdir -p "$d"
    printf '#!/bin/sh\nexit 0\n' > "$d/TBDApp"
    chmod +x "$d/TBDApp"
    mkdir -p "$d/TBD_TBDApp.bundle"
    printf 'strings' > "$d/TBD_TBDApp.bundle/Localizable.strings"
}

# A PATH whose first entry holds stub tools that log their arguments.
mkstubs() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/codesign" << 'EOF'
#!/bin/sh
printf '%s\n' "codesign $*" >> "$STUB_LOG"
EOF
    # A keychain is a file here and an identity is a line in it: create-keychain
    # makes the file (refusing one that exists, as the real one does), import
    # writes the line into the file after -k, find-identity reads it back, and
    # delete-keychain removes the file. The keychain is the last argument of
    # every other subcommand signing uses. STUB_UNLOCK_FAILS and
    # STUB_IMPORT_FAILS fail those two subcommands.
    cat > "$dir/security" << 'EOF'
#!/bin/sh
printf '%s\n' "security $*" >> "$STUB_LOG"
cmd="$1"
for last; do :; done
case "$cmd" in
    find-identity)
        if grep -qx identity "$last" 2>/dev/null; then
            echo '  1) ABC123 "TBD Dev Signing" (CSSMERR_TP_NOT_TRUSTED)'
        fi
        ;;
    create-keychain)
        [ ! -e "$last" ] || exit 48
        : > "$last"
        ;;
    delete-keychain) rm -f "$last" ;;
    unlock-keychain) [ -z "${STUB_UNLOCK_FAILS:-}" ] || exit 51 ;;
    import)
        [ -z "${STUB_IMPORT_FAILS:-}" ] || exit 1
        keychain=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -k ]; then shift; keychain="$1"; fi
            shift
        done
        echo identity >> "$keychain"
        ;;
esac
exit 0
EOF
    cat > "$dir/open" << 'EOF'
#!/bin/sh
printf '%s\n' "open $*" >> "$STUB_LOG"
EOF
    cat > "$dir/pkill" << 'EOF'
#!/bin/sh
printf '%s\n' "pkill $*" >> "$STUB_LOG"
[ -n "${STUB_PROCESS_ALIVE:-}" ] && exit 0
exit 1
EOF
    cat > "$dir/pgrep" << 'EOF'
#!/bin/sh
printf '%s\n' "pgrep $*" >> "$STUB_LOG"
if [ -n "${STUB_PROCESS_ALIVE:-}" ]; then echo 4242; exit 0; fi
exit 1
EOF
    chmod +x "$dir"/*
}

# MARK: - Build identity

test_build_identity_describes_the_tree() {
    local repo build sidecar
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    assert_ok "write_build_identity succeeds on a clean checkout" \
        write_build_identity "$repo" "$build"
    sidecar="$build/TBDBuildIdentity.json"
    assert_file "write_build_identity writes the sidecar" "$sidecar"

    assert_ok "sidecar is valid JSON" python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$sidecar"
    assert_eq "commit is the tree's HEAD" \
        "$(git -C "$repo" rev-parse HEAD)" "$(sidecar_field "$sidecar" commit)"
    assert_eq "branch is the checked-out branch" "main" "$(sidecar_field "$sidecar" branch)"
    assert_eq "sourceWorktree is the repo root" "$repo" "$(sidecar_field "$sidecar" sourceWorktree)"
    assert_eq "a clean tree is not dirty" "False" "$(sidecar_field "$sidecar" dirty)"

    local short_commit built_at
    short_commit="$(sidecar_field "$sidecar" shortCommit)"
    if [ "${#short_commit}" -ge 7 ]; then
        pass "shortCommit is at least 7 characters"
    else
        fail "shortCommit is at least 7 characters: got [$short_commit]"
    fi
    built_at="$(sidecar_field "$sidecar" builtAt)"
    if [[ "$built_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        pass "builtAt is ISO-8601 UTC"
    else
        fail "builtAt is ISO-8601 UTC: got [$built_at]"
    fi
}

# The build configuration is part of the identity when the caller names it,
# since a release and a debug build of one tree are two builds that the
# other fields cannot tell apart. Without one, the stamp records none.
test_build_identity_records_the_configuration() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/debug"
    mkbuild "$build"

    write_build_identity "$repo" "$build" debug >/dev/null 2>&1
    assert_ok "a sidecar with a configuration is valid JSON" \
        python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$build/TBDBuildIdentity.json"
    assert_eq "it records the configuration it is given" \
        "debug" "$(sidecar_field "$build/TBDBuildIdentity.json" configuration)"

    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assert_ok "a sidecar without one is valid JSON" \
        python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$build/TBDBuildIdentity.json"
    assert_eq "and records none when given none" "None" \
        "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("configuration"))' \
            "$build/TBDBuildIdentity.json")"
}

test_build_identity_marks_a_dirty_tree() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    echo "// edit" >> "$repo/Sources/Seed.swift"
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assert_eq "an edited Sources/ file makes the build dirty" \
        "True" "$(sidecar_field "$build/TBDBuildIdentity.json" dirty)"
}

test_build_identity_ignores_dirt_outside_the_build() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    echo "stray" > "$repo/notes.txt"
    mkdir -p "$repo/docs"
    echo "doc" > "$repo/docs/thing.md"
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assert_eq "dirt outside the compiled paths does not make the build dirty" \
        "False" "$(sidecar_field "$build/TBDBuildIdentity.json" dirty)"
}

test_build_identity_records_a_detached_head() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    git -C "$repo" checkout -q --detach HEAD
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assert_eq "a detached checkout records the literal HEAD as its branch" \
        "HEAD" "$(sidecar_field "$build/TBDBuildIdentity.json" branch)"
}

test_build_identity_refuses_a_non_repo() {
    local plain build
    plain="$(mktemp -d "$TEST_TMP/plain.XXXXXX")"
    build="$plain/.build/release"
    mkbuild "$build"

    assert_fail "write_build_identity refuses a directory that is not a checkout" \
        write_build_identity "$plain" "$build"
    assert_no_file "a non-checkout leaves no sidecar" "$build/TBDBuildIdentity.json"
}

# SwiftPM creates .build/<config> as a symlink and skips that step when a real
# directory is already there, which would send the binaries somewhere the
# installer never looks. The stamp defers instead of creating the directory.
test_build_identity_defers_when_the_build_dir_is_absent() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/release"

    assert_fail "write_build_identity defers when the build dir does not exist" \
        write_build_identity "$repo" "$build"
    if [ -d "$build" ]; then
        fail "deferring does not create the build directory"
    else
        pass "deferring does not create the build directory"
    fi
}

test_build_identity_rejects_missing_arguments() {
    assert_fail "write_build_identity needs both arguments" write_build_identity "" ""
}

# The daemon drops a retired column only once the bundle kept for rollback
# records a schema epoch at or past the column's, so the epoch has to reach
# the sidecar, and from the tree being built rather than from anywhere else.
test_build_identity_records_the_schema_epoch() {
    local repo build sidecar expected
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    # Read the real declaration independently of the script's own pattern, so
    # a pattern that stops matching the real file fails here.
    expected="$(python3 -c '
import re, sys
text = open(sys.argv[1]).read()
print(re.search(r"^\s*public static let current = (\d+)\s*$", text, re.M).group(1))
' "$SCHEMA_EPOCH_FILE")"
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    sidecar="$build/TBDBuildIdentity.json"
    assert_eq "the sidecar records the real SchemaEpoch.current" \
        "$expected" "$(sidecar_field "$sidecar" schemaEpoch)"
    assert_ok "the schema epoch is a JSON integer" python3 -c '
import json, sys
value = json.load(open(sys.argv[1]))["schemaEpoch"]
sys.exit(0 if type(value) is int else 1)
' "$sidecar"

    # An epoch the real file never holds, so the sidecar can only carry it by
    # reading the tree being built.
    other_epoch=$((expected + 100))
    sed -E "s/(public static let current = )[0-9]+/\1${other_epoch}/" "$SCHEMA_EPOCH_FILE" \
        > "$repo/Sources/TBDShared/SchemaEpoch.swift"
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assert_eq "the schema epoch comes from the tree being built" \
        "$other_epoch" "$(sidecar_field "$sidecar" schemaEpoch)"
}

# A bundle without an epoch holds every column drop until the next update
# replaces it, so a tree whose epoch cannot be read gets no sidecar and an
# error naming the file, never a sidecar that silently lacks the key.
test_build_identity_fails_without_a_schema_epoch() {
    local repo build err
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    rm "$repo/Sources/TBDShared/SchemaEpoch.swift"
    assert_fail "write_build_identity fails when SchemaEpoch.swift is missing" \
        write_build_identity "$repo" "$build"
    assert_no_file "a missing schema epoch leaves no sidecar" "$build/TBDBuildIdentity.json"
    err="$(write_build_identity "$repo" "$build" 2>&1 >/dev/null)"
    if [[ "$err" == *"Sources/TBDShared/SchemaEpoch.swift"* ]]; then
        pass "the failure names the missing file"
    else
        fail "the failure names the missing file: got [$err]"
    fi
}

test_build_identity_fails_on_an_unreadable_schema_epoch() {
    local repo build file
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    file="$repo/Sources/TBDShared/SchemaEpoch.swift"

    sed -E 's/(public static let current = )[0-9]+/\1base + 1/' "$SCHEMA_EPOCH_FILE" > "$file"
    assert_fail "write_build_identity fails when the epoch is not a plain integer" \
        write_build_identity "$repo" "$build"
    assert_no_file "an unreadable schema epoch leaves no sidecar" "$build/TBDBuildIdentity.json"

    rm -f "$build/TBDBuildIdentity.json"
    cp "$SCHEMA_EPOCH_FILE" "$file"
    printf '%s\n' "public enum Other {" "    public static let current = 2" "}" >> "$file"
    assert_fail "write_build_identity fails when two declarations could be the epoch" \
        write_build_identity "$repo" "$build"
    assert_no_file "an ambiguous schema epoch leaves no sidecar" "$build/TBDBuildIdentity.json"
}

test_json_escape_string() {
    assert_eq "backslashes are escaped" '/a\\b' "$(json_escape_string '/a\b')"
    assert_eq "quotes are escaped" 'say \"hi\"' "$(json_escape_string 'say "hi"')"
    assert_eq "ordinary text is unchanged" '/Users/x/tbd' "$(json_escape_string '/Users/x/tbd')"
}

# MARK: - Bundle assembly

test_assemble_bundle_produces_a_launchable_bundle() {
    local repo build bundle
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    write_build_identity "$repo" "$build" >/dev/null 2>&1

    bundle="$(bundle_dir_for_build "$build")"
    assert_eq "bundle_dir_for_build names TBD.app inside the build dir" \
        "$build/TBD.app" "$bundle"

    assert_ok "assemble_app_bundle succeeds" \
        assemble_app_bundle "$repo" "$build" "/usr/bin:/bin"

    assert_file "the bundle has an Info.plist" "$bundle/Contents/Info.plist"
    assert_ok "the generated plist lints" plutil -lint "$bundle/Contents/Info.plist"
    assert_ok "the bundle declares a microphone usage description" \
        plutil -extract NSMicrophoneUsageDescription raw -o - "$bundle/Contents/Info.plist"
    assert_ok "the bundle declares a Downloads folder usage description" \
        plutil -extract NSDownloadsFolderUsageDescription raw -o - "$bundle/Contents/Info.plist"
    assert_ok "the bundle declares a Desktop folder usage description" \
        plutil -extract NSDesktopFolderUsageDescription raw -o - "$bundle/Contents/Info.plist"
    assert_ok "the bundle declares a Documents folder usage description" \
        plutil -extract NSDocumentsFolderUsageDescription raw -o - "$bundle/Contents/Info.plist"
    assert_file "the bundle has an executable" "$bundle/Contents/MacOS/TBDApp"
    assert_file "the icon is copied in" "$bundle/Contents/Resources/AppIcon.icns"
    assert_file "the resource bundle is copied in" \
        "$bundle/Contents/Resources/TBD_TBDApp.bundle/Localizable.strings"
    assert_file "the build identity rides along in Contents/" \
        "$bundle/Contents/TBDBuildIdentity.json"
    assert_eq "SourceWorktreePath.txt names the tree that built it" \
        "$repo" "$(cat "$bundle/Contents/SourceWorktreePath.txt")"

    # A hard link, not a copy or a symlink: open(1) resolves symlinks before
    # exec, which would leave the process with no surrounding .app.
    # `ls -di` rather than `stat`, whose BSD and GNU dialects disagree about
    # what `-f` means and do not fail over to each other.
    local build_inode bundle_inode
    build_inode="$(ls -di "$build/TBDApp" | awk '{print $1}')"
    bundle_inode="$(ls -di "$bundle/Contents/MacOS/TBDApp" | awk '{print $1}')"
    assert_eq "the bundle binary is a hard link to the build output" \
        "$build_inode" "$bundle_inode"

    local embedded
    embedded="$(plutil -extract LSEnvironment.PATH raw -o - "$bundle/Contents/Info.plist")"
    assert_eq "the installing shell's PATH is embedded" "/usr/bin:/bin" "$embedded"
}

test_assemble_bundle_rejects_an_empty_path() {
    local repo build
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"

    assert_fail "assemble_app_bundle refuses an empty PATH" \
        assemble_app_bundle "$repo" "$build" ""
}

test_assemble_bundle_drops_a_stale_sidecar() {
    local repo build bundle
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    write_build_identity "$repo" "$build" >/dev/null 2>&1
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1
    bundle="$(bundle_dir_for_build "$build")"
    assert_file "the first assembly installs a sidecar" "$bundle/Contents/TBDBuildIdentity.json"

    rm -f "$build/TBDBuildIdentity.json"
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1
    assert_no_file "an unstamped build leaves no stale sidecar in the bundle" \
        "$bundle/Contents/TBDBuildIdentity.json"
}

# The app binary is hard-linked into the .app, so `Bundle.main` is TBD.app and
# a dependency that looks its own bundle up by name finds only what was staged
# there. Staging just the app's own bundle would leave Highlightr without
# highlight.min.js, and every code block silently without syntax colours.
test_assemble_bundle_stages_every_dependency_resource_bundle() {
    local repo build bundle
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    mkdir -p "$build/Highlightr_Highlightr.bundle" "$build/OtherDep_OtherDep.bundle"
    printf 'hljs' > "$build/Highlightr_Highlightr.bundle/highlight.min.js"
    printf 'asset' > "$build/OtherDep_OtherDep.bundle/Asset.txt"

    assert_ok "assemble_app_bundle succeeds with several resource bundles" \
        assemble_app_bundle "$repo" "$build" "/usr/bin:/bin"

    bundle="$(bundle_dir_for_build "$build")"
    assert_file "the bundle carrying the syntax highlighter is staged" \
        "$bundle/Contents/Resources/Highlightr_Highlightr.bundle/highlight.min.js"
    assert_file "a second dependency bundle is staged too" \
        "$bundle/Contents/Resources/OtherDep_OtherDep.bundle/Asset.txt"
    # Copying everything must not come at the cost of the one bundle whose
    # absence the assembly already warns about.
    assert_file "the app's own resource bundle survives the wider copy" \
        "$bundle/Contents/Resources/TBD_TBDApp.bundle/Localizable.strings"
}

test_assemble_bundle_skips_test_fixture_bundles() {
    local repo build bundle
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    mkdir -p "$build/TBD_TBDAppTests.bundle" "$build/Highlightr_Highlightr.bundle"
    printf 'fixture' > "$build/TBD_TBDAppTests.bundle/Fixture.json"
    printf 'hljs' > "$build/Highlightr_Highlightr.bundle/highlight.min.js"

    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1

    bundle="$(bundle_dir_for_build "$build")"
    assert_no_dir "test-target fixtures stay out of the shipped app" \
        "$bundle/Contents/Resources/TBD_TBDAppTests.bundle"
    # Paired with the exclusion so a copy loop that stages nothing at all
    # cannot pass this case by accident.
    assert_file "a real dependency bundle beside the fixture is still staged" \
        "$bundle/Contents/Resources/Highlightr_Highlightr.bundle/highlight.min.js"
}

test_assemble_bundle_clears_a_dropped_resource_bundle() {
    local repo build bundle
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    mkdir -p "$build/OldDep_OldDep.bundle"
    printf 'asset' > "$build/OldDep_OldDep.bundle/Asset.txt"
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1

    bundle="$(bundle_dir_for_build "$build")"
    assert_file "the first assembly stages the dependency" \
        "$bundle/Contents/Resources/OldDep_OldDep.bundle/Asset.txt"

    # A dependency that is dropped or renamed must not leave its bundle in the
    # .app forever: the staged set is rebuilt from what the build produced.
    rm -rf "$build/OldDep_OldDep.bundle"
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1
    assert_no_dir "a bundle the build no longer produces is cleared" \
        "$bundle/Contents/Resources/OldDep_OldDep.bundle"
    assert_file "clearing the stale set keeps the bundles that remain" \
        "$bundle/Contents/Resources/TBD_TBDApp.bundle/Localizable.strings"
}

# MARK: - Signing

# The stubs every signing case puts first on PATH.
SIGN_STUBS="$TEST_TMP/stubs-signing"
mkstubs "$SIGN_STUBS"

# A scratch directory for one signing case, echoed: <case>/log is the stubs'
# log, <case>/tmp the TMPDIR provisioning makes its key directory in, and
# <case>/keychains/tbd-signing.keychain-db the keychain, which nothing creates
# up front.
mksigncase() {
    local d="$TEST_TMP/signing/$1"
    mkdir -p "$d/tmp" "$d/bundle/TBD.app"
    : > "$d/log"
    printf '%s\n' "$d"
}

# The keychain mksigncase names for <case>.
case_keychain() {
    printf '%s\n' "$1/keychains/tbd-signing.keychain-db"
}

# Run sign_app_bundle on <case>'s bundle with the stubs first on PATH and the
# case's keychain and TMPDIR. CI is <ci>, or unset when <ci> is empty: a
# GitHub runner sets CI=true, so the harness says which it wants either way.
# stdout goes to <case>/out and stderr to <case>/err; the status is
# sign_app_bundle's.
#
#   sign_in_case <case> <ci>
sign_in_case() {
    local d="$1" ci="$2"
    (
        unset CI
        [ -z "$ci" ] || export CI="$ci"
        STUB_LOG="$d/log" PATH="$SIGN_STUBS:$PATH" TMPDIR="$d/tmp" \
            TBD_SIGNING_KEYCHAIN="$(case_keychain "$d")" \
            sign_app_bundle "$d/bundle/TBD.app" > "$d/out" 2> "$d/err"
    )
}

# The number of the first line of <file> containing <text>, or nothing.
first_line_with() {
    grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1
}

# Pass when line <a> exists and comes before line <b>, which also exists.
assert_line_before() {
    if [ -n "$2" ] && [ -n "$3" ] && [ "$2" -lt "$3" ]; then
        pass "$1"
    else
        fail "$1: expected line [$2] before line [$3]"
    fi
}

# Pass when directory <dir> exists and is empty: the scratch directory the key
# was made in is gone, and nothing else was left beside it.
assert_empty_dir() {
    local entries
    entries="$(find "$2" -mindepth 1 -maxdepth 1 2>&1)"
    if [ -d "$2" ] && [ -z "$entries" ]; then
        pass "$1"
    else
        fail "$1: $2 holds [$(tr '\n' ' ' <<< "$entries")]"
    fi
}

# What a run that signed ad-hoc and provisioned nothing looks like: status 0,
# an ad-hoc codesign, no openssl, no keychain created, and no keychain file or
# lock left behind.
assert_signed_ad_hoc_without_provisioning() {
    local why="$1" d="$2" rc="$3" log
    log="$(cat "$d/log")"
    assert_eq "$why: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "$why: the bundle is signed ad-hoc" "codesign --force --deep --sign - $d/bundle/TBD.app" "$log"
    assert_not_contains "$why: no keychain is created" "create-keychain" "$log"
    assert_no_file "$why: no keychain is left" "$(case_keychain "$d")"
    assert_no_dir "$why: no lock is left" "$(case_keychain "$d").lock"
}

test_sign_uses_an_existing_identity() {
    local d rc log
    d="$(mksigncase existing)"
    mkdir -p "$d/keychains"
    echo identity > "$(case_keychain "$d")"

    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "signing with an existing identity succeeds" "0" "$rc"
    assert_contains "an existing identity signs the bundle" \
        "--sign TBD Dev Signing --keychain $(case_keychain "$d") $d/bundle/TBD.app" "$log"
    assert_contains "an existing identity's keychain is unlocked before signing" \
        "security unlock-keychain -p tbd-signing $(case_keychain "$d")" "$log"
    assert_not_contains "an existing identity runs no openssl" "openssl " "$log"
    assert_not_contains "an existing identity creates no keychain" "create-keychain" "$log"
    assert_not_contains "an existing identity deletes no keychain" "delete-keychain" "$log"
    assert_eq "an existing identity prints nothing" "" "$(cat "$d/err" "$d/out")"
}

test_sign_provisions_a_missing_identity() {
    local d rc log keychain create settings import partition sign
    d="$(mksigncase provision)"
    keychain="$(case_keychain "$d")"

    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "signing that provisions an identity succeeds" "0" "$rc"
    create="$(first_line_with "$d/log" "security create-keychain -p tbd-signing $keychain")"
    settings="$(first_line_with "$d/log" "security set-keychain-settings $keychain")"
    import="$(first_line_with "$d/log" "security import $d/tmp/")"
    partition="$(first_line_with "$d/log" "security set-key-partition-list -S apple-tool:,apple: -s -k tbd-signing $keychain")"
    sign="$(first_line_with "$d/log" "codesign ")"
    assert_line_before "the keychain is created before the import" "$create" "$import"
    assert_line_before "its settings drop the auto-lock before the import" "$settings" "$import"
    assert_line_before "the import comes before the partition list" "$import" "$partition"
    assert_line_before "the partition list is set before the bundle is signed" "$partition" "$sign"
    assert_contains "the import lets codesign alone use the key" \
        "-k $keychain -P tbd-signing -T /usr/bin/codesign" "$log"
    assert_not_contains "the import opens the key to no other app" " -A" \
        "$(grep '^security import' "$d/log")"
    assert_not_contains "the keychain search list is left alone" "list-keychains" "$log"
    assert_contains "the new identity signs the bundle" \
        "--sign TBD Dev Signing --keychain $keychain $d/bundle/TBD.app" "$log"
    assert_not_contains "the bundle is not signed ad-hoc" "--sign - " "$log"
    assert_eq "the keychain holds the identity" "identity" "$(cat "$keychain" 2>/dev/null)"

    assert_contains "openssl makes a code-signing certificate" "openssl req -x509 -newkey rsa:2048" "$log"
    assert_contains "openssl works in the case's TMPDIR" "-keyout $d/tmp/tbd-signing." "$log"
    assert_eq "the PKCS#12 export is tried with -legacy and again without" "2" \
        "$(grep -c '^openssl pkcs12 -export' "$d/log")"
    assert_eq "the retry drops -legacy" "0" \
        "$(grep '^openssl pkcs12 -export' "$d/log" | tail -1 | grep -c -- '-legacy')"
    assert_empty_dir "the private key's scratch directory is removed" "$d/tmp"
    assert_no_dir "the lock is released" "$keychain.lock"

    assert_contains "the provisioning run says the identity is new" \
        "TBD is now signed with a stable local identity" "$(cat "$d/err")"
    assert_contains "and that earlier grants need granting again" \
        "System Settings > Privacy & Security" "$(cat "$d/err")"
    assert_eq "the notice goes to stderr only" "" "$(cat "$d/out")"

    # The next run finds the identity it made, and says nothing.
    : > "$d/log"
    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "the run after provisioning succeeds" "0" "$rc"
    assert_contains "the run after provisioning signs with the identity" "--sign TBD Dev Signing" "$log"
    assert_not_contains "the run after provisioning creates no keychain" "create-keychain" "$log"
    assert_not_contains "the run after provisioning runs no openssl" "openssl " "$log"
    assert_eq "the run after provisioning prints no notice" "" "$(cat "$d/err")"
}

# An OpenSSL 3 passed through the seam takes -legacy, and one export is enough.
test_sign_exports_legacy_pkcs12_when_openssl_takes_it() {
    local d rc
    d="$(mksigncase legacy)"
    STUB_OPENSSL_LEGACY=1 sign_in_case "$d" ""; rc=$?
    assert_eq "provisioning with an OpenSSL 3 succeeds" "0" "$rc"
    assert_eq "an openssl that takes -legacy exports once" "1" \
        "$(grep -c '^openssl pkcs12 -export -legacy' "$d/log")"
    assert_eq "and never without it" "1" "$(grep -c '^openssl pkcs12 -export' "$d/log")"
    assert_contains "an OpenSSL 3's identity signs the bundle" "--sign TBD Dev Signing" "$(cat "$d/log")"
}

test_sign_under_ci_never_provisions() {
    local d rc
    d="$(mksigncase ci)"
    sign_in_case "$d" true; rc=$?
    assert_signed_ad_hoc_without_provisioning "under CI" "$d" "$rc"
    assert_not_contains "under CI, no openssl runs" "openssl " "$(cat "$d/log")"
    assert_eq "under CI, nothing is printed" "" "$(cat "$d/err" "$d/out")"
    # MUTATION: the same case with CI unset provisions, so CI is what stopped it.
    d="$(mksigncase ci-unset)"
    sign_in_case "$d" ""; rc=$?
    assert_contains "with CI unset, the same run provisions" "create-keychain" "$(cat "$d/log")"
}

test_sign_falls_back_when_openssl_fails() {
    local d rc
    d="$(mksigncase openssl-fails)"
    STUB_OPENSSL_FAILS=1 sign_in_case "$d" ""; rc=$?
    assert_signed_ad_hoc_without_provisioning "when openssl fails" "$d" "$rc"
    assert_contains "a failed openssl was tried" "openssl req" "$(cat "$d/log")"
    assert_contains "a failed openssl is reported" "signing this build ad-hoc" "$(cat "$d/err")"
    assert_not_contains "a failed openssl prints no notice" "stable local identity" "$(cat "$d/err")"
    assert_empty_dir "a failed openssl leaves no key directory" "$d/tmp"
}

test_sign_falls_back_when_the_import_fails() {
    local d rc log
    d="$(mksigncase import-fails)"
    STUB_IMPORT_FAILS=1 sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "when the import fails: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "when the import fails: the bundle is signed ad-hoc" \
        "codesign --force --deep --sign - $d/bundle/TBD.app" "$log"
    assert_contains "when the import fails: a keychain had been created" "create-keychain" "$log"
    assert_line_before "when the import fails: the partial keychain is deleted after it" \
        "$(first_line_with "$d/log" "security import")" \
        "$(first_line_with "$d/log" "security delete-keychain $(case_keychain "$d")")"
    assert_no_file "when the import fails: no keychain is left" "$(case_keychain "$d")"
    assert_no_dir "when the import fails: no lock is left" "$(case_keychain "$d").lock"
    assert_empty_dir "when the import fails: no key directory is left" "$d/tmp"
    assert_not_contains "when the import fails: no notice" "stable local identity" "$(cat "$d/err")"
}

# restart.sh runs under `set -e` and update.sh under `set -uo pipefail`. A
# provisioning that fails must not stop either script before the ad-hoc sign.
test_sign_survives_a_failed_provisioning_in_strict_mode() {
    local d out rc
    d="$(mksigncase strict)"
    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    out="$(env -u CI STUB_LOG="$d/log" STUB_IMPORT_FAILS=1 PATH="$SIGN_STUBS:$PATH" TMPDIR="$d/tmp" \
        TBD_SIGNING_KEYCHAIN="$(case_keychain "$d")" \
        bash -c 'set -euo pipefail; source "$1"; sign_app_bundle "$2"; echo "after the sign"' \
        _ "$HELPER" "$d/bundle/TBD.app" 2>/dev/null)"; rc=$?
    assert_eq "under set -euo pipefail, a failed provisioning still signs" "0" "$rc"
    assert_contains "and the script goes on past the sign" "after the sign" "$out"
    assert_contains "and the sign was ad-hoc" "--sign - " "$(cat "$d/log")"
}

test_sign_recreates_a_keychain_without_an_identity() {
    local d rc log keychain
    d="$(mksigncase partial)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$d/keychains"
    : > "$keychain"

    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "a keychain without an identity: sign_app_bundle succeeds" "0" "$rc"
    assert_line_before "a keychain without an identity is deleted before one is created" \
        "$(first_line_with "$d/log" "security delete-keychain $keychain")" \
        "$(first_line_with "$d/log" "security create-keychain")"
    assert_eq "the new keychain holds the identity" "identity" "$(cat "$keychain" 2>/dev/null)"
    assert_contains "the new identity signs the bundle" "--sign TBD Dev Signing" "$log"
    assert_contains "remaking the keychain prints the notice" "stable local identity" "$(cat "$d/err")"
}

# A keychain at the path that TBD's password does not open was not made by TBD:
# it is left as it is, and the build is signed ad-hoc.
test_sign_leaves_a_foreign_keychain_alone() {
    local d rc log keychain
    d="$(mksigncase foreign)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$d/keychains"
    printf 'someone else\n' > "$keychain"

    STUB_UNLOCK_FAILS=1 sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "a foreign keychain: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "a foreign keychain: the bundle is signed ad-hoc" "--sign - " "$log"
    assert_not_contains "a foreign keychain is not deleted" "delete-keychain" "$log"
    assert_not_contains "a foreign keychain: no openssl runs" "openssl " "$log"
    assert_eq "a foreign keychain keeps its contents" "someone else" "$(cat "$keychain" 2>/dev/null)"
    assert_contains "a foreign keychain is reported" "does not open with TBD's password" "$(cat "$d/err")"
    assert_no_dir "a foreign keychain: the lock is released" "$keychain.lock"
}

test_sign_respects_a_live_lock_and_breaks_a_dead_one() {
    local d rc log keychain holder
    d="$(mksigncase lock-live)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    sleep 30 > /dev/null 2>&1 &
    holder=$!
    printf '%s\n' "$holder" > "$keychain.lock/pid"

    sign_in_case "$d" ""; rc=$?
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    log="$(cat "$d/log")"
    assert_eq "a live lock: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "a live lock: the bundle is signed ad-hoc" "--sign - " "$log"
    assert_not_contains "a live lock: no openssl runs" "openssl " "$log"
    assert_not_contains "a live lock: no keychain is created" "create-keychain" "$log"
    assert_eq "a live lock is left to its holder" "$holder" "$(cat "$keychain.lock/pid" 2>/dev/null)"
    assert_contains "a live lock is reported" "another run is creating the TBD signing identity" "$(cat "$d/err")"

    d="$(mksigncase lock-dead)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    unused_pid > "$keychain.lock/pid"

    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "a dead lock: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "a dead lock is broken and the identity created" "create-keychain" "$log"
    assert_contains "a dead lock: the new identity signs the bundle" "--sign TBD Dev Signing" "$log"
    assert_no_dir "a dead lock: the lock is released afterwards" "$keychain.lock"
}

# A lock is also broken by age, whatever its pid file says: one with no pid
# (its run was killed before writing it) or with a pid a live process has
# since been given would otherwise send every later run to ad-hoc for good. A
# fresh lock with no pid file is a run that has not written it yet, and is
# respected.
test_sign_breaks_a_lock_by_age_alone() {
    local d rc log keychain holder
    d="$(mksigncase lock-old-no-pid)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    touch -t 202001010000 "$keychain.lock"
    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "an old lock with no pid: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "an old lock with no pid is broken and the identity created" "create-keychain" "$log"
    assert_contains "an old lock with no pid: the new identity signs the bundle" "--sign TBD Dev Signing" "$log"
    assert_no_dir "an old lock with no pid: the lock is released afterwards" "$keychain.lock"

    # The pid file is written first: writing it would set the mtime again.
    d="$(mksigncase lock-old-live-pid)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    sleep 30 > /dev/null 2>&1 &
    holder=$!
    printf '%s\n' "$holder" > "$keychain.lock/pid"
    touch -t 202001010000 "$keychain.lock"
    sign_in_case "$d" ""; rc=$?
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    log="$(cat "$d/log")"
    assert_eq "an old lock naming a live pid: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "an old lock naming a live pid is broken all the same" "create-keychain" "$log"
    assert_no_dir "an old lock naming a live pid: the lock is released afterwards" "$keychain.lock"

    d="$(mksigncase lock-fresh-no-pid)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    sign_in_case "$d" ""; rc=$?
    log="$(cat "$d/log")"
    assert_eq "a fresh lock with no pid: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "a fresh lock with no pid: the bundle is signed ad-hoc" "--sign - " "$log"
    assert_not_contains "a fresh lock with no pid: no openssl runs" "openssl " "$log"
    assert_not_contains "a fresh lock with no pid: no keychain is created" "create-keychain" "$log"
    if [ -d "$keychain.lock" ] && [ ! -e "$keychain.lock/pid" ]; then
        pass "a fresh lock with no pid is left as it was"
    else
        fail "a fresh lock with no pid is left as it was"
    fi
    assert_contains "a fresh lock with no pid is reported" \
        "another run is creating the TBD signing identity" "$(cat "$d/err")"

    # MUTATION: the same fresh lock under a stale age of 0 is broken, so the
    # age is what spared it above.
    d="$(mksigncase lock-fresh-stale-zero)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    TBD_SIGNING_LOCK_STALE_SECONDS=0 sign_in_case "$d" ""; rc=$?
    assert_eq "a stale age of 0: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "under a stale age of 0, a fresh lock is broken" "create-keychain" "$(cat "$d/log")"
    assert_no_dir "under a stale age of 0, the lock is released afterwards" "$keychain.lock"
}

# A run that waited for the lock looks again once it has it: the run that held
# the lock may have made the identity in the meantime, and making a second one
# is what the lock is for preventing.
test_sign_rechecks_for_the_identity_after_waiting() {
    local d rc log keychain holder
    d="$(mksigncase lock-wait)"
    keychain="$(case_keychain "$d")"
    mkdir -p "$keychain.lock"
    (
        sleep 1
        echo identity > "$keychain"
        rm -rf "$keychain.lock"
    ) > /dev/null 2>&1 &
    holder=$!
    printf '%s\n' "$holder" > "$keychain.lock/pid"

    TBD_SIGNING_LOCK_WAIT_SECONDS=10 sign_in_case "$d" ""; rc=$?
    wait "$holder" 2>/dev/null
    log="$(cat "$d/log")"
    assert_eq "a run that waited: sign_app_bundle succeeds" "0" "$rc"
    assert_contains "a run that waited signs with the other run's identity" "--sign TBD Dev Signing" "$log"
    assert_not_contains "a run that waited creates no keychain" "create-keychain" "$log"
    assert_not_contains "a run that waited runs no openssl" "openssl " "$log"
    assert_eq "a run that waited prints no notice" "" "$(cat "$d/err")"
    assert_no_dir "a run that waited releases the lock" "$keychain.lock"
}

test_sign_rejects_a_missing_bundle_argument() {
    assert_fail "sign_app_bundle needs a bundle dir" sign_app_bundle ""
}

# MARK: - Installation

test_install_replaces_the_previous_bundle() {
    local repo build bundle target
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1
    bundle="$(bundle_dir_for_build "$build")"

    target="$TEST_TMP/Applications/TBD.app"
    mkdir -p "$TEST_TMP/Applications/TBD.app/Contents"
    printf 'stale' > "$TEST_TMP/Applications/TBD.app/Contents/Leftover.txt"

    export FAKE_LSREGISTER_LOG="$TEST_TMP/lsregister-install.log"
    assert_ok "install_app_bundle succeeds" install_app_bundle "$bundle" "$target"
    assert_file "the installed bundle has the binary" "$target/Contents/MacOS/TBDApp"
    assert_eq "the installed bundle names the source tree" \
        "$repo" "$(cat "$target/Contents/SourceWorktreePath.txt")"
    assert_no_file "a previous installation is replaced, not merged" \
        "$target/Contents/Leftover.txt"
    assert_eq "the installed bundle is registered with LaunchServices" \
        "lsregister -f $target" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"
    unset FAKE_LSREGISTER_LOG
}

test_install_rejects_missing_arguments() {
    assert_fail "install_app_bundle needs both arguments" install_app_bundle "" ""
}

# A dev shell (nix, direnv, Homebrew's gnubin) can put GNU coreutils first on
# PATH. GNU cp has no -c, so an install that resolved `cp` through PATH failed
# and the update rolled back. The stub stands in for that cp: it rejects -c the
# way GNU cp does and copies otherwise.
test_install_ignores_a_gnu_cp_first_on_path() {
    local repo build bundle target gnubin
    repo="$(mkrepo)"
    build="$repo/.build/release"
    mkbuild "$build"
    assemble_app_bundle "$repo" "$build" "/usr/bin:/bin" >/dev/null 2>&1
    bundle="$(bundle_dir_for_build "$build")"

    gnubin="$TEST_TMP/gnubin"
    mkdir -p "$gnubin"
    cat > "$gnubin/cp" << 'EOF'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in
        --*) ;;
        -*c*) echo "cp: invalid option -- 'c'" >&2; exit 1 ;;
    esac
done
exec /bin/cp "$@"
EOF
    chmod +x "$gnubin/cp"

    target="$TEST_TMP/Applications-gnu/TBD.app"
    mkdir -p "$(dirname "$target")"
    export FAKE_LSREGISTER_LOG="$TEST_TMP/lsregister-gnu.log"
    assert_ok "install_app_bundle succeeds with a GNU cp first on PATH" \
        env PATH="$gnubin:$PATH" bash -c 'source "$1"; install_app_bundle "$2" "$3"' \
        _ "$HELPER" "$bundle" "$target"
    assert_file "the bundle installed under a GNU cp has the binary" \
        "$target/Contents/MacOS/TBDApp"
    assert_eq "a re-sourced library registers through the stub too" \
        "lsregister -f $target" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"
    unset FAKE_LSREGISTER_LOG
}

# A directory that looks enough like an assembled bundle for an install to
# move it around, carrying <marker> in its SourceWorktreePath.txt. It has an
# Info.plist and an executable TBDApp, which is what put-back checks for.
# Echoes its path.
mkfakebundle() {
    local dir="$1" marker="$2"
    mkdir -p "$dir/Contents/MacOS"
    printf '%s' "$marker" > "$dir/Contents/SourceWorktreePath.txt"
    printf '<plist version="1.0"><dict/></plist>\n' > "$dir/Contents/Info.plist"
    printf '#!/bin/sh\nexit 0\n' > "$dir/Contents/MacOS/TBDApp"
    chmod +x "$dir/Contents/MacOS/TBDApp"
    printf '%s\n' "$dir"
}

# Write a stand-in for the library's TBD_BUNDLE_CP seam at <stub>. It records
# in <log> what <installed> holds as each copy starts and once it has finished
# — the bundle's marker, `absent`, or `incomplete` when it has no executable —
# and copies with /bin/cp in between. With STUB_COPY_FAILS set it fails once
# it has copied, leaving its tree behind as a copy cut off at its last file
# would.
#
#   mkcopystub <stub> <installed> <log>
mkcopystub() {
    local stub="$1" installed="$2" log="$3"
    cat > "$stub" << EOF
#!/bin/sh
state() {
    if [ ! -d "$installed" ]; then
        echo absent
    elif [ ! -x "$installed/Contents/MacOS/TBDApp" ]; then
        echo incomplete
    else
        cat "$installed/Contents/SourceWorktreePath.txt"
    fi
}
printf 'start %s\n' "\$(state)" >> "$log"
/bin/cp "\$@" || exit \$?
printf 'end %s\n' "\$(state)" >> "$log"
[ -z "\${STUB_COPY_FAILS:-}" ] || exit 1
EOF
    chmod +x "$stub"
}

test_install_siblings_sit_beside_the_installed_bundle() {
    assert_eq "the incoming sibling is hidden beside the bundle, with no .app" \
        "/Applications/.TBD-install-incoming" "$(app_bundle_sibling /Applications/TBD.app incoming)"
    assert_eq "the outgoing sibling likewise" \
        "/Applications/.TBD-install-outgoing" "$(app_bundle_sibling /Applications/TBD.app outgoing)"
}

# THE REGRESSION: the install removed the installed bundle and then copied the
# new one over it, so the installed path was missing or half-copied for as
# long as the copy ran, with the app running in front of it. On macOS 27 an
# app that quits then has every process in its coalition force-quit: the
# daemon, every holder and every agent session. The new bundle is now copied
# in beside the installed one and swapped in once whole. The copy stub records
# what the installed path holds as the copy starts and once it has finished,
# and both must be the old bundle, whole. The old install records `absent`, or
# nothing at all where it copies past the seam.
test_install_keeps_a_whole_bundle_installed_while_it_copies() {
    local root installed log rc=0
    root="$TEST_TMP/install-whole-while-copying"
    installed="$root/Applications/TBD.app"
    log="$root/copies.log"
    mkdir -p "$root/Applications"
    mkfakebundle "$installed" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    mkcopystub "$root/copy" "$installed" "$log"

    export FAKE_LSREGISTER_LOG="$root/lsregister.log"
    TBD_BUNDLE_CP="$root/copy" install_app_bundle "$root/new/TBD.app" "$installed" \
        >/dev/null 2>&1 || rc=$?
    assert_eq "the staged install succeeds" "0" "$rc"
    assert_eq "the old bundle is installed, whole, as the copy starts and when it ends" \
        "start old
end old" "$(cat "$log" 2>/dev/null)"
    assert_eq "the new bundle is installed" "new" \
        "$(cat "$installed/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_no_dir "no incoming sibling is left" "$root/Applications/.TBD-install-incoming"
    assert_no_dir "the replaced bundle is removed" "$root/Applications/.TBD-install-outgoing"
    assert_eq "the new bundle is registered with LaunchServices" \
        "lsregister -f $installed" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"
    unset FAKE_LSREGISTER_LOG
}

# A copy that fails, here once it has copied everything, leaves the installed
# bundle as it was and removes what it copied, and the install fails without
# registering anything.
test_install_whose_copy_fails_leaves_the_installed_bundle() {
    local root installed log rc=0
    root="$TEST_TMP/install-copy-fails"
    installed="$root/Applications/TBD.app"
    log="$root/copies.log"
    mkdir -p "$root/Applications"
    mkfakebundle "$installed" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    mkcopystub "$root/copy" "$installed" "$log"

    export FAKE_LSREGISTER_LOG="$root/lsregister.log"
    TBD_BUNDLE_CP="$root/copy" STUB_COPY_FAILS=1 \
        install_app_bundle "$root/new/TBD.app" "$installed" >/dev/null 2>&1 || rc=$?
    assert_eq "a failed copy fails the install, with the installed bundle as it was" "1" "$rc"
    assert_eq "the old bundle stays installed, whole, while the copy runs" \
        "start old
end old" "$(cat "$log" 2>/dev/null)"
    assert_eq "the old bundle is still installed" "old" \
        "$(cat "$installed/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_file "with its executable" "$installed/Contents/MacOS/TBDApp"
    assert_no_dir "the failed copy is removed" "$root/Applications/.TBD-install-incoming"
    assert_no_dir "nothing was moved out" "$root/Applications/.TBD-install-outgoing"
    assert_eq "nothing is registered" "" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"
    unset FAKE_LSREGISTER_LOG
}

# Registering with LaunchServices changes nothing about what is installed, so
# a registration that fails still installs: install_app_bundle warns and
# succeeds. It records the difference in APP_BUNDLE_REGISTERED, false rather
# than true, for a caller that reports what it installed
# (update.sh's rollback), and register_app_bundle fails when lsregister does,
# or is not there to run, where it used to swallow both.
test_install_whose_registration_fails_still_installs() {
    local root apps rc
    root="$TEST_TMP/install-unregistered"
    apps="$root/Applications"
    mkdir -p "$apps"
    mkfakebundle "$apps/TBD.app" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    cat > "$root/failing-lsregister" << 'EOF'
#!/bin/sh
exit 1
EOF
    chmod +x "$root/failing-lsregister"

    rc=0
    TBD_LSREGISTER="$root/failing-lsregister" register_app_bundle "$apps/TBD.app" || rc=$?
    assert_eq "register_app_bundle fails when lsregister does" "1" "$rc"

    rc=0
    TBD_LSREGISTER="$root/failing-lsregister" \
        install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>"$root/stderr" || rc=$?
    assert_eq "an install whose registration fails still succeeds" "0" "$rc"
    assert_eq "and installs the new bundle" "new" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_eq "it records the bundle as not registered" "false" "$APP_BUNDLE_REGISTERED"
    assert_contains "and warns" "could not register it with LaunchServices" \
        "$(cat "$root/stderr" 2>/dev/null)"

    rc=0
    install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "an install that registers succeeds" "0" "$rc"
    assert_eq "it records the bundle as registered" "true" "$APP_BUNDLE_REGISTERED"

    # An lsregister that is not there registers nothing either. Counting
    # that as registered, as register_app_bundle did, fails here.
    rc=0
    TBD_LSREGISTER="$root/no-such-lsregister" register_app_bundle "$apps/TBD.app" || rc=$?
    assert_eq "register_app_bundle fails when there is no lsregister to run" "1" "$rc"
    rc=0
    TBD_LSREGISTER="$root/no-such-lsregister" \
        install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>"$root/stderr" || rc=$?
    assert_eq "an install with no lsregister still succeeds" "0" "$rc"
    assert_eq "it records the bundle as not registered (no lsregister)" "false" \
        "$APP_BUNDLE_REGISTERED"
    assert_contains "and warns (no lsregister)" "could not register it with LaunchServices" \
        "$(cat "$root/stderr" 2>/dev/null)"
}

# The touch that bumps the installed bundle's mtime, for the icon caches, is
# no part of the registration. With lsregister succeeding and the touch
# failing, the bundle is recorded as registered, the install succeeds, and
# the one warning is about the mtime. Folding the touch into the
# registration's status, as register_app_bundle did, records a registered
# bundle as not registered and warns that LaunchServices refused it.
test_a_failed_touch_is_not_a_failed_registration() {
    local root apps rc out
    root="$TEST_TMP/install-touch-fails"
    apps="$root/Applications"
    mkdir -p "$apps" "$root/bin"
    mkfakebundle "$apps/TBD.app" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    printf '#!/bin/sh\nexit 1\n' > "$root/bin/touch"
    chmod +x "$root/bin/touch"

    rc=0
    # PATH is set in a subshell rather than as a prefix, so the shell drops
    # whatever touch it had hashed.
    ( PATH="$root/bin:$PATH"; register_app_bundle "$apps/TBD.app" ) 2>"$root/stderr" || rc=$?
    assert_eq "register_app_bundle succeeds when only the touch fails" "0" "$rc"
    assert_contains "and warns about the modification time" \
        "could not update the modification time of $apps/TBD.app" "$(cat "$root/stderr" 2>/dev/null)"

    out="$(
        PATH="$root/bin:$PATH"
        rc=0
        install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" 2>&1 >/dev/null || rc=$?
        printf 'rc=%s registered=%s\n' "$rc" "$APP_BUNDLE_REGISTERED"
    )"
    assert_contains "an install whose touch fails succeeds" "rc=0" "$out"
    assert_eq "and installs the new bundle" "new" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_contains "it records the bundle as registered" "registered=true" "$out"
    assert_contains "and warns about the modification time (install)" \
        "could not update the modification time of $apps/TBD.app" "$out"
    assert_not_contains "but not that the registration failed" \
        "could not register it with LaunchServices" "$out"
}

# The TBD_BUNDLE_CP seam is for a test to set once the library is sourced, as
# the cases above do. One a real install inherits from its environment is
# ignored: sourcing sets it to /bin/cp. Here the library is sourced the way
# restart.sh and update.sh source it, with the seam in the environment naming
# a copy stub that records each copy and then fails. The install must succeed
# and the stub must never run; honouring the inherited value fails the install
# and records the copy.
test_install_ignores_an_inherited_copy_command() {
    local root installed log rc=0
    root="$TEST_TMP/install-inherited-cp"
    installed="$root/Applications/TBD.app"
    log="$root/copies.log"
    mkdir -p "$root/Applications"
    mkfakebundle "$installed" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    mkcopystub "$root/copy" "$installed" "$log"

    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    env TBD_BUNDLE_CP="$root/copy" STUB_COPY_FAILS=1 \
        bash -c 'source "$1"; install_app_bundle "$2" "$3"' \
        _ "$HELPER" "$root/new/TBD.app" "$installed" >/dev/null 2>&1 || rc=$?
    assert_eq "an install with a copy command in its environment succeeds" "0" "$rc"
    assert_eq "the inherited copy command never runs" "" "$(cat "$log" 2>/dev/null)"
    assert_eq "the new bundle is installed with /bin/cp" "new" \
        "$(cat "$installed/Contents/SourceWorktreePath.txt" 2>/dev/null)"
}

# An install that stops part-way leaves its siblings behind, and the next one
# clears them before it starts: they are created by nothing else. An outgoing
# bundle with nothing installed is a run stopped between its two renames, and
# it is put back rather than deleted, since it is the last whole bundle there
# is. One with a bundle installed in front of it is only a leftover.
test_install_clears_what_an_interrupted_install_left() {
    local root apps out rc=0
    root="$TEST_TMP/install-leftovers"
    apps="$root/Applications"
    mkdir -p "$apps/.TBD-install-incoming/Contents"
    printf 'half' > "$apps/.TBD-install-incoming/Contents/half-copied"
    mkfakebundle "$apps/TBD.app" old >/dev/null
    mkfakebundle "$apps/.TBD-install-outgoing" left-outgoing >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null

    out="$(put_back_outgoing_app_bundle "$apps/TBD.app" 2>&1)"
    assert_eq "with a bundle installed, nothing is put back" "" "$out"
    assert_eq "and the installed bundle is untouched" "old" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "an install beside leftovers succeeds" "0" "$rc"
    assert_eq "the new bundle is installed" "new" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_no_dir "the partial copy is gone" "$apps/.TBD-install-incoming"
    assert_no_dir "the leftover outgoing bundle is gone" "$apps/.TBD-install-outgoing"

    rm -rf "$apps/TBD.app"
    mkdir -p "$apps/.TBD-install-incoming/Contents"
    printf 'half' > "$apps/.TBD-install-incoming/Contents/half-copied"
    mkfakebundle "$apps/.TBD-install-outgoing" stopped-mid-swap >/dev/null
    rc=0
    out="$(reclaim_app_bundle_siblings "$apps/TBD.app" 2>&1)" || rc=$?
    assert_eq "clearing after a run stopped mid-swap succeeds" "0" "$rc"
    assert_eq "it says what it put back" \
        "put back $apps/TBD.app from $apps/.TBD-install-outgoing, where an interrupted install had left it" \
        "$out"
    assert_eq "the outgoing bundle is installed again" "stopped-mid-swap" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_no_dir "the partial copy is gone (mid-swap)" "$apps/.TBD-install-incoming"
    assert_no_dir "nothing is left outgoing (mid-swap)" "$apps/.TBD-install-outgoing"
}

# A stand-in for `rm` at <bin>/rm that records each call in <log> and removes
# nothing, failing as a delete cut short or refused would.
#
#   mkrefusingrm <bin> <log>
mkrefusingrm() {
    local bin="$1" log="$2"
    mkdir -p "$bin"
    cat > "$bin/rm" << EOF
#!/bin/sh
printf 'rm %s\n' "\$*" >> "$log"
exit 1
EOF
    chmod +x "$bin/rm"
}

# A delete cut short leaves part of a tree behind. Deleted in place, the
# outgoing sibling would keep its name, and the next install, finding nothing
# installed, would put that part back as the bundle. So a sibling is renamed
# to the discard sibling first and deleted there. With an `rm` that removes
# nothing, the cleanup before an install, and the removal of the replaced
# bundle after one, must each leave the outgoing name empty and the tree at
# the discard name, and no rm may ever be aimed at the outgoing name. A stale
# discard sibling is cleared like the other two.
test_install_renames_a_sibling_away_before_deleting_it() {
    local root apps log rc=0
    root="$TEST_TMP/install-discard"
    apps="$root/Applications"
    log="$root/rm.log"
    mkdir -p "$apps"
    mkfakebundle "$apps/TBD.app" old >/dev/null
    mkfakebundle "$apps/.TBD-install-outgoing" left-outgoing >/dev/null
    mkrefusingrm "$root/bin" "$log"

    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    env PATH="$root/bin:$PATH" bash -c 'source "$1"; reclaim_app_bundle_siblings "$2"' \
        _ "$HELPER" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "a cleanup whose delete fails says so" "1" "$rc"
    assert_no_dir "the outgoing name is empty even though nothing was deleted" \
        "$apps/.TBD-install-outgoing"
    assert_eq "the tree waits at the discard name" "left-outgoing" \
        "$(cat "$apps/.TBD-install-discard/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_not_contains "no rm is aimed at the outgoing name" \
        "$apps/.TBD-install-outgoing" "$(cat "$log" 2>/dev/null)"
    assert_contains "the rm is aimed at the discard name" \
        "rm -rf $apps/.TBD-install-discard" "$(cat "$log" 2>/dev/null)"

    rm -rf "$apps/.TBD-install-discard" "$log"
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    rc=0
    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    env PATH="$root/bin:$PATH" bash -c 'source "$1"; install_app_bundle "$2" "$3"' \
        _ "$HELPER" "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "an install whose delete of the replaced bundle fails still installs" "0" "$rc"
    assert_eq "the new bundle is installed" "new" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_no_dir "the replaced bundle is not left under the outgoing name" \
        "$apps/.TBD-install-outgoing"
    assert_eq "it waits at the discard name" "old" \
        "$(cat "$apps/.TBD-install-discard/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_not_contains "no rm is aimed at the outgoing name (install)" \
        "$apps/.TBD-install-outgoing" "$(cat "$log" 2>/dev/null)"

    rc=0
    reclaim_app_bundle_siblings "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "the next cleanup succeeds" "0" "$rc"
    assert_no_dir "and clears the stale discard sibling" "$apps/.TBD-install-discard"
}

# A stand-in for `mv` at <bin>/mv that refuses each rename listed in
# <bin>/mv-refuses, one `<source>|<destination>` per line, recording the
# refusal in <bin>/mv.log, and makes every other move with /bin/mv.
#
#   mkrefusingmv <bin>
mkrefusingmv() {
    local bin="$1"
    mkdir -p "$bin"
    cat > "$bin/mv" << EOF
#!/bin/sh
if grep -qxF -- "\$1|\$2" "$bin/mv-refuses" 2>/dev/null; then
    printf 'refused mv %s|%s\n' "\$1" "\$2" >> "$bin/mv.log"
    exit 1
fi
exec /bin/mv "\$@"
EOF
    chmod +x "$bin/mv"
}

# The swap's renames can fail, and install_app_bundle's status says what the
# installed path holds then. When the second rename (the staged bundle into
# place) fails, the first is undone: status 1, the old bundle installed again,
# whole, the staged copy removed, nothing registered. When the undo fails as
# well: status 2, nothing installed, the old bundle whole at the outgoing
# sibling, and the staged bundle left for the next install, which puts the old
# bundle back before it starts. The mv stub refuses the chosen renames.
test_install_whose_swap_fails_says_what_is_installed() {
    local root apps incoming outgoing rc
    root="$TEST_TMP/install-swap-fails"
    apps="$root/Applications"
    incoming="$apps/.TBD-install-incoming"
    outgoing="$apps/.TBD-install-outgoing"
    mkdir -p "$apps"
    mkfakebundle "$apps/TBD.app" old >/dev/null
    mkfakebundle "$root/new/TBD.app" new >/dev/null
    mkrefusingmv "$root/bin"
    export FAKE_LSREGISTER_LOG="$root/lsregister.log"

    printf '%s|%s\n' "$incoming" "$apps/TBD.app" > "$root/bin/mv-refuses"
    rc=0
    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    env PATH="$root/bin:$PATH" bash -c 'source "$1"; install_app_bundle "$2" "$3"' \
        _ "$HELPER" "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_contains "the second rename is refused" \
        "refused mv $incoming|$apps/TBD.app" "$(cat "$root/bin/mv.log" 2>/dev/null)"
    assert_eq "a swap undone after its second rename fails returns 1" "1" "$rc"
    assert_eq "the old bundle is installed again" "old" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_file "with its executable" "$apps/TBD.app/Contents/MacOS/TBDApp"
    assert_no_dir "nothing is left at the outgoing sibling" "$outgoing"
    assert_no_dir "the staged copy is removed" "$incoming"
    assert_eq "nothing is registered" "" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"

    printf '%s|%s\n' "$outgoing" "$apps/TBD.app" >> "$root/bin/mv-refuses"
    rc=0
    # shellcheck disable=SC2016 # the script's own arguments, expanded by it
    env PATH="$root/bin:$PATH" bash -c 'source "$1"; install_app_bundle "$2" "$3"' \
        _ "$HELPER" "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_contains "the undo is refused too" \
        "refused mv $outgoing|$apps/TBD.app" "$(cat "$root/bin/mv.log" 2>/dev/null)"
    assert_eq "a swap that cannot be undone returns 2" "2" "$rc"
    assert_no_dir "nothing is installed" "$apps/TBD.app"
    assert_eq "the old bundle is at the outgoing sibling" "old" \
        "$(cat "$outgoing/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_file "whole" "$outgoing/Contents/MacOS/TBDApp"
    assert_eq "the staged bundle is left for the next install to clear" "new" \
        "$(cat "$incoming/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_eq "nothing is registered (status 2)" "" "$(cat "$FAKE_LSREGISTER_LOG" 2>/dev/null)"

    rc=0
    install_app_bundle "$root/new/TBD.app" "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
    assert_eq "the next install succeeds" "0" "$rc"
    assert_eq "and installs the new bundle" "new" \
        "$(cat "$apps/TBD.app/Contents/SourceWorktreePath.txt" 2>/dev/null)"
    assert_no_dir "with nothing left at the outgoing sibling" "$outgoing"
    assert_no_dir "or the incoming one" "$incoming"
    unset FAKE_LSREGISTER_LOG
}

# Put-back trusts the outgoing sibling only when it looks whole: an
# Info.plist, and an executable TBDApp. A tree missing either is no bundle to
# put in front of a quitting app, so it is not put back, the line says why,
# and the installed path stays empty until an install fills it; the cleanup
# then removes the tree.
test_put_back_refuses_an_outgoing_tree_that_is_not_whole() {
    local root apps out rc which
    for which in no-plist no-executable; do
        root="$TEST_TMP/put-back-$which"
        apps="$root/Applications"
        mkdir -p "$apps"
        mkfakebundle "$apps/.TBD-install-outgoing" "partial-$which" >/dev/null
        if [ "$which" = no-plist ]; then
            rm -f "$apps/.TBD-install-outgoing/Contents/Info.plist"
        else
            chmod -x "$apps/.TBD-install-outgoing/Contents/MacOS/TBDApp"
        fi

        rc=0
        out="$(put_back_outgoing_app_bundle "$apps/TBD.app" 2>&1)" || rc=$?
        assert_eq "put-back of a tree that is not whole is not an error ($which)" "0" "$rc"
        assert_contains "it says why it put nothing back ($which)" \
            "not putting back $apps/TBD.app from $apps/.TBD-install-outgoing: it lacks Contents/Info.plist or an executable Contents/MacOS/TBDApp" \
            "$out"
        assert_no_dir "nothing is installed ($which)" "$apps/TBD.app"
        assert_eq "the tree stays where it was for the cleanup ($which)" "partial-$which" \
            "$(cat "$apps/.TBD-install-outgoing/Contents/SourceWorktreePath.txt" 2>/dev/null)"

        rc=0
        reclaim_app_bundle_siblings "$apps/TBD.app" >/dev/null 2>&1 || rc=$?
        assert_eq "the cleanup succeeds ($which)" "0" "$rc"
        assert_no_dir "the cleanup installs nothing ($which)" "$apps/TBD.app"
        assert_no_dir "and removes the tree ($which)" "$apps/.TBD-install-outgoing"
    done
}

# MARK: - App process control

test_exec_pattern_escaping() {
    assert_eq "a dot in a bundle path is escaped" \
        '/Users/x/tbd\.app/Contents/MacOS/TBDApp' \
        "$(escape_exec_pattern '/Users/x/tbd.app/Contents/MacOS/TBDApp')"
    # The bracket class in restart.sh's inline escaper ended at its own `\]`,
    # so none of these were escaped and the anchored pattern was a loose match.
    assert_eq "every regex metacharacter is escaped" \
        '/w\[1\]/a\+b\(c\)\{d\}\^e\$f\|g/TBDApp' \
        "$(escape_exec_pattern '/w[1]/a+b(c){d}^e$f|g/TBDApp')"
    assert_eq "a backslash is escaped once, not twice" \
        '/w\\x/TBDApp' \
        "$(escape_exec_pattern '/w\x/TBDApp')"
    assert_eq "a plain path is unchanged" \
        '/Applications/TBD/Contents/MacOS/TBDApp' \
        "$(escape_exec_pattern '/Applications/TBD/Contents/MacOS/TBDApp')"
}

test_stop_and_launch_use_the_anchored_pattern() {
    local stubs
    stubs="$TEST_TMP/stubs-process"
    mkstubs "$stubs"
    export STUB_LOG="$TEST_TMP/process.log"
    : > "$STUB_LOG"

    assert_ok "stop_app_process succeeds when nothing matches" \
        env PATH="$stubs:$PATH" bash -c 'source "$1"; stop_app_process "/x/TBDApp"' _ "$HELPER"
    if grep -q 'pkill -f \^/x/TBDApp\$' "$STUB_LOG"; then
        pass "stop_app_process anchors the pattern at both ends"
    else
        fail "stop_app_process anchors the pattern at both ends: $(cat "$STUB_LOG")"
    fi

    assert_ok "stop_app_process with an empty pattern is a no-op" stop_app_process ""

    : > "$STUB_LOG"
    PATH="$stubs:$PATH" launch_app_bundle "$TEST_TMP/Some.app" "/usr/bin:/bin" "$TEST_TMP/app.log" >/dev/null 2>&1
    if grep -q 'open --env PATH=/usr/bin:/bin' "$STUB_LOG"; then
        pass "launch_app_bundle passes the PATH through to open"
    else
        fail "launch_app_bundle passes the PATH through to open: $(cat "$STUB_LOG")"
    fi

    assert_fail "launch_app_bundle refuses an empty PATH" \
        launch_app_bundle "$TEST_TMP/Some.app" "" "$TEST_TMP/app.log"

    local pid
    pid="$(PATH="$stubs:$PATH" STUB_PROCESS_ALIVE=1 bash -c 'source "$1"; app_process_pid "/x/TBDApp"' _ "$HELPER")"
    assert_eq "app_process_pid reports the running pid" "4242" "$pid"
    assert_fail "app_process_pid fails when nothing is running" \
        env PATH="$stubs:$PATH" bash -c 'source "$1"; app_process_pid "/x/TBDApp"' _ "$HELPER"
    unset STUB_LOG
}

# Stubs for the stop_app_process cases. They model one app whose answer to
# each signal is the content of $STUB_APP: `term` exits on SIGTERM, `kill`
# only on SIGKILL, `unkillable` on neither. No file, no app. Two knobs make the
# tools fail the ways the real ones can. With $STUB_PKILL_TERM_EXIT set, the
# SIGTERM pkill signals nothing and exits with it: 1 for a match it could not
# signal, 2 or 3 for an error. The SIGKILL pkill still works, so a case can
# show the escalation going ahead. With $STUB_PGREP_EXIT set, every pgrep
# exits with it and answers nothing.
mkstopstubs() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/pkill" << 'EOF'
#!/bin/sh
printf '%s\n' "pkill $*" >> "$STUB_LOG"
if [ -n "${STUB_PKILL_TERM_EXIT-}" ] && [ "$1" != -KILL ]; then
    exit "$STUB_PKILL_TERM_EXIT"
fi
[ -f "$STUB_APP" ] || exit 1
case "$(cat "$STUB_APP")" in
    term) rm -f "$STUB_APP" ;;
    kill) [ "$1" = -KILL ] && rm -f "$STUB_APP" ;;
esac
exit 0
EOF
    cat > "$dir/pgrep" << 'EOF'
#!/bin/sh
printf '%s\n' "pgrep $*" >> "$STUB_LOG"
[ -z "${STUB_PGREP_EXIT-}" ] || exit "$STUB_PGREP_EXIT"
[ -f "$STUB_APP" ] || exit 1
echo 4242
EOF
    chmod +x "$dir"/*
}

# Run stop_app_process against the stubs in <dir>, with the app in <state>
# (`none` for no app) and any VAR=value knobs for the stubs, and print
# "<outcome> rc=<status>". A one-second grace and a one-second wait after
# SIGKILL keep the escalating cases short; STOP_GRACE and STOP_KILL_WAIT
# among the knobs replace them.
#
#   run_stop <dir> <state> [VAR=value ...]
run_stop() {
    local dir="$1" state="$2"
    shift 2
    : > "$STUB_LOG"
    rm -f "$STUB_APP"
    [ "$state" = none ] || printf '%s' "$state" > "$STUB_APP"
    env PATH="$dir:$PATH" "$@" bash -c \
        'source "$1"
        o="$(stop_app_process "/x/TBDApp" "${STOP_GRACE:-1}" "${STOP_KILL_WAIT:-1}")"
        printf "%s rc=%s" "$o" "$?"' \
        _ "$HELPER"
}

# stop_app_process returns only once nothing matching is left, escalating to
# SIGKILL, and says which way it went.
test_stop_waits_for_the_app_and_escalates() {
    local stubs state outcome
    stubs="$TEST_TMP/stubs-stop"
    mkstopstubs "$stubs"
    export STUB_LOG="$TEST_TMP/stop.log" STUB_APP="$TEST_TMP/stop-app"

    for state in none term kill unkillable; do
        outcome="$(run_stop "$stubs" "$state")"
        case "$state" in
            none)
                assert_eq "nothing running: nothing to stop" "none rc=0" "$outcome"
                # The one pgrep is the check that pkill's "no match" means
                # nothing is running; a wait would poll again.
                assert_eq "nothing running: one pgrep confirms it, and no wait" \
                    "1" "$(grep -c '^pgrep' "$STUB_LOG")"
                ;;
            term)
                assert_eq "an app that exits on SIGTERM is stopped" "stopped rc=0" "$outcome"
                if grep -q -- '-KILL' "$STUB_LOG"; then
                    fail "an app that exits on SIGTERM is never sent SIGKILL"
                else
                    pass "an app that exits on SIGTERM is never sent SIGKILL"
                fi
                ;;
            kill)
                assert_eq "an app that ignores SIGTERM is killed" "killed rc=0" "$outcome"
                if grep -q 'pkill -KILL -f \^/x/TBDApp\$' "$STUB_LOG"; then
                    pass "the escalation is anchored on the same pattern"
                else
                    fail "the escalation is anchored on the same pattern: $(cat "$STUB_LOG")"
                fi
                if [ "$(grep -n '^pgrep' "$STUB_LOG" | head -1 | cut -d: -f1)" -lt \
                    "$(grep -n -- '-KILL' "$STUB_LOG" | head -1 | cut -d: -f1)" ]; then
                    pass "SIGKILL comes only after waiting out the grace period"
                else
                    fail "SIGKILL comes only after waiting out the grace period: $(cat "$STUB_LOG")"
                fi
                ;;
            unkillable)
                assert_eq "an app still there after SIGKILL is reported, and fails" \
                    "survived rc=1" "$outcome"
                ;;
        esac
    done
    rm -f "$STUB_APP"
    unset STUB_LOG STUB_APP
}

# A wait of 0 seconds still asks pgrep. With no poll at all, the wait after
# SIGKILL read "still matching" off its starting value, and an app that died
# on SIGKILL was reported as surviving it.
test_a_zero_second_wait_still_checks() {
    local stubs outcome
    stubs="$TEST_TMP/stubs-stop-zero"
    mkstopstubs "$stubs"
    export STUB_LOG="$TEST_TMP/stop-zero.log" STUB_APP="$TEST_TMP/stop-zero-app"

    outcome="$(run_stop "$stubs" kill STOP_GRACE=1 STOP_KILL_WAIT=0)"
    assert_eq "an app that exits on SIGKILL is killed even with no wait after it" \
        "killed rc=0" "$outcome"
    if [ "$(grep -n -- '-KILL' "$STUB_LOG" | head -1 | cut -d: -f1)" -lt \
        "$(grep -n '^pgrep' "$STUB_LOG" | tail -1 | cut -d: -f1)" ]; then
        pass "the zero-second wait after SIGKILL polls pgrep"
    else
        fail "the zero-second wait after SIGKILL polls pgrep: $(cat "$STUB_LOG")"
    fi

    rm -f "$STUB_APP"
    unset STUB_LOG STUB_APP
}

# A failed pkill is not "nothing running", and a failed pgrep is no answer.
# pkill exits 1 for a match it could not signal as well as for no match, and 2
# or 3 on an error. Read as `none`, any of them hands a running app to the
# caller as absent, and update.sh then hands the daemon over with the app
# alive and owes it no relaunch. pgrep settles it instead: an app it still
# finds is escalated like any other, and nothing found is still `none`. A
# pgrep error before the signal is no answer either way, so the stop goes on
# through the wait and the SIGKILL; only a pgrep that still cannot answer at
# the end of the wait after SIGKILL makes it `unknown`, which fails rather
# than passing for `none` or `stopped`.
test_stop_does_not_read_a_failure_as_no_app() {
    local stubs code outcome
    stubs="$TEST_TMP/stubs-stop-failures"
    mkstopstubs "$stubs"
    export STUB_LOG="$TEST_TMP/stop-failures.log" STUB_APP="$TEST_TMP/stop-failures-app"

    for code in 1 2 3; do
        outcome="$(run_stop "$stubs" term STUB_PKILL_TERM_EXIT="$code")"
        assert_eq "a running app the SIGTERM pkill failed on (exit $code) is not reported absent" \
            "killed rc=0" "$outcome"
        if grep -q 'pkill -KILL -f \^/x/TBDApp\$' "$STUB_LOG"; then
            pass "a running app the SIGTERM pkill failed on (exit $code) is escalated to SIGKILL"
        else
            fail "a running app the SIGTERM pkill failed on (exit $code) is escalated to SIGKILL: $(cat "$STUB_LOG")"
        fi

        outcome="$(run_stop "$stubs" none STUB_PKILL_TERM_EXIT="$code")"
        assert_eq "a failed pkill (exit $code) with nothing running is still none" \
            "none rc=0" "$outcome"
    done

    outcome="$(run_stop "$stubs" term STUB_PKILL_TERM_EXIT=3 STUB_PGREP_EXIT=3)"
    if grep -q 'pkill -KILL -f \^/x/TBDApp\$' "$STUB_LOG"; then
        pass "a failed pkill that pgrep cannot settle still escalates to SIGKILL"
    else
        fail "a failed pkill that pgrep cannot settle still escalates to SIGKILL: $(cat "$STUB_LOG")"
    fi
    if [ "$(grep -n -- '-KILL' "$STUB_LOG" | head -1 | cut -d: -f1)" -lt \
        "$(grep -n '^pgrep' "$STUB_LOG" | tail -1 | cut -d: -f1)" ]; then
        pass "a failed pkill that pgrep cannot settle waits after the SIGKILL"
    else
        fail "a failed pkill that pgrep cannot settle waits after the SIGKILL: $(cat "$STUB_LOG")"
    fi
    assert_eq "a failed pkill whose wait pgrep still cannot settle is unknown, and fails" \
        "unknown rc=1" "$outcome"

    outcome="$(run_stop "$stubs" term STUB_PGREP_EXIT=3)"
    assert_eq "an app whose exit pgrep cannot confirm is unknown, not stopped" \
        "unknown rc=1" "$outcome"

    rm -f "$STUB_APP"
    unset STUB_LOG STUB_APP
}

# describe_app_stop is the one wording restart.sh and update.sh both report a
# stop with, and update.test.sh matches some of these lines in update.log, so
# each outcome's line is pinned here. The grace in the `killed` line is the
# one passed in, never a constant, and an outcome stop_app_process never
# prints does not pass for a known one.
test_describe_app_stop_names_every_outcome() {
    local app="/Applications/TBD.app"
    assert_eq "nothing running names where it looked" \
        "no app running from $app to stop" "$(describe_app_stop none 5 "$app")"
    assert_eq "an app that exited on SIGTERM" \
        "the app exited" "$(describe_app_stop stopped 5 "$app")"
    assert_eq "an app killed after the grace states the grace it was given" \
        "the app ignored SIGTERM for 7s and exited on SIGKILL" "$(describe_app_stop killed 7 "$app")"
    assert_eq "an app that survived SIGKILL is a warning naming where it runs from" \
        "WARNING: the app running from $app is still running after SIGKILL" \
        "$(describe_app_stop survived 5 "$app")"
    assert_eq "an app pgrep cannot account for is a warning naming where it looked" \
        "WARNING: could not tell whether an app is still running from $app: pgrep failed" \
        "$(describe_app_stop unknown 5 "$app")"
    assert_eq "an unrecognised outcome is reported as such" \
        "WARNING: stopping the app running from $app ended in an unrecognised way: [bogus]" \
        "$(describe_app_stop bogus 5 "$app")"
}

# MARK: - Daemon process control
#
# These cases run real processes, all of them children of this harness and all
# of them `sleep` in the end: a stand-in daemon is sleep copied to a file named
# TBDDaemon, which is the name daemon_process_is_running looks for. Every pid
# they hand to anything that signals is one they started, or one nothing runs
# as.

# Copy sleep to <dir>/TBDDaemon and echo the copy's path.
mkfakedaemon() {
    local dir="$1"
    mkdir -p "$dir"
    cp "$(command -v sleep)" "$dir/TBDDaemon"
    printf '%s\n' "$dir/TBDDaemon"
}

# Start the stand-in daemon at <bin> in the background, sleeping 30 seconds,
# and set STARTED_PID to its pid. With `ignore-term` it ignores SIGTERM, which
# survives the exec, so only SIGKILL stops it. Returns once the pid names a
# daemon: until the fork has become the exec, it is still a shell.
#
#   start_fake_daemon <bin> [ignore-term]
start_fake_daemon() {
    local bin="$1" mode="${2-}" ticks=0
    if [ "$mode" = ignore-term ]; then
        ( trap '' TERM; exec "$bin" 30 ) > /dev/null 2>&1 &
    else
        "$bin" 30 > /dev/null 2>&1 &
    fi
    STARTED_PID=$!
    while ! daemon_process_is_running "$STARTED_PID" && [ "$ticks" -lt 50 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
}

# Kill the process whose pid <pid_file> holds, if it is still a running
# daemon: once a stand-in has gone, its pid is free for anything.
stop_recorded_daemon() {
    local pid
    pid="$(head -1 "$1" 2>/dev/null | tr -dc '0-9')"
    if daemon_process_is_running "$pid"; then
        kill -KILL "$pid" 2>/dev/null
    fi
}

# A pid no process runs as, by `ps`, which sees every user's processes. `kill
# -0` would not do: it also fails on a live process another user owns.
unused_pid() {
    local pid=$(( ($$ + 100000) % 60000 + 2 ))
    while ps -p "$pid" > /dev/null 2>&1; do
        pid=$((pid + 1))
    done
    printf '%s\n' "$pid"
}

# Wait, up to five seconds, until the process running as <pid> has executed
# <name>: until the fork has become the exec, it is still a shell.
wait_until_named() {
    local ticks=0
    while [ "$(ps -o ucomm= -p "$1" 2>/dev/null | tr -d ' ')" != "$2" ] && [ "$ticks" -lt 50 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
}

# Run <command...> and print "<its output> rc=<its status>".
run_word() {
    local output status=0
    output="$("$@")" || status=$?
    printf '%s rc=%s' "$output" "$status"
}

# Every budget and deadline is a whole number written the way bash arithmetic
# reads it, and every poll interval is a number above zero.
test_number_checks_refuse_what_arithmetic_and_sleep_misread() {
    local value
    for value in 0 7 10 120; do
        assert_ok "[$value] is a whole number" _is_whole_number "$value"
    done
    for value in '' 08 010 00 1.5 -1 ' 3' x 3x; do
        assert_fail "[$value] is not a whole number" _is_whole_number "$value"
    done
    assert_ok "1 is a pid" _is_pid 1
    assert_fail "0 is not a pid" _is_pid 0
    for value in 1 0.2 0.05 2.5 1.; do
        assert_ok "[$value] is an interval" _is_positive_interval "$value"
    done
    for value in '' 0 0.0 00 . 1.2.3 -1 x; do
        assert_fail "[$value] is not an interval" _is_positive_interval "$value"
    done
}

# A daemon is a live process whose executable is TBDDaemon. Anything else a pid
# file might name — a process the pid has since been handed to, one that only
# mentions a TBDDaemon path, a pid nothing runs as, a zombie, or no pid at all
# — is not one, so nothing waits on it or signals it.
test_daemon_process_is_running_wants_a_live_daemon() {
    local bin daemon other mentions renamed
    bin="$(mkfakedaemon "$TEST_TMP/daemon-running")"
    start_fake_daemon "$bin"
    daemon="$STARTED_PID"
    sleep 30 > /dev/null 2>&1 &
    other=$!
    # A reused pid that a debugger or an editor holds: a TBDDaemon path among
    # its arguments, another executable.
    tail -f "$bin" > /dev/null 2>&1 &
    mentions=$!
    wait_until_named "$mentions" tail
    # And one whose argv[0] is a TBDDaemon path while it runs sleep.
    ( exec -a "$bin" sleep 30 ) > /dev/null 2>&1 &
    renamed=$!
    wait_until_named "$renamed" sleep

    assert_ok "a live process named TBDDaemon is a running daemon" \
        daemon_process_is_running "$daemon"
    assert_fail "a live process with another name is not" daemon_process_is_running "$other"
    assert_fail "a process with a TBDDaemon path among its arguments is not" \
        daemon_process_is_running "$mentions"
    assert_fail "a process whose argv[0] is a TBDDaemon path is not" \
        daemon_process_is_running "$renamed"
    assert_ok "any live process is running" process_is_running "$other"
    kill -KILL "$daemon" "$other" "$mentions" "$renamed" 2>/dev/null
    wait "$daemon" "$other" "$mentions" "$renamed" 2>/dev/null
    assert_fail "a daemon that has exited is not running" daemon_process_is_running "$daemon"
    assert_fail "a process that has exited is not running" process_is_running "$other"
    assert_fail "a pid nothing runs as is not a running daemon" \
        daemon_process_is_running "$(unused_pid)"
    assert_fail "a pid nothing runs as is not running" process_is_running "$(unused_pid)"
    assert_fail "an empty pid is not a running daemon" daemon_process_is_running ""
    assert_fail "an empty pid is not running" process_is_running ""
    assert_fail "a pid that is not a number is not a running daemon" daemon_process_is_running "12x"
    assert_fail "pid 0 is not a running daemon" daemon_process_is_running 0
    assert_fail "pid 0 is not running" process_is_running 0
}

# A zombie keeps its name, so only its state tells it from a daemon. The
# fixture takes no chances with timing. The stand-in sleeps 30 seconds under
# a shell that then becomes a sleep of its own, which never reaps a child; the
# case kills the stand-in only once that exec has happened, so no shell is
# left that could reap it first.
test_a_zombie_daemon_is_not_running() {
    local bin parent zombie_file zombie ticks
    bin="$(mkfakedaemon "$TEST_TMP/daemon-zombie")"
    zombie_file="$TEST_TMP/daemon-zombie.pid"
    sh -c '"$1" 30 & echo "$!" > "$2"; exec sleep 60' _ "$bin" "$zombie_file" > /dev/null 2>&1 &
    parent=$!
    wait_until_named "$parent" sleep
    ticks=0
    while ! daemon_process_is_running "$(head -1 "$zombie_file" 2>/dev/null | tr -dc '0-9')" &&
        [ "$ticks" -lt 50 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
    zombie="$(head -1 "$zombie_file" 2>/dev/null | tr -dc '0-9')"
    if [ -n "$zombie" ] && [ "$(ps -o ucomm= -p "$parent" 2>/dev/null | tr -d ' ')" = sleep ]; then
        pass "the stand-in runs under a parent that will not reap it"
    else
        fail "the stand-in runs under a parent that will not reap it: pid [$zombie]"
        kill -KILL "$parent" 2>/dev/null
        return
    fi

    kill -KILL "$zombie" 2>/dev/null
    ticks=0
    while ! ps -o stat= -p "$zombie" 2>/dev/null | grep -q Z && [ "$ticks" -lt 50 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
    if ps -o stat= -p "$zombie" 2>/dev/null | grep -q Z; then
        pass "the killed stand-in is a zombie"
        assert_fail "a zombie daemon is not a running daemon" daemon_process_is_running "$zombie"
        assert_fail "a zombie is not running" process_is_running "$zombie"
    else
        fail "the killed stand-in is a zombie: pid [$zombie] never showed state Z"
    fi
    # Its parent's exit hands the zombie to launchd, which reaps it.
    kill -KILL "$parent" 2>/dev/null
    wait "$parent" 2>/dev/null
}

# Run stop_daemon_process on <pid> with a one-second grace and a one-second
# wait after SIGKILL, and print "<outcome> rc=<status>".
run_stop_daemon() {
    local outcome status=0
    outcome="$(stop_daemon_process "$1" 1 1)" || status=$?
    printf '%s rc=%s' "$outcome" "$status"
}

# stop_daemon_process returns only once the daemon has exited, escalating to
# SIGKILL, and says which way it went. It never signals a pid that names no
# daemon, nor any pid when a budget is malformed.
test_stop_daemon_waits_and_escalates() {
    local bin other outcome
    bin="$(mkfakedaemon "$TEST_TMP/daemon-stop")"

    assert_eq "no daemon at the pid: nothing to stop" "none rc=0" \
        "$(run_stop_daemon "$(unused_pid)")"

    # A budget bash arithmetic cannot use is refused before any signal.
    start_fake_daemon "$bin"
    for outcome in "0.5 1" "1 x" "08 1" "1 010"; do
        # shellcheck disable=SC2086 # the two budgets, split on purpose
        assert_eq "budgets [$outcome] are refused" "invalid rc=2" \
            "$(run_word stop_daemon_process "$STARTED_PID" $outcome)"
    done
    assert_ok "and the daemon is not signalled" daemon_process_is_running "$STARTED_PID"
    assert_eq "wait_for_daemon_exit refuses a fractional budget" "2" \
        "$(wait_for_daemon_exit "$STARTED_PID" 0.5; printf '%s' "$?")"
    kill -KILL "$STARTED_PID" 2>/dev/null
    wait "$STARTED_PID" 2>/dev/null

    sleep 30 > /dev/null 2>&1 &
    other=$!
    assert_eq "a pid that names another process is nothing to stop" "none rc=0" \
        "$(run_stop_daemon "$other")"
    if kill -0 "$other" 2>/dev/null; then
        pass "the other process is not signalled"
    else
        fail "the other process is not signalled"
    fi
    kill "$other" 2>/dev/null
    wait "$other" 2>/dev/null

    start_fake_daemon "$bin"
    assert_eq "a daemon that exits on SIGTERM is stopped" "stopped rc=0" \
        "$(run_stop_daemon "$STARTED_PID")"
    assert_fail "and it is gone" daemon_process_is_running "$STARTED_PID"
    wait "$STARTED_PID" 2>/dev/null

    start_fake_daemon "$bin" ignore-term
    assert_eq "a daemon that ignores SIGTERM is killed" "killed rc=0" \
        "$(run_stop_daemon "$STARTED_PID")"
    assert_fail "and it is gone" daemon_process_is_running "$STARTED_PID"
    wait "$STARTED_PID" 2>/dev/null

    # A process SIGKILL cannot stop is one in an uninterruptible kernel wait,
    # which no harness can make on demand. A `kill` that drops SIGKILL stands
    # in for it.
    start_fake_daemon "$bin" ignore-term
    outcome="$(
        kill() {
            [ "$1" = -KILL ] && return 0
            builtin kill "$@"
        }
        run_stop_daemon "$STARTED_PID"
    )"
    assert_eq "a daemon still running after SIGKILL is reported, and fails" \
        "survived rc=1" "$outcome"
    kill -KILL "$STARTED_PID" 2>/dev/null
    wait "$STARTED_PID" 2>/dev/null
}

# A command that records its pid in $HANG_PID_FILE and then sleeps 30 seconds:
# a probe of a daemon that accepted the connection and never replied.
mkhangingprobe() {
    local path="$1"
    cat > "$path" << 'EOF'
#!/bin/sh
printf '%s\n' "$$" > "$HANG_PID_FILE"
exec sleep 30
EOF
    chmod +x "$path"
}

# run_with_time_limit returns the command's own status, or 124 once it has
# had to stop a command that ran out of time, and refuses a malformed call.
test_run_with_time_limit_cuts_off_a_hung_command() {
    local hang started elapsed pid
    hang="$TEST_TMP/hanging-probe"
    mkhangingprobe "$hang"
    export HANG_PID_FILE="$TEST_TMP/hanging-probe.pid"

    assert_eq "a command that finishes keeps its own status" "3" \
        "$(run_with_time_limit 5 sh -c 'exit 3'; printf '%s' "$?")"
    assert_eq "and its output" "hello" "$(run_with_time_limit 5 echo hello)"

    rm -f "$HANG_PID_FILE"
    started=$SECONDS
    assert_eq "a command that hangs is cut off with 124" "124" \
        "$(run_with_time_limit 1 "$hang"; printf '%s' "$?")"
    elapsed=$((SECONDS - started))
    if [ "$elapsed" -lt 10 ]; then
        pass "the cut comes near the one-second limit"
    else
        fail "the cut comes near the one-second limit: it took ${elapsed}s"
    fi
    pid="$(head -1 "$HANG_PID_FILE" 2>/dev/null | tr -dc '0-9')"
    if [ -n "$pid" ] && ! process_is_running "$pid"; then
        pass "the hung command is stopped, not left behind"
    else
        fail "the hung command is stopped, not left behind: pid [$pid]"
        [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null
    fi

    assert_eq "a limit of 0 is refused" "125" "$(run_with_time_limit 0 true; printf '%s' "$?")"
    assert_eq "a fractional limit is refused" "125" "$(run_with_time_limit 0.5 true; printf '%s' "$?")"
    assert_eq "no command is refused" "125" "$(run_with_time_limit 5; printf '%s' "$?")"
    unset HANG_PID_FILE
}

# The pid a handover replaces comes from the pid file under TBD_HOME, where
# the daemon and the CLI look, and is 0 for a cold start.
test_handover_from_pid_reads_the_pid_file_under_tbd_home() {
    local home other_home
    home="$TEST_TMP/handover-home"
    other_home="$TEST_TMP/handover-home-env"
    mkdir -p "$home" "$other_home"

    assert_eq "no pid file is a cold start" "0" "$(handover_from_pid "$home")"
    printf '4242' > "$home/tbdd.pid"
    assert_eq "the pid the daemon wrote" "4242" "$(handover_from_pid "$home")"
    printf '  4242\n' > "$home/tbdd.pid"
    assert_eq "whitespace around it is ignored" "4242" "$(handover_from_pid "$home")"
    printf '0042\n' > "$home/tbdd.pid"
    assert_eq "a leading zero is dropped, never read as octal" "42" "$(handover_from_pid "$home")"
    printf 'garbage\n' > "$home/tbdd.pid"
    assert_eq "a file with no pid is a cold start" "0" "$(handover_from_pid "$home")"
    : > "$home/tbdd.pid"
    assert_eq "an empty file is a cold start" "0" "$(handover_from_pid "$home")"

    printf '5151\n' > "$other_home/tbdd.pid"
    assert_eq "with no argument, TBD_HOME's pid file" "5151" \
        "$(TBD_HOME="$other_home" handover_from_pid)"
    mkdir -p "$TEST_TMP/handover-user/tbd"
    printf '6161\n' > "$TEST_TMP/handover-user/tbd/tbdd.pid"
    assert_eq "with no argument and no TBD_HOME, ~/tbd's" "6161" \
        "$(unset TBD_HOME; HOME="$TEST_TMP/handover-user" handover_from_pid)"
}

# The handover cases below use this harness's own process as the new daemon
# wherever one has to be running: process_is_running does not look at names.

# The first phase of a handover: the old daemon's exit, with the new daemon's
# death and the deadline as the ways out. `none` only when the old daemon was
# never seen running, so a caller can log which it was truthfully.
test_wait_for_predecessor_exit_says_how_it_ended() {
    local bin other

    assert_eq "pid 0 is a cold start: nothing to wait for" "none rc=0" \
        "$(run_word wait_for_predecessor_exit 0 "$$" $((SECONDS + 5)))"
    sleep 30 > /dev/null 2>&1 &
    other=$!
    assert_eq "a pid that names no daemon is nothing to wait for" "none rc=0" \
        "$(run_word wait_for_predecessor_exit "$other" "$$" $((SECONDS + 5)))"
    kill "$other" 2>/dev/null
    wait "$other" 2>/dev/null

    bin="$(mkfakedaemon "$TEST_TMP/daemon-predecessor")"
    start_fake_daemon "$bin"
    ( sleep 0.5; kill "$STARTED_PID" 2>/dev/null ) > /dev/null 2>&1 &
    assert_eq "an old daemon that exits during the wait has exited" "exited rc=0" \
        "$(run_word wait_for_predecessor_exit "$STARTED_PID" "$$" $((SECONDS + 10)))"
    wait "$STARTED_PID" 2>/dev/null

    start_fake_daemon "$bin"
    assert_eq "a new daemon that is gone ends the wait at once" "successor-exited rc=1" \
        "$(run_word wait_for_predecessor_exit "$STARTED_PID" "$(unused_pid)" $((SECONDS + 30)))"
    assert_eq "an old daemon still running at the deadline is a timeout" "timeout rc=1" \
        "$(run_word wait_for_predecessor_exit "$STARTED_PID" "$$" "$SECONDS")"
    assert_ok "and the wait signals neither" daemon_process_is_running "$STARTED_PID"
    assert_eq "a deadline that is not a whole number is refused" "invalid rc=2" \
        "$(run_word wait_for_predecessor_exit "$STARTED_PID" "$$" soon)"
    assert_eq "a new daemon pid that is no pid is refused" "invalid rc=2" \
        "$(run_word wait_for_predecessor_exit "$STARTED_PID" 0 $((SECONDS + 5)))"
    kill -KILL "$STARTED_PID" 2>/dev/null
    wait "$STARTED_PID" 2>/dev/null
}

# Succeeds on its third call, counting calls in $READY_COUNT_FILE. An
# executable, as wait_until_daemon_ready's probe must be.
mkreadyonthirdcall() {
    cat > "$1" << 'EOF'
#!/bin/sh
calls="$(cat "$READY_COUNT_FILE" 2>/dev/null || printf 0)"
calls=$((calls + 1))
printf '%s\n' "$calls" > "$READY_COUNT_FILE"
[ "$calls" -ge 3 ]
EOF
    chmod +x "$1"
}

# The second phase: the caller's readiness probe, polled and each time cut
# off, with the new daemon's death and the deadline as the ways out.
test_wait_until_daemon_ready_says_how_it_ended() {
    local third hang started elapsed pid
    third="$TEST_TMP/ready-on-third-call"
    mkreadyonthirdcall "$third"
    hang="$TEST_TMP/ready-probe-hangs"
    mkhangingprobe "$hang"

    assert_eq "a probe that passes is ready, and its output is not the answer" "ready rc=0" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 5)) 0.1 5 echo noise)"
    assert_eq "the probe is asked once even past the deadline" "ready rc=0" \
        "$(run_word wait_until_daemon_ready "$$" 0 0.1 5 true)"
    export READY_COUNT_FILE="$TEST_TMP/ready-count"
    rm -f "$READY_COUNT_FILE"
    assert_eq "the probe is polled until it passes" "ready rc=0" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 10)) 0.1 5 "$third")"
    assert_eq "and was asked three times" "3" "$(cat "$READY_COUNT_FILE")"
    unset READY_COUNT_FILE
    assert_eq "a new daemon that is gone ends the wait at once" "successor-exited rc=1" \
        "$(run_word wait_until_daemon_ready "$(unused_pid)" $((SECONDS + 30)) 0.1 5 false)"
    assert_eq "a probe still failing at the deadline is a timeout" "timeout rc=1" \
        "$(run_word wait_until_daemon_ready "$$" "$SECONDS" 0.1 5 false)"

    # A daemon that accepts and never replies: each probe is cut off after a
    # second, so the wait still ends near its deadline rather than never.
    export HANG_PID_FILE="$TEST_TMP/ready-probe-hangs.pid"
    rm -f "$HANG_PID_FILE"
    started=$SECONDS
    assert_eq "a probe that hangs is cut off, and the wait times out" "timeout rc=1" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 2)) 0.1 1 "$hang")"
    elapsed=$((SECONDS - started))
    if [ "$elapsed" -lt 10 ]; then
        pass "a hung probe holds the wait past its deadline by one probe at most"
    else
        fail "a hung probe holds the wait past its deadline by one probe at most: it took ${elapsed}s"
    fi
    pid="$(head -1 "$HANG_PID_FILE" 2>/dev/null | tr -dc '0-9')"
    if [ -n "$pid" ] && ! process_is_running "$pid"; then
        pass "the hung probe is stopped, not left behind"
    else
        fail "the hung probe is stopped, not left behind: pid [$pid]"
        [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null
    fi
    unset HANG_PID_FILE

    assert_eq "a poll interval of 0 is refused" "invalid rc=2" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 5)) 0 5 true)"
    assert_eq "a malformed poll interval is refused" "invalid rc=2" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 5)) 1.2.3 5 true)"
    assert_eq "a probe limit of 0 is refused" "invalid rc=2" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 5)) 0.1 0 true)"
    assert_eq "a deadline that is not a whole number is refused" "invalid rc=2" \
        "$(run_word wait_until_daemon_ready "$$" soon 0.1 5 true)"
    assert_eq "no probe at all is refused" "invalid rc=2" \
        "$(run_word wait_until_daemon_ready "$$" $((SECONDS + 5)) 0.1 5)"
}

# Records "early" in $ORDER_FILE when the daemon whose pid is in
# $ORDER_PREDECESSOR is still running, then "asked", then succeeds. It calls
# daemon_process_is_running, so it runs this harness's copy of the library.
mkorderprobe() {
    cat > "$1" << EOF
#!/usr/bin/env bash
# shellcheck source=/dev/null
source "$HELPER"
if daemon_process_is_running "\$ORDER_PREDECESSOR"; then
    printf 'early\n' >> "\$ORDER_FILE"
fi
printf 'asked\n' >> "\$ORDER_FILE"
EOF
    chmod +x "$1"
}

# Both phases under one budget, in order: the readiness probe never runs while
# the old daemon does, and not at all when the first phase fails.
test_wait_for_daemon_handover_runs_the_phases_in_order() {
    local bin probe
    export ORDER_FILE="$TEST_TMP/handover-order"
    bin="$(mkfakedaemon "$TEST_TMP/daemon-handover")"
    probe="$TEST_TMP/handover-order-probe"
    mkorderprobe "$probe"

    assert_eq "a cold start that answers is ready" "none ready rc=0" \
        "$(run_word wait_for_daemon_handover 0 "$$" 5 0.1 5 true)"

    start_fake_daemon "$bin"
    export ORDER_PREDECESSOR="$STARTED_PID"
    rm -f "$ORDER_FILE"
    ( sleep 0.5; kill "$STARTED_PID" 2>/dev/null ) > /dev/null 2>&1 &
    assert_eq "an old daemon that exits, then an answer, is ready" "exited ready rc=0" \
        "$(run_word wait_for_daemon_handover "$STARTED_PID" "$$" 10 0.1 5 "$probe")"
    assert_eq "the readiness probe ran only after the old daemon had gone" "asked" \
        "$(cat "$ORDER_FILE" 2>/dev/null)"
    wait "$STARTED_PID" 2>/dev/null

    start_fake_daemon "$bin"
    export ORDER_PREDECESSOR="$STARTED_PID"
    rm -f "$ORDER_FILE"
    assert_eq "an old daemon still running at the deadline skips the second phase" \
        "timeout skipped rc=1" \
        "$(run_word wait_for_daemon_handover "$STARTED_PID" "$$" 0 0.1 5 "$probe")"
    assert_eq "a new daemon that dies first skips it too" "successor-exited skipped rc=1" \
        "$(run_word wait_for_daemon_handover "$STARTED_PID" "$(unused_pid)" 30 0.1 5 "$probe")"
    if [ -e "$ORDER_FILE" ]; then
        fail "a skipped second phase never asks the readiness probe"
    else
        pass "a skipped second phase never asks the readiness probe"
    fi
    kill -KILL "$STARTED_PID" 2>/dev/null
    wait "$STARTED_PID" 2>/dev/null
    unset ORDER_FILE ORDER_PREDECESSOR

    assert_eq "a new daemon that dies before it answers" "none successor-exited rc=1" \
        "$(run_word wait_for_daemon_handover 0 "$(unused_pid)" 30 0.1 5 false)"
    assert_eq "a new daemon that never answers" "none timeout rc=1" \
        "$(run_word wait_for_daemon_handover 0 "$$" 0 0.1 5 false)"
    assert_eq "a budget that is not a whole number is refused" "invalid skipped rc=2" \
        "$(run_word wait_for_daemon_handover 0 "$$" 1.5 0.1 5 true)"
}

# restart.sh goes on to the app only when the old daemon is gone and the new
# one runs; every other answer stops it, an unrecognised one included.
test_describe_daemon_handover_decides_each_outcome() {
    local outcome
    for outcome in 'exited ready' 'none ready'; do
        assert_eq "[$outcome] goes on" "Daemon ready (PID 222) rc=0" \
            "$(run_word describe_daemon_handover "$outcome" 111 222 60 /x/tbdd.log)"
    done
    for outcome in 'exited timeout' 'none timeout'; do
        assert_eq "[$outcome] goes on with a warning" \
            "WARNING: the daemon (PID 222) is running but did not answer within 60s — see /x/tbdd.log rc=0" \
            "$(run_word describe_daemon_handover "$outcome" 111 222 60 /x/tbdd.log)"
    done
    assert_eq "[successor-exited skipped] stops" \
        "ERROR: the new daemon (PID 222) exited while the old one (PID 111) was still running — see /x/tbdd.log rc=1" \
        "$(run_word describe_daemon_handover 'successor-exited skipped' 111 222 60 /x/tbdd.log)"
    for outcome in 'exited successor-exited' 'none successor-exited'; do
        assert_eq "[$outcome] stops" \
            "ERROR: the new daemon (PID 222) exited before it answered — see /x/tbdd.log rc=1" \
            "$(run_word describe_daemon_handover "$outcome" 111 222 60 /x/tbdd.log)"
    done
    assert_eq "[timeout skipped] stops" \
        "ERROR: the old daemon (PID 111) was still running after 60s — see /x/tbdd.log rc=1" \
        "$(run_word describe_daemon_handover 'timeout skipped' 111 222 60 /x/tbdd.log)"
    for outcome in '' 'invalid skipped' 'exited' 'ready' 'none ready extra'; do
        assert_eq "[$outcome] is unrecognised, and stops" \
            "ERROR: the daemon handover ended in an unrecognised way: [$outcome] — see /x/tbdd.log rc=1" \
            "$(run_word describe_daemon_handover "$outcome" 111 222 60 /x/tbdd.log)"
    done
}

# A fixture for restart_daemon_by_handover in <dir>: a TBD home named with a
# space, <dir>/acme home, a stand-in successor, a stand-in TBD Server installed
# in that home as version 1, and a stand-in `daemon status` probe.
#
# The successor, <dir>/new-daemon, answers `--launch-mode` before anything
# else: it records its arguments in probe.args and does what $STUB_LAUNCH_MODE
# says. Empty prints `direct`; `ignores` records its environment in probe.env
# and its pid in probe.pid and hangs, a daemon from before --launch-mode that
# starts serving; `twolines` prints `helper $STUB_HELPER_PATH` and a second
# line; `fails` exits 1; anything else is printed as the answer.
#
# Launched, it records its pid in new-daemon.pid, the TBD_HANDOVER_FROM_PID it
# was given in new-daemon.from and its whole environment in new-daemon.env,
# writes a line to its log, then does what $STUB_SUCCESSOR says. `retires`
# kills the daemon it was told to hand over from, the way a real successor
# retires its predecessor; `exits` exits at once; `gate` passes the pid gate
# the way a real successor does: it exits 1 when the home's pid file names a
# live process other than the daemon it was told to hand over from, and
# otherwise writes its own pid there and kills that daemon once the file
# <dir>/retire exists, as a predecessor's shutdown takes time. The test
# creates it when the waiter has seen the refused successor exit, so the
# predecessor outlives that observation; a test that never creates it leaves
# the predecessor running. Anything else leaves the old daemon alone. Unless it exits, it then becomes a copy of sleep named TBDDaemon, a
# daemon that stays up.
#
# The stand-in TBD Server, at FIXTURE_HELPER under the home, records its
# arguments in helper.args and the TBD_HANDOVER_FROM_PID it was given in
# helper.from, then does what $STUB_HELPER says. `ok` starts the daemon it was
# given with its output to the log it was given, as `--launch <daemon> <log>`
# names them, waits for its pid and prints it; `fails` fails the way a refused
# launchctl bootstrap does; `startsthenfails` starts the daemon, waits until
# the home's pid file names something other than the daemon it hands over
# from, and then fails all the same, the way a `--launch` that gave up while
# `--serve` spawned the daemon does; `garbage` prints no pid; `hangs` hangs.
#
# The probe, <dir>/probe, answers when $STUB_PROBE is empty, fails for `fails`
# and hangs for `hangs`.
FIXTURE_HELPER="helper/1/TBD Server.app/Contents/MacOS/TBDServer"
mkrestartfixture() {
    local dir="$1"
    mkdir -p "$dir/acme home/${FIXTURE_HELPER%/*}"
    mkfakedaemon "$dir/bin" > /dev/null
    cat > "$dir/new-daemon" << EOF
#!/bin/sh
if [ "\${1-}" = --launch-mode ]; then
    printf '%s\n' "\$@" > "$dir/probe.args"
    case "\${STUB_LAUNCH_MODE-}" in
        ignores) env > "$dir/probe.env"; echo \$\$ > "$dir/probe.pid"; exec sleep 30 ;;
        twolines) printf 'helper %s\nlog line\n' "\$STUB_HELPER_PATH" ;;
        fails) exit 1 ;;
        "") echo direct ;;
        *) printf '%s\n' "\$STUB_LAUNCH_MODE" ;;
    esac
    exit 0
fi
printf '%s\n' "\$\$" > "$dir/new-daemon.pid"
printf '%s\n' "\$TBD_HANDOVER_FROM_PID" > "$dir/new-daemon.from"
env > "$dir/new-daemon.env"
printf 'new-daemon started\n'
case "\${STUB_SUCCESSOR-}" in
    exits) exit 1 ;;
    retires) [ "\$TBD_HANDOVER_FROM_PID" = 0 ] || kill "\$TBD_HANDOVER_FROM_PID" ;;
    gate)
        current="\$(head -1 "$dir/acme home/tbdd.pid" 2>/dev/null | tr -dc '0-9')"
        if [ -n "\$current" ] && [ "\$current" != "\$TBD_HANDOVER_FROM_PID" ] &&
            kill -0 "\$current" 2>/dev/null; then
            exit 1
        fi
        printf '%s\n' "\$\$" > "$dir/acme home/tbdd.pid"
        # The predecessor retires only once the test creates <dir>/retire,
        # after the waiter has reported the adoption (release_when_reported).
        [ "\$TBD_HANDOVER_FROM_PID" = 0 ] || (
            ticks=0
            while [ ! -e "$dir/retire" ] && [ "\$ticks" -lt 600 ]; do sleep 0.1; ticks=\$((ticks + 1)); done
            [ ! -e "$dir/retire" ] || kill "\$TBD_HANDOVER_FROM_PID"
        ) > /dev/null 2>&1 &
        ;;
esac
exec "$dir/bin/TBDDaemon" 60
EOF
    cat > "$dir/acme home/$FIXTURE_HELPER" << EOF
#!/bin/sh
printf '%s\n' "\$@" > "$dir/helper.args"
printf '%s\n' "\${TBD_HANDOVER_FROM_PID-unset}" > "$dir/helper.from"
case "\${STUB_HELPER-}" in
    ok)
        "\$2" > "\$3" 2>&1 &
        ticks=0
        while [ ! -s "$dir/new-daemon.pid" ] && [ "\$ticks" -lt 50 ]; do
            sleep 0.1
            ticks=\$((ticks + 1))
        done
        head -1 "$dir/new-daemon.pid"
        ;;
    fails) echo 'TBDServer: launchctl bootstrap failed (exit 5): stub' >&2; exit 1 ;;
    startsthenfails)
        "\$2" > "\$3" 2>&1 &
        ticks=0
        while [ "\$(head -1 "$dir/acme home/tbdd.pid" 2>/dev/null | tr -dc '0-9')" = "\${TBD_HANDOVER_FROM_PID-}" ] &&
            [ "\$ticks" -lt 50 ]; do
            sleep 0.1
            ticks=\$((ticks + 1))
        done
        echo 'TBDServer: TBD Server claimed the launch but reported no result within a further 5 seconds' >&2
        exit 1
        ;;
    garbage) echo nope ;;
    hangs) exec sleep 30 ;;
esac
EOF
    cat > "$dir/probe" << 'EOF'
#!/bin/sh
case "${STUB_PROBE-}" in
    fails) exit 1 ;;
    hangs) exec sleep 30 ;;
esac
exit 0
EOF
    chmod +x "$dir/new-daemon" "$dir/acme home/$FIXTURE_HELPER" "$dir/probe"
}

# Run restart_daemon_by_handover against the fixture in <dir> with a budget
# of <timeout> seconds and a one-second probe limit, and print its stdout and
# stderr, then "rc=<status>". Any VAR=value arguments after <timeout> are set
# for the run. The launch-mode probe's fence is made in the harness's scratch.
#
#   run_restart <dir> <timeout> [VAR=value ...]
run_restart() {
    local dir="$1" timeout="$2"
    shift 2
    (
        export DAEMON_LAUNCH_PROBE_TMP="$TEST_TMP"
        for assignment in "$@"; do
            export "${assignment?}"
        done
        restart_daemon_by_handover "$dir/acme home" "$dir/new-daemon" "$dir/tbdd.log" \
            "$timeout" 1 "$dir/probe" > "$dir/restart.out" 2>&1
        rc=$?
        cat "$dir/restart.out"
        printf 'rc=%s\n' "$rc"
    )
}

# In the background, create <dir>/retire once <dir>/restart.out holds <text>,
# the waiter's report that it has seen the fallback exit and adopted the
# daemon TBD Server started. The poll is bounded to a minute.
release_when_reported() {
    local dir="$1" text="$2"
    (
        ticks=0
        while [ "$ticks" -lt 600 ]; do
            if grep -qF -- "$text" "$dir/restart.out" 2>/dev/null; then
                : > "$dir/retire"
                exit 0
            fi
            sleep 0.1
            ticks=$((ticks + 1))
        done
    ) > /dev/null 2>&1 &
    RELEASER_PID=$!
}

# restart.sh's daemon step, every branch: the pid it hands over from, a cold
# start, a handover the new daemon completes, one it never completes, a new
# daemon that dies, and one that runs but does not answer. A step that stops
# the restart stops the new daemon first; one that goes on leaves it running.
test_restart_daemon_by_handover_takes_every_branch() {
    local dir out new_pid old_pid probe

    # A cold start that answers. The log the last daemon left is kept.
    dir="$TEST_TMP/restart-cold"
    mkrestartfixture "$dir"
    printf 'the last daemon\n' > "$dir/tbdd.log"
    out="$(run_restart "$dir" 10)"
    new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
    assert_contains "a cold start goes on" "rc=0" "$out"
    assert_contains "and says it starts the daemon" "Starting daemon..." "$out"
    assert_contains "and that it is ready" "Daemon ready (PID $new_pid)" "$out"
    assert_eq "the new daemon is told there is no daemon to hand over from" "0" \
        "$(cat "$dir/new-daemon.from" 2>/dev/null)"
    assert_eq "the previous log is kept beside the new one" "the last daemon" \
        "$(cat "$dir/tbdd.log.1" 2>/dev/null)"
    assert_ok "a restart that goes on leaves the new daemon running" \
        daemon_process_is_running "$new_pid"
    stop_recorded_daemon "$dir/new-daemon.pid"

    # A pid file with no pid in it is a cold start too.
    dir="$TEST_TMP/restart-garbage"
    mkrestartfixture "$dir"
    printf 'garbage\n' > "$dir/acme home/tbdd.pid"
    out="$(run_restart "$dir" 10)"
    assert_contains "a pid file with no pid goes on as a cold start" "rc=0" "$out"
    assert_eq "and hands over from nothing" "0" "$(cat "$dir/new-daemon.from" 2>/dev/null)"
    stop_recorded_daemon "$dir/new-daemon.pid"

    # A handover the new daemon completes: it retires the old one.
    dir="$TEST_TMP/restart-handover"
    mkrestartfixture "$dir"
    start_fake_daemon "$dir/bin/TBDDaemon"
    old_pid="$STARTED_PID"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"
    out="$(run_restart "$dir" 10 STUB_SUCCESSOR=retires)"
    new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
    assert_contains "a completed handover goes on" "rc=0" "$out"
    assert_contains "and names the daemon it handed over from" \
        "handing over from PID $old_pid" "$out"
    assert_eq "the new daemon is told which daemon to replace" "$old_pid" \
        "$(cat "$dir/new-daemon.from" 2>/dev/null)"
    assert_contains "and the new daemon is ready" "Daemon ready (PID $new_pid)" "$out"
    assert_fail "the old daemon is gone" daemon_process_is_running "$old_pid"
    wait "$old_pid" 2>/dev/null
    stop_recorded_daemon "$dir/new-daemon.pid"

    # A handover that never completes: the old daemon is still running at the
    # deadline. The restart stops, and stops the new daemon it started. Two
    # seconds, because SECONDS ticks on the wall clock's second boundaries: a
    # budget of 1 could end within milliseconds, before the stand-in successor
    # has become the TBDDaemon that stop_daemon_process looks for.
    dir="$TEST_TMP/restart-refused"
    mkrestartfixture "$dir"
    start_fake_daemon "$dir/bin/TBDDaemon"
    old_pid="$STARTED_PID"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"
    out="$(run_restart "$dir" 2)"
    new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
    assert_contains "an old daemon that outlives the budget stops the restart" "rc=1" "$out"
    assert_contains "and says so" "ERROR: the old daemon (PID $old_pid) was still running after 2s" "$out"
    assert_contains "and stops the new daemon" "Stopped the new daemon (PID $new_pid): stopped" "$out"
    assert_fail "which is no longer running" daemon_process_is_running "$new_pid"
    assert_ok "while the old daemon is left alone" daemon_process_is_running "$old_pid"
    kill -KILL "$old_pid" 2>/dev/null
    wait "$old_pid" 2>/dev/null
    stop_recorded_daemon "$dir/new-daemon.pid"

    # A new daemon that dies at once, with an old one still running.
    dir="$TEST_TMP/restart-successor-exits"
    mkrestartfixture "$dir"
    start_fake_daemon "$dir/bin/TBDDaemon"
    old_pid="$STARTED_PID"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"
    out="$(run_restart "$dir" 30 STUB_SUCCESSOR=exits)"
    assert_contains "a new daemon that dies stops the restart" "rc=1" "$out"
    assert_contains "and says so" "exited while the old one (PID $old_pid) was still running" "$out"
    assert_not_contains "there is nothing left to stop" "Stopped the new daemon" "$out"
    kill -KILL "$old_pid" 2>/dev/null
    wait "$old_pid" 2>/dev/null

    # A new daemon that runs but never answers, because the probe fails or
    # hangs: a warning, and the restart goes on with it running.
    for probe in fails hangs; do
        dir="$TEST_TMP/restart-probe-$probe"
        mkrestartfixture "$dir"
        out="$(run_restart "$dir" 2 STUB_PROBE="$probe")"
        new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
        assert_contains "a new daemon whose probe $probe goes on" "rc=0" "$out"
        assert_contains "with a warning ($probe)" "WARNING: the daemon (PID $new_pid) is running but did not answer" "$out"
        assert_ok "and leaves the new daemon running ($probe)" daemon_process_is_running "$new_pid"
        stop_recorded_daemon "$dir/new-daemon.pid"
    done

    out="$(restart_daemon_by_handover "$dir/acme home" "$dir/new-daemon" 2>&1; printf 'rc=%s' "$?")"
    assert_contains "a call missing its arguments is refused" "rc=1" "$out"
}

# MARK: - Launching through TBD Server
#
# restart_daemon_by_handover asks the new daemon how to launch it
# (read_daemon_launch_mode), then launches it directly or through TBD Server
# (launch_daemon_for_handover). Both launch limits are one second here, so a
# probe or a helper that hangs costs a second, not five or fifteen.

# run_restart with both launch limits at one second and a ten-second budget.
#
#   run_launch <dir> [VAR=value ...]
run_launch() {
    local dir="$1"
    shift
    run_restart "$dir" 10 DAEMON_LAUNCH_MODE_LIMIT=1 DAEMON_HELPER_LAUNCH_LIMIT=1 "$@"
}

# Milliseconds since the epoch. SECONDS ticks on whole seconds, too coarse to
# tell a one-second cut-off from an answer at once.
now_ms() {
    perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'
}

# The value of <name> in the `env` listing <file>, or nothing.
env_value() {
    sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

# What a direct launch in the fixture <dir> leaves behind: the launch mode was
# asked, the daemon was launched with no fallback reason, TBD Server never ran,
# and <out> says nothing about it.
assert_launched_directly() {
    local why="$1" dir="$2" out="$3"
    assert_file "$why: the launch mode is asked" "$dir/probe.args"
    assert_file "$why: the daemon is launched" "$dir/new-daemon.env"
    assert_eq "$why: with no fallback reason" "" \
        "$(grep '^TBD_LAUNCH_FALLBACK_REASON=' "$dir/new-daemon.env" 2>/dev/null)"
    assert_no_file "$why: TBD Server never runs" "$dir/helper.args"
    assert_not_contains "$why: nothing is reported about TBD Server" "TBD Server" "$out"
}

# Wait, up to five seconds, until the fixture daemon in <dir> has written its
# line to the log <log>: by then it has recorded its pid and environment.
wait_for_fixture_launch() {
    local log="$1" ticks=0
    while ! grep -qx 'new-daemon started' "$log" 2>/dev/null && [ "$ticks" -lt 50 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
}

# Called directly, so that what it returns and the two globals it sets can be
# read. The shell's own notice of a job killed by a signal goes to /dev/null:
# where a copied sleep is killed at exec, it would land in the output.
test_a_direct_launch_keeps_the_unchanged_line() {
    local dir out new_pid
    dir="$TEST_TMP/launch-direct"
    mkrestartfixture "$dir"
    out="$(
        exec 2>/dev/null
        export STUB_HELPER=ok DAEMON_LAUNCH_MODE_LIMIT=1 DAEMON_HELPER_LAUNCH_LIMIT=1
        export DAEMON_LAUNCH_PROBE_TMP="$TEST_TMP"
        launch_daemon_for_handover "$dir/new-daemon" "$dir/tbdd.log" 0 "$dir/acme home"
        printf 'rc=%s pid=%s report=[%s]\n' "$?" "${LAUNCHED_DAEMON_PID-}" "${DAEMON_LAUNCH_REPORT-unset}"
    )"
    wait_for_fixture_launch "$dir/tbdd.log"
    new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
    assert_ok "the daemon is launched" _is_pid "$new_pid"
    assert_eq "a direct launch returns 0 with the daemon's pid, and reports nothing" \
        "rc=0 pid=$new_pid report=[]" "$out"
    assert_eq "the launch mode is asked of the new daemon, for the TBD home" \
        "$(printf '%s\n' --launch-mode --home "$dir/acme home")" \
        "$(cat "$dir/probe.args" 2>/dev/null)"
    assert_no_file "a direct launch never runs TBD Server" "$dir/helper.args"
    assert_eq "the daemon is told there is no daemon to hand over from" "0" \
        "$(env_value "$dir/new-daemon.env" TBD_HANDOVER_FROM_PID)"
    assert_eq "with no fallback reason" "" \
        "$(grep '^TBD_LAUNCH_FALLBACK_REASON=' "$dir/new-daemon.env" 2>/dev/null)"
    assert_eq "and its output goes to the log it was given" "new-daemon started" \
        "$(head -1 "$dir/tbdd.log" 2>/dev/null)"
    stop_recorded_daemon "$dir/new-daemon.pid"
}

# A daemon from before --launch-mode ignores the arguments and starts serving.
# Fenced, it reaches no real home, retires no predecessor, and is killed at the
# limit; and the fence goes with it.
test_the_probe_runs_fenced() {
    local dir out started elapsed before name value pid
    dir="$TEST_TMP/launch-fenced"
    mkrestartfixture "$dir"
    mkdir -p "$dir/probe-tmp"
    before="$(find "$dir/acme home" | sort)"
    started="$(now_ms)"
    out="$(
        export STUB_LAUNCH_MODE=ignores TBD_HANDOVER_FROM_PID=99
        # Overrides a launcher can inherit, each naming the real installation.
        export TBD_SOCKET_PATH="$dir/acme home/sock" TBD_MOD_SOCKET_PATH="$dir/acme home/mod.sock"
        export DAEMON_LAUNCH_PROBE_TMP="$dir/probe-tmp" DAEMON_LAUNCH_MODE_LIMIT=1
        read_daemon_launch_mode "$dir/new-daemon" "$dir/acme home" 2>&1
    )"
    elapsed=$(($(now_ms) - started))
    assert_eq "a probe that never answers reads as direct" "direct" "$out"
    if [ "$elapsed" -ge 1000 ]; then
        pass "and is given its whole second (${elapsed}ms)"
    else
        fail "and is given its whole second: it took ${elapsed}ms"
    fi
    for name in TBD_HOME TBD_SOCKET_PATH TBD_MOD_SOCKET_PATH HOME CFFIXED_USER_HOME; do
        value="$(env_value "$dir/probe.env" "$name")"
        case "$value" in
            "$dir/probe-tmp/tbd-probe."*) pass "the probe's $name is inside the fence" ;;
            *) fail "the probe's $name is inside the fence: [$value]" ;;
        esac
        assert_not_contains "the probe's $name does not name the TBD home" "$dir/acme home" "$value"
    done
    assert_file "the probe recorded its environment" "$dir/probe.env"
    assert_eq "the probe is told to hand over from nothing" "" \
        "$(grep '^TBD_HANDOVER_FROM_PID=' "$dir/probe.env" 2>/dev/null)"
    pid="$(head -1 "$dir/probe.pid" 2>/dev/null | tr -dc '0-9')"
    assert_ok "the probe recorded its pid" _is_pid "$pid"
    if _is_pid "$pid"; then
        assert_fail "the probe was killed at the limit" kill -0 "$pid"
    fi
    assert_empty_dir "the fence is removed" "$dir/probe-tmp"
    assert_eq "and nothing in the TBD home changed" "$before" "$(find "$dir/acme home" | sort)"
}

test_a_probe_that_prints_two_lines_reads_as_direct() {
    local dir out
    dir="$TEST_TMP/launch-twolines"
    mkrestartfixture "$dir"
    out="$(run_launch "$dir" STUB_LAUNCH_MODE=twolines STUB_HELPER=ok \
        "STUB_HELPER_PATH=$dir/acme home/$FIXTURE_HELPER")"
    assert_contains "a probe that prints two lines goes on" "rc=0" "$out"
    assert_launched_directly "a probe that prints two lines" "$dir" "$out"
    stop_recorded_daemon "$dir/new-daemon.pid"
}

# A daemon a helper launched carries TBD_LAUNCH_MODE and TBD_HELPER_VERSION in
# its environment, and passes them on to an update it starts. A direct launch
# from there must not inherit the label.
test_a_direct_launch_drops_inherited_launch_labels() {
    local dir out name
    dir="$TEST_TMP/launch-labels"
    mkrestartfixture "$dir"
    out="$(run_launch "$dir" TBD_LAUNCH_MODE=helper TBD_HELPER_VERSION=1 \
        TBD_LAUNCH_FALLBACK_REASON=stale)"
    assert_contains "a direct launch with inherited labels goes on" "rc=0" "$out"
    assert_file "the daemon is launched" "$dir/new-daemon.env"
    for name in TBD_LAUNCH_MODE TBD_HELPER_VERSION TBD_LAUNCH_FALLBACK_REASON; do
        assert_eq "a direct launch drops an inherited $name" "" \
            "$(grep "^$name=" "$dir/new-daemon.env" 2>/dev/null)"
    done
    stop_recorded_daemon "$dir/new-daemon.pid"
}

test_a_helper_launch_waits_on_the_pid_the_helper_prints() {
    local dir out old_pid new_pid
    dir="$TEST_TMP/launch-helper"
    mkrestartfixture "$dir"
    # A pid file naming no daemon: a stale one, so the restart hands over from
    # a pid that is not 0 and goes on at once.
    old_pid="$(unused_pid)"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"
    out="$(run_launch "$dir" "STUB_LAUNCH_MODE=helper $dir/acme home/$FIXTURE_HELPER" STUB_HELPER=ok)"
    new_pid="$(head -1 "$dir/new-daemon.pid" 2>/dev/null | tr -dc '0-9')"
    assert_ok "TBD Server launched the daemon" _is_pid "$new_pid"
    assert_contains "a helper launch goes on" "rc=0" "$out"
    assert_contains "and says the daemon was launched through TBD Server" \
        "  launched through TBD Server (PID $new_pid)" "$out"
    assert_contains "and waits on the pid TBD Server printed" "Daemon ready (PID $new_pid)" "$out"
    assert_not_contains "with no warning" "WARNING" "$out"
    assert_eq "TBD Server is asked to launch the daemon into the log" \
        "$(printf '%s\n' --launch "$dir/new-daemon" "$dir/tbdd.log")" \
        "$(cat "$dir/helper.args" 2>/dev/null)"
    assert_eq "and is told which daemon to hand over from" "$old_pid" \
        "$(cat "$dir/helper.from" 2>/dev/null)"
    assert_eq "the daemon it launched carries no fallback reason" "" \
        "$(grep '^TBD_LAUNCH_FALLBACK_REASON=' "$dir/new-daemon.env" 2>/dev/null)"
    stop_recorded_daemon "$dir/new-daemon.pid"
}

# Every way a helper launch fails ends in a direct launch that names why, in
# the warning and in the daemon's environment, in place of any inherited label.
test_a_failed_helper_launch_falls_back_with_its_reason() {
    local dir out stub helper reason
    for stub in fails garbage hangs missing; do
        dir="$TEST_TMP/launch-fallback-$stub"
        mkrestartfixture "$dir"
        helper="$dir/acme home/$FIXTURE_HELPER"
        case "$stub" in
            fails) reason='launchctl bootstrap failed (exit 5): stub' ;;
            garbage) reason='TBD Server printed no pid' ;;
            hangs) reason='TBD Server did not finish within 1s' ;;
            missing)
                helper="$dir/acme home/helper/2/TBD Server.app/Contents/MacOS/TBDServer"
                reason="no helper at $helper"
                ;;
        esac
        out="$(run_launch "$dir" "STUB_LAUNCH_MODE=helper $helper" "STUB_HELPER=$stub" \
            TBD_LAUNCH_MODE=helper TBD_HELPER_VERSION=1 TBD_LAUNCH_FALLBACK_REASON=stale)"
        assert_contains "a helper launch that fails ($stub) goes on" "rc=0" "$out"
        assert_contains "with a warning that names the reason ($stub)" \
            "  WARNING: TBD Server could not launch the daemon ($reason); launching it directly" "$out"
        assert_eq "and the daemon launched directly carries the reason ($stub)" "$reason" \
            "$(env_value "$dir/new-daemon.env" TBD_LAUNCH_FALLBACK_REASON)"
        assert_eq "and none of the inherited labels ($stub)" "" \
            "$(grep -E '^TBD_(LAUNCH_MODE|HELPER_VERSION)=' "$dir/new-daemon.env" 2>/dev/null)"
        stop_recorded_daemon "$dir/new-daemon.pid"
    done
}

# helper_launched_successor names the daemon an uncertain TBD Server launch
# left in the pid file, and only that: it needs the launch to have fallen back
# after running TBD Server, the launched daemon to be gone, and the pid file
# to name a running daemon that is neither the old daemon nor the one
# launched.
test_helper_launched_successor_names_only_the_daemon_an_uncertain_launch_left() {
    local dir other gone out
    dir="$TEST_TMP/helper-successor"
    mkdir -p "$dir/home"
    mkfakedaemon "$dir/bin" > /dev/null
    start_fake_daemon "$dir/bin/TBDDaemon"
    other="$STARTED_PID"
    gone="$(unused_pid)"
    printf '%s\n' "$other" > "$dir/home/tbdd.pid"

    out="$(LAUNCH_HELPER_UNCERTAIN=1 helper_launched_successor "$dir/home" 0 "$gone"; printf 'rc=%s' "$?")"
    assert_eq "after an uncertain launch, the daemon in the pid file is named" "$other
rc=0" "$out"
    out="$(LAUNCH_HELPER_UNCERTAIN='' helper_launched_successor "$dir/home" 0 "$gone"; printf 'rc=%s' "$?")"
    assert_eq "after any other launch, nothing is" "rc=1" "$out"
    out="$(LAUNCH_HELPER_UNCERTAIN=1 helper_launched_successor "$dir/home" "$other" "$gone"; printf 'rc=%s' "$?")"
    assert_eq "the old daemon is never named" "rc=1" "$out"
    out="$(LAUNCH_HELPER_UNCERTAIN=1 helper_launched_successor "$dir/home" 0 "$other"; printf 'rc=%s' "$?")"
    assert_eq "nor is the launched daemon while it runs" "rc=1" "$out"

    kill -KILL "$other" 2>/dev/null
    wait "$other" 2>/dev/null
    out="$(LAUNCH_HELPER_UNCERTAIN=1 helper_launched_successor "$dir/home" 0 "$gone"; printf 'rc=%s' "$?")"
    assert_eq "nor a pid file naming no running daemon" "rc=1" "$out"
}

# TBD Server gives up while the daemon it was spawning starts anyway. That
# daemon takes the pid file and begins retiring the old one, so the direct
# fallback is refused at the pid gate and exits. The restart then hands over
# to the daemon TBD Server started, rather than stopping on the fallback's
# exit while that daemon serves untracked.
test_a_daemon_the_helper_started_after_all_takes_over_the_handover() {
    local dir out old_pid helper_pid
    dir="$TEST_TMP/launch-helper-after-all"
    mkrestartfixture "$dir"
    start_fake_daemon "$dir/bin/TBDDaemon"
    old_pid="$STARTED_PID"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"

    release_when_reported "$dir" "gave way to the daemon TBD Server started after all"
    out="$(run_launch "$dir" "STUB_LAUNCH_MODE=helper $dir/acme home/$FIXTURE_HELPER" \
        STUB_HELPER=startsthenfails STUB_SUCCESSOR=gate)"
    kill "$RELEASER_PID" 2>/dev/null
    helper_pid="$(head -1 "$dir/acme home/tbdd.pid" 2>/dev/null | tr -dc '0-9')"

    assert_contains "the restart goes on" "rc=0" "$out"
    assert_contains "the fallback is reported" "launching it directly" "$out"
    assert_contains "the daemon TBD Server started is named as the successor" \
        "gave way to the daemon TBD Server started after all (PID $helper_pid)" "$out"
    assert_contains "and it is the one ready" "Daemon ready (PID $helper_pid)" "$out"
    assert_ok "it is still running" daemon_process_is_running "$helper_pid"
    assert_fail "the old daemon is gone" daemon_process_is_running "$old_pid"
    kill -KILL "$helper_pid" 2>/dev/null
    kill -KILL "$old_pid" 2>/dev/null
    wait "$old_pid" 2>/dev/null
}

# The daemon TBD Server started, when it then fails the handover, is the one
# stopped before the restart gives up, so no daemon is left serving untracked.
# The old daemon outlives a one-second budget, so the handover to the adopted
# daemon times out with that daemon still running.
test_a_daemon_the_helper_started_after_all_is_stopped_when_it_fails() {
    local dir out old_pid helper_pid
    dir="$TEST_TMP/launch-helper-after-all-fails"
    mkrestartfixture "$dir"
    start_fake_daemon "$dir/bin/TBDDaemon"
    old_pid="$STARTED_PID"
    printf '%s\n' "$old_pid" > "$dir/acme home/tbdd.pid"

    out="$(run_restart "$dir" 1 DAEMON_LAUNCH_MODE_LIMIT=1 DAEMON_HELPER_LAUNCH_LIMIT=1 \
        "STUB_LAUNCH_MODE=helper $dir/acme home/$FIXTURE_HELPER" STUB_HELPER=startsthenfails \
        STUB_SUCCESSOR=gate)"
    helper_pid="$(head -1 "$dir/acme home/tbdd.pid" 2>/dev/null | tr -dc '0-9')"

    assert_contains "the restart fails" "rc=1" "$out"
    assert_contains "the daemon TBD Server started is named as the successor" \
        "gave way to the daemon TBD Server started after all (PID $helper_pid)" "$out"
    assert_contains "and it is the one stopped" "Stopped the new daemon (PID $helper_pid)" "$out"
    assert_fail "it is no longer running" daemon_process_is_running "$helper_pid"
    kill -KILL "$helper_pid" 2>/dev/null
    kill -KILL "$old_pid" 2>/dev/null
    wait "$old_pid" 2>/dev/null
}

# A launch mode that fails, hangs, or answers something else reads as direct.
# The hang is `ignores`, a daemon from before --launch-mode, cut off at the
# one-second limit.
test_a_failing_launch_mode_launches_directly() {
    local dir out mode pid
    for mode in fails ignores banana; do
        dir="$TEST_TMP/launch-mode-$mode"
        mkrestartfixture "$dir"
        out="$(run_launch "$dir" "STUB_LAUNCH_MODE=$mode" STUB_HELPER=ok \
            "STUB_HELPER_PATH=$dir/acme home/$FIXTURE_HELPER")"
        assert_contains "a launch mode that answers [$mode] goes on" "rc=0" "$out"
        assert_launched_directly "a launch mode that answers [$mode]" "$dir" "$out"
        stop_recorded_daemon "$dir/new-daemon.pid"
    done
    pid="$(head -1 "$TEST_TMP/launch-mode-ignores/probe.pid" 2>/dev/null | tr -dc '0-9')"
    assert_ok "the probe that hangs recorded its pid" _is_pid "$pid"
    if _is_pid "$pid"; then
        assert_fail "and was cut off at the limit" kill -0 "$pid"
    fi
}

# MARK: - Installing TBD Server

# A fixture for install_launch_helper in <dir>: a TBD home named with a space,
# a stand-in TBDServer that prints $STUB_HELPER_VERSION (default 1) for
# --helper-version, an Info.plist, and a stub codesign in <dir>/bin that logs
# to <dir>/log. With $STUB_CODESIGN_WINNER set, signing also creates a file
# named `winner` in that directory: the copy a concurrent install renamed into
# place first. $STUB_CODESIGN_VERIFY_FAILS fails the verification.
mkinstallfixture() {
    local dir="$1"
    mkdir -p "$dir/bin" "$dir/acme home"
    cat > "$dir/bin/codesign" << EOF
#!/bin/sh
printf 'codesign %s\n' "\$*" >> "$dir/log"
if [ "\$1" = --force ] && [ -n "\${STUB_CODESIGN_WINNER-}" ]; then
    mkdir -p "\$STUB_CODESIGN_WINNER" && : > "\$STUB_CODESIGN_WINNER/winner"
fi
if [ "\$1" = --verify ] && [ -n "\${STUB_CODESIGN_VERIFY_FAILS-}" ]; then
    exit 1
fi
exit 0
EOF
    cat > "$dir/TBDServer" << 'EOF'
#!/bin/sh
[ "${1-}" = --helper-version ] || exit 2
printf '%s\n' "${STUB_HELPER_VERSION-1}"
EOF
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n' \
        > "$dir/Info.plist"
    chmod +x "$dir/bin/codesign" "$dir/TBDServer"
}

# Run install_launch_helper against the fixture in <dir>, with the stub
# codesign first on PATH and lsregister logging to <dir>/log, and print its
# output, then "rc=<status>". Any VAR=value arguments are set for the run.
#
#   run_install <dir> [VAR=value ...]
run_install() {
    local dir="$1"
    shift
    (
        for assignment in "$@"; do
            export "${assignment?}"
        done
        export PATH="$dir/bin:$PATH" FAKE_LSREGISTER_LOG="$dir/log"
        install_launch_helper "$dir/acme home" "$dir/TBDServer" "$dir/Info.plist" 2>&1
        printf 'rc=%s\n' "$?"
    )
}

test_an_install_runs_only_when_the_version_is_missing() {
    local dir out app log
    dir="$TEST_TMP/install-once"
    mkinstallfixture "$dir"
    app="$dir/acme home/helper/1/TBD Server.app"
    out="$(run_install "$dir")"
    log="$(cat "$dir/log" 2>/dev/null)"
    assert_contains "an install succeeds" "rc=0" "$out"
    assert_eq "and prints one line" "1" "$(grep -vc '^rc=' <<< "$out")"
    assert_ok "the helper's executable is installed" \
        cmp "$dir/TBDServer" "$app/Contents/MacOS/TBDServer"
    assert_ok "and stays executable" test -x "$app/Contents/MacOS/TBDServer"
    assert_ok "beside its Info.plist" cmp "$dir/Info.plist" "$app/Contents/Info.plist"
    assert_contains "the helper is signed ad hoc" "codesign --force --sign - " "$log"
    assert_contains "and its signature verified" "codesign --verify --strict " "$log"
    assert_contains "and it is registered where it was installed" "lsregister -f $app" "$log"
    assert_eq "no .install-* directory is left" "" \
        "$(find "$dir/acme home/helper" -name '.install-*' 2>/dev/null)"

    out="$(run_install "$dir")"
    assert_contains "a second install succeeds" "rc=0" "$out"
    assert_contains "and says the version is already installed" "TBD Server 1 already installed" "$out"
    assert_eq "and signs nothing again" "$(grep -c '^codesign' <<< "$log")" \
        "$(grep -c '^codesign' "$dir/log")"
    assert_contains "but registers it again" "lsregister -f $app" "$(tail -n 1 "$dir/log")"
}

# A registration that failed after the rename leaves the version directory
# behind, and the next run must try again without failing over it.
test_an_installed_version_is_registered_again_and_a_failure_is_not_fatal() {
    local dir out app
    dir="$TEST_TMP/install-reregister"
    mkinstallfixture "$dir"
    app="$dir/acme home/helper/1/TBD Server.app"
    run_install "$dir" > /dev/null
    : > "$dir/log"
    out="$(run_install "$dir")"
    assert_contains "an already-installed version succeeds" "rc=0" "$out"
    assert_contains "and says so" "TBD Server 1 already installed" "$out"
    assert_eq "and registers the bundle once" "lsregister -f $app" "$(cat "$dir/log")"

    printf '#!/bin/sh\nexit 1\n' > "$dir/failing-lsregister"
    chmod +x "$dir/failing-lsregister"
    out="$(run_install "$dir" "TBD_LSREGISTER=$dir/failing-lsregister")"
    assert_contains "a failing registration still succeeds" "rc=0" "$out"
    assert_contains "and still says the version is installed" "TBD Server 1 already installed" "$out"
    assert_eq "and prints no warning" "" "$(grep 'warning:' <<< "$out")"
}

# Two installs of one version at once: the one whose rename comes second finds
# the version directory full, and must neither nest its copy inside nor replace
# the winner's.
test_an_install_that_loses_the_race_leaves_the_winners_copy() {
    local dir out app
    dir="$TEST_TMP/install-race"
    mkinstallfixture "$dir"
    app="$dir/acme home/helper/1/TBD Server.app"
    out="$(run_install "$dir" "STUB_CODESIGN_WINNER=$app")"
    assert_contains "an install that loses the race succeeds" "rc=0" "$out"
    assert_contains "and says the version is already installed" "TBD Server 1 already installed" "$out"
    assert_file "the winner's copy stays" "$app/winner"
    assert_eq "nothing is nested in the winner's version directory" "" \
        "$(find "$dir/acme home/helper/1" -name '.install-*' 2>/dev/null)"
    assert_eq "the temporary directory is gone" "" \
        "$(find "$dir/acme home/helper" -maxdepth 1 -name '.install-*' 2>/dev/null)"
}

test_an_install_with_a_bad_version_fails_and_leaves_nothing() {
    local dir out version
    for version in x ''; do
        dir="$TEST_TMP/install-bad-version-${version:-empty}"
        mkinstallfixture "$dir"
        out="$(run_install "$dir" "STUB_HELPER_VERSION=$version")"
        assert_contains "an install whose version is [$version] fails" "rc=1" "$out"
        assert_contains "with a warning ([$version])" "warning:" "$out"
        assert_eq "and leaves nothing under helper/ ([$version])" "" \
            "$(ls -A "$dir/acme home/helper" 2>/dev/null)"
        assert_eq "and signs nothing ([$version])" "" "$(cat "$dir/log" 2>/dev/null)"
    done
}

test_an_install_whose_signature_fails_leaves_nothing() {
    local dir out
    dir="$TEST_TMP/install-bad-signature"
    mkinstallfixture "$dir"
    out="$(run_install "$dir" STUB_CODESIGN_VERIFY_FAILS=1)"
    assert_contains "an install whose signature does not verify fails" "rc=1" "$out"
    assert_contains "with a warning" "warning:" "$out"
    assert_eq "and leaves nothing under helper/" "" "$(ls -A "$dir/acme home/helper" 2>/dev/null)"
    assert_not_contains "and registers nothing" "lsregister" "$(cat "$dir/log" 2>/dev/null)"
}

test_runtime_products_are_executable_targets() {
    local product
    if [ "${#RUNTIME_PRODUCTS[@]}" -eq 0 ]; then
        fail "RUNTIME_PRODUCTS names at least one product"
        return
    fi
    # A name that is not an executable target fails every restart at the
    # per-product build step, so pin each one to Package.swift.
    for product in "${RUNTIME_PRODUCTS[@]}"; do
        if grep -A1 "\.executableTarget(" "$REPO_ROOT/Package.swift" \
                | grep -q "name: \"$product\""; then
            pass "RUNTIME_PRODUCTS: $product is an executable target"
        else
            fail "RUNTIME_PRODUCTS: $product is not an executable target in Package.swift"
        fi
    done
}

test_helper_refuses_direct_execution() {
    if bash "$HELPER" >/dev/null 2>&1; then
        fail "the helper refuses to be run directly"
    else
        pass "the helper refuses to be run directly"
    fi
}

# seed_tmux_fallback cases. Each builds its own dir (with a space in the
# name, on purpose) holding a fake tmux, and runs the function in a subshell
# on a PATH of that dir plus /usr/bin:/bin, where no real tmux lives.
seed_fixture() {
    local d="$TEST_TMP/seed $1"
    mkdir -p "$d/bin" "$d/home"
    printf '#!/bin/sh\n' > "$d/bin/tmux"; chmod +x "$d/bin/tmux"
    echo "$d"
}

test_seed_writes_when_missing() {
    local d; d="$(seed_fixture missing)"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed writes the shell's tmux when no file exists" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path" 2>/dev/null)"
}

test_seed_creates_missing_tbd_home() {
    local d; d="$(seed_fixture newhome)"; rm -rf "${d:?}/home"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_file "seed creates tbd_home" "$d/home/tmux-executable-path"
}

test_seed_rewrites_a_dead_saved_path() {
    local d; d="$(seed_fixture dead)"
    printf '%s\n' "$d/gone/tmux" > "$d/home/tmux-executable-path"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed replaces a saved path whose target is gone" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
}

test_seed_rewrites_a_non_executable_or_directory_saved_path() {
    local d; d="$(seed_fixture nonexec)"
    printf 'x' > "$d/plain"; printf '%s' "$d/plain" > "$d/home/tmux-executable-path"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed replaces a non-executable saved path" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
    printf '%s' "$d/bin" > "$d/home/tmux-executable-path"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed replaces a directory saved path" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
    printf 'tmux\n' > "$d/home/tmux-executable-path"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed replaces a relative saved path" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
}

test_seed_survives_an_unreadable_saved_file_under_set_e() {
    local d; d="$(seed_fixture unreadable)"
    printf '%s' "$d/gone/tmux" > "$d/home/tmux-executable-path"
    chmod 000 "$d/home/tmux-executable-path"
    local out
    out="$(PATH="$d/bin:/usr/bin:/bin" bash -c \
        'set -e; source "$1"; seed_tmux_fallback "$2"; echo survived' _ "$HELPER" "$d/home" 2>/dev/null)"
    chmod 644 "$d/home/tmux-executable-path"
    assert_eq "seed does not abort a set -e caller on an unreadable file" "survived" "$out"
    assert_eq "seed replaces an unreadable saved file" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
}

test_seed_warns_when_the_file_path_is_a_directory() {
    local d; d="$(seed_fixture dirfile)"
    mkdir -p "$d/home/tmux-executable-path"
    local err rc
    err="$( ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>&1 >/dev/null )"; rc=$?
    assert_eq "seed succeeds when the file path is a directory" "0" "$rc"
    assert_eq "seed leaves a directory at the file path empty" "" \
        "$(ls -A "$d/home/tmux-executable-path")"
    assert_eq "seed warns once when it cannot save" "1" "$(printf '%s\n' "$err" | grep -c .)"
}

test_seed_keeps_a_valid_saved_path() {
    local d; d="$(seed_fixture keep)"
    mkdir -p "$d/other"; printf '#!/bin/sh\n' > "$d/other/tmux"; chmod +x "$d/other/tmux"
    # Surrounding whitespace and a trailing newline, as a hand edit leaves it.
    printf '  %s\n' "$d/other/tmux" > "$d/home/tmux-executable-path"
    local before; before="$(cat "$d/home/tmux-executable-path")"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed never overwrites a valid saved path" \
        "$before" "$(cat "$d/home/tmux-executable-path")"
}

test_seed_warns_and_succeeds_without_tmux() {
    local d; d="$(seed_fixture notmux)"; rm "$d/bin/tmux"
    local err rc
    err="$( ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>&1 >/dev/null )"; rc=$?
    assert_eq "seed succeeds when the shell has no tmux" "0" "$rc"
    assert_no_file "seed writes nothing without tmux" "$d/home/tmux-executable-path"
    assert_eq "seed prints exactly one warning line" "1" "$(printf '%s\n' "$err" | grep -c .)"
}

test_seed_keeps_a_symlinked_tmux_path() {
    local d; d="$(seed_fixture symlink)"
    mkdir -p "$d/cellar"; mv "$d/bin/tmux" "$d/cellar/tmux"; ln -s ../cellar/tmux "$d/bin/tmux"
    ( PATH="$d/bin:/usr/bin:/bin" seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_eq "seed writes the PATH-visible symlink, not its target" \
        "$d/bin/tmux" "$(cat "$d/home/tmux-executable-path")"
}

test_seed_ignores_a_non_absolute_command_v() {
    local d; d="$(seed_fixture alias)"; rm "$d/bin/tmux"
    ( PATH="$d/bin:/usr/bin:/bin"; tmux() { :; }; seed_tmux_fallback "$d/home" ) 2>/dev/null
    assert_no_file "seed ignores a tmux shell function" "$d/home/tmux-executable-path"
}

test_seed_rejects_a_missing_argument() {
    assert_fail "seed requires tbd_home" seed_tmux_fallback
}

test_default_cli_install_path_is_under_home() {
    assert_eq "the CLI installs to ~/.local/bin/tbd, as CLIInstaller's default does" \
        "/x home/.local/bin/tbd" "$(HOME="/x home" default_cli_install_path)"
}

# relink_installed_cli cases. Each builds its own dir (with a space in the
# name, on purpose) holding an executable new CLI at build/TBDCLI and the
# install path's directory, bin/.
relink_fixture() {
    local d="$TEST_TMP/relink $1"
    mkdir -p "$d/build" "$d/bin"
    printf '#!/bin/sh\nexit 0\n' > "$d/build/TBDCLI"
    chmod +x "$d/build/TBDCLI"
    echo "$d"
}

# `ls -di` rather than `stat`, whose BSD and GNU dialects disagree.
file_inode() {
    ls -di "${1-}" 2>/dev/null | awk '{print $1}'
}

# The hidden sibling relink_installed_cli stages through, spelled out rather
# than derived: it must stay the name CLIInstaller.stagingPath uses, which
# CLIInstallerTests pins the same way.
relink_staging() {
    printf '%s\n' "$1/bin/.tbd.tbd-install"
}

assert_no_staging() {
    if [ -e "$(relink_staging "$2")" ] || [ -L "$(relink_staging "$2")" ]; then
        fail "$1: $(relink_staging "$2") was left behind"
    else
        pass "$1"
    fi
}

test_relink_points_an_installed_regular_file_at_the_new_cli() {
    local d out
    d="$(relink_fixture regular)"
    printf 'old\n' > "$d/bin/tbd"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_eq "relink makes an installed regular file the new CLI's inode" \
        "$(file_inode "$d/build/TBDCLI")" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink says what it refreshed" "refreshed $d/bin/tbd" "$out"
    assert_no_staging "relink leaves no staging link after a refresh" "$d"
}

test_relink_leaves_an_already_current_link_alone() {
    local d out before
    d="$(relink_fixture current)"
    ln "$d/build/TBDCLI" "$d/bin/tbd"
    before="$(file_inode "$d/bin/tbd")"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_eq "relink keeps a link that is already the new CLI" "$before" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink says nothing when the link is already current" "" "$out"
    assert_no_staging "relink stages nothing when the link is already current" "$d"
}

test_relink_replaces_a_leftover_staging_link() {
    local d out
    d="$(relink_fixture leftover)"
    printf 'old\n' > "$d/bin/tbd"
    printf 'leftover\n' > "$(relink_staging "$d")"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_eq "relink refreshes past a leftover staging link" \
        "$(file_inode "$d/build/TBDCLI")" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink reports that refresh" "refreshed $d/bin/tbd" "$out"
    assert_no_staging "relink leaves no leftover staging link" "$d"
}

# `ln` given a directory links into it, so a directory at the sibling's name
# must stop the relink with nothing created inside it.
test_relink_refuses_a_directory_at_the_staging_name() {
    local d out before staging
    d="$(relink_fixture stagingdir)"
    printf 'old\n' > "$d/bin/tbd"
    before="$(file_inode "$d/bin/tbd")"
    staging="$(relink_staging "$d")"
    mkdir -p "$staging"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_contains "relink warns about a directory at the staging name" \
        "WARNING: could not refresh $d/bin/tbd, left it as it was: $staging is in the way" "$out"
    assert_eq "relink keeps the installed file past a directory at the staging name" \
        "$before" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink links nothing into a directory at the staging name" "" "$(ls -A "$staging")"
}

# A symlink to a directory is removed, not followed: the relink then succeeds,
# the install is a regular file again, and nothing lands in the directory.
test_relink_removes_a_symlink_at_the_staging_name() {
    local d out
    d="$(relink_fixture stagingsymlink)"
    printf 'old\n' > "$d/bin/tbd"
    mkdir -p "$d/elsewhere"
    ln -s "$d/elsewhere" "$(relink_staging "$d")"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_eq "relink refreshes past a symlink at the staging name" "refreshed $d/bin/tbd" "$out"
    if [ -f "$d/bin/tbd" ] && [ ! -L "$d/bin/tbd" ]; then
        pass "the install stays a regular file"
    else
        fail "the install stays a regular file"
    fi
    assert_eq "the install is the new CLI" "$(file_inode "$d/build/TBDCLI")" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink links nothing into the directory the symlink named" "" "$(ls -A "$d/elsewhere")"
    assert_no_staging "relink leaves no staging link after removing a symlink there" "$d"
}

test_relink_leaves_a_symlink_alone() {
    local d out
    d="$(relink_fixture symlink)"
    printf 'theirs\n' > "$d/theirs"
    ln -s "$d/theirs" "$d/bin/tbd"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    if [ -L "$d/bin/tbd" ]; then
        pass "relink leaves a symlink at the install path a symlink"
    else
        fail "relink leaves a symlink at the install path a symlink"
    fi
    assert_eq "relink leaves the symlink's destination alone" "$d/theirs" "$(readlink "$d/bin/tbd")"
    assert_eq "relink leaves the file the symlink names alone" "theirs" "$(cat "$d/theirs")"
    assert_eq "relink says nothing when it leaves a symlink" "" "$out"
}

test_relink_never_creates_an_install() {
    local d out
    d="$(relink_fixture absent)"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    if [ -e "$d/bin/tbd" ] || [ -L "$d/bin/tbd" ]; then
        fail "relink does not install a CLI the operator never installed"
    else
        pass "relink does not install a CLI the operator never installed"
    fi
    assert_eq "relink says nothing when there is no install" "" "$out"
}

test_relink_skips_a_non_executable_new_cli() {
    local d out before
    d="$(relink_fixture nonexec)"
    chmod 644 "$d/build/TBDCLI"
    printf 'old\n' > "$d/bin/tbd"
    before="$(file_inode "$d/bin/tbd")"
    out="$(relink_installed_cli "$d/bin/tbd" "$d/build/TBDCLI")"
    assert_eq "relink keeps the installed file when the new CLI is not executable" \
        "$before" "$(file_inode "$d/bin/tbd")"
    assert_eq "relink leaves that file's contents alone" "old" "$(cat "$d/bin/tbd")"
    assert_eq "relink says nothing when the new CLI is not executable" "" "$out"
}

# restart.sh runs under set -e, so a failed relink must come back as a warning
# and a zero status, not end the restart, and it must leave the installed file
# exactly as it was. Each case puts one stub first on PATH and runs the relink
# in a set -e shell.
#
#   run_relink_with_stub <dir> <stub name> <stub body>
run_relink_with_stub() {
    local d="$1"
    mkdir -p "$d/stub"
    printf '#!/bin/sh\n%s\n' "$3" > "$d/stub/$2"
    chmod +x "$d/stub/$2"
    PATH="$d/stub:/usr/bin:/bin" bash -c \
        'set -e; source "$1"; relink_installed_cli "$2" "$3"; echo survived' \
        _ "$HELPER" "$d/bin/tbd" "$d/build/TBDCLI" 2>/dev/null
}

# The stub ln does what BSD `ln -f` does when the link itself fails, as across
# volumes: it unlinks its target first, then reports EXDEV. Aimed at the
# install path, as a bare `ln -f` would be, that deletes the operator's tbd.
test_relink_warns_and_keeps_the_file_when_ln_fails() {
    local d out rc before
    d="$(relink_fixture lnfails)"
    printf 'old\n' > "$d/bin/tbd"
    before="$(file_inode "$d/bin/tbd")"
    out="$(run_relink_with_stub "$d" ln \
        'for last; do :; done; rm -f "$last"; echo "ln: $last: Cross-device link" >&2; exit 1')"; rc=$?
    assert_eq "relink returns 0 to a set -e caller when ln fails" "0" "$rc"
    assert_contains "relink warns when ln fails" "WARNING: could not refresh $d/bin/tbd" "$out"
    assert_contains "the warning carries ln's own error" "Cross-device link" "$out"
    assert_eq "the warning is one line" "1" "$(grep -c WARNING <<< "$out")"
    assert_contains "a set -e caller carries on after a failed ln" "survived" "$out"
    assert_eq "a failed ln leaves the installed file's inode" "$before" "$(file_inode "$d/bin/tbd")"
    assert_eq "a failed ln leaves the installed file's contents" "old" "$(cat "$d/bin/tbd" 2>/dev/null)"
    assert_no_staging "a failed ln leaves no staging link" "$d"
}

# The real ln has made the staging link by the time mv fails, so this is the
# case that proves the cleanup.
test_relink_warns_and_keeps_the_file_when_mv_fails() {
    local d out rc before
    d="$(relink_fixture mvfails)"
    printf 'old\n' > "$d/bin/tbd"
    before="$(file_inode "$d/bin/tbd")"
    out="$(run_relink_with_stub "$d" mv \
        'echo "mv: rename failed:" >&2; echo "Permission denied" >&2; exit 1')"; rc=$?
    assert_eq "relink returns 0 to a set -e caller when mv fails" "0" "$rc"
    assert_contains "relink warns when mv fails" "WARNING: could not refresh $d/bin/tbd" "$out"
    assert_contains "the warning carries mv's own error, joined onto one line" \
        "mv: rename failed: Permission denied" "$out"
    assert_contains "a set -e caller carries on after a failed mv" "survived" "$out"
    assert_eq "a failed mv leaves the installed file's inode" "$before" "$(file_inode "$d/bin/tbd")"
    assert_eq "a failed mv leaves the installed file's contents" "old" "$(cat "$d/bin/tbd" 2>/dev/null)"
    assert_no_staging "a failed mv removes the staging link" "$d"
}

# restart.sh cannot be run here (it builds and launches the real app), so this
# reads it. The relink must sit in the branch that starts a daemon from
# $BUILD_DIR, and before that daemon's handover: the app records the install
# when a new daemon first answers it, so a relink after the handover could
# land after that answer and leave the record on the old file. --app skips the
# whole branch, so it never relinks, and --dry-run exits long before it.
# Within the branch it must sit in the then-arm of the default-TBD_HOME guard,
# so a sandboxed instance never re-points the developer's tbd: the guard comes
# first, and no `else` or `fi` falls between the guard and the relink.
# shellcheck disable=SC2016 # literal restart.sh text, not expansions
test_restart_relinks_the_cli_before_starting_a_daemon() {
    local restart="$HERE/restart.sh" branch guard relink handover skip between
    local order="wrong"
    branch="$(grep -nF 'if [ "$app_only" = false ] && [ "$install_to_applications" = true ]; then' "$restart" | head -1 | cut -d: -f1)"
    guard="$(grep -nF 'if is_default_tbd_home "${TBD_HOME:-}" "$HOME"; then' "$restart" | head -1 | cut -d: -f1)"
    relink="$(grep -nF 'relink_installed_cli "$(default_cli_install_path)" "$BUILD_DIR/TBDCLI"' "$restart" | head -1 | cut -d: -f1)"
    handover="$(grep -nF 'restart_daemon_by_handover "${TBD_HOME:-$HOME/tbd}"' "$restart" | head -1 | cut -d: -f1)"
    skip="$(grep -nF 'elif [ "$app_only" = false ] && [ "$install_to_applications" = false ]; then' "$restart" | head -1 | cut -d: -f1)"
    if [[ -n "$branch" && -n "$guard" && -n "$relink" && -n "$handover" && -n "$skip" ]] \
        && (( branch < guard && guard < relink && relink < handover && handover < skip )); then
        between="$(sed -n "$((guard + 1)),$((relink - 1))p" "$restart" | grep -cE '^[[:space:]]*(else|elif|fi)([[:space:]]|;|$)')"
        [ "$between" = 0 ] && order="right"
    fi
    assert_eq "restart.sh relinks the CLI (line ${relink:-?}) inside the default-TBD_HOME guard (${guard:-?}), before the handover (${handover:-?}), in the daemon branch (${branch:-?} to ${skip:-?})" \
        "right" "$order"
    # A second call elsewhere would relink on --app, or for a sandbox, too.
    assert_eq "restart.sh calls relink_installed_cli once" \
        "1" "$(grep -cF 'relink_installed_cli "' "$restart")"
}

test_is_default_tbd_home_wants_the_default_or_nothing() {
    assert_ok "an unset TBD_HOME is the default home" is_default_tbd_home "" "/x home"
    assert_ok "HOME/tbd is the default home" is_default_tbd_home "/x home/tbd" "/x home"
    assert_ok "HOME/tbd/ is the default home, even before it exists" is_default_tbd_home "/x home/tbd/" "/x home"
    assert_fail "another TBD_HOME is a sandbox" is_default_tbd_home "/tmp/sandbox/tbd" "/x home"
    assert_fail "a TBD_HOME under the default is a sandbox" is_default_tbd_home "/x home/tbd/sub" "/x home"
}

# The same directory under another name, against a scratch HOME whose tbd
# exists: a symlink to it, or the path with a trailing slash, is the default.
test_is_default_tbd_home_follows_the_directory() {
    local home="$TEST_TMP/default home"
    mkdir -p "$home/tbd" "$TEST_TMP/sandbox home/tbd"
    ln -s "$home/tbd" "$TEST_TMP/link to tbd"
    assert_ok "a symlink to HOME/tbd is the default home" \
        is_default_tbd_home "$TEST_TMP/link to tbd" "$home"
    assert_ok "HOME/tbd/ is the default home" is_default_tbd_home "$home/tbd/" "$home"
    assert_ok "a symlink with a trailing slash is the default home" \
        is_default_tbd_home "$TEST_TMP/link to tbd/" "$home"
    assert_fail "another existing tbd is a sandbox" \
        is_default_tbd_home "$TEST_TMP/sandbox home/tbd" "$home"
}

test_build_identity_describes_the_tree
test_build_identity_records_the_configuration
test_build_identity_marks_a_dirty_tree
test_build_identity_ignores_dirt_outside_the_build
test_build_identity_records_a_detached_head
test_build_identity_refuses_a_non_repo
test_build_identity_defers_when_the_build_dir_is_absent
test_build_identity_rejects_missing_arguments
test_build_identity_records_the_schema_epoch
test_build_identity_fails_without_a_schema_epoch
test_build_identity_fails_on_an_unreadable_schema_epoch
test_json_escape_string
test_assemble_bundle_produces_a_launchable_bundle
test_assemble_bundle_rejects_an_empty_path
test_assemble_bundle_drops_a_stale_sidecar
test_assemble_bundle_stages_every_dependency_resource_bundle
test_assemble_bundle_skips_test_fixture_bundles
test_assemble_bundle_clears_a_dropped_resource_bundle
test_sign_uses_an_existing_identity
test_sign_provisions_a_missing_identity
test_sign_exports_legacy_pkcs12_when_openssl_takes_it
test_sign_under_ci_never_provisions
test_sign_falls_back_when_openssl_fails
test_sign_falls_back_when_the_import_fails
test_sign_survives_a_failed_provisioning_in_strict_mode
test_sign_recreates_a_keychain_without_an_identity
test_sign_leaves_a_foreign_keychain_alone
test_sign_respects_a_live_lock_and_breaks_a_dead_one
test_sign_breaks_a_lock_by_age_alone
test_sign_rechecks_for_the_identity_after_waiting
test_sign_rejects_a_missing_bundle_argument
test_install_replaces_the_previous_bundle
test_install_rejects_missing_arguments
test_install_ignores_a_gnu_cp_first_on_path
test_install_siblings_sit_beside_the_installed_bundle
test_install_keeps_a_whole_bundle_installed_while_it_copies
test_install_whose_copy_fails_leaves_the_installed_bundle
test_install_whose_registration_fails_still_installs
test_a_failed_touch_is_not_a_failed_registration
test_install_ignores_an_inherited_copy_command
test_install_clears_what_an_interrupted_install_left
test_install_renames_a_sibling_away_before_deleting_it
test_install_whose_swap_fails_says_what_is_installed
test_put_back_refuses_an_outgoing_tree_that_is_not_whole
test_exec_pattern_escaping
test_stop_and_launch_use_the_anchored_pattern
test_stop_waits_for_the_app_and_escalates
test_a_zero_second_wait_still_checks
test_stop_does_not_read_a_failure_as_no_app
test_describe_app_stop_names_every_outcome
test_number_checks_refuse_what_arithmetic_and_sleep_misread
test_daemon_process_is_running_wants_a_live_daemon
test_a_zombie_daemon_is_not_running
test_stop_daemon_waits_and_escalates
test_run_with_time_limit_cuts_off_a_hung_command
test_handover_from_pid_reads_the_pid_file_under_tbd_home
test_wait_for_predecessor_exit_says_how_it_ended
test_wait_until_daemon_ready_says_how_it_ended
test_wait_for_daemon_handover_runs_the_phases_in_order
test_describe_daemon_handover_decides_each_outcome
test_restart_daemon_by_handover_takes_every_branch
test_a_direct_launch_keeps_the_unchanged_line
test_the_probe_runs_fenced
test_a_probe_that_prints_two_lines_reads_as_direct
test_a_direct_launch_drops_inherited_launch_labels
test_a_helper_launch_waits_on_the_pid_the_helper_prints
test_a_failed_helper_launch_falls_back_with_its_reason
test_helper_launched_successor_names_only_the_daemon_an_uncertain_launch_left
test_a_daemon_the_helper_started_after_all_takes_over_the_handover
test_a_daemon_the_helper_started_after_all_is_stopped_when_it_fails
test_a_failing_launch_mode_launches_directly
test_an_install_runs_only_when_the_version_is_missing
test_an_install_that_loses_the_race_leaves_the_winners_copy
test_an_install_with_a_bad_version_fails_and_leaves_nothing
test_an_installed_version_is_registered_again_and_a_failure_is_not_fatal
test_an_install_whose_signature_fails_leaves_nothing
test_runtime_products_are_executable_targets
test_helper_refuses_direct_execution
test_seed_writes_when_missing
test_seed_creates_missing_tbd_home
test_seed_rewrites_a_dead_saved_path
test_seed_rewrites_a_non_executable_or_directory_saved_path
test_seed_keeps_a_valid_saved_path
test_seed_warns_when_the_file_path_is_a_directory
test_seed_survives_an_unreadable_saved_file_under_set_e
test_seed_warns_and_succeeds_without_tmux
test_seed_keeps_a_symlinked_tmux_path
test_seed_ignores_a_non_absolute_command_v
test_seed_rejects_a_missing_argument
test_default_cli_install_path_is_under_home
test_relink_points_an_installed_regular_file_at_the_new_cli
test_relink_leaves_an_already_current_link_alone
test_relink_replaces_a_leftover_staging_link
test_relink_refuses_a_directory_at_the_staging_name
test_relink_removes_a_symlink_at_the_staging_name
test_relink_leaves_a_symlink_alone
test_relink_never_creates_an_install
test_relink_skips_a_non_executable_new_cli
test_relink_warns_and_keeps_the_file_when_ln_fails
test_relink_warns_and_keeps_the_file_when_mv_fails
test_restart_relinks_the_cli_before_starting_a_daemon
test_is_default_tbd_home_wants_the_default_or_nothing
test_is_default_tbd_home_follows_the_directory

# A TRAP BELONGS TO THE SHELL THAT INSTALLED IT. A child that bash forks for a
# background job keeps a copy of this harness's EXIT trap until it execs, so a
# signal that lands first runs the trap in the CHILD, which would delete the
# directory under the running suite. No case can win that race on demand, so
# this one runs the trap's own text in a subshell, which is a forked child just
# as `cmd &` is until its exec, aimed at a decoy so the real directory is safe.
# It runs on every bash. On bash 3.2 a check built on `${BASHPID:-$$}` would
# fail the forked-child assertion below, which keeps that form from coming back.
dir_state() { if [ -d "$1" ]; then echo present; else echo gone; fi; }

# Run trap text $1 in this shell with TEST_TMP aimed at directory $2.
run_trap_aimed_at() {
    local TEST_TMP="$2"
    eval "$1"
}

test_only_the_harness_shell_deletes_the_scratch_dir() {
    local spec body unguarded decoy
    spec="$(trap -p EXIT)"
    eval "set -- $spec"
    body="${3:-}"
    # shellcheck disable=SC2016 # the trap's text, not its expansion
    case "$body" in *'rm -rf "$TEST_TMP"'*) pass "the EXIT trap removes the scratch dir" ;; *) fail "the EXIT trap removes the scratch dir: [$body]" ;; esac

    # A check that never deletes anything would pass the child case, so the
    # owner has to get through first.
    decoy="$(mktemp -d "$TEST_TMP/trap-owner.XXXXXX")"
    run_trap_aimed_at "$body" "$decoy"
    assert_eq "the harness shell itself deletes it" "gone" "$(dir_state "$decoy")"

    decoy="$(mktemp -d "$TEST_TMP/trap-owner.XXXXXX")"
    ( run_trap_aimed_at "$body" "$decoy" )
    assert_eq "a forked child running the trap leaves the directory alone" "present" "$(dir_state "$decoy")"

    # MUTATION: the trap as it was before the check, run by the same child.
    unguarded="${body#*&& }"
    # shellcheck disable=SC2016 # the trap's text, not its expansion
    assert_eq "the mutant really is the bare rm" 'rm -rf "$TEST_TMP"' "$unguarded"
    ( run_trap_aimed_at "$unguarded" "$decoy" )
    assert_eq "mutation: without the check, a forked child deletes the directory" "gone" "$(dir_state "$decoy")"
    rm -rf "$decoy"
}

test_only_the_harness_shell_deletes_the_scratch_dir

if [ "$FAIL" -ne 0 ]; then
    echo "SOME RESTART BUNDLE TESTS FAILED"
    exit 1
fi

echo "ALL RESTART BUNDLE TESTS PASSED"
