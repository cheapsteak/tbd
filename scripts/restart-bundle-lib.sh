#!/usr/bin/env bash
# Bundle-assembly helpers shared by scripts/restart.sh and scripts/update.sh.
#
# Safe to source: this file defines functions and does not act on its own. Two
# scripts install TBD now — restart.sh from the operator's worktree, update.sh
# from the update clone under ~/tbd/updates/src — and they must produce a byte
# -identical bundle, so the assembly lives here once rather than twice.
#
# Every function takes the paths it acts on as explicit parameters. Nothing
# reads a global from the calling script, so scripts/restart-bundle-lib.test.sh
# can drive each one against a temp directory.

TBD_BUNDLE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The plist writer lives next door. restart.sh sources it first for its PATH
# precondition check; update.sh does not, so pull it in when it is missing.
if ! declare -F write_restart_environment_plist >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    source "$TBD_BUNDLE_LIB_DIR/restart-environment-lib.sh"
fi

# The paths whose contents decide what a build produces. Same set the WIP guard
# calls install-affecting, and the set whose dirtiness the build identity
# records: a change under any of them means the sidecar's commit no longer
# describes the binary beside it.
# The LaunchServices registration tool. A variable because it is an absolute
# path: a test cannot shadow it by putting a stub first on PATH the way it can
# with codesign or open, and a harness that ran the real one would register its
# fixture bundles with the developer's LaunchServices database.
TBD_LSREGISTER="${TBD_LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister}"

BUILD_IDENTITY_PATHSPECS=(
    Sources
    Resources
    Package.swift
    Package.resolved
)

# Every product a running installation needs. scripts/restart.sh and
# scripts/update.sh both build exactly this list, so a product added here
# reaches both paths. TBDCLI, TBDHolder and TBDPeerHelper are each found by a
# SIBLING lookup beside the daemon binary, and a sibling that was never built
# fails in the field rather than in the build:
#
#   TBDDaemon      launched in place from .build/<config>.
#   TBDApp         hard-linked into the .app bundle by assemble_app_bundle.
#   TBDCLI         `tbd`. Every replacement agent process is handed the
#                  daemon's sibling copy as TBD_CLI_PATH and its hooks run that
#                  one, swallowing the error when it is missing
#                  (AgentProcessEnvironment, ClaudeHookOverlay,
#                  CodexHomeManager). restart.sh and update.sh both
#                  re-link an existing ~/.local/bin/tbd hard link to it
#                  (relink_installed_cli).
#   TBDHolder      the pty holder the daemon spawns for a holder-backed session
#                  (HolderSpawner.locateSiblingExecutable). Missing, the daemon
#                  reports ptyHolderSupported=false, Settings says why, and
#                  every new session is refused with an error that names the
#                  missing helper.
#   TBDPeerHelper  the shadow-peer helper for remote peer messaging
#                  (ShadowPeerHelperProcessSpawner). Missing, a remote lane
#                  fails to arm with executableMissing.
#   TBDServer      the helper app's executable (TBD Server.app), which launches
#                  the daemon outside the app's coalition when
#                  daemon_launch_helper_enabled is on. Missing, the install
#                  step has nothing to bundle and the daemon launches directly.
#
# Every product here is all-or-nothing: a helper that fails to compile stops
# the restart or update the same way a daemon that fails to compile does. That
# is deliberate. Each helper degrades gracefully at runtime when it is ABSENT,
# and that graceful path is exactly how a never-built helper went unnoticed;
# building it as a warning would put the same silent degradation one scroll
# above the "Daemon ready" line. The holder, peer helper and server depend on
# TBDKernel and nothing else, and the CLI on TBDShared, TBDKernel and packages
# the daemon also links, so a helper that
# fails while the daemon builds is a broken tree, and a broken tree is what a
# restart should refuse.
#
# scripts/restart-bundle-lib.test.sh checks that each name is an executable
# target in Package.swift, so a rename or typo fails there and not on the next
# restart.
# shellcheck disable=SC2034 # consumed by the two scripts that source this file
RUNTIME_PRODUCTS=(TBDDaemon TBDApp TBDCLI TBDHolder TBDPeerHelper TBDServer)

# MARK: - Build identity

# Escape a value for embedding in a JSON string literal. Backslashes first,
# then quotes — the other order would double-escape the backslash it just
# inserted. Paths and branch names cannot contain a raw newline in git, so
# control-character escaping is not needed here.
json_escape_string() {
    printf '%s' "${1-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# The source file whose SchemaEpoch.current a build records, relative to the
# repo root.
SCHEMA_EPOCH_SOURCE="Sources/TBDShared/SchemaEpoch.swift"

# Print the schema epoch the tree at <repo_root> carries: the integer in the
# one `public static let current = <N>` line of SchemaEpoch.swift.
#
#   read_schema_epoch <repo_root>
#
# Strict on purpose. The daemon drops a retired column only once the bundle
# kept for rollback records an epoch at or past the column's, so a bundle
# stamped without one holds every drop until the next update replaces it.
# Fails, naming the file, when the file is missing or the line is not exactly
# one plain decimal declaration.
read_schema_epoch() {
    local repo_root="${1-}"
    local file="$repo_root/$SCHEMA_EPOCH_SOURCE"
    local values count

    if [ ! -f "$file" ]; then
        echo "error: $file is missing — cannot record the schema epoch in the build identity" >&2
        return 1
    fi
    values="$(sed -n -E 's/^[[:space:]]*public static let current = (0|[1-9][0-9]*)[[:space:]]*$/\1/p' "$file")"
    count="$(printf '%s' "$values" | grep -c '^' || true)"
    if [ "$count" != 1 ]; then
        echo "error: $file has no single 'public static let current = <integer>' line — cannot record the schema epoch in the build identity" >&2
        return 1
    fi
    printf '%s\n' "$values"
}

# Write TBDBuildIdentity.json into a build directory, describing the tree
# <repo_root> is at when this is called, and, when given, the build
# configuration (release or debug) as `configuration`: two configurations of
# one tree are two builds, and nothing else in the identity tells them apart.
#
#   write_build_identity <repo_root> <build_dir> [<configuration>]
#
# scripts/restart.sh calls this BEFORE the compiler runs, so a binary and the
# sidecar beside it always name the same commit. A failed build leaves the
# same mismatch there too — a sidecar naming a commit that was never built,
# next to whatever binaries were already in place — but it is narrower and
# self-healing: it is one developer's own worktree, and the next restart
# (successful or not) stamps that worktree's actual HEAD fresh. scripts/
# update.sh calls this only AFTER a successful build instead, because its
# build directory lives in one long-lived clone every update reuses: the same
# mismatch there would misdescribe that clone indefinitely, with no later
# write to correct it until the clone's next successful build.
#
# The sidecar also records the tree's schema epoch (read_schema_epoch above),
# which the daemon compares against each retired column before dropping it.
#
# Returns non-zero without writing anything in three cases. When <repo_root> is
# not a git checkout, a build that cannot be described gets no sidecar rather
# than a wrong one, and the loader falls back as the design says. When the
# tree's schema epoch cannot be read, the error names the file: a bundle
# without an epoch holds every column drop, so a missing one has to be loud
# rather than silently stamped. When <build_dir> does not exist yet — a tree
# that has never been built — the stamp is DEFERRED rather than forced:
# SwiftPM creates `.build/<config>` as a symlink to `.build/<triple>/<config>`
# and skips that step when a real directory already occupies the path, so
# creating one here would send the binaries somewhere the installer never
# looks. Callers stamp again after the build for that case.
write_build_identity() {
    local repo_root="${1-}"
    local build_dir="${2-}"
    local configuration="${3-}" configuration_line=""
    local commit short_commit branch dirty_output dirty built_at sidecar schema_epoch

    if [ -z "$repo_root" ] || [ -z "$build_dir" ]; then
        echo "error: write_build_identity needs a repo root and a build dir" >&2
        return 1
    fi

    if ! commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" || [ -z "$commit" ]; then
        echo "warning: $repo_root has no git HEAD — skipping build identity" >&2
        return 1
    fi
    if ! schema_epoch="$(read_schema_epoch "$repo_root")"; then
        echo "error: no build identity stamped for $repo_root" >&2
        return 1
    fi
    short_commit="$(git -C "$repo_root" rev-parse --short HEAD 2>/dev/null || printf '%s' "${commit:0:7}")"
    branch="$(git -C "$repo_root" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)"

    # A detached checkout — every update clone — reports the literal "HEAD".
    # That is the value the design names, so it is recorded as-is.
    dirty_output="$(git -C "$repo_root" status --porcelain -- "${BUILD_IDENTITY_PATHSPECS[@]}" 2>/dev/null)"
    if [ -n "$dirty_output" ]; then
        dirty=true
    else
        dirty=false
    fi

    if [ ! -d "$build_dir" ]; then
        echo "warning: $build_dir does not exist yet — deferring the build identity stamp" >&2
        return 1
    fi

    built_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ -z "$configuration" ] ||
        configuration_line="  \"configuration\": \"$(json_escape_string "$configuration")\","

    sidecar="$build_dir/TBDBuildIdentity.json"
    cat > "$sidecar" << EOF
{
  "commit": "$(json_escape_string "$commit")",
  "shortCommit": "$(json_escape_string "$short_commit")",
  "branch": "$(json_escape_string "$branch")",
  "builtAt": "$(json_escape_string "$built_at")",
  "sourceWorktree": "$(json_escape_string "$repo_root")",
  "dirty": $dirty,
$configuration_line
  "schemaEpoch": $schema_epoch
}
EOF
}

# MARK: - Bundle assembly

# The bundle a build directory carries. One place decides the name so callers
# never compose it themselves.
bundle_dir_for_build() {
    printf '%s\n' "${1-}/TBD.app"
}

