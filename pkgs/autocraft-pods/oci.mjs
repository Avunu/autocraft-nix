// One container of a pod as an OCI bundle: a root of links into the image's store path, the
// mounts the pod names, and the restrictions every container gets whatever its spec says: a fixed
// unprivileged uid, no capabilities, no new privileges, a read-only root, the default seccomp
// profile and the pod's own network namespace.
import { chmodSync, lstatSync, mkdirSync, readdirSync, readlinkSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { invalid, quantity } from "./errors.mjs";

const OWN_ETC = new Set(["resolv.conf", "hosts", "hostname", "passwd", "group", "nsswitch.conf"]);
const OWN_TOP = new Set(["proc", "sys", "dev", "nix", "etc", "tmp", "run", "work", "home"]);
const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/** What the kernel's default masks hide, as every OCI runtime's default spec does. */
const MASKED = ["/proc/acpi", "/proc/asound", "/proc/kcore", "/proc/keys", "/proc/latency_stats", "/proc/timer_list", "/proc/timer_stats", "/proc/sched_debug", "/proc/scsi", "/sys/firmware", "/sys/devices/virtual/powercap"];
const READONLY = ["/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys", "/proc/sysrq-trigger"];

/** The container's process: its argv, env and working directory with the fixed restrictions. */
export function processOf(config, image, c, env) {
  const args = [...(c.command ?? image.entrypoint ?? []), ...(c.args ?? [])];
  if (!args.length || !args.every((a) => typeof a === "string" && !a.includes("\0"))) throw invalid(`container ${c.name} has no usable command`);
  return {
    terminal: false,
    user: { uid: config.uid, gid: config.uid, umask: 0o022 },
    args,
    env: Object.entries(env).map(([k, v]) => `${k}=${v}`),
    cwd: c.workingDir ?? "/",
    capabilities: { bounding: [], effective: [], permitted: [], inheritable: [], ambient: [] },
    noNewPrivileges: true,
    rlimits: [{ type: "RLIMIT_NOFILE", soft: 65536, hard: 65536 }],
    oomScoreAdj: 500,
  };
}

export function envOf(image, c, hostname) {
  const env = { PATH: "/usr/local/bin:/usr/bin:/bin", HOSTNAME: hostname, ...image.env };
  for (const e of c.env ?? []) {
    if (!NAME.test(e.name ?? "")) throw invalid(`container ${c.name}: "${e.name}" is not a variable name`);
    if (e.valueFrom) throw invalid(`container ${c.name}: ${e.name} comes from a Secret or a field, which there is none of here`);
    env[e.name] = String(e.value ?? "");
  }
  return env;
}

/**
 * A link in the container's root for one entry of an image. An image's own link is kept as it is
 * written (`/lib` to `/usr/lib` means the container's), and anything else is linked to in the store.
 */
function linkTo(from, to) {
  symlinkSync(lstatSync(from).isSymbolicLink() ? readlinkSync(from) : from, to);
}

/** Links to the image's top directories; real, empty directories where the pod mounts something. */
function makeRoot(root, image, mountPaths, o) {
  mkdirSync(root, { recursive: true });
  for (const d of ["proc", "sys", "dev", "nix/store", "etc", "tmp", "run", "work", "home"]) mkdirSync(join(root, d), { recursive: true });
  chmodSync(join(root, "tmp"), 0o1777);
  for (const e of readdirSync(image.root)) if (!OWN_TOP.has(e)) linkTo(join(image.root, e), join(root, e));
  const etc = join(image.root, "etc");
  let names = [];
  try { names = readdirSync(etc); } catch { /* an image without /etc */ }
  for (const e of names) if (!OWN_ETC.has(e)) linkTo(join(etc, e), join(root, "etc", e));
  writeFileSync(join(root, "etc/passwd"), `root:x:0:0:root:/:/bin/sh\nautocraft:x:${o.uid}:${o.uid}:AutoCraft pod:/tmp:/bin/sh\n`);
  writeFileSync(join(root, "etc/group"), `root:x:0:\nautocraft:x:${o.uid}:\n`);
  writeFileSync(join(root, "etc/nsswitch.conf"), "passwd: files\ngroup: files\nhosts: files dns\n");
  writeFileSync(join(root, "etc/hostname"), `${o.hostname}\n`);
  writeFileSync(join(root, "etc/hosts"), `127.0.0.1 localhost\n::1 localhost\n127.0.0.1 ${o.hostname}\n${o.hosts.map((h) => `${h.ip} ${h.hostnames.join(" ")}\n`).join("")}`);
  writeFileSync(join(root, "etc/resolv.conf"), o.dns ? `nameserver ${o.dns}\n` : "");
  for (const p of mountPaths) {
    // Below an image's directory there is only the store, which nothing can be mounted over.
    let at = root;
    for (const part of p.split("/").filter(Boolean)) {
      at = join(at, part);
      let st = null;
      try { st = lstatSync(at); } catch { /* made below */ }
      if (st && !st.isDirectory()) throw invalid(`nothing can be mounted at ${p}: the image has it`);
      if (!st) mkdirSync(at);
    }
  }
}

/**
 * Writes the bundle of container `c` into `dir`. `mounts`: { source, destination, readOnly }[], each source a path only root
 * can change; `o`: { hostname, hosts, dns, netns, cgroup, terminationLog }.
 */
export function writeBundle(config, dir, image, c, mounts, o) {
  const root = join(dir, "rootfs");
  // A mount below another one's path is made on that volume by the runtime, not in the root.
  const under = (p) => mounts.some((m) => m.destination !== p && p.startsWith(`${m.destination}/`));
  makeRoot(root, image, mounts.map((m) => m.destination).filter((p) => !under(p)), { ...o, uid: config.uid });
  const env = envOf(image, c, o.hostname);
  const process = processOf(config, image, c, env);
  const limits = c.resources?.limits ?? {}, requests = c.resources?.requests ?? {};
  const cpu = quantity(limits.cpu), memory = Math.floor(quantity(limits.memory));
  const spec = {
    ociVersion: "1.1.0",
    process,
    root: { path: "rootfs", readonly: true },
    hostname: o.hostname,
    mounts: [
      { destination: "/proc", type: "proc", source: "proc", options: ["nosuid", "noexec", "nodev"] },
      { destination: "/dev", type: "tmpfs", source: "tmpfs", options: ["nosuid", "strictatime", "mode=755", "size=65536k"] },
      { destination: "/dev/pts", type: "devpts", source: "devpts", options: ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620"] },
      { destination: "/dev/shm", type: "tmpfs", source: "shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=256m"] },
      { destination: "/dev/termination-log", type: "bind", source: o.terminationLog, options: ["bind", "rw", "nosuid", "nodev", "noexec"] },
      { destination: "/sys", type: "sysfs", source: "sysfs", options: ["nosuid", "noexec", "nodev", "ro"] },
      { destination: "/sys/fs/cgroup", type: "cgroup", source: "cgroup", options: ["nosuid", "noexec", "nodev", "relatime", "ro"] },
      { destination: "/nix/store", type: "bind", source: "/nix/store", options: ["bind", "ro", "nosuid", "nodev"] },
      ...[...mounts].sort((a, b) => a.destination.length - b.destination.length)
        .map((m) => ({ destination: m.destination, type: "bind", source: m.source, options: ["bind", "nosuid", "nodev", m.readOnly ? "ro" : "rw"] })),
    ],
    linux: {
      namespaces: [{ type: "pid" }, { type: "ipc" }, { type: "uts" }, { type: "mount" }, { type: "cgroup" }, { type: "network", path: o.netns }],
      cgroupsPath: o.cgroup,
      resources: {
        ...(memory ? { memory: { limit: memory, swap: memory } } : {}),
        cpu: { shares: sharesOf(requests.cpu), ...(cpu ? { period: 100000, quota: Math.max(1000, Math.round(cpu * 100000)) } : {}) },
        pids: { limit: config.pidsLimit },
      },
      seccomp: config.seccomp,
      maskedPaths: MASKED,
      readonlyPaths: READONLY,
    },
  };
  mkdirSync(dirname(join(dir, "config.json")), { recursive: true });
  writeFileSync(join(dir, "config.json"), JSON.stringify(spec));
  return process;
}

export const sharesOf = (cpu) => Math.min(262144, Math.max(2, Math.round((quantity(cpu) || 0.1) * 1024)));
