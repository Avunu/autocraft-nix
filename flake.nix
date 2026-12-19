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

  outputs =
    inputs@{ self, flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      flake.nixosModules = {
        # services.autocraft, with this flake's package as the default.
        server =
          { lib, pkgs, ... }:
          {
            imports = [ ./modules/server.nix ];
            services.autocraft.package =
              lib.mkDefault
                self.packages.${pkgs.stdenv.hostPlatform.system}.autocraft;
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
          carriedPatches = import ./lib/patches.nix pkgs.lib ./patches;
        in
        {
          packages = rec {
            autocraft = pkgs.callPackage ./pkgs/autocraft {
              inherit (inputs) pnpm2nix;
              nodeLib = inputs.nix-devops.lib.node;
              upstream = inputs.autocraft;
              inherit carriedPatches;
            };
            autocraft-task-runner = pkgs.callPackage ./pkgs/autocraft-task-runner {
              upstream = inputs.autocraft;
              inherit carriedPatches;
            };
            craft-repo-status = pkgs.callPackage ./pkgs/craft-repo-status {
              upstream = inputs.craft-repo-status-app;
              carriedPatches = import ./lib/patches.nix pkgs.lib ./patches/craft-repo-status;
            };
            default = autocraft;
          };
          checks = {
            vm = import ./tests/vm.nix { inherit pkgs self system; };
            task-runner = import ./tests/task-runner.nix { inherit pkgs self system; };
            repo-status = import ./tests/repo-status.nix { inherit pkgs self; };
          };
          formatter = pkgs.nixfmt;
        };
    };
}
