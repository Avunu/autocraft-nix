---
title: Repository status
description: Publish your GitHub repositories' releases, issues and pull requests as a read-only web page on NixOS.
order: 6
tags: [repo-status, github, dashboard, nixos]
updated: 2026-12-22
---

[Craft Repo Status](https://github.com/storytold/craft-repo-status-app) is a macOS-first tray app. It shows GitHub repositories' releases, downloads, activity and urgent issues, and every open pull request graded by CI, reviews, mergeability and CodeRabbit. `nixosModules.repo-status` runs it headless, as a read-only web page. It has nothing to do with AutoCraft beyond the name.

## Set it up

```nix
imports = [ inputs.autocraft-nix.nixosModules.repo-status ];

services.craft-repo-status = {
  enable = true;
  repos = [
    "example-org/app"
    "example-org/library"
  ];
  firstPartyOwners = [ "example-org" ]; # null: every owner in repos
  categories."example-org/library" = "library";
  tokenFile = "/run/secrets/github-token";
};
```

The token is read through systemd's `LoadCredential`. A fine-grained token with read-only Contents, Issues, Pull requests and Metadata on the repositories is enough.

The page is served by nginx on `127.0.0.1:3006`.

> [!CAUTION]
> The page shows the titles of private repositories' issues and pull requests to anyone who reaches it. Put it behind an access proxy such as Cloudflare Access, or keep it on loopback or a VPN.

## What runs

`craft-repo-status-fetch.service` runs on a timer, every `intervalMinutes` (60). It publishes each of its two data files whole. A repository that fails is logged and the rest are still published. The run then fails, so it shows in systemd.

```sh
systemctl start craft-repo-status-fetch.service   # fetch now
journalctl -u craft-repo-status-fetch.service
```

Each run costs about 7 GraphQL points per repository, plus about 4 per first-party repository, from the token owner's 5000 an hour.

Claude's summaries are not run, and the page says Claude is off.

`settings` passes more of upstream's config file through, merged over what the other options set.

## What differs from upstream

Three [carried patches](../../patches/README.md): repository categories come from the config, the page learns the first-party owners from the config, and the pull request fetch keeps going past a failing repository.