# Assemble .build/<config>/TBD.app from a finished build.
#
#   assemble_app_bundle <repo_root> <build_dir> <launch_path>
#
# macOS resolves tbd:// URLs via LaunchServices, which requires a
# CFBundleURLTypes entry in an Info.plist inside a .app bundle. The bundle's
# binary is a HARD LINK to the swift-build output: open(1) resolves symlinks
# before exec, which would leave the process appearing to run from
# .build/.../TBDApp with no surrounding .app, so every API that reads
# CFBundleIdentifier (UNUserNotificationCenter for banners, and the rest)
# silently fails. A hard link shares the inode — zero extra disk, and the
# governed Swift build updates it directly — while keeping the
# kernel-reported exec path inside the bundle.
assemble_app_bundle() {
    local repo_root="${1-}"
    local build_dir="${2-}"
    local launch_path="${3-}"
    local bundle_dir bundle_macos bundle_plist source_plist
    local app_exec_path bundle_resources source_icon bundle_icon
    local source_resource_bundle bundle_resource_bundle resource_bundle_name sidecar

    if [ -z "$repo_root" ] || [ -z "$build_dir" ]; then
        echo "error: assemble_app_bundle needs a repo root and a build dir" >&2
        return 1
    fi
    require_restart_path "$launch_path" || return 1

    bundle_dir="$(bundle_dir_for_build "$build_dir")"
    bundle_macos="$bundle_dir/Contents/MacOS"
    bundle_plist="$bundle_dir/Contents/Info.plist"
    source_plist="$repo_root/Resources/TBDApp.Info.plist"

    mkdir -p "$bundle_macos" || return 1

    # Recreate the generated plist from the machine-independent source every
    # run, then embed and verify the installation's exact PATH before signing.
    write_restart_environment_plist "$source_plist" "$bundle_plist" "$launch_path" || return 1

    # Resolve the absolute real path of the swift-build output first, so `ln`
    # below gets an absolute path (sidesteps cwd-relative resolution) and the
    # caller has a stable pgrep/pkill match target.
    app_exec_path="$(/usr/bin/readlink -f "$build_dir/TBDApp")" || return 1
    # `ln -f` replaces any existing entry (including a stale symlink from an
    # older restart.sh) idempotently.
    ln -f "$app_exec_path" "$bundle_macos/TBDApp" || return 1

    # macOS reads the bundled icon for Notification Center banners, System
    # Settings → Notifications, and Finder — none of those look at
    # NSApp.applicationIconImage, which still drives the per-worktree Dock icon
    # at runtime. Bake a new one with `swift run IconBaker
    # Resources/AppIcon.icns` after changing Sources/TBDAppIcon/AppIcon.swift.
    bundle_resources="$bundle_dir/Contents/Resources"
    source_icon="$repo_root/Resources/AppIcon.icns"
    bundle_icon="$bundle_resources/AppIcon.icns"
    mkdir -p "$bundle_resources" || return 1
    if [ -f "$source_icon" ] && { [ ! -f "$bundle_icon" ] || [ "$source_icon" -nt "$bundle_icon" ]; }; then
        cp "$source_icon" "$bundle_icon" || return 1
    fi

    # Every SwiftPM resource bundle next to the built products goes into the
    # .app. SPM produces them in .build/arm64-apple-macosx/<config>; $build_dir
    # is a symlink to that directory, so reach them through it rather than
    # composing a path with ../arm64-apple-macosx/<config>.
    #
    # TBD_TBDApp.bundle carries the sidebar's icons and the Markdown stylesheet
    # and its guide. The app reads it through AppResources, which searches
    # Contents/Resources and answers nil for a missing file, so without it the
    # app launches with those features missing and nothing on screen saying
    # why. The dependencies' bundles fail just as quietly, for a subtler
    # reason: a SwiftPM library's `Bundle.module` accessor falls back to the
    # absolute `.build/.../<Pkg>_<Target>.bundle` path baked in at compile time, which
    # happens to resolve on the machine that built the binary — so a missing
    # bundle looks fine here and breaks anywhere else. Code that probes for its
    # bundle by name instead (TBD's Highlightr fork does, deliberately,
    # because the generated accessor `fatalError`s) looks only at `Bundle.main`
    # — its `resourceURL` and its `bundleURL` — and finds nothing when the
    # bundle is staged nowhere. The app binary is hard-linked INTO the bundle,
    # so `Bundle.main` is TBD.app, and without `Highlightr_Highlightr.bundle`,
    # which carries `highlight.min.js`, there, `Highlightr()` returns nil and
    # every code block and diff shows without syntax colours, with nothing on
    # screen saying why.
    #
    # Copying all of them is both shorter than naming two and the right
    # invariant: an .app must carry every resource bundle its executable may
    # look up at runtime. They are small, and a stale one is worse than a
    # redundant one, so the staged set is cleared first and rebuilt from what
    # the build actually produced — otherwise a dependency that is dropped or
    # renamed leaves its bundle in the .app forever, and the next person
    # debugging a resource lookup finds two plausible candidates.
    rm -rf "$bundle_resources"/*.bundle
    for source_resource_bundle in "$build_dir"/*.bundle; do
        [ -d "$source_resource_bundle" ] || continue
        resource_bundle_name="$(basename "$source_resource_bundle")"
        # Test-target resource bundles are fixtures, not app resources. They can
        # be large and they ship nothing the app reads, so keep them out.
        case "$resource_bundle_name" in
            *Tests.bundle) continue ;;
        esac
        bundle_resource_bundle="$bundle_resources/$resource_bundle_name"
        rm -rf "$bundle_resource_bundle"
        cp -R "$source_resource_bundle" "$bundle_resource_bundle" || return 1
    done
    # The app's own bundle keeps a check: its absence costs features without
    # failing anything, so this warning is the one place that names it.
    if [ ! -d "$bundle_resources/TBD_TBDApp.bundle" ]; then
        echo "warning: TBD_TBDApp.bundle not found at $build_dir/TBD_TBDApp.bundle" >&2
    fi

    # Stash the source worktree path inside the bundle so the running app can
    # show it in the status bar — it can no longer infer this from its own exec
    # path now that it runs from /Applications instead of .build/.
    printf '%s' "$repo_root" > "$bundle_dir/Contents/SourceWorktreePath.txt" || return 1

    # Carry the build identity into the bundle, next to SourceWorktreePath.txt.
    # The app resolves its own identity from Contents/, where the daemon
    # resolves it from the directory beside its executable.
    sidecar="$build_dir/TBDBuildIdentity.json"
    if [ -f "$sidecar" ]; then
        cp "$sidecar" "$bundle_dir/Contents/TBDBuildIdentity.json" || return 1
    else
        rm -f "$bundle_dir/Contents/TBDBuildIdentity.json"
    fi
}

# MARK: - Signing and installation

# The stable signing identity: its name, the dedicated keychain that holds it,
# and that keychain's password. The password is fixed and public on purpose:
# codesign has to unlock the keychain without a prompt, and the key it guards
# signs nothing that leaves this machine. The keychain path is a seam, so a
# harness keeps provisioning out of the developer's ~/Library/Keychains.
TBD_SIGNING_IDENTITY="TBD Dev Signing"
TBD_SIGNING_KEYCHAIN="${TBD_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/tbd-signing.keychain-db}"
TBD_SIGNING_KEYCHAIN_PASSWORD="tbd-signing"

# The openssl that makes the identity's key and certificate. An absolute path,
# like TBD_LSREGISTER, so a Homebrew or nix OpenSSL 3 first on PATH is never
# the one used, and a variable so a harness can point it at a stub instead of
# generating real keys.
TBD_OPENSSL="${TBD_OPENSSL:-/usr/bin/openssl}"

# How many seconds a run waits for another run that is creating the identity
# before it signs ad-hoc instead. A seam so a harness never waits.
TBD_SIGNING_LOCK_WAIT_SECONDS="${TBD_SIGNING_LOCK_WAIT_SECONDS:-30}"

# How many seconds old a provisioning lock has to be before it is broken
# whatever its pid file says. Creating the identity takes a few seconds, so a
# lock ten minutes old was left behind: by a run killed before it wrote its
# pid, or one whose pid the system has since handed to a live process. A seam
# so a harness can break a fresh lock.
TBD_SIGNING_LOCK_STALE_SECONDS="${TBD_SIGNING_LOCK_STALE_SECONDS:-600}"

# Sign a bundle in place.
#
#   sign_app_bundle <bundle_dir>
#
# Re-signing with --force --deep makes the codesign identifier match
# CFBundleIdentifier; SPM's default ad-hoc signature uses TBDApp-<hash>, which
# macOS uses for permission tracking and rejects.
#
# The signature comes from a stable self-signed identity, so privacy (TCC)
# grants and denials persist across rebuilds. An ad-hoc signature gives TCC
# only a bare cdhash with no stable anchor, so every rebuild — and even
# repeated accesses within one build, when access is attributed via a spawned
# child like a `claude` session — fails the stored code-requirement check:
# macOS re-prompts, or denies outright while System Settings still shows the
# grant switched on. The first install on a machine creates the "TBD Dev
# Signing" identity in a dedicated tbd-signing keychain
# (provision_signing_identity; docs/tcc-signing.md), and every install after
# signs with it. Under CI, when creating the identity fails, or while another
# run holds the provisioning lock past the wait, the bundle is signed ad-hoc
# instead: a missing identity never stops an install.
sign_app_bundle() {
    local bundle_dir="${1-}"
    local sign_keychain="$TBD_SIGNING_KEYCHAIN"

    if [ -z "$bundle_dir" ]; then
        echo "error: sign_app_bundle needs a bundle dir" >&2
        return 1
    fi

    if signing_identity_present "$sign_keychain" ||
        provision_signing_identity "$sign_keychain"; then
        security unlock-keychain -p "$TBD_SIGNING_KEYCHAIN_PASSWORD" "$sign_keychain" 2>/dev/null || true
        codesign --force --deep --identifier com.github.cheapsteak.tbd \
            --sign "$TBD_SIGNING_IDENTITY" --keychain "$sign_keychain" "$bundle_dir" >/dev/null
    else
        codesign --force --deep --sign - "$bundle_dir" >/dev/null
    fi
}

# True when <keychain> holds the signing identity. find-identity lists it with
# CSSMERR_TP_NOT_TRUSTED beside it, as it does any self-signed identity: nothing
# outside this machine trusts the certificate, and codesign signs with it all
# the same. The output is read from a variable rather than piped into grep, so
# that under a caller's pipefail an early-exiting grep cannot turn a match into
# a SIGPIPE failure.
#
#   signing_identity_present <keychain>
signing_identity_present() {
    local keychain="${1-}" identities=""

    if [ -z "$keychain" ] || [ ! -f "$keychain" ]; then
        return 1
    fi
    identities="$(security find-identity -p codesigning "$keychain" 2>/dev/null)" || true
    grep -qF -- "$TBD_SIGNING_IDENTITY" <<< "$identities"
}

# Run one provisioning step with its output discarded. When it fails, say
# which step it was, and fail.
_signing_step() {
    if "$@" >/dev/null 2>&1; then
        return 0
    fi
    echo "warning: could not create the TBD signing identity: '${1##*/} ${2-}' failed; signing this build ad-hoc" >&2
    return 1
}

