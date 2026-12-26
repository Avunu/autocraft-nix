# Status

What has been verified, and what is open.

## Verified

- [x] The server package builds and the dashboard serves. Checked against a scratch database with a dummy App:
  - Migrations run, and the setup commands succeed.
  - `dash serve` listens, and the UI and assets need sign-in (401).
  - `/auth/signin` redirects to GitHub OAuth with PKCE.
  - `/mcp/autocraft.mjs` (the Task Runner helper) is served.
  - `/webhooks/github` refuses an unsigned delivery (401) and accepts a signed one (200).
- [x] `nixosModules.server` and `checks.server`. The VM runs offline with a throwaway App:
  - The secrets file is assembled, with mode 0600.
  - The setup applies, and applies again unchanged.
  - The dashboard, runner and periodic processes stay up with no restarts.
  - Sign-in redirects to GitHub with the App's client id and `baseUrl` callback.
  - Only correctly signed webhooks are accepted.
  - An untrackable repository fails `autocraft-repos` alone.
  - The backup writes a snapshot.
- [x] `nixosModules.task-runner` and `checks.task-runner`. One VM runs the server and a Task Runner, with upstream's `scripts/fake-claude.mjs`, built as a Nix `claude`, as the harness:
  - The user service waits for the runner's login.
  - A credential from `remote token` logs the runner in.
  - `autocraft doctor` passes: bubblewrap, a sandbox, the harness inside it, the server.
  - Before claiming, the runner reads the plan usage of the Claude login. The VM answers `api.anthropic.com` itself with low usage.
  - `remote test-call` is claimed, run in the sandbox and answered. Inside, the harness has `/work`, an empty home and the token.
  - A shell in the runner's sandbox reads the store, git and the CA bundle. It cannot write `/usr` or the store, and cannot read the user's home, `~/.ssh` or the runner's credential.
- [x] The sandbox with a real Claude Code (nixpkgs/llm-agents' `claude-code`) on a NixOS workstation: `claude --version` runs inside it.
- [x] `packages.craft-repo-status` against real GitHub, from a workstation with a user token. `craft-fetch` and `pr-fetch --all` were run over three Avunu repositories and storytold/autocraft, and the page was rendered in headless Chrome.
- [x] `nixosModules.repo-status` and `checks.repo-status`, in a VM with no route to GitHub.
- [x] The repository settings and rulesets in `.github/repo-policy/` are applied to Avunu/autocraft-nix.

## Open

- [ ] `runner serve` and `periodic` against real GitHub. They need the App.
- [ ] `jev` against TypeSafe's real API. `checks.jev` uses a stand-in that follows the published schema of their SDK.
- [ ] A real model call from a Task Runner against a real server.
- [ ] The first release, `1.0.0` ([Releases](docs/reference/releases.md)).
- [x] autocraft-nix in `Avunu/site-docs`' `projects.json` (since its v0.8.0).
