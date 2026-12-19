# autocraft-nix

[AutoCraft](https://github.com/storytold/autocraft) on Nix: the server as a package and a NixOS module, and
(next) the Task Runner for workstations. Upstream is a pinned
non-flake input. Nix-specific changes live here, in [patches/](patches/README.md), and
never in a fork.

```sh
nix build .#autocraft                    # bin/autocraft-server, the tree under lib/autocraft
nix build .#checks.x86_64-linux.vm       # the NixOS module in a VM, offline
```

## The package (`pkgs/autocraft`)

- Built from upstream's two pnpm locks (server and dashboard) with devops-nix's pnpm plan:
  one fixed-output fetch per tarball, one offline `--ignore-scripts` install per lock, and
  pnpm 11 from nixpkgs with the version switch off.
- The dashboard is built with `VITE_BRANDING=neutral` (the AutoCraft mark, no ArtCraft
  files), like upstream's `--standalone` image.
- It runs on Node 26 (as upstream's image), from source through type stripping. The tree
  matches the image's app stage: `src`, `scripts`, `worker`, `docs`, `deploy`,
  `web/src` (the server imports helpers it shares with the dashboard), `web/dist`, and
  the production `node_modules`.
- The prebuilt native modules (onnxruntime-node, sharp with libvips) run **as shipped**.
  Each finds its own libraries through an `$ORIGIN` rpath, and node supplies libstdc++.
  patchelf on the vendored libvips made sharp segfault.
- The wrapper puts the image's runtime tools on `PATH`: gh, git, bubblewrap, sqlite3,
  curl, coreutils, tar, gzip, zstd, `script`. It sets `AUTOCRAFT_WEB_DIST` and
  `DISABLE_AUTOUPDATER`. No Claude CLI: model calls go to Task Runners.
- The install check imports every module `src/cli.ts` loads, and checks that the usage
  lists the core commands and that `@huggingface/transformers` loads with both native
  runtimes.

Closure: about 875 MiB (the output itself is 261 MiB, mostly `node_modules`).

## First start (GitHub App identity)

From upstream's docs/operations.md, "Set up sign-in with a GitHub App":

1. Register a GitHub App on the org. The user authorization callback is
   `<AUTOCRAFT_BASE_URL>/auth/callback` and the webhook is
   `<AUTOCRAFT_BASE_URL>/webhooks/github`. Use the permissions of `appManifest` in
   upstream's `src/github/app.ts`, then install it on the repositories to track.
2. `AUTOCRAFT_SECRETS_FILE` (0600 JSON) holds these string fields: `session_key` (≥ 32
   chars), `github_app_id`, `github_app_slug`, `github_app_private_key`,
   `github_app_client_id`, `github_app_client_secret` and `github_app_webhook_secret`. No
   OAuth App pair. The first start imports the App into the database, sealed with
   `session_key`, so `session_key` must never change after that.
3. `identity app`, `access add <login> --operator`, `repos home-owner <org>`,
   `repos track <org>/<repo>`, then the services.

## The NixOS module (`nixosModules.default`, `services.autocraft`)

Upstream's systemd layout (`deploy/systemd`), as one system user `autocraft` over one
SQLite database in `/var/lib/autocraft`, with caches in `/var/cache/autocraft`:

| Unit | What |
| --- | --- |
| `autocraft-secrets` | Only with `secretFiles`. Assembles `/run/autocraft/secrets.json` (0600) from one file per field, for agenix or the cluster's `/run/secrets`. |
| `autocraft-setup` | Applies `identity`, `homeOwner`, `operators`, `mention` and `pipeline` with the CLI. It is local to the database; if it fails, the services do not start. It runs again when its settings change, which restarts the services that require it. |
| `autocraft-dashboard` | `dash serve`: the web UI, API, MCP and `/webhooks/github`, on `listen` (TCP host:port only; put a proxy in front). |
| `autocraft-runner` | `runner serve` and the worker API on `workerListen`. |
| `autocraft-periodic` | `periodic --no-backup`: the sync lanes. |
| `autocraft-repos` | Tracks `trackedRepos` and sets their switches (`defaultSwitches`: review on; fix, merge and mainfix off). Tracking asks GitHub whether the App covers the repo, so this runs after the dashboard, retries every 5 minutes, and never holds anything else down. |
| `autocraft-backup` (+ timer) | Upstream's `deploy/backup.sh daily 7` into `/var/lib/autocraft/backups`. |

The declarative settings only add: an operator or repo removed from the options stays until
`autocraft-server access remove` or `repos untrack` removes it. `mainfix` cannot be switched
on from Nix: upstream allows that only for a person on the dashboard.

`autocraft-server` on the system path is the admin CLI. It uses the services' settings and
runs as the service user (it uses runuser when started as root).

## Status

- [x] Spike 1: the package builds and the dashboard serves. Checked against a scratch
  database with a dummy App:
  - Migrations run, and the CLI steps above succeed.
  - `dash serve` listens, and the UI and assets need sign-in (401).
  - `/auth/signin` redirects to GitHub OAuth with PKCE.
  - `/mcp/autocraft.mjs` (the Task Runner helper) is served.
  - `/webhooks/github` refuses an unsigned delivery (401) and accepts a signed one (200).
- [ ] Not yet run: `runner serve` and `periodic` against real GitHub (they need the App).
- [x] `nixosModules.default` and `checks.vm`. The VM runs offline with a throwaway App and
  checks the following:
  - The secrets file is assembled, with mode 0600.
  - The setup applies, and applies again unchanged.
  - The dashboard, runner and periodic processes stay up with no restarts.
  - Sign-in redirects to GitHub with the App's client id and `baseUrl` callback.
  - Only correctly signed webhooks are accepted.
  - An untrackable repo fails `autocraft-repos` alone.
  - The backup writes a snapshot.
- [ ] `nixosModules.runner` (the Task Runner).
