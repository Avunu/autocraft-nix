# Carried patches

Changes to an upstream that this flake needs and upstream does not have yet. Each `*.patch`
file in this directory is applied to the pinned AutoCraft source, and each in
`craft-repo-status/` to the pinned Craft Repo Status source, in name order, so number them:
`0001-short-name.patch`.

- Prefer runtime settings (environment, `autocraft-server` CLI, the database) and the Nix
  build over a patch. A patch is for what neither can do.
- Make a patch against the pinned commit with `git format-patch`, so it applies with `-p1`.
  Write the commit message as the pull request description to upstream, and name any
  environment variable it adds.
- A patch must not change a lock (`pnpm-lock.yaml`, `package-lock.json`, `Cargo.lock`) or
  a manifest's dependencies: the dependencies are fetched from upstream's own locks,
  before any patch.
- Offer each one upstream and delete it here once it is in.

| Patch | Variable | Purpose |
| --- | --- | --- |
| `0001-linux-sandbox-system-root.patch` | `AUTOCRAFT_RUNNER_BWRAP`, `AUTOCRAFT_RUNNER_SANDBOX_USR`, `AUTOCRAFT_RUNNER_SANDBOX_BINDS` | The Task Runner's bubblewrap sandbox mounts the host's `/usr` and runs `/usr/bin/bwrap`; NixOS has neither. The variables name a `/usr`, extra read-only mounts (`/nix/store`) and bubblewrap, each defaulting to upstream's. |
| `0002-review-model.patch` | `AUTOCRAFT_REVIEW_MODEL` | Every review runs on Opus; a setting in the database changes only the full review of a pull request. The variable (`opus`, `sonnet` or `haiku`) is the model of all reviews: full, follow-up, issue, before and after the merge, and of AutoCraft's own fixes. Unset, upstream's. |

### `craft-repo-status/`

| Patch | Purpose |
| --- | --- |
| `0001-config-categories.patch` | Repo categories (the Type column, the kind chips) come only from a list in the code, so every other repo is `—`. A `[categories]` table in the config maps `owner/name` to a category, ahead of that list. |
| `0002-ui-first-party-owners.patch` | The UI hard-codes `storytold` as the only first-party owner, so every other org's repos are tagged `3P`. `get_meta` now carries the config's `first_party_owners`. In a browser, an optional `meta.json` gives them, and `dev-data.json`'s optional `status` gives the PR tab's footer. |
| `0003-pr-fetch-all.patch` | `pr-fetch` fetched only the repos on its command line and stopped at the first error. `--all` fetches every watched repo, and a repo that fails is reported while the rest are still dumped, with exit status 1. |
