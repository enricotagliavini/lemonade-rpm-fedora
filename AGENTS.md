# AGENTS.md — how to work in this repo

This repo is a **layered** RPM build tree for [Lemonade](https://github.com/lemonade-sdk/lemonade),
a lightweight local LLM server. It mirrors upstream [`abn/lemonade-rpm`](https://github.com/abn/lemonade-rpm)
(Fedora RPM packaging for Lemonade) while carrying our own changes as small, reviewable patches.

Read this before editing anything beyond trivial typos.

## Layered model (the whole point)

The root working tree is a *combination* of two things:

1. **Pristine upstream** — held in the `original-sources/` git submodule. This is the source of truth.
   Whatever upstream tracks is what we start from.
2. **Our patches** — flat `<NNNN>-<file>.diff` files in `patches/`, applied on top of #1 in sorted order.

`tools/sync.sh` reconciles these two into the checked-out root tree and commits the delta; it never
pushes and never rewrites history.

Because of this, the files you see in the working tree may differ from the last commit even without an
edit — they're the result of materializing upstream + applying patches. Treat `git log`/`git diff` with
that in mind.

## Directory layout

| Path | What it is | Notes |
| --- | --- | --- |
| `.gitignore` | Ignores build output / cache. | |
| `.gitmodules` | Declares the `original-sources` submodule. | Keep it in sync with reality. |
| `sources/` | Recorded SHA512 digests of built tarballs. | Mirrored into the spec's `Source0`. |
| `original-sources/` | **Submodule.** Pristine upstream RPM sources. | Never edit files inside it directly. |
| `patches/` | Our layered patches (`<NNNN>-<file>.diff`). | One patch per differing file, numbered ascending. |
| `tools/sync.sh` | The carry-over sync loop. | Fetch → materialize → apply patches → commit. |
| `tools/regen-patch.sh` | Regenerate a stale patch from the working tree. | Run after `sync.sh` reports one stale. |

## Tools

### `tools/sync.sh`

Reconciles upstream + our patches and commits the delta. Four phases:

1. **Fetch + advance** the `original-sources` submodule to the latest `main` tip, bumping the recorded
   submodule pointer when it moves.
2. **Materialize** the root by copying every file `original-sources` tracks into the working dir
   (`cp -f`, so the submodule's own `.git` file is left untouched).
3. **Re-apply** each patch in `patches/` (sorted) with `git apply`. Fails fast via a structured report
   if any patch no longer applies cleanly against the new upstream context.
4. **Stage + commit** only the known dist-git files (`DISTGIT_FILES`) plus `patches/` and the submodule
   pointer, so stray/untracked files are never committed. Reports "up-to-date" if nothing changed.

Facts worth internalizing about `sync.sh`:
- It computes `ROOT_DIR` from its own location, then operates on relative paths.
- `DISTGIT_FILES` (in the static config) lists exactly which root files get committed. Add or remove a
  tracked file type there and it will be picked up automatically on the next run — but don't forget to
  update it, or the change won't sync.
- On a stale patch it writes `tools/.sync-failure.json` (git-ignored) and exits non-zero WITHOUT
  committing. Fix the patch, then re-run.

### `tools/regen-patch.sh`

Regenerates patches from your *current* edited working tree. On success it is read-only w.r.t. the real
tree: it only writes the regenerated patch file(s). If the current patch doesn't parse it errors out
without truncating it.

Usage:
- `./tools/regen-patch.sh patches/0001-my-change.diff` — regenerate one named patch (baseline = prior
  state of that file without the old hunk).
- `./tools/regen-patch.sh` (no arg) — refresh every existing patch against pristine upstream.
- `--to <dir>` — write regenerated patches elsewhere for inspection instead of overwriting them.

How it works: it rebuilds a pre-patch baseline (pristine upstream + surviving patches), diffs it against
the working tree, and emits one patch per differing file. New files with no patch yet are skipped unless
you name them explicitly. After emitting it self-verifies that applying the generated patches to a fresh
baseline reproduces your working tree exactly — it refuses to trust a patch that doesn't.

Patch naming convention: `<NNNN>-<file>.diff`, zero-padded number ascending, e.g.
`0001-lemonade.spec.diff`. Files under subpaths keep their real path inside the patch's `a//b/` headers.

## Workflow when making a change

1. Edit the file in the working tree (this is where materialized upstream + patches land).
2. Run `./tools/regen-patch.sh patches/<name>-<file>.diff` to record it as a patch.
3. Run `./tools/sync.sh` to apply the patch set and commit.
4. If step 3 fails with a stale-patch report, read it, adjust the edit so its context matches upstream,
   and go to step 2. Never hand-edit files inside `original-sources/`; never push here — there's no remote
   configured, push once the delta is finalized.

## Building / testing

RPMs build via tito inside the rpmbuilder container (see `README.md`). There is no unit-test suite for
the sync loop itself; verify packaging changes by running `sync.sh` end-to-end after editing.

## Conventions & rules

- Keep our patch set minimal; each patch focused on one file/change.
- Don't duplicate logic between `sync.sh` and `regen-patch.sh`; if shared behavior appears, propose the
  abstraction before implementing it.
- Keep `sources/`, `lemonade.spec`, and sync.sh's `DISTGIT_FILES` consistent: when any of them moves, update all affected places together.
- To tell "ours" from "upstream": check `git submodule status` and whether a file lives in `patches/` vs
  `original-sources/`.
