# `autocraft-update` moves the commit an upstream input is pinned at (flake.nix, flake.lock).
# upstream-update.yml runs it every day; a person can run it in a checkout.
{
  lib,
  writeShellApplication,
  coreutils,
  curl,
  findutils,
  gnugrep,
  gnused,
  jq,
  nix,
  patch,
}:
writeShellApplication {
  name = "autocraft-update";
  runtimeInputs = [
    coreutils
    curl
    findutils
    gnugrep
    gnused
    jq
    nix
    patch
  ];
  text = builtins.readFile ./autocraft-update.sh;
  meta = {
    description = "Moves the upstream commits autocraft-nix is pinned at";
    license = lib.licenses.mit;
  };
}
