# Craft Repo Status, headless: upstream craft-repo-status-app's two fetchers and its UI as
# static files, without the Tauri tray app.
#
#   bin/craft-fetch   the Downloads tab's snapshot: per repo releases, downloads, activity,
#                     urgent issues (--snapshot PATH)
#   bin/pr-fetch      the PR tab's data: every open PR graded (--all --dump PATH)
#   share/craft-repo-status/ui
#                     index.html and the compiled TypeScript. In a plain browser the UI reads
#                     ./dev-snapshot.json, ./dev-data.json and the optional ./meta.json
#                     (patches/craft-repo-status/0002) beside it.
#
# Both fetchers read ~/.craft_status_config.toml and cache under $XDG_CACHE_HOME. The
# Claude summaries and the tray app (crates/pr-claude, crates/craft-status-app) are not
# built.
{
  lib,
  rustPlatform,
  buildNpmPackage,
  importNpmLock,
  nodejs_24,
  applyPatches,
  upstream,
  # patches/craft-repo-status/*.patch.
  carriedPatches ? [ ],
}:

let
  version = "0.1.0-unstable-${upstream.lastModifiedDate or "0"}";

  src = applyPatches {
    name = "craft-repo-status-src";
    src = upstream;
    patches = carriedPatches;
  };

  ui = buildNpmPackage {
    pname = "craft-repo-status-ui";
    inherit version src;
    nodejs = nodejs_24;
    # The locks from the unpatched source: no patch changes a dependency, and reading
    # them from `src` would build it during evaluation.
    npmDeps = importNpmLock { npmRoot = upstream; };
    npmConfigHook = importNpmLock.npmConfigHook;
    npmBuildScript = "build";

    doCheck = true;
    # Every UI test but repo.test.ts, which asks git what is committed.
    checkPhase = ''
      runHook preCheck
      node --test $(ls ui/src/*.test.ts | grep -v '/repo\.test\.ts$')
      runHook postCheck
    '';

    # The window's own controls (refresh, pin, hide, edit config, resize, the shortcut)
    # do nothing in a browser: hide them.
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r ui/index.html ui/style.css ui/build $out/
      cat > $out/static.css <<'EOF'
      #refresh, #pin, #hide, #edit-config, #shortcut, #resize, .row-refresh { display: none !important; }
      EOF
      substituteInPlace $out/index.html \
        --replace-fail '<link rel="stylesheet" href="style.css">' \
          '<link rel="stylesheet" href="style.css"><link rel="stylesheet" href="static.css">'
      runHook postInstall
    '';
  };
in
rustPlatform.buildRustPackage {
  pname = "craft-repo-status";
  inherit version src;

  # As for npmDeps: the lock no patch changes, read without building `src`.
  cargoLock.lockFile = "${upstream}/Cargo.lock";

  cargoBuildFlags = [
    "-p"
    "craft-github"
    "-p"
    "pr-github"
  ];
  cargoTestFlags = [
    "-p"
    "craft-core"
    "-p"
    "pr-core"
    "-p"
    "craft-github"
    "-p"
    "pr-github"
  ];

  postInstall = ''
    mkdir -p $out/share/craft-repo-status
    ln -s ${ui} $out/share/craft-repo-status/ui
  '';

  passthru = { inherit ui src; };

  meta = {
    description = "Craft Repo Status's fetchers and static UI: a GitHub dashboard of releases, issues and pull requests";
    homepage = "https://github.com/storytold/craft-repo-status-app";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "craft-fetch";
  };
}