# Create the signing identity in <keychain> when it is missing.
#
#   provision_signing_identity <keychain>
#
# Succeeds when the identity is in <keychain> at the end, whether this run made
# it or a concurrent run did, and fails otherwise, leaving no keychain of its
# own behind. Under CI it does nothing and fails: a runner is thrown away after
# every job, and an identity made there would go with it.
#
# No step prompts. openssl makes a self-signed code-signing certificate and
# its key, a PKCS#12 file carries both into a new keychain with the fixed
# password, only codesign may use the key (-T), and the partition list lets
# codesign use it without asking. The keychain is never added to the search
# list; codesign is told where it is with --keychain.
#
# The key, the certificate and the PKCS#12 file live in a scratch directory
# from mktemp. On every exit, an interrupt included, a trap deletes a keychain
# this run left half made, removes that directory, and releases the lock last.
# The body is a subshell so that these traps leave the traps of the script that
# sourced this file in place.
provision_signing_identity() (
    set +e
    umask 077
    keychain="${1-}"
    lock="$keychain.lock"
    p12_password="tbd-signing"
    wait_seconds="$TBD_SIGNING_LOCK_WAIT_SECONDS"
    stale_seconds="$TBD_SIGNING_LOCK_STALE_SECONDS"
    work=""
    locked=false
    created=false
    provisioned=false

    [ -n "$keychain" ] || exit 1
    [ -z "${CI:-}" ] || exit 1
    _is_whole_number "$wait_seconds" || wait_seconds=30
    _is_whole_number "$stale_seconds" || stale_seconds=600

    trap '
        if [ "$created" = true ] && [ "$provisioned" != true ]; then
            security delete-keychain "$keychain" >/dev/null 2>&1 || rm -f "$keychain"
        fi
        [ -z "$work" ] || rm -rf "$work"
        [ "$locked" != true ] || rm -rf "$lock"
    ' EXIT
    trap 'exit 1' HUP INT TERM

    mkdir -p "$(dirname "$keychain")" 2>/dev/null || exit 1

    # Two runs that each imported an identity would leave two of one name in
    # the keychain, and codesign refuses an ambiguous name on every run after.
    # So creating one holds a lock: a directory beside the keychain naming the
    # pid of the script that holds it. A lock whose pid file is not written yet
    # is taken to be held. It is broken once that process is gone, and also,
    # whatever its pid file says, once it is older than stale_seconds, so that
    # neither a missing pid nor a reused one can hold it for good. Its age is
    # the directory's mtime, which writing the pid file sets; /usr/bin/stat by
    # absolute path, since a GNU stat first on PATH reads -f as "file system".
    waited=0
    until mkdir "$lock" 2>/dev/null; do
        [ -d "$lock" ] || exit 1
        owner="$(head -1 "$lock/pid" 2>/dev/null | tr -dc '0-9')"
        lock_mtime="$(/usr/bin/stat -f %m "$lock" 2>/dev/null)"
        now="$(date +%s)"
        if [ -n "$owner" ] && ! process_is_running "$owner"; then
            rm -rf "$lock" || exit 1
            continue
        fi
        if _is_whole_number "$lock_mtime" && _is_whole_number "$now" &&
            [ $((now - lock_mtime)) -ge "$stale_seconds" ]; then
            rm -rf "$lock" || exit 1
            continue
        fi
        if [ "$waited" -ge "$wait_seconds" ]; then
            echo "warning: another run is creating the TBD signing identity (lock: $lock); signing this build ad-hoc" >&2
            exit 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    locked=true
    printf '%s\n' "$$" > "$lock/pid"

    # Another run may have made the identity while this one waited. A keychain
    # with no identity in it is what a run stopped partway leaves, and is made
    # again. One that TBD's password does not open was made some other way,
    # and is left alone.
    if [ -f "$keychain" ]; then
        if ! security unlock-keychain -p "$TBD_SIGNING_KEYCHAIN_PASSWORD" "$keychain" >/dev/null 2>&1; then
            echo "warning: $keychain does not open with TBD's password, so TBD leaves it alone and signs this build ad-hoc; delete it with 'security delete-keychain $keychain' to have TBD make a new one" >&2
            exit 1
        fi
        signing_identity_present "$keychain" && exit 0
        security delete-keychain "$keychain" >/dev/null 2>&1 || rm -f "$keychain"
        [ ! -e "$keychain" ] || exit 1
    fi

    work="$(mktemp -d "${TMPDIR:-/tmp}/tbd-signing.XXXXXX")" || exit 1
    printf '%s\n' \
        '[ req ]' \
        'distinguished_name = dn' \
        'x509_extensions = v3' \
        'prompt = no' \
        '[ dn ]' \
        "CN = $TBD_SIGNING_IDENTITY" \
        '[ v3 ]' \
        'basicConstraints = critical,CA:false' \
        'keyUsage = critical,digitalSignature' \
        'extendedKeyUsage = critical,codeSigning' > "$work/codesign.cnf" || exit 1

    _signing_step "$TBD_OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -config "$work/codesign.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" || exit 1
    # OpenSSL 3 writes PKCS#12 with AES and PBKDF2 unless told -legacy, and
    # macOS cannot import that file: its MAC check fails. /usr/bin/openssl is
    # LibreSSL, which has no -legacy and writes the older format already. So
    # the export is tried with -legacy, then again without it.
    p12_args=(-inkey "$work/key.pem" -in "$work/cert.pem" -name "$TBD_SIGNING_IDENTITY"
        -passout "pass:$p12_password" -out "$work/identity.p12")
    if ! "$TBD_OPENSSL" pkcs12 -export -legacy "${p12_args[@]}" >/dev/null 2>&1; then
        rm -f "$work/identity.p12"
        _signing_step "$TBD_OPENSSL" pkcs12 -export "${p12_args[@]}" || exit 1
    fi

    created=true
    _signing_step security create-keychain -p "$TBD_SIGNING_KEYCHAIN_PASSWORD" "$keychain" || exit 1
    # No settings means no auto-lock timeout.
    _signing_step security set-keychain-settings "$keychain" || exit 1
    _signing_step security unlock-keychain -p "$TBD_SIGNING_KEYCHAIN_PASSWORD" "$keychain" || exit 1
    _signing_step security import "$work/identity.p12" -k "$keychain" -P "$p12_password" \
        -T /usr/bin/codesign || exit 1
    _signing_step security set-key-partition-list -S apple-tool:,apple: -s \
        -k "$TBD_SIGNING_KEYCHAIN_PASSWORD" "$keychain" || exit 1
    if ! signing_identity_present "$keychain"; then
        echo "warning: could not create the TBD signing identity: $keychain lists none after the import; signing this build ad-hoc" >&2
        exit 1
    fi
    provisioned=true

    {
        echo "note: TBD is now signed with a stable local identity, \"$TBD_SIGNING_IDENTITY\" in $keychain."
        echo "note: Privacy permissions granted to earlier builds need granting again, once:"
        echo "note: in System Settings > Privacy & Security, remove TBD from each list that"
        echo "note: grants it access (Screen Recording, for example) and add it back."
        echo "note: From then on, grants persist across rebuilds."
        echo "note: Programs in TBD terminals use the folder permissions of the app that"
        echo "note: started the TBD daemon, normally the terminal app this install ran in."
        echo "note: macOS asks under that app's name when one opens Downloads, Desktop or"
        echo "note: Documents. Click Allow for Downloads: agents often need a file you just"
        echo "note: downloaded. Desktop and Documents are your choice. To change a choice"
        echo "note: later, run"
        echo "note:   open \"x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders\""
        echo "note: or see docs/tcc-signing.md."
    } >&2
    exit 0
)

# The cp that copy_app_bundle runs. Sourcing this file always sets it to
# `/bin/cp`, whatever the environment holds, so nothing a real install
# inherits decides what it runs. A test points it at a copy that records what
# the installed path holds while the copy runs by setting it once the file is
# sourced: scripts/restart-bundle-lib.test.sh for one call, and
# scripts/update.test.sh as the install begins, since update.sh's main
# sources this file again as it starts.
TBD_BUNDLE_CP=/bin/cp

# Copy a bundle, as an APFS clone where the volume allows.
#
#   copy_app_bundle <source_bundle> <destination>
#
# `cp -cR` uses APFS clonefile (copy-on-write, ~zero disk cost). It is
# `/bin/cp` by absolute path because -c is BSD-only: a dev shell that puts GNU
# coreutils first on PATH (nix, direnv, Homebrew's gnubin) resolves a bare `cp`
# to one that rejects the flag, and the install fails. <destination> must not
# exist, or cp copies into it rather than making it.
copy_app_bundle() {
    "$TBD_BUNDLE_CP" -cR "${1-}" "${2-}"
}

# The path of one of the three siblings an install passes through:
#
#   app_bundle_sibling <installed_bundle> incoming|outgoing|discard
#
# The new bundle is copied to the incoming sibling while the installed bundle
# stays where it is. Then the installed bundle is renamed to the outgoing
# sibling and the incoming one renamed into its place (see
# swap_in_staged_app_bundle). A sibling that is done with is renamed to the
# discard sibling and deleted there (discard_app_bundle_sibling). All three
# sit in the installed bundle's own directory, so each move is a rename
# within one volume. All are dot-prefixed, so Finder hides them, and lack the
# `.app` extension, so none is named as an application. For
# /Applications/TBD.app they are /Applications/.TBD-install-incoming,
# /Applications/.TBD-install-outgoing and /Applications/.TBD-install-discard.
app_bundle_sibling() {
    local installed_bundle="${1-}"
    local role="${2-}"
    printf '%s/.%s-install-%s\n' "$(dirname "$installed_bundle")" \
        "$(basename "$installed_bundle" .app)" "$role"
}

# True when <dir> looks like a whole app bundle: Contents/Info.plist present
# and Contents/MacOS/TBDApp executable. A tree that a copy or a delete was cut
# short in can lack either. The one test for every caller that decides
# whether a tree left beside a bundle is a bundle to put back or to point the
# operator at: put_back_outgoing_app_bundle here, and update.sh.
#
#   app_bundle_looks_whole <dir>
app_bundle_looks_whole() {
    [ -f "${1-}/Contents/Info.plist" ] && [ -x "${1-}/Contents/MacOS/TBDApp" ]
}

# Put back a bundle an install left at the outgoing sibling with nothing
# installed in its place: an install that stopped between its two renames.
# A moment before, that bundle was the installed one, whole, so it is the one
# that belongs there.
#
#   put_back_outgoing_app_bundle <installed_bundle>
#
# Only a tree that looks whole goes back (app_bundle_looks_whole). Nothing
# deletes the outgoing sibling in
# place (discard_app_bundle_sibling renames it away first), but a tree there
# that fails the check is still no bundle to put in front of a quitting app,
# so it is left for an install's cleanup (reclaim_app_bundle_siblings) and
# the line printed says why.
#
# Prints a line saying what it put back or why it did not, and nothing when
# there was nothing to put back. Non-zero, with an error on stderr, when the
# rename fails.
put_back_outgoing_app_bundle() {
    local installed_bundle="${1-}"
    local outgoing

    [ -n "$installed_bundle" ] || return 1
    outgoing="$(app_bundle_sibling "$installed_bundle" outgoing)"
    if [ -e "$installed_bundle" ] || [ ! -d "$outgoing" ]; then
        return 0
    fi
    if ! app_bundle_looks_whole "$outgoing"; then
        printf 'not putting back %s from %s: it lacks Contents/Info.plist or an executable Contents/MacOS/TBDApp, so it is left for an install to clear\n' \
            "$installed_bundle" "$outgoing"
        return 0
    fi
    if ! mv "$outgoing" "$installed_bundle"; then
        echo "error: nothing is installed at $installed_bundle, and the bundle an interrupted install left at $outgoing could not be put back" >&2
        return 1
    fi
    printf 'put back %s from %s, where an interrupted install had left it\n' \
        "$installed_bundle" "$outgoing"
}

# Remove the incoming or outgoing sibling of <installed_bundle> by renaming
# it to the discard sibling and deleting it there.
#
#   discard_app_bundle_sibling <installed_bundle> incoming|outgoing
#
# A delete cut short leaves part of a tree behind. Under the outgoing name the
# next install would find it with nothing installed and take it for the
# bundle to put back; under the discard name nothing reads it, and the next
# install clears it (reclaim_app_bundle_siblings). Non-zero when the sibling
# is still at its own name afterwards.
discard_app_bundle_sibling() {
    local installed_bundle="${1-}"
    local role="${2-}"
    local sibling discard

    sibling="$(app_bundle_sibling "$installed_bundle" "$role")"
    discard="$(app_bundle_sibling "$installed_bundle" discard)"
    [ -e "$sibling" ] || return 0
    rm -rf "$discard" 2>/dev/null || true
    # A discard the rm could not remove would make mv move the sibling into it.
    if [ -e "$discard" ] || ! mv "$sibling" "$discard"; then
        return 1
    fi
    rm -rf "$discard" 2>/dev/null || true
}

