# The AutoCraft server (dashboard, runner and periodic sync), built from upstream's two
# pnpm locks and run in place on Node's type stripping, as upstream's image does
# (deploy/container/Dockerfile): the dashboard bundle under web/dist, the sources, and
# a production-only node_modules.
#
# Every tarball is a fixed-output fetch whose hash the lock already records (devops-nix's
# pnpm plan, which is pnpm2nix's lockfile.nix), added to one pnpm store in the build
# directory, and installed offline with --ignore-scripts. Two packages ship prebuilt
# native code: onnxruntime-node (the CPU runtime of the local embeddings) and sharp with
# its libvips. They run as shipped: each finds its own libraries through an $ORIGIN
# rpath, and libc, libstdc++ and libgcc_s are the ones node itself has already loaded.
# patchelf is not used on them: rewriting the prebuilt libvips made sharp segfault.
{
  lib,
  stdenv,
  makeWrapper,
  nodejs_26,
  nodejs-slim_26,
  pnpm_11,
  bash,
  bubblewrap,
  coreutils,
  curl,
  findutils,
  gh,
  git,
  gnugrep,
  gnused,
  gnutar,
  gzip,
  sqlite,
  util-linux,
  zstd,
  writeText,
  nodeLib,
  pnpm2nix,
  pkgs,
  upstream,
  # patches/*.patch, applied to the upstream source before the build.
  carriedPatches ? [ ],
  # The dashboard's mark: "neutral" (AutoCraft) or "artcraft" (upstream's default).
  branding ? "neutral",
}:

let
  # Node 26, as upstream's image (deploy/container/Dockerfile, dhi.io/node:26).
  nodejs = nodejs_26;
  # nixpkgs' pnpm 11, not the exact 11.x upstream's packageManager names: the major
  # picks the manager (devops-nix conventions, JavaScript rule 4), and the version
  # switch is turned off below. Both write and read lock version 9.0.
  pnpm = pnpm_11.override { nodejs-slim = nodejs-slim_26; };

  planOf =
    lockFile:
    nodeLib.pnpmLock.plan {
      inherit pkgs pnpm2nix lockFile;
      registry = nodeLib.pnpmLock.registryOf upstream;
    };
  serverPlan = planOf (upstream + "/pnpm-lock.yaml");
  webPlan = planOf (upstream + "/web/pnpm-lock.yaml");

  tarballs = writeText "autocraft-tarballs" (
    lib.concatMapStringsSep "\n" toString (
      lib.unique (serverPlan.dependencyTarballs ++ webPlan.dependencyTarballs)
    )
  );
  serverLock = writeText "pnpm-lock.yaml" (builtins.toJSON serverPlan.patchedLockfile);
  webLock = writeText "pnpm-lock.yaml" (builtins.toJSON webPlan.patchedLockfile);

  # What the server runs as child processes: the GitHub CLI and git for sync and every
  # GitHub call, bubblewrap for the sandboxed local calls, sqlite3 and the coreutils
  # for backup.sh and periodic.sh, tar/gzip/zstd for reference docs and the worker,
  # and `script` (util-linux) for agent logins. Mirrors the image's runtime tools.
  runtimePath = [
    bash
    bubblewrap
    coreutils
    curl
    findutils
    gh
    git
    gnugrep
    gnused
    gnutar
    gzip
    nodejs
    sqlite
    util-linux
    zstd
  ];

  # What every pnpm run in the build gets. The version switch is off: pnpm would
  # download the version package.json names, which a sandbox cannot do. The check
  # before a run is off: it would reinstall.
  sandboxEnv = {
    pnpm_config_manage_package_manager_versions = "false";
    pnpm_config_pm_on_fail = "ignore";
    pnpm_config_verify_deps_before_run = "false";
    pnpm_config_trust_lockfile = "true";
    pnpm_config_update_notifier = "false";
    npm_config_update_notifier = "false";
    npm_config_fund = "false";
    npm_config_audit = "false";
    VITE_BRANDING = branding;
  };
