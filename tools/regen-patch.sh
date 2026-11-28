#!/usr/bin/env bash
#
# regen-patch.sh -- regenerate a stale patch from the patched working tree.
#
# Use it after `tools/sync.sh` fails on a patch. Full loop:
#
#   1. ./tools/sync.sh                 # fails fast, emits a structured report
#   2. edit the working tree to the new intent. At this point original-sources is
#      already at the new commit and the stale patch was NOT applied, so your
#      edits sit on top of pristine original-sources + the surviving (earlier) patches.
#   3. ./tools/regen-patch.sh patches/0001-lemonade.spec.diff
#      -> writes one patch per differing file capturing "pristine upstream ->
#         your edits". Files already in the pre-patch baseline that match the
#         working tree are skipped, so in the common single-file case this
#         rewrites just that one patch.
#   4. ./tools/sync.sh                 # verifies the regenerated patch(es) apply
#
# Overall logic, in three phases: (1) reconstruct the pre-patch baseline,
# (2) diff it against your edited working tree writing one patch per differing
# file, (3) apply every generated patch to a fresh baseline copy and confirm the
# whole tree reproduces your edits.
#
# The pre-patch baseline is reconstructed in a temporary directory from pristine
# original-sources + the patches that sort *before* the target, so earlier changes are
# accounted for and your in-progress edits are never clobbered. The baseline is
# deliberately NOT `HEAD` (HEAD still carries the old, now-replaced patch),
# which would double-apply the stale hunk.
#
# This script is read-only with respect to the real tree: on success it only
# writes the new patch file (default: overwriting the stale patch, which is
# still recoverable from git history); if the current patch does not parse it
# errors out WITHOUT truncating it.
#
set -euo pipefail

# ---- static config ----------------------------------------------------------
# Repo root and the paths we operate on. ROOT_DIR is always absolute; the other
# paths are resolved relative to it.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

UPSTREAM_PATH="original-sources"   # pristine dist-git submodule (source of truth)
PATCH_DIR="patches"          # our layered patch set
# Absolute path to patches/. `git -C <dir> apply <patch>` resolves the patch
# file path relative to <dir> (its own cwd), not the process cwd, so we hand it
# an absolute path to find the file itself; its internal a//b/ paths then apply
# correctly against <dir>'s tree.
ABS_PATCH_DIR="$(cd "$PATCH_DIR" && pwd)"
# When set, refresh every existing patch (baseline = pristine upstream) instead
# of a single named target. Brand-new files with no patch yet are skipped
# (see emit_patches); add those explicitly by passing a patch as the argument.
REGEN_ALL=0

# ---- small helpers ----------------------------------------------------------

# Print usage and exit (2 = command-line misuse).
usage() {
    cat >&2 <<USAGE
usage: tools/regen-patch.sh [patch] [--to <output-dir>]

Regenerate the patch(es) that carry our changes over a stale Fedora upstream.
Run it after tools/sync.sh fails on a patch; the working tree should already
hold the new intent. This script does not fetch or move the submodule.

Arguments:
  [patch]   path to a stale patch under patches/ to regenerate. When omitted,
            refresh every EXISTING patch (the baseline is pristine upstream);
            files with no patch yet are skipped — add those explicitly.

Options:
  --to      write the regenerated patch(es) here instead of overwriting them
            in patches/ (default: patches/). Handy to inspect before committing.

Examples:
  # Regenerate the patch that carries lemonade.spec (rewrites 0001 in place).
  ./tools/regen-patch.sh patches/0001-lemonade.spec.diff

  # Add a patch for a new file (tracked in original-sources, no patch yet): pass any
  # existing patch as the target so a baseline is built; the new file is
  # numbered after the highest existing patch, e.g. 0003-ggml.h.diff.
  ./tools/regen-patch.sh patches/0002-.gitignore.diff

  # Refresh every existing patch in one shot, for convenience.
  ./tools/regen-patch.sh
USAGE
    exit 2
}

# Print an error to stderr and exit (1 = runtime failure).
die() {
    echo "regen-patch.sh: $*" >&2
    exit 1
}