# Clear the siblings of <installed_bundle> before an install uses them.
#
#   reclaim_app_bundle_siblings <installed_bundle>
#
# An interrupted install can leave any of them behind: a partial copy at the
# incoming sibling, the bundle it replaced at the outgoing one, part of a
# deleted tree at the discard one. Nothing but an install creates them, and
# every install starts here, so this create-time cleanup is their reclaimer.
# An outgoing bundle with nothing installed in its place is put back first
# (put_back_outgoing_app_bundle), since it is the last whole bundle there is,
# and that line is printed. Non-zero, with an error on stderr, when any
# sibling is still there afterwards.
reclaim_app_bundle_siblings() {
    local installed_bundle="${1-}"
    local incoming outgoing discard

    [ -n "$installed_bundle" ] || return 1
    put_back_outgoing_app_bundle "$installed_bundle" || return 1
    incoming="$(app_bundle_sibling "$installed_bundle" incoming)"
    outgoing="$(app_bundle_sibling "$installed_bundle" outgoing)"
    discard="$(app_bundle_sibling "$installed_bundle" discard)"
    rm -rf "$discard" 2>/dev/null || true
    discard_app_bundle_sibling "$installed_bundle" incoming || true
    discard_app_bundle_sibling "$installed_bundle" outgoing || true
    if [ -e "$incoming" ] || [ -e "$outgoing" ] || [ -e "$discard" ]; then
        echo "error: could not remove $incoming, $outgoing and $discard, left by an earlier install" >&2
        return 1
    fi
}

# Copy <source_bundle> to the incoming sibling of <installed_bundle>, and leave
# the installed bundle alone. A copy that fails is removed, so a failed stage
# changes nothing.
#
#   stage_app_bundle <source_bundle> <installed_bundle>
stage_app_bundle() {
    local source_bundle="${1-}"
    local installed_bundle="${2-}"
    local incoming

    if [ -z "$source_bundle" ] || [ -z "$installed_bundle" ]; then
        echo "error: stage_app_bundle needs a bundle and an install path" >&2
        return 1
    fi
    incoming="$(app_bundle_sibling "$installed_bundle" incoming)"
    if [ -e "$incoming" ]; then
        echo "error: $incoming is in the way" >&2
        return 1
    fi
    if ! copy_app_bundle "$source_bundle" "$incoming"; then
        discard_app_bundle_sibling "$installed_bundle" incoming || true
        echo "error: could not copy $source_bundle to $incoming" >&2
        return 1
    fi
}

# Put the staged bundle in place of the installed one. The installed bundle is
# renamed to the outgoing sibling and the staged one renamed into its place,
# with nothing between the two renames, so the installed path holds a whole
# bundle before the first and after the second and is empty only for the
# moment between them. With nothing installed, the staged bundle is renamed
# into place on its own.
#
#   swap_in_staged_app_bundle <installed_bundle>
#
# Returns 0 when the staged bundle is installed, with the bundle it replaced,
# if any, at the outgoing sibling. Returns 1 when the installed path is as it
# was. Returns 2 when the second rename failed and the replaced bundle could
# not be put back either, so that nothing is installed and the replaced bundle
# is at the outgoing sibling, where the next install puts it back.
swap_in_staged_app_bundle() {
    local installed_bundle="${1-}"
    local incoming outgoing

    [ -n "$installed_bundle" ] || return 1
    incoming="$(app_bundle_sibling "$installed_bundle" incoming)"
    outgoing="$(app_bundle_sibling "$installed_bundle" outgoing)"
    if [ ! -d "$incoming" ]; then
        echo "error: no bundle is staged at $incoming" >&2
        return 1
    fi
    if [ ! -e "$installed_bundle" ]; then
        mv "$incoming" "$installed_bundle" || return 1
        return 0
    fi
    if [ -e "$outgoing" ]; then
        echo "error: $outgoing is in the way" >&2
        return 1
    fi

    mv "$installed_bundle" "$outgoing" || return 1
    if mv "$incoming" "$installed_bundle"; then
        return 0
    fi
    if mv "$outgoing" "$installed_bundle"; then
        echo "error: could not move $incoming into place; the bundle that was installed is back at $installed_bundle" >&2
        return 1
    fi
    echo "error: could not move $incoming into place, nor the bundle that was installed back from $outgoing: nothing is installed at $installed_bundle" >&2
    return 2
}

# True once the latest install_app_bundle has installed its bundle and
# registered it with LaunchServices; false from the moment an install starts
# until then. update.sh reads it to say whether a bundle its rollback put
# back is registered.
APP_BUNDLE_REGISTERED=false

# Install a signed bundle in place of the installed one and re-register it.
#
#   install_app_bundle <bundle_dir> <installed_bundle>
#
# /Applications is the only path macOS 15 accepts for requestAuthorization;
# bundles elsewhere return UNErrorDomain Code=1 with no permission dialog. All
# TBD worktrees share CFBundleIdentifier=com.github.cheapsteak.tbd, so
# whichever tree most recently installed "wins" /Applications — the same
# last-install-wins behavior already documented for tbd:// URL routing.
#
# The new bundle is staged beside the installed one and swapped in by two
# renames (stage_app_bundle, swap_in_staged_app_bundle), and the bundle it
# replaced is removed afterwards, by way of the discard sibling
# (discard_app_bundle_sibling). Nothing deletes the installed bundle and
# copies over it in place, because the installed path has to hold a whole
# bundle whenever the app quits. On macOS 27, a quitting app makes
# LaunchServices ask Background Task Management whether the app may stay in
# the background, and BTM answers from its record for the bundle identifier,
# which it finds by reading the bundle at the app's installed path. A path
# that is missing or half-copied at that instant fails the read,
# LaunchServices takes the failure for "not allowed", and about a second
# later it force-quits every process in the app's coalition: TBD's daemon,
# every pty holder and every agent session under them. A whole bundle with
# this bundle identifier passes, the old build or the new. Both callers
# install while the app is running, and it can quit at any moment, so the
# installed path is never without a whole bundle except between the two
# renames. A copy that fails leaves the installed bundle untouched.
#
# Returns 0 once the new bundle is installed, and otherwise what
# swap_in_staged_app_bundle says about the installed path: 1 when it is as it
# was, 2 when nothing is installed. Records a registration that worked in
# APP_BUNDLE_REGISTERED.
# shellcheck disable=SC2034 # APP_BUNDLE_REGISTERED is read by scripts/update.sh
install_app_bundle() {
    local bundle_dir="${1-}"
    local installed_bundle="${2-}"
    local status=0

    if [ -z "$bundle_dir" ] || [ -z "$installed_bundle" ]; then
        echo "error: install_app_bundle needs a bundle dir and an install path" >&2
        return 1
    fi

    APP_BUNDLE_REGISTERED=false
    reclaim_app_bundle_siblings "$installed_bundle" || return 1
    stage_app_bundle "$bundle_dir" "$installed_bundle" || return 1
    swap_in_staged_app_bundle "$installed_bundle" || status=$?
    case "$status" in
        0) ;;
        2) return 2 ;;
        *)
            discard_app_bundle_sibling "$installed_bundle" incoming || true
            return 1
            ;;
    esac
    discard_app_bundle_sibling "$installed_bundle" outgoing || true
    if register_app_bundle "$installed_bundle"; then
        APP_BUNDLE_REGISTERED=true
    else
        echo "warning: installed $installed_bundle but could not register it with LaunchServices" >&2
    fi
}

# Tell LaunchServices about a bundle that appeared or moved at <path>, as
# install_app_bundle does after every install, an update's rollback included —
# a bundle LaunchServices does not know about takes no tbd:// URL and shows a
# stale icon. Non-zero when $TBD_LSREGISTER is not executable or fails,
# which is the registration failing. That changes nothing about what is
# installed, so install_app_bundle only warns and still returns 0 (so
# restart.sh, which calls it under `set -e`, carries on), and records it
# (APP_BUNDLE_REGISTERED) for a caller that reports the install. The touch
# below is no part of the registration: one that fails gets its own warning
# and changes neither the status nor the install.
register_app_bundle() {
    local installed_bundle="${1-}"
    local status=0

    [ -n "$installed_bundle" ] || return 1

    if [ -x "$TBD_LSREGISTER" ]; then
        "$TBD_LSREGISTER" -f "$installed_bundle" >/dev/null 2>&1 || status=1
    else
        # No lsregister to run registers nothing, which is a failure to
        # register as much as one that runs and fails.
        status=1
    fi

    # Bump the installed bundle's mtime so Notification Center and System
    # Settings pick up an updated AppIcon.icns instead of serving a stale
    # icon-cache entry. `lsregister -f` alone does not always invalidate those
    # caches; `touch` does. A touch that fails leaves only those caches as
    # they were.
    touch "$installed_bundle" 2>/dev/null ||
        echo "warning: could not update the modification time of $installed_bundle, so Notification Center and System Settings may show an old icon for it" >&2
    return "$status"
}

# MARK: - App process control

# Resolve a path through symlinks. Separate from the escaper below so callers
# can hold on to the resolved path itself.
resolve_exec_path() {
    /usr/bin/readlink -f "${1-}"
}

# Escape a resolved executable path for an end-anchored pgrep/pkill pattern, so
# a match can only ever be that exact command line — never a swift build
# subprocess, an editor, or a sibling worktree whose command line merely
# contains "TBDApp".
#
# Three expressions rather than one bracket class: BSD sed rejects a class that
# opens with `]`, and a class written `[...\[\]...]` silently ends at the first
# `]` — which is what the inline escaper in restart.sh did, leaving every
# metacharacter unescaped. The backslash goes first so the backslashes the
# later expressions insert are not escaped again.
escape_exec_pattern() {
    printf '%s' "${1-}" \
        | sed -e 's/[\\.+*?(){}^$|]/\\&/g' -e 's/\[/\\[/g' -e 's/\]/\\]/g'
}

