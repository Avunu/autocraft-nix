---
title: Releases
description: How autocraft-nix is versioned and released, how a host follows a release, and the repository settings the automation needs.
order: 4
tags: [reference, releases, ci]
updated: 2026-12-22
---

autocraft-nix is released with [release-please](https://github.com/googleapis/release-please). Its version is its own, not AutoCraft's: the commits pinned in `flake.nix` record what a version packages.

## How a release is cut

Every push to `main` updates one release pull request. Merging it tags `vX.Y.Z`, writes `CHANGELOG.md` and `version.txt`, and fast-forwards the `release` branch to the tag.

- `fix:` makes a patch release, and `feat:` a minor one.
- `!` after the type, with a `BREAKING CHANGE:` footer, makes a major one.
- A `Release-As: X.Y.Z` footer sets the version outright.

All of them go out on the one `release` channel.

The first release is `1.0.0`. The manifest starts at `0.0.0`, so put a `Release-As: 1.0.0` footer in the first releasable commit merged to `main`, as the last paragraph of its message.

### Approve the release pull request's runs

GitHub holds the workflow runs of a pull request that `GITHUB_TOKEN` opened or updated, as the release pull request is. Before merging, select **Approve workflows to run** on it. A later push to the pull request holds its runs again.

The `check` and `pr-policy` runs that `release.yml` dispatches do not count towards the pull request's required checks, so it stays blocked until the approved runs pass.

## Following a release

A host follows `github:Avunu/autocraft-nix/release`, and its own `flake.lock` pins what it runs.

## Dependencies

Dependabot proposes updates to the flake inputs, the hooks and the actions. Flake input and hook updates merge once the required checks pass. Action updates wait for a person. The two upstream pins are moved by hand: see [Repository layout](layout.md#move-an-upstream).

## Repository settings

Set once, by an administrator, from the files in `.github/repo-policy/`:

```sh
repo=Avunu/autocraft-nix
policy=.github/repo-policy

jq .repository $policy/repo-settings.json | gh api -X PATCH "repos/$repo" --input -
jq .actions_workflow_permissions $policy/repo-settings.json | gh api -X PUT "repos/$repo/actions/permissions/workflow" --input -
jq .fork_pr_contributor_approval $policy/repo-settings.json | gh api -X PUT "repos/$repo/actions/permissions/fork-pr-contributor-approval" --input -
gh api -X PUT "repos/$repo/vulnerability-alerts"
gh api -X PUT "repos/$repo/automated-security-fixes"
for ruleset in $policy/rulesets/*.json; do
  gh api -X POST "repos/$repo/rulesets" --input "$ruleset"
done
```

> [!WARNING]
> The repository is public and CI runs on self-hosted runners. Set the fork approval policy above, so that a fork's pull request runs nothing until a maintainer approves it.

The organization settings and accounts around it:

- The runners labelled `self-hosted` and `nixos`, with KVM.
- Optionally, access to the secret `AVUNU_CI_PRIVATE_KEY` beside the variable `AVUNU_CI_APP_ID`. With both, an auto-merged pull request starts the `main` workflows at once. Without them, the daily release run catches up.
- The project in `Avunu/site-docs`' `projects.json` and as a submodule there, or the documentation site does not carry these pages. The `docs` check reads the registry at the `site-docs` release that `docs.yml` pins, so it fails until a release includes this project and the pin moves to it.
