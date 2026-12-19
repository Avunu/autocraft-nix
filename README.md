# autocraft-nix

[AutoCraft](https://github.com/storytold/autocraft) on Nix: the server and the Task Runner, each
as a package and a NixOS module, and [Craft Repo Status](https://github.com/storytold/craft-repo-status-app)
as a web page. Each upstream is a pinned non-flake input. Nix-specific changes live here, in
[patches/](patches/README.md), and never in a fork.

```sh
nix build .#autocraft                          # bin/autocraft-server, the tree under lib/autocraft
nix build .#autocraft-task-runner              # bin/autocraft, the Task Runner
nix build .#checks.x86_64-linux.vm             # the server module in a VM, offline
nix build .#checks.x86_64-linux.task-runner    # a Task Runner answering that server's call
nix build .#craft-repo-status                  # bin/craft-fetch, bin/pr-fetch, share/craft-repo-status/ui
nix build .#checks.x86_64-linux.repo-status    # the repo status page in a VM, offline
```

## The package (`pkgs/autocraft`)

- Built from upstream's two pnpm locks (server and dashboard) with nix-devops's pnpm plan:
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

## The Task Runner (`nixosModules.task-runner`, `services.autocraft-task-runner`)

The server makes no model calls. A Task Runner on a maintainer's machine claims them and
runs each under that maintainer's own Claude login, in a bubblewrap sandbox. Upstream
installs it as one file that updates itself (`curl <server>/mcp/autocraft.mjs`); here it is
`packages.autocraft-task-runner`, the same file from the pinned commit, so the runner and
the server are always one version.

```nix
imports = [ autocraft-nix.nixosModules.task-runner ];
services.autocraft-task-runner = {
  enable = true;
  user = "alice";
  claudePackage = pkgs.claude-code;   # or null: the claude on alice's PATH
};
```

The module is a systemd user service of `user`, `autocraft work --no-auto-update`, with
lingering on, so it runs while the user is logged out. It starts once the runner holds a
credential. The two logins are the user's to make, once:

```sh
autocraft login https://autocraft.avunu.net --runner   # approve the code on the Connect page
autocraft harness claude --config-dir                  # use ~/.claude's login (or pipe in a setup-token)
autocraft doctor
systemctl --user start autocraft-task-runner
```

An operator can make the runner credential on the server instead of the Connect page:
`autocraft-server remote token <login> | ssh <machine> autocraft login <url> --stdin`.

**The sandbox on NixOS.** Upstream's sandbox mounts the host's `/usr` and runs
`/usr/bin/bwrap`, and NixOS has neither.
[`0001-linux-sandbox-system-root.patch`](patches/README.md) lets the environment name what
to use instead, and the package's wrapper sets it:

- `/usr` is `sandboxUsr`: links to a shell, coreutils, git, grep, ripgrep and a few more.
- `/nix/store` and `/etc/static` are mounted read-only. The store holds everything those
  links and the harness load. `/etc/static` is where `/etc/ssl`'s links point.
- bubblewrap comes from nixpkgs and runs unprivileged (user namespaces, the NixOS default).

So any Nix-built `claude` runs in the sandbox, nixpkgs' wrapper script included. The
sandbox sees the store, which is world-readable on the host anyway, but no home
directory, `~/.ssh`, or other files of the user.

Do not run upstream's `autocraft service install`, `setup` or `update` on top of the module:
they write a unit and a runner of their own.

## Repo status (`nixosModules.repo-status`, `services.craft-repo-status`)

Upstream Craft Repo Status is a macOS-first Tauri tray app: a dashboard of GitHub repos'
releases, downloads, activity and urgent issues (Downloads), and of every open PR graded by
CI, reviews, mergeability and CodeRabbit (PRs). It has nothing to do with AutoCraft beyond
the name. Here it runs headless, as a read-only web page:

- `packages.craft-repo-status` builds only the two fetchers (`craft-fetch`, `pr-fetch`)
  and the UI (TypeScript compiled by `tsc`, no bundler). Neither the tray app nor the
  Claude summaries are built. The UI's own tests and the four headless crates' tests run
  in the build.
- In a plain browser the UI reads `dev-snapshot.json` and `dev-data.json` beside it
  (upstream's preview mode). `static.css` hides the window's own controls.
- `services.craft-repo-status` runs `craft-repo-status-fetch.service` every
  `intervalMinutes` (60). It runs `craft-fetch --snapshot` and `pr-fetch --all --dump`
  and publishes each file whole. nginx serves the page on `listen` (127.0.0.1:3006).
  `meta.json` (who is first party) comes from the Nix config.
- A repo that fails is logged and the rest are still published. The run then fails, so it
  shows in systemd.
- The token comes from `tokenFile` (LoadCredential). Use a fine-grained token with
  read-only Contents, Issues, Pull requests and Metadata. Each run costs about 7 GraphQL
  points per repo, plus about 4 per first-party repo, from the token owner's 5000 an hour.

```nix
imports = [ autocraft-nix.nixosModules.repo-status ];
services.craft-repo-status = {
  enable = true;
  repos = [ "Avunu/nixos-cluster-orchestration" "Avunu/autocraft-nix" ];
  firstPartyOwners = [ "Avunu" ];            # null: every owner in repos
  categories."Avunu/nixos-cluster-orchestration" = "library";
  tokenFile = "/run/secrets/github-token";
};
```

The page shows private repos' issue and PR titles to whoever reaches it. Put it behind
Cloudflare Access, or keep it on loopback or a VPN.

Three carried patches (`patches/craft-repo-status/`, see [patches/](patches/README.md)):
repo categories come from the config, the UI learns the first-party owners from the config,
and `pr-fetch --all` keeps going past a failing repo.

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
- [x] `nixosModules.task-runner` and `checks.task-runner`. One VM runs the server and
  alice's Task Runner. Upstream's `scripts/fake-claude.mjs`, built as a Nix `claude`, is
  the harness. The VM checks the following:
  - The user service waits for the runner's login.
  - A credential from `remote token` logs the runner in.
  - `autocraft doctor` passes: bubblewrap, a sandbox, the harness inside it, the server.
  - Before claiming, the runner reads the plan usage of the Claude login. The VM answers
    `api.anthropic.com` itself with low usage.
  - `remote test-call` is claimed, run in the sandbox and answered. Inside, the harness
    has `/work`, an empty home and the token.
  - A shell in the runner's sandbox reads the store, git and the CA bundle. It cannot
    write `/usr` or the store, and cannot read alice's home, `~/.ssh` or the runner's
    credential.
- [x] The sandbox with a real Claude Code (nixpkgs/llm-agents' `claude-code`) on a NixOS
  workstation: `claude --version` runs inside it. Not yet: a real call against a real
  server.
- [x] `packages.craft-repo-status` against real GitHub, from a workstation with a user
  token. `craft-fetch` and `pr-fetch --all` were run over three Avunu repos and
  storytold/autocraft. The page was rendered in headless Chrome. It shows the configured
  categories, tags only storytold/autocraft as third party, grades the Avunu PRs and says
  Claude is off.
- [x] `nixosModules.repo-status` and `checks.repo-status`, in a VM with no route to GitHub.
  The VM checks the following:
  - The fetch reads its token, records each repo's failure, publishes both files whole
    (0640, the service's and nginx's), and fails.
  - Only first-party repos are fetched for PRs.
  - Categories reach the snapshot.
  - nginx serves the page, the JSON, `meta.json` and its headers.
