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
- [x] `services.autocraft.pods` and `checks.pods`, `checks.pods-nested` (on a machine, and in a NixOS container):
  - Upstream's Kubernetes client starts its own workspace and build pods; exec, logs, exit codes, memory, time and disk limits, and queueing for room behave as it expects.
  - A pod has no capabilities, no network, no way to the host's files, and cannot leave its volume through a link.
  - A pod that downloads reaches public addresses only.
  - AutoCraft itself opens a workspace on a commit, reads, searches, writes and runs commands in it, and removes it.
  - AutoCraft runs a build task through all its stages, to the uploaded artifact.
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

- [ ] `upstream-update.yml` on GitHub: its first run opens the pull request. The command and the script are tested against fakes, and the command against the real upstream.
- [ ] `runner serve` and `periodic` against real GitHub. They need the App.
- [ ] `jev` against TypeSafe's real API. `checks.jev` uses a stand-in that follows the published schema of their SDK.
- [ ] A review of a real pull request in a pod, with a real model.
- [ ] A real model call from a Task Runner against a real server.
- [ ] The first release, `1.0.0` ([Releases](docs/reference/releases.md)).
- [x] autocraft-nix in `Avunu/site-docs`' `projects.json` (since its v0.8.0).
