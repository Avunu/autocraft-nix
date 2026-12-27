# autocraft-nix

[AutoCraft](https://github.com/storytold/autocraft), a backlog and pull request pipeline for GitHub repositories, on NixOS: its server, its Task Runner, and [Craft Repo Status](https://github.com/storytold/craft-repo-status-app) as a web page, as packages and NixOS modules. Built on [nix-devops](https://github.com/Avunu/nix-devops).

**Documentation:** [docs.avunu.net/autocraft-nix/](https://docs.avunu.net/autocraft-nix/). The same pages are in [`docs/`](docs/README.md), so they also read on GitHub.

## What it provides

-   **A server**, `nixosModules.server` (also `default`): the dashboard (web UI, API, MCP and the GitHub webhook), the pipeline runner, the periodic sync and a daily database snapshot as systemd units over SQLite, with the operators and tracked repositories declared in Nix.
-   **Reviews, fixes and builds without Kubernetes**, `services.autocraft.pods`: upstream's workspace pods as containers on the server's own machine.
-   **A Task Runner**, `nixosModules.task-runner`: a systemd user service on a maintainer's machine. The server makes no model calls; this runs them in a bubblewrap sandbox under the maintainer's own Claude Code login.
-   **Repository status**, `nixosModules.repo-status`: Craft Repo Status's releases, issues and pull requests as a read-only web page, fetched on a timer. It is independent of AutoCraft.

Each upstream is pinned at one commit and built from its own lock files. Changes Nix needs are carried as [patches](patches/README.md), never as a fork.

## Quick start

```nix
# flake inputs; before the first release, use github:Avunu/autocraft-nix
autocraft-nix.url = "github:Avunu/autocraft-nix/release";

# a host's configuration
imports = [ inputs.autocraft-nix.nixosModules.server ];
services.autocraft = {
  enable = true;
  baseUrl = "https://autocraft.example.com";
  secretsFile = config.age.secrets.autocraft.path; # owned by the autocraft user, closed to others
  homeOwner = "example-org";
  operators = [ "your-github-login" ];
  trackedRepos = [ "example-org/example-repo" ];
  pipeline = "on"; # it starts off
};
```

The server also needs a GitHub App of your own and an HTTPS proxy in front of it. See [Getting started](docs/getting-started.md).

## Where to read more

| I want to… | Read |
| --- | --- |
| set up a server | [Getting started](docs/getting-started.md) |
| register the GitHub App, choose its permissions and events | [GitHub App](docs/production/github-app.md) |
| run the server | [Server](docs/production/server.md), [Operations](docs/production/operations.md) |
| have it review, fix and build | [Reviews, fixes and builds](docs/production/pods.md) |
| run model calls on a maintainer's machine | [Task Runner](docs/production/task-runner.md) |
| publish a repository status page | [Repository status](docs/production/repo-status.md) |
| look up an option or output | [Options](docs/reference/options.md), [Flake outputs](docs/reference/outputs.md) |
| work on autocraft-nix itself | [Repository layout](docs/reference/layout.md), [Releases](docs/reference/releases.md) |

## Development

```sh
direnv allow              # or: nix develop
nix fmt                   # format the Nix files
nix flake check           # the flake checks CI runs, VM tests included
prek run --all-files      # the hooks CI's lint job runs
```

Commits follow [Conventional Commits](https://www.conventionalcommits.org/), as `committed.toml` defines them. [STATUS.md](STATUS.md) records what has been verified and what is open.

## License

MIT, Copyright (c) 2026 Avunu LLC. See [LICENSE](LICENSE). The license covers this repository's packaging; the software it builds keeps its own license.
