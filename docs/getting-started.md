---
title: Getting started
description: Add autocraft-nix to a NixOS host, register a GitHub App, and bring up an AutoCraft server.
order: 1
tags: [quick-start, nixos, github-app, secrets]
updated: 2026-12-22
---

This page takes a NixOS host to a running AutoCraft server. It assumes an `x86_64-linux` host with flakes enabled. The examples use the address `autocraft.example.com`, the organization `example-org` and the repository `example-repo`: replace them with your own.

## 1. Add the flake

```nix
inputs.autocraft-nix.url = "github:Avunu/autocraft-nix/release";
```

The `release` branch moves only when a release is tagged. Before the first release it does not exist: use `github:Avunu/autocraft-nix`.

## 2. Register a GitHub App

Register an App on the organization, with these two addresses:

- Callback URL: `https://autocraft.example.com/auth/callback`
- Webhook URL: `https://autocraft.example.com/webhooks/github`

[GitHub App](production/github-app.md) lists the permissions to grant and the events to subscribe to. Then install the App on the repositories to track, the home owner among them.

## 3. Write the secrets

The server reads one JSON file, readable by the `autocraft` user and by no group or others (mode `0600`, or agenix's `0400`). Every value is a string:

```json
{
  "session_key": "<AT LEAST 32 RANDOM CHARACTERS>",
  "github_app_id": "<APP ID>",
  "github_app_slug": "<APP SLUG>",
  "github_app_private_key": "<THE .pem FILE, EACH NEW LINE WRITTEN AS \n>",
  "github_app_client_id": "<CLIENT ID>",
  "github_app_client_secret": "<CLIENT SECRET>",
  "github_app_webhook_secret": "<WEBHOOK SECRET>"
}
```

`openssl rand -hex 32` makes a session key. Keep the file out of the Nix store: use [agenix](https://github.com/ryantm/agenix), sops-nix or your own secret manager.

> [!WARNING]
> Never change `session_key` after the first start. It seals the App's keys that the first start imports into the database.

If your secret manager gives one file per value, set `secretFiles` instead of `secretsFile`, with the same field names. The module assembles the JSON at boot, and the private key file can then be the `.pem` as downloaded.

## 4. Declare the server

```nix
{ config, inputs, ... }:
{
  imports = [ inputs.autocraft-nix.nixosModules.server ];

  age.secrets.autocraft = {
    file = ./secrets/autocraft.age;
    owner = "autocraft";
  };

  services.autocraft = {
    enable = true;
    baseUrl = "https://autocraft.example.com";
    secretsFile = config.age.secrets.autocraft.path;
    homeOwner = "example-org";
    operators = [ "your-github-login" ];
    trackedRepos = [ "example-org/example-repo" ];
    pipeline = "on";
  };
}
```

`pipeline` is the instance-wide switch, and it starts off: nothing is triaged or reviewed until it is on. A tracked repository starts with review on and fix, merge and main-branch fix off.

## 5. Put HTTPS in front

The dashboard listens on `127.0.0.1:3005` over plain HTTP. The proxy in front must pass `Host`, add `X-Forwarded-For`, and not buffer or cut off `GET /api/live`, an event stream. With nginx on the same host:

```nix
services.nginx = {
  enable = true;
  recommendedProxySettings = true;
  virtualHosts."autocraft.example.com" = {
    forceSSL = true;
    enableACME = true;
    locations."/".proxyPass = "http://127.0.0.1:3005";
  };
};
security.acme = {
  acceptTerms = true;
  defaults.email = "admin@example.com";
};
networking.firewall.allowedTCPPorts = [
  80
  443
];
```

`trustProxy` is the number of proxies that add to `X-Forwarded-For`. It is 1 by default.

## 6. Rebuild and check

```sh
sudo nixos-rebuild switch
systemctl status autocraft-dashboard autocraft-runner autocraft-periodic
journalctl -u autocraft-setup -u autocraft-repos
```

Then open `https://autocraft.example.com` and sign in with GitHub. `autocraft-repos` tracks the repositories after the dashboard is up. While the App does not cover one, it logs `could not track` and tries again every 5 minutes.

## 7. Add a Task Runner

The server queues model calls but cannot run them. Set up a [Task Runner](production/task-runner.md) on a maintainer's machine.