# Stop the app process whose command line is exactly <pattern>, and wait until
# nothing matching it is left.
#
#   stop_app_process <pattern> [grace_seconds] [kill_wait_seconds]
#
# SIGTERM (pkill's default) first, then up to <grace_seconds> (default 5) for
# it to exit, then SIGKILL and up to <kill_wait_seconds> (default 3) more.
# The wait is the point. An app that is still on its way out can reconnect to
# a daemon the caller has just started and re-attach a session, leaving that
# daemon holding a claim for a viewer about to die; and `open` on a bundle
# whose process is still running activates that process instead of launching
# a new one, so the relaunch is lost when it finishes exiting.
#
# Both waits are whole numbers of seconds (see _wait_for_no_match), and a
# wait of 0 still checks once.
#
# Prints one word saying how it ended, for the caller to report:
#   none      nothing matched, so nothing was signalled
#   stopped   nothing matching was left within the grace period after SIGTERM
#   killed    something matching outlived the grace period and was gone after
#             SIGKILL
#   survived  something matching is still running after SIGKILL
#   unknown   pgrep failed at the end of the wait after SIGKILL instead of
#             answering, so whether anything matching is still running cannot
#             be told
# Returns non-zero for `survived` and `unknown`: either way the app may still
# be running.
stop_app_process() {
    local pattern="${1-}"
    local grace="${2:-5}"
    local kill_wait="${3:-3}"
    local status=0

    if [ -z "$pattern" ]; then
        printf 'none\n'
        return 0
    fi

    # A failed pkill is not by itself "nothing running". pkill exits 1 when
    # nothing matched, but also when every match refused the signal, since a
    # process it could not signal does not count as a match; and it exits 2
    # or 3 on an error that says nothing either way. Read as `none`, any of
    # those hands the caller a running app as absent, and an update then hands
    # the daemon over with it alive and owes it no relaunch. So pgrep decides,
    # and only its own "no match" is `none`. Everything else goes on to the
    # wait and the SIGKILL like an app that took the signal. An app pgrep
    # still finds may never have received the SIGTERM, and the escalation is
    # what finds out whether anything can stop it. A pgrep that errors instead
    # of answering leaves the app possibly there, and stopping here would never
    # signal one that is; going on costs nothing when it is not, since an app
    # that is gone simply matches nothing. That case can end `stopped` or
    # `killed` with nothing ever running, which the callers treat as an app
    # that was: at worst a relaunch nobody needed, where `none` would risk
    # never bringing back an app that was open. Only a wait that still gets
    # no answer after SIGKILL is `unknown`.
    pkill -f "^${pattern}\$" 2>/dev/null || status=$?
    if [ "$status" -ne 0 ]; then
        status=0
        pgrep -f "^${pattern}\$" >/dev/null 2>&1 || status=$?
        if [ "$status" -eq 1 ]; then
            printf 'none\n'
            return 0
        fi
    fi

    status=0
    _wait_for_no_match "$pattern" "$grace" || status=$?
    if [ "$status" -eq 0 ]; then
        printf 'stopped\n'
        return 0
    fi

    # Still matching, or pgrep could not say: SIGKILL either way, since an
    # app that has already gone simply matches nothing.
    pkill -KILL -f "^${pattern}\$" 2>/dev/null || true
    status=0
    _wait_for_no_match "$pattern" "$kill_wait" || status=$?
    case "$status" in
        0)
            printf 'killed\n'
            return 0
            ;;
        1)
            printf 'survived\n'
            return 1
            ;;
        *)
            printf 'unknown\n'
            return 1
            ;;
    esac
}

# The line that reports how a stop_app_process call ended, for the caller to
# print or log. One wording for every script that stops the app, so the same
# outcome reads the same in a restart's output and an update's log.
#
#   describe_app_stop <outcome> <grace_seconds> <app>
#
# <grace_seconds> is the grace the stop was given, so the `killed` line states
# the wait that actually ran. <app> names where the app runs from, a bundle or
# an executable path, for the lines that need it to be actionable. An
# outcome stop_app_process never prints gets a line of its own rather than
# borrowing another outcome's wording.
describe_app_stop() {
    local outcome="${1-}"
    local grace="${2-}"
    local app="${3-}"
    case "$outcome" in
        none) printf 'no app running from %s to stop\n' "$app" ;;
        stopped) printf 'the app exited\n' ;;
        killed) printf 'the app ignored SIGTERM for %ss and exited on SIGKILL\n' "$grace" ;;
        survived) printf 'WARNING: the app running from %s is still running after SIGKILL\n' "$app" ;;
        unknown) printf 'WARNING: could not tell whether an app is still running from %s: pgrep failed\n' \
            "$app" ;;
        *) printf 'WARNING: stopping the app running from %s ended in an unrecognised way: [%s]\n' \
            "$app" "$outcome" ;;
    esac
}

# Wait up to <seconds> for no process's command line to be exactly <pattern>.
#
#   _wait_for_no_match <pattern> <seconds>
#
# <seconds> is a whole number: it is multiplied in bash arithmetic, which has
# no fractions. Polled in tenths of a second: the app usually exits within the
# first one, and a whole-second poll would add that second to every restart.
# The first poll comes before any sleep, so a wait of 0 still asks pgrep once
# and answers from what it says rather than from no poll at all.
#
# Returns 0 once pgrep finds nothing, 1 if something still matched at the last
# poll, and 2 if the last poll was a pgrep error. Only pgrep's own "no match"
# (exit 1) counts as gone: an error (2 or 3) is no answer at all, and read as
# one it reports a running app as stopped.
_wait_for_no_match() {
    local pattern="$1"
    local ticks=$(($2 * 10))
    local status
    while :; do
        status=0
        pgrep -f "^${pattern}\$" >/dev/null 2>&1 || status=$?
        if [ "$status" -eq 1 ]; then
            return 0
        fi
        [ "$ticks" -gt 0 ] || break
        sleep 0.1
        ticks=$((ticks - 1))
    done
    if [ "$status" -eq 0 ]; then
        return 1
    fi
    return 2
}

# MARK: - Daemon process control

# True when <value> is a whole number written the way bash arithmetic reads
# it: digits only, at least one, and no leading zero unless it is 0 itself,
# because arithmetic reads a leading zero as octal (08 is an error, 010 is
# eight). Every budget below is checked with it before anything is signalled:
# a budget like 0.5 would otherwise fail mid-wait, after a SIGTERM had gone
# out.
_is_whole_number() {
    case "${1-}" in
        '' | *[!0-9]* | 0?*) return 1 ;;
    esac
}

# True when <value> is a pid: a whole number above zero.
_is_pid() {
    _is_whole_number "${1-}" && [ "$1" -gt 0 ]
}

# True when <value> is a number of seconds above zero that sleep accepts:
# digits with at most one decimal point, not all of them zeros. A poll
# interval of 0 would spin.
_is_positive_interval() {
    case "${1-}" in
        '' | . | *[!0-9.]* | *.*.*) return 1 ;;
    esac
    [ -n "${1//[0.]/}" ]
}

# Print "<state> <name>" for the process running as <pid>, from one `ps`, or
# nothing when no process runs as <pid>. The name is the kernel's accounting
# name (`ucomm`): the file the process executed, which neither its arguments
# nor its argv[0] can change.
_process_state_and_name() {
    _is_pid "${1-}" || return 1
    ps -o stat= -o ucomm= -p "$1" 2>/dev/null
}

# True while a process runs as <pid>. A zombie, exited but not yet reaped by
# its parent, does not count: it holds no socket and serves nothing, and
# `kill -0` alone would call it alive until its parent got round to it.
#
#   process_is_running <pid>
process_is_running() {
    local state
    read -r state _ <<< "$(_process_state_and_name "${1-}")"
    case "$state" in
        '' | Z*) return 1 ;;
    esac
    return 0
}

# True while <pid> is a running TBD daemon: a running process, not a zombie,
# whose executable is named TBDDaemon. The shell's counterpart of
# ProcessLiveness.isLiveNamedProcess, which the daemon's own single-instance
# gate and handover use.
#
#   daemon_process_is_running <pid>
#
# The name is what makes a pid read out of the pid file safe to wait on or to
# signal: after a crash or a reboot the file can name a pid the system has
# since handed to something unrelated, which no wait should hang on and no
# SIGKILL should reach. Only the executable counts: a debugger or an editor
# with a TBDDaemon path among its arguments is not a daemon. A zombie keeps
# its name, so the state is checked too.
daemon_process_is_running() {
    local state name
    read -r state name <<< "$(_process_state_and_name "${1-}")"
    case "$state" in
        '' | Z*) return 1 ;;
    esac
    [ "$name" = TBDDaemon ]
}

# Wait up to <seconds> for <pid> to stop being a running daemon.
#
#   wait_for_daemon_exit <pid> <seconds>
#
# <seconds> is a whole number. Polled in tenths of a second, the first poll
# before any sleep, as _wait_for_no_match is: a wait of 0 still looks once.
# Returns 0 once it is gone, 1 if it was still running at the last poll, and 2
# for a budget that is not a whole number.
wait_for_daemon_exit() {
    local pid="${1-}" seconds="${2-}" ticks
    _is_whole_number "$seconds" || return 2
    ticks=$((seconds * 10))
    while daemon_process_is_running "$pid"; do
        [ "$ticks" -gt 0 ] || return 1
        sleep 0.1
        ticks=$((ticks - 1))
    done
    return 0
}

# Stop the daemon running as <pid>, and wait until it has exited.
#
#   stop_daemon_process <pid> [grace_seconds] [kill_wait_seconds]
#
# SIGTERM first, then up to <grace_seconds> (default 30) for the daemon to
# finish its shutdown, then SIGKILL and up to <kill_wait_seconds> (default 5)
# more. The defaults are the budgets a successor daemon gives its predecessor
# in a handover (DaemonHandover.termBudget and killBudget): stop() is a
# sequence of awaits that releases every holder reader and stops both servers,
# and takes seconds. Both budgets are whole numbers, checked before anything
# is signalled.
#
# Signals only a pid daemon_process_is_running vouches for, so a stale pid
# cannot get an unrelated process killed.
#
# Prints one word saying how it ended, for the caller to report:
#   none      no daemon is running as <pid>, so nothing was signalled
#   stopped   it exited within the grace period after SIGTERM
#   killed    it outlived the grace period and exited after SIGKILL
#   survived  it is still running after SIGKILL
#   invalid   a budget was not a whole number, so nothing was signalled
# Returns 1 for `survived` and 2 for `invalid`.
stop_daemon_process() {
    local pid="${1-}"
    local grace="${2:-30}"
    local kill_wait="${3:-5}"

    if ! _is_whole_number "$grace" || ! _is_whole_number "$kill_wait"; then
        printf 'invalid\n'
        return 2
    fi
    if ! daemon_process_is_running "$pid"; then
        printf 'none\n'
        return 0
    fi
    kill -TERM "$pid" 2>/dev/null || true
    if wait_for_daemon_exit "$pid" "$grace"; then
        printf 'stopped\n'
        return 0
    fi
    kill -KILL "$pid" 2>/dev/null || true
    if wait_for_daemon_exit "$pid" "$kill_wait"; then
        printf 'killed\n'
        return 0
    fi
    printf 'survived\n'
    return 1
}

# Run <command> for at most <seconds>, a whole number above zero, and return
# its own status: 124, as timeout(1) returns, when it ran out of time and was
# stopped (SIGTERM, then SIGKILL a second later), and 125 for a malformed
# call. macOS has no timeout(1).
#
#   run_with_time_limit <seconds> <command> [args...]
#
# <command> must be an executable, not a shell function: the process stopped
# is the one `&` started, and a function's own children would outlive it. It
# is watched with `kill -0`, which is safe on a child of this shell: its pid
# stays its own until this shell reaps it in the `wait` below.
run_with_time_limit() {
    local limit="${1-}" pid ticks
    if [ "$#" -lt 2 ] || ! _is_pid "$limit"; then
        return 125
    fi
    shift
    "$@" &
    pid=$!
    ticks=$((limit * 10))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -le 0 ]; then
            kill -TERM "$pid" 2>/dev/null
            ticks=10
            while kill -0 "$pid" 2>/dev/null && [ "$ticks" -gt 0 ]; do
                sleep 0.1
                ticks=$((ticks - 1))
            done
            kill -KILL "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.1
        ticks=$((ticks - 1))
    done
    wait "$pid"
}

