# lemonade-rpm

> Layered Fedora RPM packaging for [Lemonade](https://github.com/lemonade-sdk/lemonade),
> a lightweight, high-performance local LLM server.

This repository holds a **layered** RPM build tree for Lemonade. It mirrors the
upstream [`abn/lemonade-rpm`](https://github.com/abn/lemonade-rpm) packaging while
carrying our own changes as small, reviewable patches instead of editing the base package in place.

A **special thanks** to Arun Babu Neelicattu for creating and maintaing the lemonade-rpm repository.

## What is Lemonade?

A fast, easy-to-run local LLM server with a tidy API. See the
[upstream project page](https://github.com/lemonade-sdk/lemonade) for details.

## The layered model

The root working tree is a combination of two things:

1. **Pristine upstream** — held in the `original-sources/` git submodule. This is the source of truth.
2. **Our patches** — flat `<NNNN>-<file>.diff` files in [`patches/`](patches/) applied on top of #1.

`tools/sync.sh` reconciles those two into the checked-out tree and commits the result. Because divergences
are explicit patches, the base package stays identical to upstream and every change is easy to audit.

### Layout

| Path | Purpose |
| --- | --- |
| `original-sources/` | Git submodule holding pristine upstream RPM sources. Never edit inside it directly. |
| `patches/` | Our layered patches (`<NNNN>-<file>.diff`). |
| `sources/` | Recorded SHA512 digests of built source tarballs (mirrored into the spec's `Source0`). |
| `tools/sync.sh` | Fetch upstream, re-materialize the tree, apply patches, commit the delta. |
| `tools/regen-patch.sh` | Regenerate a patch after `sync.sh` reports one stale. |


## Build locally

RPMs are built with tito inside the rpmbuilder container:

```bash
fedpkg --release f44 mockbuild --enable-network
```

## Change carry-over workflow

Edit the file in the working tree, then record it as a patch so `sync.sh` can carry it over:

```bash
./tools/regen-patch.sh patches/0001-my-change.diff
./tools/sync.sh
```

If `sync.sh` stops because a patch is stale, read its structured failure report and regenerate just that
patch with `regen-patch.sh`, then re-run `sync.sh`.
