---
title: Flake outputs
description: The modules, packages and checks the autocraft-nix flake exports, and how its packages are built.
order: 2
tags: [reference, flake, packages]
updated: 2026-12-28
---

Everything is built for `x86_64-linux`.

## Modules

| Output | What it is |
| --- | --- |
| `nixosModules.server`, `.default` | The AutoCraft server, `services.autocraft`. |
| `nixosModules.task-runner` | A Task Runner, `services.autocraft-task-runner`. |
| `nixosModules.repo-status` | The status page, `services.craft-repo-status`. |

Each sets its package option to this flake's build.

## Packages

| Output | Commands |
| --- | --- |
| `packages.<system>.autocraft`, `.default` | `autocraft-server`, `craft-auto` |
| `packages.<system>.autocraft-jev` | `jev` |
| `packages.<system>.autocraft-pods` | `autocraft-pods` |
| `packages.<system>.autocraft-task-runner` | `autocraft` |
| `packages.<system>.autocraft-update` | `autocraft-update`, which [moves an upstream](layout.md#move-an-upstream) |
| `packages.<system>.craft-repo-status` | `craft-fetch`, `pr-fetch`, and the page under `share/craft-repo-status/ui` |

The other outputs are `checks`, `devShells.default` and `formatter`; see [Repository layout](layout.md).

## The server package

- It is built from upstream's two pnpm lock files, the server's and the dashboard's, with nix-devops's pnpm plan: one fixed-output fetch per tarball, one offline `--ignore-scripts` install per lock, and pnpm 11 from nixpkgs.
- The dashboard is built with `VITE_BRANDING=neutral`: the AutoCraft mark, and no ArtCraft files.
- It runs on Node 26, from source through type stripping, as upstream's image does.
- The prebuilt native modules (onnxruntime-node, and sharp with libvips) run as shipped. Patching the vendored libvips made sharp crash.
- The wrapper puts the runtime tools on `PATH`: gh, git, bubblewrap, sqlite3, curl, coreutils, tar, gzip, zstd and `script`. There is no Claude CLI: model calls go to Task Runners.
- The build imports every module the command line loads, and checks that the native modules load.

The closure is about 875 MiB; the output itself is 261 MiB, mostly `node_modules`.

## The status page packages

Only the two fetchers and the page are built, not the tray app or the Claude summaries. The page's own tests and the headless crates' tests run in the build.