# MARK: - Handing the daemon over
#
# scripts/update.sh and scripts/restart.sh replace the running daemon the same
# way. They start the new daemon with TBD_HANDOVER_FROM_PID naming the old one,
# and the new daemon does the rest: it writes its own pid over the pid file,
# retires the old daemon, and binds its sockets only once the old one has
# exited. With the new daemon's pid in the pid file from the first instant,
# the app's watchdog finds a live daemon there and starts no rescue daemon of
# its own. The scripts only wait, in two phases under one deadline. A deadline
# is a value of bash's SECONDS, which a subshell shares with its parent.
#
# Until the old daemon has exited, a reply on the socket can be the old
# daemon's. It goes on answering for the whole of its shutdown, after it has
# let go of every session, and a local build runs both daemons from the same
# file, so not even the executable path tells them apart. Once it is gone, a
# reply can only be the new daemon's. Hence the order: the old daemon's exit,
# then a reply.

# The pid a handover replaces: the one in the pid file under <tbd_home>
# (default $TBD_HOME, else ~/tbd, where the daemon and the CLI look too), or
# 0 when there is no file or no pid in it, which is a cold start. Whether that
# pid is still a daemon is for the new daemon to decide and for
# wait_for_predecessor_exit to watch.
#
#   handover_from_pid [tbd_home]
handover_from_pid() {
    local home="${1:-${TBD_HOME:-$HOME/tbd}}" pid
    pid="$(head -1 "$home/tbdd.pid" 2>/dev/null | tr -dc '0-9')"
    # A leading zero would read as octal later. The daemon never writes one.
    while [ "${pid#0}" != "$pid" ]; do
        pid="${pid#0}"
    done
    printf '%s\n' "${pid:-0}"
}

# Wait for the daemon a handover replaces to exit, giving up early if the new
# daemon dies first: a new daemon that dies never signals the old one, which
# would otherwise be waited on to the deadline.
#
#   wait_for_predecessor_exit <old_pid> <new_pid> <deadline>
#
# Polled every tenth of a second, and cheaply: both daemons are looked at with
# `kill -0`, a builtin that starts no process, and with the `ps` checks once a
# second, on the first look and every tenth one after. Those confirm the old
# daemon is still a daemon, not a zombie or a pid handed on, and catch a new
# one that has exited but is not yet reaped. `kill -0` fails on another user's
# process, but both daemons are this user's own. Prints one word:
#   none              <old_pid> named no running daemon at the first look: a
#                     cold start (<old_pid> 0), or a stale pid file
#   exited            it was running, and has exited
#   successor-exited  <new_pid> stopped running while the old daemon still ran
#   timeout           the old daemon was still running at <deadline>
#   invalid           <deadline> is not a whole number, or <new_pid> no pid
# Returns 0 for `none` and `exited`, 1 for the failures and 2 for `invalid`.
wait_for_predecessor_exit() {
    local old_pid="${1-}" new_pid="${2-}" deadline="${3-}" seen=false ticks=0
    if ! _is_whole_number "$deadline" || ! _is_pid "$new_pid"; then
        printf 'invalid\n'
        return 2
    fi
    while :; do
        if [ $((ticks % 10)) -eq 0 ]; then
            daemon_process_is_running "$old_pid" || break
        else
            kill -0 "$old_pid" 2>/dev/null || break
        fi
        seen=true
        if ! kill -0 "$new_pid" 2>/dev/null ||
            { [ $((ticks % 10)) -eq 0 ] && ! process_is_running "$new_pid"; }; then
            printf 'successor-exited\n'
            return 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            printf 'timeout\n'
            return 1
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    if [ "$seen" = true ]; then
        printf 'exited\n'
    else
        printf 'none\n'
    fi
}

# Wait until <command>, the caller's test that the new daemon answers,
# succeeds, giving up early if the new daemon dies. <command> runs with its
# output discarded, at least once even past <deadline>, then every
# <poll_seconds> (a number above zero; fractions allowed). Each run is cut off
# after <probe_seconds> (run_with_time_limit), so a daemon that accepts a
# connection and never replies cannot hold the wait past its deadline by more
# than one probe. <command> is therefore an executable, not a shell function.
#
#   wait_until_daemon_ready <new_pid> <deadline> <poll_seconds> <probe_seconds> <command> [args...]
#
# Prints one word:
#   ready             <command> succeeded
#   successor-exited  <new_pid> stopped running first
#   timeout           <command> had not succeeded by <deadline>
#   invalid           a malformed argument, or no <command>
# Returns 0 for `ready`, 1 for the failures and 2 for `invalid`.
wait_until_daemon_ready() {
    local new_pid="${1-}" deadline="${2-}" poll="${3-}" probe="${4-}"
    if [ "$#" -lt 5 ] || ! _is_pid "$new_pid" || ! _is_whole_number "$deadline" ||
        ! _is_positive_interval "$poll" || ! _is_pid "$probe"; then
        printf 'invalid\n'
        return 2
    fi
    shift 4
    while :; do
        if run_with_time_limit "$probe" "$@" > /dev/null 2>&1; then
            printf 'ready\n'
            return 0
        fi
        if ! process_is_running "$new_pid"; then
            printf 'successor-exited\n'
            return 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            printf 'timeout\n'
            return 1
        fi
        sleep "$poll"
    done
}

# Both phases of a handover under one <timeout> in whole seconds: the old
# daemon's exit, then <command>, which runs only once the old daemon is gone.
#
#   wait_for_daemon_handover <old_pid> <new_pid> <timeout> <poll_seconds> <probe_seconds> <command> [args...]
#
# Prints the two phases' words on one line, wait_for_predecessor_exit's then
# wait_until_daemon_ready's, with `skipped` for a second phase that never ran:
# `exited ready`, `none ready`, `timeout skipped`, `exited successor-exited`
# and so on, or `invalid skipped` for a malformed call. Returns 0 only when it
# ends `ready`.
wait_for_daemon_handover() {
    local old_pid="${1-}" new_pid="${2-}" timeout="${3-}" poll="${4-}" probe="${5-}"
    local deadline predecessor ready=skipped
    if [ "$#" -lt 6 ] || ! _is_whole_number "$timeout"; then
        printf 'invalid skipped\n'
        return 2
    fi
    shift 5
    deadline=$((SECONDS + timeout))
    predecessor="$(wait_for_predecessor_exit "$old_pid" "$new_pid" "$deadline")"
    case "$predecessor" in
        exited | none)
            ready="$(wait_until_daemon_ready "$new_pid" "$deadline" "$poll" "$probe" "$@")"
            ;;
    esac
    printf '%s %s\n' "$predecessor" "$ready"
    [ "$ready" = ready ]
}

# What a restart does with wait_for_daemon_handover's answer: print the line
# that reports it, and return 0 to go on to the app or 1 to stop.
#
#   describe_daemon_handover <outcome> <old_pid> <new_pid> <timeout> <log_path>
#
# Going on is right only once the old daemon is gone, because until then an
# app reaches the old daemon on its way out, and only while the new daemon
# still runs. A new daemon that runs but has not answered yet is a warning,
# not a stop: the app retries until it does. Everything else stops, an outcome
# this does not recognise included, so a malformed answer can never pass for a
# good one.
describe_daemon_handover() {
    local outcome="${1-}" old_pid="${2-}" new_pid="${3-}" timeout="${4-}" log_path="${5-}"
    case "$outcome" in
        'exited ready' | 'none ready')
            printf 'Daemon ready (PID %s)\n' "$new_pid"
            return 0
            ;;
        'exited timeout' | 'none timeout')
            printf 'WARNING: the daemon (PID %s) is running but did not answer within %ss — see %s\n' \
                "$new_pid" "$timeout" "$log_path"
            return 0
            ;;
        'successor-exited skipped')
            printf 'ERROR: the new daemon (PID %s) exited while the old one (PID %s) was still running — see %s\n' \
                "$new_pid" "$old_pid" "$log_path"
            return 1
            ;;
        'exited successor-exited' | 'none successor-exited')
            printf 'ERROR: the new daemon (PID %s) exited before it answered — see %s\n' \
                "$new_pid" "$log_path"
            return 1
            ;;
        'timeout skipped')
            printf 'ERROR: the old daemon (PID %s) was still running after %ss — see %s\n' \
                "$old_pid" "$timeout" "$log_path"
            return 1
            ;;
        *)
            printf 'ERROR: the daemon handover ended in an unrecognised way: [%s] — see %s\n' \
                "$outcome" "$log_path"
            return 1
            ;;
    esac
}

# MARK: - Launching through TBD Server
#
# With daemon_launch_helper_enabled on, the daemon is launched by TBD Server,
# a helper app that submits it to launchd as a one-shot job, so the daemon and
# every session it starts run outside the launching app's or terminal's
# coalition, and quitting that app cannot reach them. The daemon binary is
# asked which way to launch, since the flag lives in its database and no
# daemon may be running to ask. A helper launch that fails in any way falls
# back to the direct launch, with the reason in the daemon's environment
# (TBD_LAUNCH_FALLBACK_REASON), so it never leaves the user without a daemon.
# See docs/specs/2026-11-22-daemon-launch-helper-design.md.

# Seconds the fenced --launch-mode probe may run before run_with_time_limit
# stops it. A daemon binary from before --launch-mode ignores the flag and
# starts serving; the limit ends it. Tests lower it.
DAEMON_LAUNCH_MODE_LIMIT=5

# Where the probe's fence is made. Short, so that "<fence>/s" fits a socket
# path (sun_path holds about 104 characters on darwin). Tests point it into
# their own scratch.
DAEMON_LAUNCH_PROBE_TMP=/tmp

# Seconds `TBD Server --launch` may take: its 5-second wait for the pid, a
# further 5 seconds when the job has claimed the launch, and a margin. Tests
# lower it.
DAEMON_HELPER_LAUNCH_LIMIT=15

# Print how <daemon_bin> says to launch it for the TBD home <tbd_home>:
# `direct`, or `helper <absolute path>` naming the TBD Server executable.
#
#   read_daemon_launch_mode <daemon_bin> <tbd_home>
#
# Runs `<daemon_bin> --launch-mode --home <tbd_home>` fenced: TBD_HOME,
# TBD_SOCKET_PATH, TBD_MOD_SOCKET_PATH, HOME and CFFIXED_USER_HOME point into
# an empty directory made for the probe and removed after it (each socket's
# override wins over TBD_HOME, so each is fenced by name),
# TBD_HANDOVER_FROM_PID is removed,
# and it is stopped after DAEMON_LAUNCH_MODE_LIMIT seconds. A binary from
# before --launch-mode then serves harmlessly until it is stopped: it claims
# no real pid file or socket, writes nothing in a real place, and retires no
# predecessor. `env` execs the daemon, so the process stopped is the daemon.
#
# The answer counts only when the probe exits 0 and prints exactly `direct`,
# or `helper /…` on one line. Anything else, a failure, a timeout or no fence,
# prints `direct`. Always returns 0.
read_daemon_launch_mode() {
    local daemon_bin="${1-}" tbd_home="${2-}" fence out rc=0
    if ! fence="$(mktemp -d "$DAEMON_LAUNCH_PROBE_TMP/tbd-probe.XXXXXX" 2>/dev/null)"; then
        printf 'direct\n'
        return 0
    fi
    out="$(run_with_time_limit "$DAEMON_LAUNCH_MODE_LIMIT" env -u TBD_HANDOVER_FROM_PID \
        TBD_HOME="$fence/tbd" TBD_SOCKET_PATH="$fence/s" TBD_MOD_SOCKET_PATH="$fence/m" \
        HOME="$fence" CFFIXED_USER_HOME="$fence" \
        "$daemon_bin" --launch-mode --home "$tbd_home" 2>/dev/null)" || rc=$?
    rm -rf "$fence"
    if [ "$rc" -eq 0 ]; then
        case "$out" in
            *$'\n'*) ;;
            direct | 'helper /'*)
                printf '%s\n' "$out"
                return 0
                ;;
        esac
    fi
    printf 'direct\n'
}

