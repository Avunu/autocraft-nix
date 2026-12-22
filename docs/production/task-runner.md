---
title: Task Runner
description: Run an AutoCraft server's model calls on a maintainer's NixOS machine, under their own Claude Code login, in a sandbox.
order: 4
tags: [task-runner, nixos, claude-code, sandbox]
updated: 2026-12-22
---

The server makes no model calls. A Task Runner on a maintainer's machine claims them and runs each under that maintainer's own Claude Code login, in a bubblewrap sandbox. Upstream installs it as one file that updates itself. Here it is `packages.autocraft-task-runner`, the same file from the pinned commit, so keep the runner and the server on one version of autocraft-nix.

## Set it up

```nix
imports = [ inputs.autocraft-nix.nixosModules.task-runner ];

services.autocraft-task-runner = {
  enable = true;
  user = "alice";
  claudePackage = pkgs.claude-code; # or null: the claude on alice's PATH
};
```

It is a systemd user service of `user`, with lingering on, so it runs while the user is logged out. It starts once the runner holds a credential. The two logins are that user's to make, once:

```sh
autocraft login https://autocraft.example.com --runner   # approve the code on the Connect page
autocraft harness claude --config-dir                    # use ~/.claude's login, or pipe in a setup-token
autocraft doctor                                         # every line "ok"
systemctl --user start autocraft-task-runner
```

An operator can make the runner credential on the server instead of on the Connect page:

```sh
sudo autocraft-server remote token <LOGIN> | ssh <MACHINE> autocraft login <URL> --stdin
```

The logs are in `journalctl --user -u autocraft-task-runner`.

> [!WARNING]
> Do not run upstream's `autocraft service install`, `setup` or `update` on top of the module. They write a unit and a runner of their own.

## The sandbox on NixOS

Upstream's sandbox mounts the host's `/usr` and runs `/usr/bin/bwrap`, and NixOS has neither. [A carried patch](../../patches/README.md) lets the environment name what to use instead, and the package's wrapper sets it:

- `/usr` is a set of links to a shell, coreutils, git, grep, ripgrep and a few more tools.
- `/nix/store` and `/etc/static` are mounted read-only. The store holds everything those links and Claude Code load. `/etc/static` is where the links in `/etc/ssl` point.
- bubblewrap comes from nixpkgs and runs unprivileged, in user namespaces. The module asserts that they are allowed.

So any Nix-built `claude` runs in the sandbox, nixpkgs' wrapper script included. The sandbox sees the store, which is world-readable on the host anyway, but no home directory, `~/.ssh` or other files of the user.
