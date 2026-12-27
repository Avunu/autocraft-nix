# The service that runs AutoCraft's workspaces without Kubernetes (server.mjs says how), and the
# default seccomp profile its containers get.
{
  lib,
  runCommand,
  makeWrapper,
  nodejs_26,
  crun,
  iproute2,
  passt,
  util-linux,
  coreutils,
  systemd,
  docker,
}:

runCommand "autocraft-pods"
  {
    nativeBuildInputs = [ makeWrapper ];
    meta = {
      description = "Runs AutoCraft's workspace pods with crun, behind the Kubernetes API calls AutoCraft makes";
      license = lib.licenses.mit;
      mainProgram = "autocraft-pods";
      platforms = [ "x86_64-linux" ];
    };
  }
  ''
    mkdir -p $out/lib/autocraft-pods $out/share/autocraft-pods
    cp ${./api.mjs} $out/lib/autocraft-pods/api.mjs
    cp ${./errors.mjs} $out/lib/autocraft-pods/errors.mjs
    cp ${./oci.mjs} $out/lib/autocraft-pods/oci.mjs
    cp ${./paths.mjs} $out/lib/autocraft-pods/paths.mjs
    cp ${./pods.mjs} $out/lib/autocraft-pods/pods.mjs
    cp ${./server.mjs} $out/lib/autocraft-pods/server.mjs
    for f in $out/lib/autocraft-pods/*.mjs; do ${lib.getExe nodejs_26} --check "$f"; done
    ${lib.getExe nodejs_26} ${./seccomp.mjs} \
      ${docker.moby.src}/vendor/github.com/moby/profiles/seccomp/default.json \
      > $out/share/autocraft-pods/seccomp.json
    makeWrapper ${lib.getExe nodejs_26} $out/bin/autocraft-pods \
      --add-flags $out/lib/autocraft-pods/server.mjs \
      --set PATH ${
        lib.makeBinPath [
          coreutils
          crun
          iproute2
          passt
          systemd
          util-linux
        ]
      }
  ''
