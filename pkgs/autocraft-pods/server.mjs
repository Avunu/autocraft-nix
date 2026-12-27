// autocraft-pods: what AutoCraft needs of a cluster, without one.
//
// Upstream runs every review, fix and build in a "workspace pod", through about twenty calls of
// the Kubernetes API (src/build/kube-api.ts). This process answers those calls on loopback and
// runs each pod's containers with crun, on root filesystems Nix built. Nothing else of
// Kubernetes is here: one node, no scheduler beyond "does it fit", no controllers, no registry.
//
//   api.mjs    the HTTPS server: routes, the bearer token, exec over WebSocket
//   pods.mjs   pods, volumes and their life
//   oci.mjs    a container spec as an OCI bundle
//   paths.mjs  opening paths on volumes that a pod may have written to
//
// usage: autocraft-pods <config.json>   (made by modules/pods.nix)
import { readFileSync } from "node:fs";
import { Pods } from "./pods.mjs";
import { serve } from "./api.mjs";

const config = JSON.parse(readFileSync(process.argv[2], "utf8"));
const pods = new Pods(config);
await pods.start();
const server = await serve(config, pods);
console.log(`listening on ${config.host}:${config.port}; images: ${Object.keys(config.images).join(", ")}`);
if (process.env.NOTIFY_SOCKET) (await import("node:child_process")).spawn("systemd-notify", ["--ready"], { stdio: "inherit" });

let stopping = false;
for (const sig of ["SIGTERM", "SIGINT"]) {
  process.on(sig, () => {
    if (stopping) return;
    stopping = true;
    server.close();
    server.closeAllConnections();
    void pods.stop().finally(() => process.exit(0));
  });
}
