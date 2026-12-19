# Carried patches

Changes to upstream AutoCraft that this flake needs and upstream does not have yet. Each
`*.patch` file here is applied to the pinned upstream source in name order, so number
them: `0001-short-name.patch`.

- Prefer runtime settings (environment, `autocraft-server` CLI, the database) and the Nix
  build over a patch. A patch is for what neither can do.
- Make a patch against the pinned commit with `git format-patch`, so it applies with `-p1`.
  Write the commit message as the pull request description to upstream, and name any
  environment variable it adds.
- A patch must not change `pnpm-lock.yaml` or a `package.json`'s dependencies: the
  dependencies are fetched from upstream's own locks, before any patch.
- Offer each one upstream and delete it here once it is in.

| Patch | Variable | Purpose |
| --- | --- | --- |
| `0001-linux-sandbox-system-root.patch` | `AUTOCRAFT_RUNNER_BWRAP`, `AUTOCRAFT_RUNNER_SANDBOX_USR`, `AUTOCRAFT_RUNNER_SANDBOX_BINDS` | The Task Runner's bubblewrap sandbox mounts the host's `/usr` and runs `/usr/bin/bwrap`; NixOS has neither. The variables name a `/usr`, extra read-only mounts (`/nix/store`) and bubblewrap, each defaulting to upstream's. |
