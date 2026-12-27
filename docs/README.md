---
title: autocraft-nix documentation
description: Run AutoCraft on NixOS, its Task Runner on a maintainer's machine, and a repository status page, with one Nix flake.
nav_title: Overview
order: 0
tags: [autocraft, nix, nixos, overview]
updated: 2026-12-22
---

autocraft-nix packages [AutoCraft](https://github.com/storytold/autocraft) as a Nix flake. AutoCraft mirrors the issues and pull requests of GitHub repositories, triages them, and can review, fix and merge them, with a web dashboard over all of it. The flake is built on [nix-devops](https://github.com/Avunu/nix-devops), like [samba-nix](https://docs.avunu.net/samba-nix/) and [rakazo-nix](https://docs.avunu.net/rakazo-nix/).

## Three jobs

| You want to | Use | Read |
| --- | --- | --- |
| run an AutoCraft server | `nixosModules.server` | [Getting started](getting-started.md), [Server](production/server.md) |
| have it review, fix and build | `services.autocraft.pods` | [Reviews, fixes and builds](production/pods.md) |
| run the server's model calls under your own Claude login | `nixosModules.task-runner` | [Task Runner](production/task-runner.md) |
| publish your repositories' releases, issues and pull requests | `nixosModules.repo-status` | [Repository status](production/repo-status.md) |

## What the server is

A dashboard, a pipeline runner and a periodic sync process run as systemd units over one SQLite database. They reach GitHub as a GitHub App you register. They make no model calls of their own: a Task Runner, on a machine where a maintainer is signed in to Claude Code, claims each call and returns the reply.

Upstream's own documentation describes what AutoCraft does: [operations](https://github.com/storytold/autocraft/blob/main/docs/operations.md) and the [pipeline](https://github.com/storytold/autocraft/blob/main/docs/pipeline.md). These pages cover what is different on NixOS.

## Pages

- [Getting started](getting-started.md): from a NixOS host to a signed-in dashboard.
- [GitHub App](production/github-app.md): its URLs, permissions, events and secrets.
- [Server](production/server.md), [Operations](production/operations.md), [Task Runner](production/task-runner.md) and [Repository status](production/repo-status.md): running each part.
- [Options](reference/options.md) and [Flake outputs](reference/outputs.md): what there is to set and to build.
- [Repository layout](reference/layout.md) and [Releases](reference/releases.md): for work on autocraft-nix itself.
