# The AutoCraft Task Runner (`autocraft`): upstream's worker/autocraft.mjs, the one file the
# dashboard serves at /mcp/autocraft.mjs, from the same pinned commit and carried patches as
# the server, so a workstation and the cluster run one version.
#
# It runs model calls in a bubblewrap sandbox that mounts the host's /usr. NixOS has no FHS
# /usr, so the wrapper names one (patches/0001-linux-sandbox-system-root.patch):
#   AUTOCRAFT_RUNNER_SANDBOX_USR    `sandboxUsr` below: the tools a call may run, as /usr
#   AUTOCRAFT_RUNNER_SANDBOX_BINDS  /nix/store (what every binary loads from, the harness's
#                                   wrapper included) and /etc/static (where /etc/ssl's
#                                   links point), both read-only
#   AUTOCRAFT_RUNNER_BWRAP          nixpkgs' bubblewrap (unprivileged user namespaces, which
#                                   NixOS allows by default; no setuid wrapper)
# The harness is `claude` from the package given as `claude`, or the PATH's when it is null.
{
  lib,
  stdenvNoCC,
  makeWrapper,
  buildEnv,
  nodejs_26,
  bubblewrap,
  bashNonInteractive,
  coreutils,
  diffutils,
  findutils,
  gawk,
  git,
  gnugrep,
  gnused,
  gnutar,
  gzip,
  procps,
  ripgrep,
  which,
  upstream,
  # patches/*.patch, applied to the upstream source as for the server.
  carriedPatches ? [ ],
  # Claude Code. null: the `claude` on the runner's PATH.
  claude ? null,
}:

let
  nodejs = nodejs_26;

  # The sandbox's /usr: a shell and the tools a harness reaches for, as bin/ links into the
  # store, which the sandbox mounts too. Also the PATH of the runner's host-side grep.
  sandboxUsr = buildEnv {
    name = "autocraft-task-runner-sandbox-usr";
    paths = [
      bashNonInteractive
      coreutils
      diffutils
      findutils
      gawk
      git
      gnugrep
      gnused
      gnutar
      gzip
      procps
      ripgrep
      which
    ];
    pathsToLink = [ "/bin" ];
  };
in
stdenvNoCC.mkDerivation {
  pname = "autocraft-task-runner";
  version = "0.1.0-${upstream.shortRev or "unknown"}";

  src = upstream;
  patches = carriedPatches;

  nativeBuildInputs = [ makeWrapper ];
  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/autocraft-task-runner
    cp worker/autocraft.mjs worker/autocraft-task.mjs $out/lib/autocraft-task-runner/

    # `work` is started with --no-auto-update by the module: the store is read-only, and
    # a new runner comes with a new autocraft-nix.
    makeWrapper ${lib.getExe nodejs} $out/bin/autocraft \
      --add-flags "--no-warnings $out/lib/autocraft-task-runner/autocraft.mjs" \
      --set-default AUTOCRAFT_RUNNER_BWRAP ${lib.getExe bubblewrap} \
      --set-default AUTOCRAFT_RUNNER_SANDBOX_USR ${sandboxUsr} \
      --set-default AUTOCRAFT_RUNNER_SANDBOX_BINDS /nix/store:/etc/static \
      ${
        lib.optionalString (claude != null) "--set-default AUTOCRAFT_RUNNER_CLAUDE_BIN ${lib.getExe claude}"
      } \
      --prefix PATH : ${
        lib.makeBinPath [
          git
          gnutar
          gzip
        ]
      }
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    # The patch is in: the system part of the sandbox follows the environment.
    ${lib.getExe nodejs} --input-type=module -e '
      const h = await import("'$out'/lib/autocraft-task-runner/autocraft.mjs");
      const a = h.sandboxSystem({ AUTOCRAFT_RUNNER_SANDBOX_USR: "${sandboxUsr}", AUTOCRAFT_RUNNER_SANDBOX_BINDS: "/nix/store:/etc/static" });
      if (a[1] !== "${sandboxUsr}" || !a.join(" ").includes("--ro-bind /nix/store /nix/store")) throw new Error("sandboxSystem ignores the environment: " + a.join(" "));
    '
    HOME=$TMPDIR $out/bin/autocraft --help >/dev/null
    test -x ${sandboxUsr}/bin/sh && test -x ${sandboxUsr}/bin/true && test -x ${sandboxUsr}/bin/grep
    runHook postInstallCheck
  '';

  passthru = {
    inherit sandboxUsr nodejs;
  };

  meta = {
    description = "AutoCraft Task Runner: runs an AutoCraft server's model calls under the user's own harness login";
    homepage = "https://github.com/storytold/autocraft";
    license = with lib.licenses; [
      mit
      asl20
    ];
    mainProgram = "autocraft";
    platforms = lib.platforms.linux;
  };
}