# Parse arguments into the global PATCH (stale patch path) and TO (optional
# output directory). Errors out on misuse.
parse_args() {
    PATCH=""
    TO=""
    REGEN_ALL=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --to) [ $# -ge 2 ] || die "--to needs a path"; TO="$2"; shift 2 ;;
            --) shift; break ;;
            -h|--help) usage ;;
            -*) die "unknown option $1" ;;
            *) [ -z "$PATCH" ] && PATCH="$1"; shift ;;
        esac
    done
    # No positional argument: regenerate ALL existing patches (convenience).
    # Use an if, not a `test && assign`, so parse_args returns 0 when PATCH is
    # set — a non-zero function return would trip set -e on the call in main.
    if [ -z "$PATCH" ]; then
        REGEN_ALL=1
    fi
}

# Resolve a path relative to the repo root into an absolute one. Needed wherever
# we hand a path to `git -C <dir>`: that resolves the argument against <dir>, not
# the process cwd, so a relative path would point at the wrong location.
absolutize() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *)  printf '%s/%s' "$ROOT_DIR" "$1" ;;
    esac
}

# ---- patch-numbering --------------------------------------------------------

# Echo the numeric prefix of an existing patch file named <num>-<file>.diff in
# patches/, or return non-zero if that file has no patch yet. The naming
# convention is <number>-<tracked-file>.diff.
patch_num_for_file() {
    local f="$1" p num stem
    for p in "$PATCH_DIR"/*; do
        [ -e "$p" ] || continue
        p="$(basename "$p")"
        case "$p" in [0-9]*-*.diff) : ;; *) continue ;; esac
        num="${p%%-*}"
        stem="${p#*-}"; stem="${stem%.diff}"
        [ "$stem" = "$f" ] && { printf '%s' "$num"; return 0; }
    done
    return 1
}

# Echo the highest numeric prefix currently in patches/ (0 when empty).
find_max_patch_num() {
    local p num max_num=0
    for p in "$PATCH_DIR"/*; do
        [ -e "$p" ] || continue
        p="$(basename "$p")"
        case "$p" in [0-9]*-*.diff) : ;; *) continue ;; esac
        num="${p%%-*}"
        if [ "$((10#$num))" -gt "$max_num" ] 2>/dev/null; then max_num="$((10#$num))"; fi
    done
    printf '%s' "$max_num"
}

# ---- baseline reconstruction ------------------------------------------------

# Print every FILE tracked in the upstream submodule whose mode is 100644
# (regular files), one path per line. Nested submodules are gitlinks (mode
# 160000); they are opaque boundaries here, so like the parent repo's own .git
# they are skipped rather than flattened-copied into the baseline nor diffed as
# flat patches. `ls-files --stage` prints "<mode> <sha> ...<TAB><path>", so the
# path is everything after the first TAB and may safely contain spaces.
tracked_files() {
    local line path
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "${line%% *}" in
            100644) : ;;
            *)      continue ;;
        esac
        path="${line#*$'\t'}"
        # Exclude things this fork keeps locally rather than carrying over from
        # upstream: the `.agents/` and `.tito/` directories above (their repo
        # lives here / is managed by tito), plus `.gitmodules`, which names THIS
        # repo's own submodule ("original-sources") and therefore can never match
        # any upstream version. Like the others it must never enter the baseline
        # nor become a patch (see tools/sync.sh materialize_root for parity).
        case "$path" in
            .agents/*|.agents|.tito/*|.tito|.gitmodules) continue ;;
        esac
        printf '%s\n' "$path"
    done < <(git -C "$UPSTREAM_PATH" ls-files --stage)
}

# Materialize pristine original-sources into <dest>: copy every regular file the
# submodule tracks. Gitlinks are excluded by tracked_files(), so only real files
# land here and the submodule's own .git file is untouched (a plain cp -a would
# clobber it).
materialize_pristine() {
    local dest="$1" f
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        mkdir -p "$dest/$(dirname "$f")"
        cp -f "$UPSTREAM_PATH/$f" "$dest/$f"
    done < <(tracked_files)
}

# Build the pre-patch baseline in <dest>: materialize pristine original-sources, then
# apply the surviving patches in sorted order. In the explicit (single-target)
# path every patch is applied except the target, so the baseline matches the
# state just before it and the target's old hunk is not re-applied. In the
# no-argument regen-all path (REGEN_ALL) every patch is skipped, so the baseline
# is pristine upstream; because each tracked file is owned by exactly one patch,
# this yields identical per-file diffs and lets a patch be refreshed without
# naming it.
build_baseline() {
    local dest="$1" p
    materialize_pristine "$dest"
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ "$REGEN_ALL" = 1 ] && continue
        [ -n "$PATCH" ] && [ "$p" = "$(basename "$PATCH")" ] && continue
        if ! git -C "$dest" apply "$ABS_PATCH_DIR/$p"; then
            die "patch $p did not apply to the baseline (the committed patch set is itself broken?)"
        fi
    done < <(ls -1 "$PATCH_DIR" | sort)
}

# ---- emit & verify ----------------------------------------------------------

# For <file>, diff <base> against the working tree and, if it differs, write
# <out_dir>/<num>-<file>.diff. Echo the patch path on success and return 0;
# return 1 (no output) when the files are identical; exit non-zero on error.
# Runs in a command substitution (see emit_patches), so it must not rely on any
# state it sets — the patch file it writes is on the real filesystem, so it
# persists, and its path is returned via stdout.
gen_patch_for() {
    local f="$1" out_dir="$2" num="$3" base="$4" diff_file rc=0
    diff_file="$(mktemp)"
    # rc=1 => differs (emit); rc=0 => identical (skip); rc>1 => error.
    diff -u -L "a/$f" -L "b/$f" "$base/$f" "$ROOT_DIR/$f" >"$diff_file" 2>/dev/null || rc=$?
    if [ "$rc" -gt 1 ]; then
        rm -f "$diff_file"; die "diff error on $f (rc=$rc)"
    fi
    if [ "$rc" -ne 1 ]; then
        rm -f "$diff_file"; return 1
    fi
    mkdir -p "$out_dir"
    # Flatten the tracked path into a single filename (e.g. .tito/tito.props ->
    # .tito-tito.props) so the patch stays a flat file in OUT_DIR; the real path is
    # preserved in the patch's a//b/ headers below.
    local flat="${f//\//-}"
    local out="$out_dir/${num}-${flat}.diff"
    mv "$diff_file" "$out"
    printf '%s' "$out"
}

# Return 0 (true) when <base>/<f> differs from the working-tree copy of <f>, or
# non-zero when they are identical. Reuses the same unified-diff invocation as
# gen_patch_for() so there is one comparison implementation; we only need to know
# whether output was produced, hence the redirect to /dev/null. Drives the
# "skipped" notice below so an unmodified tracked file that simply has no patch
# yet is never reported as needing one. Sets no persistent state.
file_differs_from_baseline() {
    local f="$1" base="$2" rc=0
    diff -u -L "a/$f" -L "b/$f" "$base/$f" "$ROOT_DIR/$f" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ]
}

# Iterate every tracked file, assign each its patch number, and emit one patch
# per differing file. Collected patch paths go into the global `generated`
# array, which main reads back. Numbering happens here in the running shell (not
# a subshell) so the increment below persists across iterations.
emit_patches() {
    local out_dir="$1" baseline="$2" f existing num out
    generated=()
    generated_files=()
    skipped_new=0
    for f in $TARGET_FILES; do
        [ -n "$f" ] || continue
        case "$f" in
            README.md|*README.md) continue ;;   # maintained locally; never carried as a patch
            .agents/*|.agents|.tito/*|.tito) continue ;;   # excluded: kept as local dirs, never carried as patches
        esac
        # Number: reuse an existing patch's prefix for this file, otherwise append
        # after the highest existing number. Only consume a new number once a patch
        # is actually emitted (see below), so skipped files leave no gap in the run.
        existing="$(patch_num_for_file "$f" 2>/dev/null)" || true
        if [ -n "$existing" ]; then
            num="$(printf '%04d' "$((10#$existing))")"
        else
            # Brand-new file with no patch yet: only emitted in the explicit
            # (single-target) path. The no-argument regen-all path refreshes
            # existing patches only; new patches must be added explicitly.
            if [ "$REGEN_ALL" = 1 ]; then
                # Only count files that ACTUALLY differ from pristine upstream;
                # an unmodified tracked file without a patch yet (e.g. .gitignore)
                # must not be reported as needing an explicit first patch.
                if file_differs_from_baseline "$f" "$baseline"; then
                    skipped_new=$((skipped_new + 1))
                fi
                continue
            fi
            num="$(printf '%04d' "$next_num")"
        fi
        if out="$(gen_patch_for "$f" "$out_dir" "$num" "$baseline")"; then
            generated+=("$out")
            generated_files+=("$f")
            if [ -z "$existing" ]; then
                next_num=$((next_num + 1))
            fi
        fi
    done
}

# Apply every generated patch to a fresh copy of the baseline and confirm the
# whole tree reproduces the edited working tree. Return 0 on a match.
verify_against_working_tree() {
    local check="$1" g f bad=0
    cp -a "$BASELINE/." "$check/"
    for g in "${generated[@]}"; do
        if ! git -C "$check" apply "$(absolutize "$g")"; then
            echo "regen-patch.sh: FAILED — $(basename "$g") does not apply to the pre-patch baseline:" >&2
            git -C "$check" apply "$(absolutize "$g")" 2>&1 | sed 's/^/    /' >&2
            return 1
        fi
    done
    for f in "${generated_files[@]}"; do
        [ -n "$f" ] || continue
        if ! cmp -s "$check/$f" "$ROOT_DIR/$f"; then
            echo "regen-patch.sh: mismatch after applying generated patch to $f" >&2
            bad=1
        fi
    done
    [ "$bad" -eq 0 ]
}

# Ensure the pristine upstream submodule is usable before we touch it. It must
# exist and be checked out at the commit recorded by the parent repo; otherwise
# `git -C original-sources ...` fails and there is nothing left to diff against. We
# read `git submodule status`, whose first column encodes each submodule's state:
# ' ' up-to-date, '-' not cloned yet, '+' detached/changed, 'U' conflict. For '-'
# we clone it (after telling the user); for '+'/'U' we abort clearly; for ' ' we
# fall through straight to regenerating. IFS is set to newline so a literal
# leading space is preserved — plain `read` would eat it and make '-'
# indistinguishable from an empty marker.
ensure_submodule_ready() {
    local line ch
    while IFS=$'\n' read -r line; do
        [ -z "$line" ] && continue
        ch="${line:0:1}"
        case "$ch" in
            ' ') : ;;                                                 # initialized, on commit
            '-') echo "regen-patch.sh: $UPSTREAM_PATH is not cloned yet; initializing it now..." >&2
                 git submodule update --init || die "failed to initialize $UPSTREAM_PATH."
                 return 0 ;;                                          # only one submodule
            '+') die "$UPSTREAM_PATH is checked out at a different commit than the parent records." ;;
            'U') die "$UPSTREAM_PATH has unresolved merge conflicts; resolve them before regenerating." ;;
            *)   die "unexpected \$UPSTREAM_PATH status in git submodule status ($ch)." ;;
        esac
    done < <(git submodule status)
}

# ---- main -------------------------------------------------------------------
#
# Flow: ensure the upstream submodule is ready -> reconstruct the pre-patch
# baseline -> validate the target files -> emit one patch per differing file ->
# self-verify that the patches reproduce the edited working tree.
main() {
    parse_args "$@"
    ensure_submodule_ready
    # Files carried over as patches = every regular file tracked in the pristine
    # submodule. Deriving this from the submodule (not the patch headers) lets a
    # patch freely gain or lose files on regen; gitlinks are excluded via
    # tracked_files(). Computed up front so we can validate an explicitly-named
    # target (below) against the set of files we actually manage.
    TARGET_FILES="$(tracked_files)"
    [ -n "$TARGET_FILES" ] || die "no tracked files in $UPSTREAM_PATH — nothing to diff."

    if [ "$REGEN_ALL" = 0 ]; then
        [ -n "$PATCH" ] || usage
        # Naming a patch that does not exist yet is how the FIRST patch for a file
        # is created (the common case: your first divergence from upstream). The
        # emit logic below assigns a fresh number for exactly this situation, so we
        # must not reject it here. But the name still has to refer to a real
        # tracked file, otherwise reject clearly instead of silently regenerating
        # unrelated patches.
        local patch_stem="" tf matched=0
        # Reduce the argument to the bare tracked-file path so it can be matched
        # against tracked_files(). Patches are named "<NNNN>-<file>.diff", mirroring
        # patch_num_for_file(): drop any directory prefix, then the "NNNN-" number,
        # then the ".diff" suffix (e.g. "patches/0001-lemonade.spec.diff" ->
        # "lemonade.spec").
        patch_stem="${PATCH##*/}"
        patch_stem="${patch_stem%.diff}"
        patch_stem="${patch_stem#*-}"
        while IFS= read -r tf; do
            [ "$tf" = "$patch_stem" ] && { matched=1; break; }
        done <<< "$TARGET_FILES"
        [ "$matched" = 1 ] || \
            die "cannot create a patch for '$patch_stem': it is not a tracked file in $UPSTREAM_PATH."
    fi

    # Where regenerated patches land: default is patches/ (each file rewrites its
    # own existing patch in place); --to <dir> stages them elsewhere for inspection.
    OUT_DIR="$PATCH_DIR"
    [ -n "$TO" ] && OUT_DIR="$TO"
    mkdir -p "$OUT_DIR"

    # Assign brand-new files numbers after the highest existing patch.
    next_num=$(( $(find_max_patch_num) + 1 ))

    BASELINE="$(mktemp -d)"
    CHECK=""
    cleanup() {
        [ -n "${BASELINE:-}" ] && rm -rf "$BASELINE"
        [ -n "${CHECK:-}" ] && rm -rf "$CHECK"
    }
    trap cleanup EXIT

    # Reconstruct the pre-patch baseline (pristine upstream, with surviving
    # patches applied — all but the target in the explicit path, none in the
    # no-argument regen-all path).
    build_baseline "$BASELINE"

    # Validate that every target file exists in both the baseline and the working
    # tree before we write anything, so a broken state fails clearly instead of
    # producing a corrupt patch.
    local f g skipped_new=0
    for f in $TARGET_FILES; do
        [ -n "$f" ] || continue
        [ -f "$BASELINE/$f" ] || die "'$f' is not in the pre-patch baseline — is it still tracked in $UPSTREAM_PATH?"
        [ -f "$ROOT_DIR/$f" ] || die "working tree has no $f — did you edit it before running this?"
    done

    # Emit one patch per differing file.
    emit_patches "$OUT_DIR" "$BASELINE"

    if [ "${#generated[@]}" -eq 0 ]; then
        if [ "$REGEN_ALL" = 1 ]; then
            # Refresh mode rewrites EXISTING patches only; files with no patch yet
            # are skipped even when they differ. So an uncommitted change is not
            # captured yet — tell the user how to create the first patch explicitly
            # rather than claiming there is nothing to regenerate.
            echo "regen-patch.sh: note — new patches must be created explicitly; to capture your changes, name the target:" >&2
            echo "    ./tools/regen-patch.sh patches/0001-lemonade.spec.diff" >&2
        else
            echo "regen-patch.sh: WARNING — nothing to regenerate: your working tree matches the pre-patch baseline." >&2
        fi
        exit 0
    fi

    echo "regen-patch.sh: wrote ${#generated[@]} patch(es):"
    for g in "${generated[@]}"; do
        echo "  $g"
    done

    # In the no-argument regen-all path, files with no patch yet are skipped.
    # Nudge the user to add those explicitly rather than silently dropping them.
    if [ "$REGEN_ALL" = 1 ] && [ "$skipped_new" -gt 0 ]; then
        echo "regen-patch.sh: note — skipped $skipped_new file(s) with no existing patch; add them explicitly, e.g.:" >&2
        echo "    ./tools/regen-patch.sh patches/0001-lemonade.spec.diff" >&2
    fi

    # Self-verify: apply every generated patch to a fresh baseline copy and confirm
    # the whole tree reproduces the edited working tree.
    CHECK="$(mktemp -d)"
    verify_against_working_tree "$CHECK" || die "generated patch(es) do not reproduce your edited working tree."
    echo "regen-patch.sh: verified — the generated patch reproduces your edited working tree."
}

main "$@"
