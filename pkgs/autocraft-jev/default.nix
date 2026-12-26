# `jev`, the command AutoCraft calls for TypeSafe's Jev model, over TypeSafe's HTTP API.
# Upstream runs one it does not publish; jev.mjs has what it expects of it, and
# checks.jev holds that against upstream's own code.
{
  lib,
  runCommand,
  makeWrapper,
  nodejs_26,
}:

runCommand "autocraft-jev"
  {
    nativeBuildInputs = [ makeWrapper ];
    meta = {
      description = "The jev command AutoCraft runs, over TypeSafe's API";
      license = lib.licenses.mit;
      mainProgram = "jev";
      platforms = [ "x86_64-linux" ];
    };
  }
  ''
    install -Dm444 ${./jev.mjs} $out/lib/autocraft-jev/jev.mjs
    makeWrapper ${lib.getExe nodejs_26} $out/bin/jev \
      --add-flags $out/lib/autocraft-jev/jev.mjs
  ''
