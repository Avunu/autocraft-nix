{
  description = "AutoCraft on Nix: the backlog server, its Task Runner and Craft Repo Status, as packages and NixOS modules";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Upstream source at one commit. The server is built from its two pnpm locks (the
    # server's and the dashboard's), so the commit pins both the code and the
    # dependencies that run. Nix-specific changes are carried in patches/, not a fork.
    autocraft = {
      url = "github:storytold/autocraft/1f4e35e8346cc7ad3a3808530f25b167296e12c9";
      flake = false;
    };
    # Craft Repo Status, for its fetchers and UI (packages.craft-repo-status); its carried
    # patches are in patches/craft-repo-status/.
    craft-repo-status-app = {
      url = "github:storytold/craft-repo-status-app/f78fe9af341589544e9319284758e2815cd17802";
      flake = false;
    };
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    # The pnpm lock importer, as rakazo-nix, frappe-nix and odoo-nix take it.
    nix-devops = {
      url = "github:Avunu/nix-devops/release";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
    # pnpm2nix's lockfile.nix turns a lock into one fetch per package. A source tree,
    # not a flake, so its own inputs add nothing to this lock.
    pnpm2nix = {
      url = "github:FliegendeWurst/pnpm2nix-nzbr";
      flake = false;
    };
  };

  # Nix takes a nixConfig only from the flake it is run on, never from an input's, so this names
  # nix-devops's cache too, which this repository builds on. Both are public.
  nixConfig = {
    extra-substituters = [
      "https://cache.avunu.io/autocraft-nix"
      "https://cache.avunu.io/nix-devops"
    ];
    extra-trusted-public-keys = [
      "autocraft-nix-1:QX0sJKK1Lp9cbvF+f1rSMKlFuqVhd+718GcNCHGFLQY="
      "nix-devops-1:yB/UIHsKLQXLTkDUo+pIbsDj1R9gpKsjqVpR7ZHu1gE="
    ];
  };

  outputs =
    inputs@{ self, flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      flake.nixosModules = {
        # services.autocraft, with this flake's package as the default.
        server =
          { lib, pkgs, ... }:
          {
            imports = [ ./modules/server.nix ];
            services.autocraft = {
              package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft;
              jev.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft-jev;
              pods.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft-pods;
            };
          };
        # services.autocraft-task-runner: a Task Runner on a workstation.
        task-runner =
          { lib, pkgs, ... }:
          {
            imports = [ ./modules/task-runner.nix ];
            services.autocraft-task-runner.package =
              lib.mkDefault
                self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft-task-runner;
          };
        # services.craft-repo-status: Craft Repo Status as a web page, fetched on a timer.
        repo-status =
          { lib, pkgs, ... }:
          {
            imports = [ ./modules/repo-status.nix ];
            services.craft-repo-status.package =
              lib.mkDefault
                self.packages.${pkgs.stdenv.hostPlatform.system}.craft-repo-status;
          };
        default = self.nixosModules.server;
      };

      # The server is built for x86_64-linux only, like the cluster it runs on.
      systems = [ "x86_64-linux" ];

      perSystem =
        { pkgs, system, ... }:
        let
          inherit (pkgs) lib;
          carriedPatches = import ./lib/patches.nix lib ./patches;
          base = inputs.nix-devops.lib;
          # Checks named autocraft-nix-<x>-check (VM tests: vm-test-run-autocraft-nix-<x>).
          checks = base.checks.mk {
            inherit pkgs;
            product = "autocraft-nix";
          };
        in
        {
          packages = rec {
            autocraft = pkgs.callPackage ./pkgs/autocraft {
              inherit (inputs) pnpm2nix;
              nodeLib = inputs.nix-devops.lib.node;
              upstream = inputs.autocraft;
              inherit carriedPatches;
            };
            autocraft-jev = pkgs.callPackage ./pkgs/autocraft-jev { };
            autocraft-pods = pkgs.callPackage ./pkgs/autocraft-pods { };
            autocraft-task-runner = pkgs.callPackage ./pkgs/autocraft-task-runner {
              upstream = inputs.autocraft;
              inherit carriedPatches;
            };
            autocraft-update = pkgs.callPackage ./pkgs/autocraft-update { };
            craft-repo-status = pkgs.callPackage ./pkgs/craft-repo-status {
              upstream = inputs.craft-repo-status-app;
              carriedPatches = import ./lib/patches.nix pkgs.lib ./patches/craft-repo-status;
            };
            default = autocraft;
          };
          checks = {
            nix-lint = base.checks.nixLint {
              inherit pkgs;
              product = "autocraft-nix";
              src = self;
            };
            shared-config = base.checks.sharedConfig {
              inherit pkgs;
              product = "autocraft-nix";
              src = self;
              # There is no Python here, so no ruff.toml.
              files = [
                ".editorconfig"
                ".pre-commit-config.yaml"
                "committed.toml"
              ];
            };
            # actionlint (with shellcheck over each run:) and zizmor, offline,
            # with .github/zizmor.yml.
            workflows =
              checks.script "workflows"
                {
                  tools = [
                    pkgs.actionlint
                    pkgs.git
                    pkgs.shellcheck
                    pkgs.zizmor
                  ];
                }
                ''
                  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
                  mkdir repo
                  cp -r ${./.github} repo/.github
                  chmod -R u+w repo
                  cd repo
                  git init -q
                  actionlint
                  zizmor --offline --config .github/zizmor.yml .github/workflows
                '';
            jev = import ./tests/jev.nix { inherit checks pkgs self; };
            review-model = import ./tests/review-model.nix { inherit checks pkgs self; };
            pods = import ./tests/pods.nix { inherit checks pkgs self; };
            pods-nested = import ./tests/pods.nix {
              inherit checks pkgs self;
              nested = true;
            };
            server = import ./tests/server.nix { inherit checks pkgs self; };
            task-runner = import ./tests/task-runner.nix { inherit checks pkgs self; };
            repo-status = import ./tests/repo-status.nix { inherit checks pkgs self; };
            autocraft-update = import ./tests/autocraft-update.nix { inherit checks pkgs self; };
            upstream-update = import ./tests/upstream-update.nix { inherit checks pkgs; };
          }
          # ci-pins, dependabot and check-names. env-vars does not apply: the
          # AUTOCRAFT_* variables are upstream's names.
          // removeAttrs (base.checks.conventions {
            inherit pkgs;
            checks = self.checks.${system};
            # These two move only what this repository's CI and hooks run
            # (.github/dependabot.yml).
            dependabot.development = [
              { ecosystem = "pre-commit"; }
              { ecosystem = "github-actions"; }
            ];
            product = "autocraft-nix";
            src = self;
          }) [ "env-vars" ];
          devShells.default = pkgs.mkShell {
            packages = [
              pkgs.actionlint
              pkgs.committed
              pkgs.deadnix
              pkgs.gh
              pkgs.nixfmt-rs
              pkgs.prek
              pkgs.shellcheck
              pkgs.statix
              pkgs.zizmor
            ];
          };
          # `nix fmt` with no arguments formats the whole tree.
          formatter = pkgs.writeShellScriptBin "autocraft-nix-fmt" ''
            if [ "$#" -gt 0 ]; then exec ${lib.getExe pkgs.nixfmt-rs} "$@"; fi
            exec ${pkgs.findutils}/bin/find . \
              \( -path ./.git -o -path ./.direnv \) -prune -o \
              -name '*.nix' -type f -exec ${lib.getExe pkgs.nixfmt-rs} {} +
          '';
        };
    };
}
