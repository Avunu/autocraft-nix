---
title: Server
description: What the server module runs on a NixOS host, how its declared settings apply, and where its state lives.
order: 3
tags: [server, nixos, systemd]
updated: 2026-12-22
---

`nixosModules.server` is upstream's systemd layout (`deploy/systemd`), run as one system user, `autocraft`, over one SQLite database. Stopping `autocraft.target` stops the services.

## Units

| Unit | What it does |
| --- | --- |
| `autocraft-secrets` | Only with `secretFiles`. Assembles `/run/autocraft/secrets.json` (0600). |
| `autocraft-setup` | Applies `identity`, `homeOwner`, `operators`, `mention` and `pipeline`. It only touches the database. If it fails, the services do not start. |
| `autocraft-dashboard` | The web UI, API, MCP and `/webhooks/github`, on `listen`. |
| `autocraft-runner` | The pipeline runner, and the worker API on `workerListen`. |
| `autocraft-periodic` | The sync with GitHub. |
| `autocraft-repos` | Tracks `trackedRepos` and sets their switches. It asks GitHub whether the App covers each one, so it runs after the dashboard, retries every 5 minutes, and holds nothing else down. |
| `autocraft-backup` and its timer | A daily snapshot of the database. |

## Declared settings

`autocraft-setup` and `autocraft-repos` run again whenever their settings change.

They only add. An operator or a repository removed from the configuration stays until you remove it:

```sh
sudo autocraft-server access remove <LOGIN>
sudo autocraft-server repos untrack <NAME>
```

A repository's switches are `defaultSwitches`, or its own entry in `repoSwitches`. A switch set to `null` is left as the database has it, so a change made on the dashboard stays. `mainfix` cannot be switched on from Nix: upstream allows that only for a person on the dashboard.

## The admin command

`autocraft-server` is on the system path. It runs with the services' settings, as the service user.

```sh
sudo autocraft-server access list
sudo autocraft-server repos list
sudo autocraft-server pipeline status
```

## Where the state is

| Path | What it holds |
| --- | --- |
| `/var/lib/autocraft/mirror.db` | The database. |
| `/var/lib/autocraft/backups` | The snapshots. |
| `/var/lib/autocraft/artifacts` | Build artifacts. |
| `/var/cache/autocraft` | Clones, checkouts, diffs and job logs. |

## Network

The dashboard (`listen`, `127.0.0.1:3005`) and the worker API (`workerListen`, `127.0.0.1:8981`) listen on loopback by default. The module opens no firewall ports. Put an HTTPS proxy in front of the dashboard, as [Getting started](../getting-started.md#5-put-https-in-front) shows. Task Runners reach the server through the dashboard's address.

## More settings

`environment` adds variables to every process, such as those in upstream's [operations page](https://github.com/storytold/autocraft/blob/main/docs/operations.md). Its values are world-readable in the Nix store, so put no secrets there.
