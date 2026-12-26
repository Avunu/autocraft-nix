# `jev` against upstream's own code: askJev and exec from the built server start the
# command as the runner does, over a scratch database, with a stand-in for TypeSafe's API.
# An upstream commit that calls `jev` another way, or reads its output another way, fails
# here. The stand-in's replies follow TypeSafe's published schema (typesafe-sdk).
{
  pkgs,
  checks,
  self,
}:

let
  packages = self.packages.${pkgs.stdenv.hostPlatform.system};
in
checks.script "jev"
  {
    tools = [
      packages.autocraft-jev
      packages.autocraft.nodejs
    ];
  }
  ''
    export HOME=$PWD/home AUTOCRAFT_DB=$PWD/mirror.db XDG_CACHE_HOME=$PWD/cache
    mkdir -p "$HOME" "$XDG_CACHE_HOME"
    export AUTOCRAFT_SRC=${packages.autocraft}/lib/autocraft/src
    node --no-warnings ${./jev.mjs}
  ''