# Start <daemon_bin> for a handover from <old_pid>, as <tbd_home>'s daemon
# says to (read_daemon_launch_mode), with its output in <log_path>.
#
#   launch_daemon_for_handover <daemon_bin> <log_path> <old_pid> <tbd_home>
#
# Sets LAUNCHED_DAEMON_PID to the new daemon's pid, and DAEMON_LAUNCH_REPORT
# to one line for the caller to print: empty for a plain direct launch,
# `launched through TBD Server (PID <pid>)`, or a `WARNING:` naming why TBD
# Server could not launch it. Always returns 0: every path ends in a daemon
# launched one way or the other.
#
# A direct launch is a background job of the calling shell, so its pid is
# `$!`, and it removes TBD_LAUNCH_MODE, TBD_HELPER_VERSION and
# TBD_LAUNCH_FALLBACK_REASON from the daemon's environment: a daemon passes
# its environment on to an update it starts, and the update's launch must not
# inherit the label of the one before. A helper launch runs
# `TBD Server --launch <daemon_bin> <log_path>` with TBD_HANDOVER_FROM_PID in
# its environment, which it passes on to the daemon, for at most
# DAEMON_HELPER_LAUNCH_LIMIT seconds, and takes the pid it prints. The daemon
# is then no child of this shell, but every wait after the launch watches it
# by pid, not by `wait`.
#
# The fallback is a direct launch with TBD_LAUNCH_FALLBACK_REASON set to one of:
#   no helper at <path>                       the executable is not installed
#   <its last stderr line>                    it failed, `TBDServer: ` removed
#   TBD Server printed no pid                 it exited 0 with no pid, or failed silently
#   TBD Server did not finish within <n>s     it was stopped at the limit
#
# Every fallback but the first follows a TBD Server run that may still start
# a daemon, so it sets LAUNCH_HELPER_UNCERTAIN to 1 (helper_launched_successor);
# every other launch sets it empty.
launch_daemon_for_handover() {
    local daemon_bin="${1-}" log_path="${2-}" old_pid="${3-}" tbd_home="${4-}"
    local mode helper reason out err_file last rc=0
    LAUNCHED_DAEMON_PID=""
    DAEMON_LAUNCH_REPORT=""
    LAUNCH_HELPER_UNCERTAIN=""
    mode="$(read_daemon_launch_mode "$daemon_bin" "$tbd_home")"
    case "$mode" in
        'helper '*)
            helper="${mode#helper }"
            ;;
        *)
            env -u TBD_LAUNCH_MODE -u TBD_HELPER_VERSION -u TBD_LAUNCH_FALLBACK_REASON \
                TBD_HANDOVER_FROM_PID="$old_pid" "$daemon_bin" > "$log_path" 2>&1 &
            LAUNCHED_DAEMON_PID=$!
            return 0
            ;;
    esac

    if [ ! -f "$helper" ] || [ ! -x "$helper" ]; then
        reason="no helper at $helper"
    else
        err_file="$(mktemp "${TMPDIR:-/tmp}/tbd-launch.XXXXXX" 2>/dev/null)" || err_file=""
        out="$(TBD_HANDOVER_FROM_PID="$old_pid" run_with_time_limit "$DAEMON_HELPER_LAUNCH_LIMIT" \
            "$helper" --launch "$daemon_bin" "$log_path" 2> "${err_file:-/dev/null}")" || rc=$?
        last=""
        if [ -n "$err_file" ]; then
            last="$(awk 'NF { line = $0 } END { print line }' "$err_file" 2>/dev/null)" || last=""
            rm -f "$err_file"
        fi
        if [ "$rc" -eq 0 ] && _is_pid "$out"; then
            LAUNCHED_DAEMON_PID="$out"
            DAEMON_LAUNCH_REPORT="launched through TBD Server (PID $out)"
            return 0
        fi
        if [ "$rc" -eq 124 ]; then
            reason="TBD Server did not finish within ${DAEMON_HELPER_LAUNCH_LIMIT}s"
        elif [ "$rc" -ne 0 ] && [ -n "$last" ]; then
            reason="${last#TBDServer: }"
        else
            reason="TBD Server printed no pid"
        fi
        LAUNCH_HELPER_UNCERTAIN=1
    fi

    DAEMON_LAUNCH_REPORT="WARNING: TBD Server could not launch the daemon ($reason); launching it directly"
    env -u TBD_LAUNCH_MODE -u TBD_HELPER_VERSION -u TBD_LAUNCH_FALLBACK_REASON \
        TBD_LAUNCH_FALLBACK_REASON="$reason" \
        TBD_HANDOVER_FROM_PID="$old_pid" "$daemon_bin" > "$log_path" 2>&1 &
    LAUNCHED_DAEMON_PID=$!
    return 0
}

# The daemon an uncertain TBD Server launch started after all, once the
# direct launch that replaced it has exited: the pid <tbd_home>'s pid file
# names, when that is a running daemon other than <old_pid> and <new_pid>.
#
#   helper_launched_successor <tbd_home> <old_pid> <new_pid>
#
# A TBD Server launch that fails or is stopped can still start a daemon:
# `--serve` may be spawning it as `--launch` gives up or is killed. That
# daemon and the direct fallback both carry TBD_HANDOVER_FROM_PID, so the pid
# gate lets one of them through and refuses the other. When the fallback is
# the one refused, it exits, and the daemon that is taking over is one nothing
# watches: a restart would stop on the fallback's exit while it served, and an
# update would roll the bundle back with it still running. The callers watch
# this pid instead, and stop it if the handover still fails.
#
# Prints the pid and returns 0. Prints nothing and returns 1 unless the last
# launch_daemon_for_handover fell back after running TBD Server
# (LAUNCH_HELPER_UNCERTAIN is 1) and <new_pid> is no longer running, or when
# the pid file names no such daemon.
helper_launched_successor() {
    local tbd_home="${1-}" old_pid="${2-}" new_pid="${3-}" pid
    [ "${LAUNCH_HELPER_UNCERTAIN-}" = 1 ] || return 1
    if process_is_running "$new_pid"; then
        return 1
    fi
    pid="$(handover_from_pid "$tbd_home")"
    if [ "$pid" = "$old_pid" ] || [ "$pid" = "$new_pid" ] || ! daemon_process_is_running "$pid"; then
        return 1
    fi
    printf '%s\n' "$pid"
}

# Install TBD Server for <tbd_home> from the built <helper_bin> and
# <info_plist>, unless its version is installed already, and print one line
# saying how it went.
#
#   install_launch_helper <tbd_home> <helper_bin> <info_plist>
#
# The version is what `<helper_bin> --helper-version` prints, digits only, and
# the install is <tbd_home>/helper/<version>/TBD Server.app. Nothing is done
# when that version directory exists: a version is installed once, signed
# once, and never rebuilt in place, so the privacy grants the user gave it
# stay with it. Otherwise the app is assembled in a temporary directory beside
# it, .install-<version>.<pid>, signed ad hoc, verified, renamed into place
# whole, then registered with Launch Services so the Local Network prompt and
# System Settings show it by name.
#
# The rename is rename(2), through perl: it refuses a version directory that
# another install filled first, where `mv` would move this copy inside it. A
# refused rename leaves the other install's copy, which is the same version.
# Every failure removes the temporary directory; OrphanGC reclaims one a kill
# leaves behind.
#
# Prints `TBD Server <version> installed at <path>`, `TBD Server <version>
# already installed`, or a line starting `warning:`. Returns 0 when the version
# is installed and 1 when it is not, or is but could not be registered.
# Callers never stop on it: without the helper, launches are direct.
install_launch_helper() {
    local tbd_home="${1-}" helper_bin="${2-}" info_plist="${3-}"
    local version installed tmp app
    if [ -z "$tbd_home" ] || [ -z "$helper_bin" ] || [ -z "$info_plist" ]; then
        printf 'warning: install_launch_helper needs a TBD home, a helper and an Info.plist\n'
        return 1
    fi
    version="$("$helper_bin" --helper-version 2>/dev/null)" || version=""
    case "$version" in
        '' | *[!0-9]*)
            printf 'warning: %s printed no helper version; TBD Server is not installed\n' "$helper_bin"
            return 1
            ;;
    esac
    installed="$tbd_home/helper/$version"
    if [ -d "$installed" ]; then
        # An earlier run may have renamed the bundle into place and then failed
        # to register it, and nothing else would retry. Best effort, and silent:
        # a registration that fails again never fails the restart or the update.
        "$TBD_LSREGISTER" -f "$installed/TBD Server.app" > /dev/null 2>&1 || true
        printf 'TBD Server %s already installed\n' "$version"
        return 0
    fi

    tmp="$tbd_home/helper/.install-$version.$$"
    app="$tmp/TBD Server.app"
    if ! mkdir -p "$tbd_home/helper" || ! rm -rf "$tmp" ||
        ! mkdir -p "$app/Contents/MacOS" ||
        ! cp "$helper_bin" "$app/Contents/MacOS/TBDServer" ||
        ! cp "$info_plist" "$app/Contents/Info.plist"; then
        rm -rf "$tmp"
        printf 'warning: could not assemble TBD Server %s in %s\n' "$version" "$tmp"
        return 1
    fi
    if ! codesign --force --sign - "$app" > /dev/null 2>&1; then
        rm -rf "$tmp"
        printf 'warning: could not sign TBD Server %s\n' "$version"
        return 1
    fi
    if ! codesign --verify --strict "$app" > /dev/null 2>&1; then
        rm -rf "$tmp"
        printf 'warning: the signature of TBD Server %s does not verify\n' "$version"
        return 1
    fi
    if ! perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$installed"; then
        rm -rf "$tmp"
        if [ -d "$installed" ]; then
            printf 'TBD Server %s already installed\n' "$version"
            return 0
        fi
        printf 'warning: could not move TBD Server %s into %s\n' "$version" "$installed"
        return 1
    fi
    if ! "$TBD_LSREGISTER" -f "$installed/TBD Server.app" > /dev/null 2>&1; then
        printf 'warning: TBD Server %s is installed at %s, but Launch Services did not register it\n' \
            "$version" "$installed/TBD Server.app"
        return 1
    fi
    printf 'TBD Server %s installed at %s\n' "$version" "$installed/TBD Server.app"
}

