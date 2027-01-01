---
title: Repository layout
description: Where each part of autocraft-nix lives, how to work on it, and what CI checks.
order: 3
tags: [reference, contributing, ci]
updated: 2026-12-28
---

## Layout

| Path | What it holds |
| --- | --- |
| `flake.nix` | The inputs and every output. The two upstreams are pinned here by commit. |
| `pkgs/` | The packages. |
| `modules/` | The three NixOS modules, and `pods.nix`, a part of the server's. |
| `patches/` | The changes carried against each upstream. See its [README](../../patches/README.md). |
| `lib/patches.nix` | Reads a patch directory. |
| `lib/pod-images.nix` | The root filesystems of the workspace pods. |
| `tests/` | One NixOS VM test per module, the test of `jev`, and the throwaway GitHub App they use. |
| `.github/` | CI, Dependabot, releases and the repository settings as data (`repo-policy/`). |

## Working on it

```sh
direnv allow              # or: nix develop
nix fmt                   # format the Nix files
nix flake check           # the flake checks CI runs, VM tests included
prek run --all-files      # the hooks CI's lint job runs
```

The VM tests need KVM.

## Move an upstream

`upstream-update.yml` does this every day and keeps [a pull request](releases.md#the-upstream-pins) for each upstream. By hand:

1. Run `nix run .#autocraft-update -- autocraft`, or `craft-repo-status-app`. It takes the newest commit of upstream's `main` that passed upstream's own checks; add a commit to choose one yourself. It refuses if a carried patch no longer applies.
2. Read upstream's changes to the files this repository repeats by hand, and carry them into the modules, the pods and these pages. They are `package.json`, `deploy/`, `docs/operations.md`, `src/github/app.ts`, `src/build/kube-api.ts` and the pod specs (`src/build/pods.ts`, `src/build/workspace-pods.ts`).
3. Run `nix flake check`.

The server and the Task Runner are built from the same commit.

## What CI checks

`nix flake check` covers:

- `nix-lint` (nixfmt-rs, statix, deadnix), `shared-config`, and nix-devops's convention checks `ci-pins`, `dependabot` and `check-names`;
- `workflows`: actionlint and zizmor over `.github`;
- `jev`: the `jev` command, started by upstream's own code, against a stand-in for TypeSafe's API;
- `server`: a VM running the server offline. It checks the secrets file, the declared settings, `jev` and its key, that the processes stay up, sign-in, signed webhooks and the backup;
- `pods` and `pods-nested`: the workspaces, on a machine and in a NixOS container. Upstream's own Kubernetes client and pod specs run against `autocraft-pods`: what a pod may reach, its limits, and its end. Then AutoCraft itself opens a workspace, works in it, and runs a build task. An upstream commit that needs more of the API fails here;
- `task-runner`: a VM running the server and a Task Runner, with upstream's stand-in for Claude. It checks the login, `autocraft doctor`, one call, and what the sandbox can read;
- `repo-status`: a VM with no route to GitHub. It checks the failure path, the published files and the page;
- `autocraft-update` and `upstream-update`: the command that moves an upstream, and the script that keeps its pull request, against fakes.

Pull requests need `lint`, `flake` and `pr-policy` to pass. Commits follow [Conventional Commits](https://www.conventionalcommits.org/), as `committed.toml` defines them.
