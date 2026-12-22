---
title: GitHub App
description: The GitHub App an AutoCraft server acts as, with its URLs, permissions, webhook events and secrets.
order: 2
tags: [github-app, webhooks, permissions, secrets]
updated: 2026-12-22
---

Each AutoCraft instance acts on GitHub as a GitHub App of its own. Sign-in, the sync, and every write go through it. Register it by hand, in the organization's settings under Developer settings. The module's secrets fields cover the App alone, not the separate OAuth App that upstream's registration from the dashboard needs.

## URLs

| Setting | Value |
| --- | --- |
| Callback URL (user authorization) | `<BASE_URL>/auth/callback` |
| Webhook URL | `<BASE_URL>/webhooks/github` |
| Webhook content type | `application/json` |
| Webhook | Active |

`<BASE_URL>` is `services.autocraft.baseUrl`.

## Permissions

These are the permissions of upstream's default App (`appManifest` in [`src/github/app.ts`](https://github.com/storytold/autocraft/blob/main/src/github/app.ts)):

| Repository permission | Access |
| --- | --- |
| Actions | read and write |
| Checks | read |
| Contents | read and write |
| Issues | read and write |
| Metadata | read |
| Pull requests | read and write |
| Repository security advisories | read and write |

Add Commit statuses (read) if you subscribe to the Status event. When you raise a permission later, the owner of each installation has to approve it before it takes effect.

## Events

Subscribe to:

- Issues
- Issue comment
- Pull request
- Pull request review
- Pull request review comment
- Check suite
- Push

GitHub also sends `installation` and `installation_repositories` deliveries to every App by itself. AutoCraft uses them, and there is nothing to subscribe to.

Status is optional. Add it when your CI reports commit statuses rather than check suites.

A webhook is not required for the server to work: the sync also polls. With one, changes arrive in seconds.

## Secrets

| Field | Where it comes from |
| --- | --- |
| `github_app_id` | App ID, on the App's General page |
| `github_app_slug` | the last part of the App's public URL, `github.com/apps/<SLUG>` |
| `github_app_private_key` | the private key you generate and download |
| `github_app_client_id` | Client ID |
| `github_app_client_secret` | a client secret you generate |
| `github_app_webhook_secret` | the webhook secret you type into the App's settings |
| `session_key` | not from GitHub: at least 32 random characters |

A delivery signed with any other secret, or none, is refused with 401.

## Install it

Install the App on every owner of a tracked repository, and on the home owner (`services.autocraft.homeOwner`).

A private App can be installed only on the account that owns it. To let another organization install it, make the App public and list the accounts you allow: `autocraft-server app owners allow <LOGIN>`. Once that list is not empty, an installation on any other account is removed.

## Check it

In the App's settings, open Advanced, then Recent Deliveries. The `ping` delivery answers 200.

## Commands in comments

A comment line that starts with `@<SLUG>` is a command to AutoCraft. `services.autocraft.mention` sets another name than the App's slug. Upstream carries these commands out only while its `core_v2` setting is on, and that is off by default. Upstream's [operations page](https://github.com/storytold/autocraft/blob/main/docs/operations.md) says which commands there are and who may give them.
