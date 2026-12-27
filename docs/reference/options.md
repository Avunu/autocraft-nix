---
title: Options
description: Every option of the server, Task Runner and repository status modules, with its default.
order: 1
tags: [reference, options]
updated: 2026-12-26
---

## Server: `services.autocraft`

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Run the server. |
| `package` | this flake's `autocraft` | The server package. |
| `user`, `group` | `autocraft` | Who the services run as. Another name has to exist already. |
| `baseUrl` | none, required | The public origin: `https`, no path. |
| `listen` | `127.0.0.1:3005` | `host:port` of the dashboard. TCP only. |
| `workerListen` | `127.0.0.1:8981` | `host:port` of the runner's worker API. |
| `trustProxy` | `1` | Proxies in front of the dashboard that add to `X-Forwarded-For`. 0 uses the socket address. |
| `secretsFile` | `null` | A JSON file of secrets. Set this or `secretFiles`, not both. |
| `secretFiles` | `{ }` | One file per field of that JSON. |
| `identity` | `"app"` | Whose GitHub access is used: `"app"`, the GitHub App, or `"box"`, the service user's own `gh` login. `null` leaves it as the database has it. |
| `homeOwner` | `null` | The GitHub owner whose repositories the instance is for. |
| `operators` | `[ ]` | GitHub logins with the operator role. Only added. |
| `mention` | `null` | The name after `@` in comments. `null`: the App's slug. |
| `pipeline` | `null` | `"on"` or `"off"`, the instance-wide switch. `null` leaves it as the database has it; a new one is off. |
| `trackedRepos` | `[ ]` | `owner/name` of each repository to track. Only added. |
| `defaultSwitches` | review on; fix, merge, mainfix off | The switches of a tracked repository. |
| `repoSwitches` | `{ }` | Switches per `owner/name`, in place of `defaultSwitches`. Each repository must be in `trackedRepos`. |
| `jev.apiKeyFile` | `null` | A file with a TypeSafe API key, for [Jev](../production/server.md#jev). `null`: Haiku does Jev's work. |
| `jev.package` | this flake's `autocraft-jev` | The `jev` command. |
| `environment` | `{ }` | More environment for every process. It is in the store: no secrets. |
| `backup.enable` | `true` | The daily database snapshot. |
| `backup.keep` | `7` | Snapshots kept. |
| `backup.calendar` | `*-*-* 03:20:00 UTC` | When, as a systemd calendar expression. |

### Pods: `services.autocraft.pods`

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Run [reviews, fixes and builds](../production/pods.md) in containers on this host. |
| `package` | this flake's `autocraft-pods` | The service that runs them. |
| `itemCore` | `true` | Switch on upstream's item core, which does the reviews. `false` leaves it as the database has it. |
| `port` | `8982` | The loopback port of the service. |
| `cpus` | `4` | CPUs all pods may ask for together, and the most one may use. |
| `memoryMB` | `8192` | Memory for all pods together. A pod that does not fit waits. |
| `workspaceSlots` | `2` | Workspaces at once. |
| `workspace.memoryMB` | `2048` | Memory of one workspace. |
| `buildSlots` | `1` | Builds at once. |
| `build.memoryMB` | `4096` | Memory of one build step. |
| `volumeGB` | `10` | The most one workspace or build may keep on disk. |
| `minFreeGB` | `20` | Free disk space below which no pod starts. |
| `pidsLimit` | `4096` | Processes and threads in one container. |
| `toolchains` | `node-24`, `rust-stable` | The environments commands and builds run in. Each has `nodejs` and `packages`. |

The fields of the secrets JSON are `session_key`, `github_app_id`, `github_app_slug`, `github_app_private_key`, `github_app_client_id`, `github_app_client_secret` and `github_app_webhook_secret`.

A switch is one of `review`, `fix`, `merge` and `mainfix`, each `true`, `false` or `null`. `null` leaves it as the database has it. `mainfix` cannot be `true`.

## Task Runner: `services.autocraft-task-runner`

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Run a Task Runner. |
| `package` | this flake's `autocraft-task-runner` | The runner package. |
| `user` | none, required | The user whose runner this is. |
| `claudePackage` | `null` | The Claude Code to run calls with. `null`: the `claude` on the user's `PATH`. |
| `linger` | `true` | Keep the runner going while the user is logged out. |

## Repository status: `services.craft-repo-status`

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Serve the page. |
| `package` | this flake's `craft-repo-status` | The fetchers and the page. |
| `repos` | none, required | The repositories, as `owner/name`. |
| `firstPartyOwners` | `null` | Owners whose repositories are your own. `null`: every owner in `repos`. |
| `categories` | `{ }` | What each repository is: `app`, `library`, `assets`, `ci` or `tooling`. |
| `tokenFile` | none, required | A file holding the GitHub token. |
| `intervalMinutes` | `60` | Minutes from the end of one fetch to the start of the next. |
| `staleMinutes` | `3 * intervalMinutes` | How old the data gets before the page flags it. |
| `prDetails` | `25` | Open pull requests inspected closely per repository and fetch. |
| `settings` | `{ }` | More of upstream's config file, merged over the above. |
| `listen.address` | `127.0.0.1` | Where nginx serves the page. |
| `listen.port` | `3006` | The page's port. |
