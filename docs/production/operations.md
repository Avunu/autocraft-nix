---
title: Operations
description: Logs, backups, restore, upgrades, secret changes and troubleshooting for an AutoCraft server on NixOS.
order: 6
tags: [operations, backup, restore, upgrade, troubleshooting]
updated: 2026-12-22
---

## Logs

```sh
systemctl status autocraft-dashboard autocraft-runner autocraft-periodic
journalctl -u 'autocraft-*'
```

## Backups

`autocraft-backup.timer` runs upstream's `deploy/backup.sh` daily (`backup.calendar`). It writes `daily-<TIME>.db.zst` into `/var/lib/autocraft/backups` and keeps the newest `backup.keep` (7). To take one now:

```sh
sudo systemctl start autocraft-backup.service
```

The snapshots are on the same disk as the database. Copy them elsewhere yourself, and keep `session_key` with them: without it the App keys stored in the database cannot be read.

## Restore

Stop the services, replace the database, and start them again:

```sh
sudo systemctl stop autocraft.target
sudo -u autocraft sh -c 'cd /var/lib/autocraft && rm -f mirror.db-wal mirror.db-shm && zstd -dfc backups/daily-<TIME>.db.zst > mirror.db'
sudo systemctl start autocraft-dashboard autocraft-runner autocraft-periodic
```

## Upgrade and roll back

```sh
nix flake update autocraft-nix
sudo nixos-rebuild switch
```

The server changes its database schema as it starts. Take a backup first.

A NixOS rollback brings back the previous build, but not the previous database. Upstream leaves the tables and triggers that newer code added in place. If the older build does not work with them, restore the backup you took.

## Change a secret

With `secretFiles`, the JSON is assembled when `autocraft-secrets` starts, so a changed value needs a restart. It restarts the services too:

```sh
sudo systemctl restart autocraft-secrets.service
```

With `secretsFile`, restart the services:

```sh
sudo systemctl restart autocraft-dashboard autocraft-runner autocraft-periodic
```

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| Evaluation fails: "set exactly one of secretsFile and secretFiles" | Both or neither are set. |
| Evaluation fails: "mainfix can only be switched on by a person on the dashboard" | Set `mainfix` to `false` or `null` and switch it on in the dashboard. |
| Nothing is triaged or reviewed | The pipeline is off. Set `pipeline = "on"`, or switch it on in the dashboard. |
| Items are triaged but nothing is reviewed or fixed | Reviews need the [pods](pods.md): set `services.autocraft.pods.enable = true`. |
| Work waits and no model call is made | No [Task Runner](task-runner.md) is ready. |
| `autocraft-repos` logs `could not track` | The App is not installed on that repository, or GitHub did not answer. It retries every 5 minutes. |
| Webhook deliveries answer 401 | The App's webhook secret differs from `github_app_webhook_secret`, or none is set. |
| Sign-in fails at GitHub with a redirect URI error | The App's callback URL is not exactly `<BASE_URL>/auth/callback`. |
| The Task Runner's service does not start | It has no credential yet. Run `autocraft login`, then `autocraft doctor`. |