# Replace the running daemon with <daemon_bin> by a handover, the whole of
# scripts/restart.sh's daemon step, and say how it went.
#
#   restart_daemon_by_handover <tbd_home> <daemon_bin> <log_path> <timeout> <probe_seconds> <ready_command> [args...]
#
# The daemon replaced is the one <tbd_home>'s pid file names
# (handover_from_pid), and <ready_command> is the test that the new daemon
# answers, run once the old one is gone (wait_for_daemon_handover), every 0.2
# seconds and cut off after <probe_seconds> each time. The previous log at
# <log_path> is kept as <log_path>.1: the daemon does not persist os.Logger
# output, so that file is the only record of a crash before the restart.
#
# The new daemon is launched as it says to (launch_daemon_for_handover):
# directly, as a background job of this shell, or through TBD Server when
# daemon_launch_helper_enabled is on in <tbd_home>, falling back to the direct
# launch when the helper cannot launch it. A helper launch, or a fallback, is
# reported on the line under "Starting daemon", the fallback's warning on
# stderr. Either way the waits below watch the pid the launch produced.
#
# A new daemon that exits after a fallback from TBD Server may have given way
# to a daemon TBD Server started after all (helper_launched_successor). The
# handover is then that daemon's, and the waits run again on its pid, with a
# budget of their own.
#
# Progress goes to stdout and a failure to stderr. Returns 0 when the caller
# may go on to the app (describe_daemon_handover) and 1 when it must stop. A
# stop first stops the new daemon if it is still running, so a refused or
# abandoned handover does not leave it behind, waiting on the old daemon or
# serving beside it.
restart_daemon_by_handover() {
    local tbd_home="${1-}" daemon_bin="${2-}" log_path="${3-}" timeout="${4-}" probe="${5-}"
    local old_pid new_pid outcome report stop adopted
    if [ "$#" -lt 6 ]; then
        printf 'ERROR: restart_daemon_by_handover needs a TBD home, a daemon, a log, a budget, a probe limit and a readiness test\n' >&2
        return 1
    fi
    shift 5
    old_pid="$(handover_from_pid "$tbd_home")"
    if [ -f "$log_path" ]; then
        mv "$log_path" "$log_path.1"
    fi
    if [ "$old_pid" = 0 ]; then
        printf 'Starting daemon...\n'
    else
        printf 'Starting daemon, handing over from PID %s...\n' "$old_pid"
    fi
    launch_daemon_for_handover "$daemon_bin" "$log_path" "$old_pid" "$tbd_home"
    new_pid="$LAUNCHED_DAEMON_PID"
    case "$DAEMON_LAUNCH_REPORT" in
        '') ;;
        WARNING:*) printf '  %s\n' "$DAEMON_LAUNCH_REPORT" >&2 ;;
        *) printf '  %s\n' "$DAEMON_LAUNCH_REPORT" ;;
    esac

    outcome="$(wait_for_daemon_handover "$old_pid" "$new_pid" "$timeout" 0.2 "$probe" "$@")"
    case "$outcome" in
        *successor-exited*)
            if adopted="$(helper_launched_successor "$tbd_home" "$old_pid" "$new_pid")"; then
                printf '  The direct launch (PID %s) gave way to the daemon TBD Server started after all (PID %s)\n' \
                    "$new_pid" "$adopted"
                new_pid="$adopted"
                outcome="$(wait_for_daemon_handover "$old_pid" "$new_pid" "$timeout" 0.2 "$probe" "$@")"
            fi
            ;;
    esac
    if report="$(describe_daemon_handover "$outcome" "$old_pid" "$new_pid" "$timeout" "$log_path")"; then
        printf '  %s\n' "$report"
        return 0
    fi
    printf '  %s\n' "$report" >&2
    stop="$(stop_daemon_process "$new_pid" 5 3)"
    case "$stop" in
        none) ;;
        stopped | killed)
            printf '  Stopped the new daemon (PID %s): %s\n' "$new_pid" "$stop" >&2
            ;;
        *)
            printf '  WARNING: could not stop the new daemon (PID %s): %s\n' "$new_pid" "$stop" >&2
            ;;
    esac
    return 1
}

# Launch a bundle through LaunchServices with an explicit PATH.
#
#   launch_app_bundle <bundle_dir> <launch_path> <log_path>
#
# The PATH the installing shell had is the PATH contract for every TBD process
# launched from this bundle; LaunchServices ignores LSEnvironment.PATH on a
# login relaunch, so pass it here too.
launch_app_bundle() {
    local bundle_dir="${1-}"
    local launch_path="${2-}"
    local log_path="${3:-/tmp/tbdapp.log}"

    if [ -z "$bundle_dir" ]; then
        echo "error: launch_app_bundle needs a bundle dir" >&2
        return 1
    fi
    require_restart_path "$launch_path" || return 1

    open --env "PATH=$launch_path" "$bundle_dir" --stdout "$log_path" --stderr "$log_path"
}

# Seed the saved tmux path with the installing shell's tmux.
#
#   seed_tmux_fallback <tbd_home>
#
# TBD runs no tmux. The leftover-tmux probe reads this file only for the name
# of the binary, to recognize a tmux server an earlier version started from a
# tmux of any name. Write it from this shell unless it already names a usable
# executable, so a path saved earlier survives. Never fails the install, and a
# shell with no tmux is not a problem: there is nothing to save.
# See docs/specs/2026-09-22-tmux-fallback-install-seeding-design.md.
seed_tmux_fallback() {
    local tbd_home="${1-}"
    if [ -z "$tbd_home" ]; then
        echo "error: seed_tmux_fallback needs a tbd home" >&2
        return 1
    fi
    local file="$tbd_home/tmux-executable-path"
    local saved=""
    if [ -f "$file" ]; then
        # Trim surrounding whitespace and newlines, as the Swift reader does.
        # An unreadable file counts as unusable; under set -e a failed read
        # must not abort the install.
        saved="$(cat "$file" 2>/dev/null)" || saved=""
        saved="${saved#"${saved%%[![:space:]]*}"}"
        saved="${saved%"${saved##*[![:space:]]}"}"
    fi
    if _is_absolute_regular_executable "$saved"; then
        return 0
    fi
    local found
    found="$(command -v tmux 2>/dev/null || true)"
    if ! _is_absolute_regular_executable "$found"; then
        echo "note: no tmux on PATH, so no tmux path was saved; TBD needs none" >&2
        return 0
    fi
    local unsaved="warning: could not save $found to $file; the leftover-tmux probe will recognize tmux only by the name tmux"
    # A directory at the file's path would swallow the mv below.
    if [ -d "$file" ] || ! mkdir -p "$tbd_home" 2>/dev/null; then
        echo "$unsaved" >&2
        return 0
    fi
    local tmp
    if ! tmp="$(mktemp "$file.tmp.XXXXXX" 2>/dev/null)"; then
        echo "$unsaved" >&2
        return 0
    fi
    if printf '%s' "$found" > "$tmp" && mv -f "$tmp" "$file"; then
        return 0
    fi
    rm -f "$tmp"
    echo "$unsaved" >&2
    return 0
}

# True when <path> is absolute and, after following symlinks, a regular file
# that is executable: what a saved tmux path has to name.
_is_absolute_regular_executable() {
    case "${1-}" in /*) ;; *) return 1 ;; esac
    [ -f "$1" ] && [ -x "$1" ]
}

# Echo the pid of the running app matching <pattern>, or nothing. Non-zero when
# no process matches.
app_process_pid() {
    local pattern="${1-}"
    local pid
    [ -n "$pattern" ] || return 1
    pid="$(pgrep -f "^${pattern}\$" 2>/dev/null | head -1)"
    [ -n "$pid" ] || return 1
    printf '%s\n' "$pid"
}

# MARK: - The CLI hard link

# Where an operator's `tbd` lives: the one install path restart.sh and update.sh
# re-link, and the default CLIInstaller (TBDShared) installs to from the app.
default_cli_install_path() {
    printf '%s\n' "$HOME/.local/bin/tbd"
}

# True when <tbd_home> is TBD's default home for <home>: empty (TBD_HOME
# unset); equal to <home>/tbd once one trailing slash is stripped; or, by
# `-ef`, the same file as <home>/tbd, such as a symlink to it. Any other
# TBD_HOME is a sandboxed instance, whose builds must not re-point the
# developer's global `tbd`.
#
#   is_default_tbd_home <tbd_home> <home>
is_default_tbd_home() {
    local tbd_home="${1-}" default_home="${2-}/tbd"
    [ -z "$tbd_home" ] && return 0
    [ "${tbd_home%/}" = "$default_home" ] && return 0
    [ "$tbd_home" -ef "$default_home" ]
}

# Re-link an existing <install_path> (default_cli_install_path for both
# callers) to <new_cli>, the TBDCLI beside the daemon the caller just started.
# The app compares the install against that same file at launch, so after this
# it finds the CLI current and has nothing to ask. restart.sh and update.sh
# both call it, each right after starting a daemon from a build.
#
# Only when the operator already installed one, as a regular file: creating it
# here would be a gesture they never made, and a symlink there is theirs (or a
# legacy install the app offers to replace). A hard link for the same reason
# the app uses one: the target keeps working when a build directory goes away.
# Nothing happens when <new_cli> is not executable, or when <install_path> is
# already a link to it.
#
# Never destructive. A bare `ln -f` over <install_path> unlinks the old file
# before it links the new one, so a link that then fails (a build on another
# volume, say) would delete a working `tbd` on every restart. Instead the new
# link goes to a hidden sibling first, and `mv` renames it over the install
# path in one step; on any failure the sibling is removed and the old file
# stays as it was. A directory at the sibling's name is left alone and stops
# the relink. The sibling's name is fixed, `.<name>.tbd-install`, the same
# one CLIInstaller.stagingPath (TBDShared) uses, so a leftover from a crash
# here or in the app is replaced by the next install from either side.
#
# Prints one line saying what it did, for the caller to print or log, and
# nothing when it did nothing. A failure's line carries the error ln or mv
# gave, because that is the fix: a cross-volume link fails the same way from
# the app's installer. Always returns 0: a CLI it could not re-link must not
# fail an install that otherwise succeeded, and the app checks the CLI again
# at its next launch.
#
#   relink_installed_cli <install_path> <new_cli>
relink_installed_cli() {
    local install_path="${1-}" new_cli="${2-}" staging reason
    if [ ! -f "$install_path" ] || [ -L "$install_path" ] || [ ! -x "$new_cli" ]; then
        return 0
    fi
    # Already current. Besides saving the work, this keeps the rename below
    # from ever seeing two links to one file, which mv refuses and rename(2)
    # treats as nothing to do, leaving the sibling behind.
    if [ "$install_path" -ef "$new_cli" ]; then
        return 0
    fi
    staging="$(dirname "$install_path")/.$(basename "$install_path").tbd-install"
    # Clear a leftover sibling first, and link only to a name that is then
    # free: `ln` given an existing directory, or a symlink to one, puts the
    # link inside it. `rm -f` removes a file or a symlink without following
    # it and leaves a directory, which then stops the relink here.
    rm -f "$staging" 2>/dev/null || true
    if [ -e "$staging" ] || [ -L "$staging" ]; then
        printf 'WARNING: could not refresh %s, left it as it was: %s is in the way\n' "$install_path" "$staging"
        return 0
    fi
    if ! reason="$(ln "$new_cli" "$staging" 2>&1 >/dev/null)"; then
        reason="${reason:-ln failed}"
    elif ! reason="$(mv -f "$staging" "$install_path" 2>&1 >/dev/null)"; then
        reason="${reason:-mv failed}"
    else
        printf 'refreshed %s\n' "$install_path"
        return 0
    fi
    rm -f "$staging" 2>/dev/null || true
    printf 'WARNING: could not refresh %s, left it as it was: %s\n' "$install_path" "${reason//$'\n'/ }"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "error: source this helper from restart.sh, update.sh, or their test harnesses" >&2
    exit 64
fi
