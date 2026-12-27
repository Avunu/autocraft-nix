---
title: Reviews, fixes and builds
description: Run AutoCraft's workspaces and builds as containers on the server itself, without Kubernetes.
order: 5
tags: [server, pods, crun, review, build]
updated: 2026-12-26
---

Upstream does every review, fix and build in a "workspace pod" that it starts through the Kubernetes API. Without a cluster it triages and does nothing else. `services.autocraft.pods` provides those pods on the server's own machine, with no cluster, registry or container daemon.

```nix
services.autocraft.pods = {
  enable = true;
  cpus = 4;          # for all pods together
  memoryMB = 8192;   # for all pods together
  workspaceSlots = 2;
};
```

> [!IMPORTANT]
> This also switches on upstream's item core (`autocraft-server core on`), which does the reviews. The switch migrates the live items first. Take a database snapshot before the first start with it, or set `itemCore = false` and switch it on yourself when you are ready.

A Task Runner still makes every model call. The pods hold the source tree that the model reads and changes, and run its commands.

## How it works

`autocraft-pods` is a small service that answers the Kubernetes API calls AutoCraft makes, on `127.0.0.1:8982`, over TLS with a token made at each start. It runs a pod's containers with [crun](https://github.com/containers/crun). AutoCraft finds it as it would find a cluster, so no upstream code is patched.

`autocraft-setup` declares it as the build environment `pods`. To see it:

```sh
sudo autocraft-server envs list
journalctl -u autocraft-pods     # each pod's start and end
```

## What a pod can do

| | |
| --- | --- |
| User | uid 10001, no capabilities, no new privileges, Docker's default seccomp profile |
| Files | a read-only root, the Nix store read-only, and its own volumes |
| Network | none for a review, a session's commands and a build's steps. A step that downloads dependencies reaches the public internet over IPv4, and no private address or address of the host |
| Limits | memory, CPU, processes, time, and disk (checked every 30 seconds) |

> [!NOTE]
> A pod can read the whole Nix store. As on any NixOS host, keep secrets out of it.

Builds and downloads need `/dev/net/tun`. In a NixOS container, set `enableTun = true`. Reviews, and the commands a session runs offline, work without it.

## Toolchains

Commands and builds run in environments that Nix builds, named as upstream names its images:

- a repository with a `pnpm-lock.yaml` gets the nearest `node-<major>`;
- every other repository gets `rust-stable`, whatever its language. Here it also has Node, Python, PHP, a C compiler and Nix linters.

Add what your repositories' checks need:

```nix
services.autocraft.pods.toolchains.rust-stable.packages = [ pkgs.go ];
```

## Limits of this setup

- Rust dependencies are not downloaded: upstream fetches them only through a crate mirror. Repositories that vendor their crates build.
- Upstream's warm build cache and its Postgres service for build steps are not available.
- Restarting `autocraft-pods` ends the running pods. Their volumes stay, and AutoCraft starts them again.
