# The root filesystems of AutoCraft's workspace pods, as store paths instead of images from a
# registry (upstream's are deploy/container/Dockerfile and Containerfile.*). Every pod mounts the
# store read-only, so an image is a tree of links.
#
#   autocraft          AutoCraft's own programs: the `ws` helper and `worker pod <phase>`
#   toolchain { .. }   what a session's commands and a build's steps find on their PATH: an FHS
#                      tree, so the prebuilt binaries npm packages carry find their loader
{ pkgs }:

let
  inherit (pkgs) lib;

  certificates = {
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    NIX_SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    GIT_SSL_CAINFO = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  };

  # What `ws` and the scripts upstream runs in a pod call.
  helperTools = with pkgs; [
    bashInteractive
    coreutils
    curl
    diffutils
    file
    findutils
    gawk
    git
    gnugrep
    gnused
    gnutar
    gzip
    hostname
    jq
    procps
    ripgrep
    util-linux
    which
    xz
    zstd
  ];
in
{
  autocraft =
    { package }:
    {
      root = pkgs.runCommand "autocraft-pod-image" { } ''
        mkdir -p $out/app/deploy
        ln -s ${
          pkgs.buildEnv {
            name = "autocraft-pod-image-usr";
            paths = helperTools;
            pathsToLink = [ "/bin" ];
          }
        } $out/usr
        ln -s usr/bin $out/bin
        ln -s ${package}/lib/autocraft/deploy/container/ws $out/app/deploy/ws
      '';
      entrypoint = [ (lib.getExe package) ];
      env = certificates;
      trusted = true;
    };

  toolchain =
    {
      name,
      nodejs,
      packages ? [ ],
    }:
    {
      root =
        (pkgs.buildFHSEnv {
          name = "autocraft-toolchain-${name}";
          targetPkgs =
            p:
            helperTools
            ++ [
              nodejs
              (pkgs.pnpm_11.override { inherit nodejs; })
            ]
            ++ (with p; [
              actionlint
              gcc
              gnumake
              imagemagick
              openssl
              openssl.dev
              patch
              pkg-config
              python3
              ruff
              shellcheck
              sqlite
              stdenv.cc.cc.lib
              unzip
              uv
              zlib
              zlib.dev
            ])
            ++ packages;
        }).fhsenv;
      entrypoint = [ ];
      env = certificates // {
        # As upstream's Containerfile.node-24: the image's pnpm, whatever package.json names, and
        # headers for native modules without a download.
        COREPACK_ENABLE_DOWNLOAD_PROMPT = "0";
        npm_config_nodedir = "${nodejs}";
        npm_config_update_notifier = "false";
        pnpm_config_pm_on_fail = "ignore";
      };
      trusted = false;
    };
}