in
stdenv.mkDerivation {
  pname = "autocraft";
  version = "0.1.0-${upstream.shortRev or "unknown"}";

  src = upstream;
  patches = carriedPatches;

  nativeBuildInputs = [
    nodejs
    pnpm
    makeWrapper
  ];
  env = sandboxEnv;
  dontConfigure = true;
  # node_modules runs on this node through the wrapper, not through a shebang rewrite
  # of every file in it, and the prebuilt native modules stay as shipped.
  dontFixup = true;

  buildPhase = ''
    runHook preBuild
    export HOME="$NIX_BUILD_TOP/home"
    mkdir -p "$HOME"

    pnpm store add --silent $(cat ${tarballs})

    # The dashboard bundle (the image's web stage). Its build reads ../src and ../docs
    # (shared API types, the About page), so the root sources must be in place.
    (
      cd web
      cp ${webLock} pnpm-lock.yaml
      pnpm install --frozen-lockfile --offline --force --ignore-scripts
      pnpm exec vite build --outDir dist --emptyOutDir
      node ../scripts/web-branding.ts dist
      test -f dist/index.html
      rm -rf node_modules
    )

    # The server's production dependencies (the image's deps stage).
    cp ${serverLock} pnpm-lock.yaml
    pnpm install --frozen-lockfile --prod --offline --force --ignore-scripts

    # pnpm writes each tarball's store path into these files, which would pull every
    # tarball into the closure. Nothing at runtime reads them.
    rm -f node_modules/.pnpm/lock.yaml node_modules/.pnpm-workspace-state-v1.json
    find node_modules/.pnpm -type f \( -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' -o -name '*.map' \) -delete
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    app=$out/lib/autocraft
    mkdir -p $app
    # What the image keeps (its app stage): the sources the server runs, the worker
    # helper it serves to Task Runners, the deploy scripts it calls, and the dashboard.
    cp -R package.json pnpm-workspace.yaml src scripts worker docs deploy node_modules $app/
    # web/src too: the server imports the helpers it shares with the dashboard
    # (src/prstatus/status.ts loads web/src/lib/links.ts), as the image's app stage keeps.
    mkdir -p $app/web
    cp -R web/dist web/src $app/web/
    cp ${upstream}/pnpm-lock.yaml $app/pnpm-lock.yaml
    printf '%s\n' "${upstream.rev or "unknown"}" > $app/.source-commit

    # Other platforms' onnxruntime binaries are never loaded here.
    for d in $app/node_modules/.pnpm/onnxruntime-node@*/node_modules/onnxruntime-node/bin/napi-v*; do
      find "$d" -mindepth 1 -maxdepth 1 ! -name linux -exec rm -rf {} +
      find "$d/linux" -mindepth 1 -maxdepth 1 ! -name x64 -exec rm -rf {} +
    done

    for bin in autocraft-server craft-auto; do
      makeWrapper ${lib.getExe nodejs} $out/bin/$bin \
        --add-flags "--no-warnings $app/src/cli.ts" \
        --prefix PATH : ${lib.makeBinPath runtimePath} \
        --set-default AUTOCRAFT_WEB_DIST $app/web/dist \
        --set-default DISABLE_AUTOUPDATER 1
    done
    runHook postInstall
  '';

  # Every module the CLI loads (MODULES in src/cli.ts) must import: the CLI skips one
  # that is not found, so a file the install left out would otherwise only show as a
  # missing command, or as a link error in a module that imports it.
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    cd $out/lib/autocraft
    for m in $(grep -oE '"\./[^"]+\.ts"' src/cli.ts | tr -d '"' | sort -u); do
      ${lib.getExe nodejs} --no-warnings --input-type=module -e "await import('./src/''${m#./}')" \
        || { echo "src/cli.ts loads $m, which does not import" >&2; exit 1; }
    done
    # Usage (no command) lists every command the modules export.
    usage=$($out/bin/autocraft-server 2>&1)
    for c in sync dash runner periodic repos labels; do
      grep -qE "^  $c " <<<"$usage" || { echo "autocraft-server lists no '$c' command" >&2; exit 1; }
    done
    # The native modules the embeddings load: onnxruntime, and sharp, which
    # transformers imports with it.
    ${lib.getExe nodejs} --input-type=module -e '
      const t = await import("@huggingface/transformers");
      if (typeof t.pipeline !== "function") throw new Error("transformers has no pipeline");
    '
    cd - >/dev/null
    runHook postInstallCheck
  '';

  passthru = {
    inherit serverPlan webPlan nodejs;
  };

  meta = {
    description = "Backlog mirror, triage pipeline and dashboard for GitHub repositories";
    homepage = "https://github.com/storytold/autocraft";
    license = with lib.licenses; [
      mit
      asl20
    ];
    mainProgram = "autocraft-server";
    platforms = [ "x86_64-linux" ];
  };
}
