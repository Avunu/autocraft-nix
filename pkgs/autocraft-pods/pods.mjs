// Pods, volumes and their life. State is what runs: a restart of this process ends every pod (its
// cgroup is this service's), and AutoCraft starts them again; volumes stay on disk.
import { execFile, spawn } from "node:child_process";
import {
  chmodSync, chownSync, closeSync, createWriteStream, mkdirSync, openSync, readdirSync, readFileSync, readSync, renameSync, rmdirSync, rmSync, statfsSync, writeFileSync,
} from "node:fs";
import { cpus, totalmem } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";
import { promisify } from "node:util";
import { ApiError, invalid, notFound, quantity } from "./errors.mjs";
import { processOf, envOf, sharesOf, writeBundle } from "./oci.mjs";
import { openBelow, parts } from "./paths.mjs";

const run = promisify(execFile);
const NAME = /^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$/;
const CONTAINER_NAME = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;
const DEST = /^\/[A-Za-z0-9._\/-]+$/;
const LOG_MAX = 32 * 1024 * 1024;
/**
 * How long the pod of a workspace's command reads as Running at least. Its caller looks every 2 s
 * (workspace-build.ts, POLL_MS), and AutoCraft's launcher deletes such a pod once it reads as
 * ended; on a cluster the kubelet is slow enough for the caller to see it first. Here a short
 * command starts and ends within one look, and would be reported as a pod that vanished.
 */
const SEEN_MS = 2500, CALL_LABEL = "craft.build/build-call";
const iso = () => new Date().toISOString().replace(/\.\d+Z$/, "Z");
const log = (s) => console.log(s);
/**
 * The addresses in a pod with a network. They are the same in each, and nobody else's: the host's
 * own addressing would make its gateway, which is a private address, part of the pod's network.
 * DNS_IP is the host's resolver, and HOST_IP the host's loopback for AutoCraft's own image.
 */
const POD_IP = "169.254.53.2", GATEWAY_IP = "169.254.53.1", DNS_IP = "169.254.53.53", HOST_IP = "169.254.53.54";
/** Never reached from a pod: every range that is not the public internet's. */
const PRIVATE = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4"];

/** A label selector of the forms `k=v`, `k==v`, `k!=v`, `k` and `!k`, joined by commas. */
export function matches(labels = {}, selector = "") {
  for (const part of selector.split(",").map((s) => s.trim()).filter(Boolean)) {
    let m;
    if ((m = /^([^!=]+)!=(.*)$/.exec(part))) { if (labels[m[1]] === m[2]) return false; }
    else if ((m = /^([^!=]+)==?(.*)$/.exec(part))) { if (labels[m[1]] !== m[2]) return false; }
    else if (part.startsWith("!")) { if (part.slice(1) in labels) return false; }
    else if (!(part in labels)) return false;
  }
  return true;
}

const cpuOf = (c) => quantity(c.resources?.requests?.cpu);
const memOf = (c) => quantity(c.resources?.requests?.memory);
/** What a pod asks for: its containers together, or its largest init container. */
export function requestOf(spec) {
  const sum = (f) => spec.containers.reduce((n, c) => n + f(c), 0);
  const top = (f) => Math.max(0, ...(spec.initContainers ?? []).map(f));
  return { cpu: Math.max(sum(cpuOf), top(cpuOf)), memory: Math.max(sum(memOf), top(memOf)) };
}

/** A container's output: lines stamped with the time each arrived, as the kubelet keeps them. */
class Log {
  #file; #out; #part = Buffer.alloc(0); #size = 0; #full = false;
  constructor(file) { this.#file = file; this.#out = createWriteStream(file, { mode: 0o600 }); }
  write(chunk) {
    let b = this.#part.length ? Buffer.concat([this.#part, chunk]) : chunk;
    for (let i; (i = b.indexOf(10)) >= 0; b = b.subarray(i + 1)) this.#line(b.subarray(0, i));
    if (b.length > 16384) { this.#line(b); b = Buffer.alloc(0); }
    this.#part = Buffer.from(b);
  }
  #line(l) {
    if (this.#full) return;
    if (this.#size > LOG_MAX) { this.#full = true; l = Buffer.from("autocraft-pods: the output passed 32 MiB; the rest is not kept"); }
    // Nanoseconds as the client expects them; the clock gives milliseconds.
    const out = Buffer.concat([Buffer.from(`${new Date().toISOString().replace("Z", "000000Z")} `), l, Buffer.from("\n")]);
    this.#size += out.length;
    this.#out.write(out);
  }
  end() {
    if (this.#part.length) this.#line(this.#part);
    this.#part = Buffer.alloc(0);
    return new Promise((r) => this.#out.end(r));
  }
}

/** The start of a log, at most `limit` bytes, from the lines stamped at or after `since`. */
export function readLog(file, { limit, since, timestamps }) {
  let text;
  try { text = readFileSync(file); } catch (e) { if (e.code === "ENOENT") return Buffer.alloc(0); throw e; }
  const out = [];
  let used = 0;
  for (let i = 0; i < text.length && used < limit;) {
    let end = text.indexOf(10, i);
    if (end < 0) end = text.length;
    const line = text.subarray(i, end + 1);
    i = end + 1;
    const sp = line.indexOf(32);
    if (since !== undefined && Date.parse(line.subarray(0, sp).toString()) < since) continue;
    const shown = timestamps ? line : line.subarray(sp + 1);
    out.push(shown);
    used += shown.length;
  }
  return Buffer.concat(out).subarray(0, limit);
}

export class Pods {
  constructor(config) {
    this.config = {
      ...config,
      seccomp: JSON.parse(readFileSync(config.seccomp, "utf8")),
      cpus: config.cpus ?? cpus().length,
      memory: config.memory ?? totalmem(),
    };
    this.volumesDir = join(config.stateDir, "volumes");
    this.scratchDir = join(config.stateDir, "scratch");
    this.runDir = config.runDir;
    this.pods = new Map();
    this.pvcs = new Map();
    this.configMaps = new Map();
    for (const [name, data] of Object.entries(config.configMaps ?? {})) this.configMaps.set(name, { metadata: { name, resourceVersion: "1" }, data });
    this.stopped = false;
  }

  async start() {
    for (const d of [this.volumesDir, this.runDir]) mkdirSync(d, { recursive: true, mode: 0o700 });
    await this.#sweepRun();
    rmSync(this.scratchDir, { recursive: true, force: true });
    mkdirSync(this.scratchDir, { mode: 0o700 });
    for (const name of readdirSync(this.volumesDir)) {
      try {
        const pvc = JSON.parse(readFileSync(join(this.volumesDir, name, "claim.json"), "utf8"));
        this.pvcs.set(name, pvc);
      } catch {
        // Its claim was never written, or it was being deleted.
        rmSync(join(this.volumesDir, name), { recursive: true, force: true });
      }
    }
    // systemd put this process into a group of its own below the service's (DelegateSubgroup), so
    // the service's can hand its controllers to the pods'.
    const own = readFileSync("/proc/self/cgroup", "utf8").trim().split("\n").find((l) => l.startsWith("0::")).slice(3);
    this.cgroup = join(own, "..");
    this.cgroupFs = join("/sys/fs/cgroup", this.cgroup);
    for (const d of [this.cgroupFs, join(this.cgroupFs, "pods")]) {
      mkdirSync(d, { recursive: true });
      writeFileSync(join(d, "cgroup.subtree_control"), "+cpu +memory +pids");
    }
    this.diskTimer = setInterval(() => void this.#checkDisk().catch((e) => log(`disk check: ${e.message}`)), this.config.diskCheckSec * 1000);
  }

  async stop() {
    this.stopped = true;
    clearInterval(this.diskTimer);
    await Promise.all([...this.pods.values()].map((p) => this.#end(p, 2)));
  }

  /** What an earlier process left mounted or running below the run directory. */
  async #sweepRun() {
    const mounts = readFileSync("/proc/self/mountinfo", "utf8").split("\n").map((l) => l.split(" ")[4]).filter((m) => m?.startsWith(`${this.runDir}/`));
    for (const m of mounts.reverse()) await run("umount", ["-l", m]).catch(() => {});
    for (const d of readdirSync(this.runDir)) rmSync(join(this.runDir, d), { recursive: true, force: true });
    const { stdout } = await run("ip", ["netns", "list"]);
    for (const n of stdout.split("\n").map((l) => l.split(" ")[0]).filter((x) => x.startsWith("acpod-"))) await run("ip", ["netns", "del", n]).catch(() => {});
  }

  // ---- volumes

  createPvc(pvc) {
    const name = this.#name(pvc);
    if (this.pvcs.has(name)) throw new ApiError(409, `persistentvolumeclaims "${name}" already exists`);
    quantity(pvc.spec?.resources?.requests?.storage);
    this.#room();
    const claim = { ...pvc, metadata: { ...pvc.metadata, creationTimestamp: iso(), uid: randomUUID() }, status: { phase: "Bound" } };
    const dir = join(this.volumesDir, name);
    this.#makeData(dir);
    writeFileSync(join(dir, "claim.json"), JSON.stringify(claim));
    this.pvcs.set(name, claim);
  }

  #makeData(dir) {
    mkdirSync(join(dir, "data"), { recursive: true, mode: 0o700 });
    chmodSync(dir, 0o700);
    chownSync(join(dir, "data"), this.config.uid, this.config.uid);
  }

  deletePvc(name) {
    const pvc = this.pvcs.get(name);
    if (!pvc) throw notFound("persistentvolumeclaims", name);
    pvc.metadata.deletionTimestamp ??= iso();
    this.#reapVolumes();
  }

  /** Removes the deleted volumes no pod uses any more. */
  #reapVolumes() {
    const used = new Set([...this.pods.values()].flatMap((p) => p.claims));
    for (const [name, pvc] of this.pvcs) {
      if (!pvc.metadata.deletionTimestamp || used.has(name)) continue;
      this.pvcs.delete(name);
      const dir = join(this.volumesDir, name), gone = join(this.scratchDir, `gone-${randomUUID()}`);
      // Out of the way at once, so the name is free; the files go in the background.
      renameSync(dir, gone);
      void run("rm", ["-rf", "--", gone]).catch((e) => log(`volume ${name}: ${e.message}`));
    }
  }

  listPvcs(selector) { return [...this.pvcs.values()].filter((v) => matches(v.metadata.labels, selector)); }

  /** Refuses new work while the disk is nearly full. */
  #room() {
    const s = statfsSync(this.config.stateDir);
    if (s.bavail * s.bsize < this.config.minFreeBytes) throw new ApiError(500, `less than ${Math.round(this.config.minFreeBytes / 1024 ** 3)} GiB is free for volumes`);
  }

  /** A volume or emptyDir past its size ends the pods that use it, as an eviction. */
  async #checkDisk() {
    const used = async (path) => Number((await run("du", ["-sxB1", "--", path]).catch((e) => ({ stdout: e.stdout ?? "0" }))).stdout.split("\t")[0]) || 0;
    const s = statfsSync(this.config.stateDir);
    const full = s.bavail * s.bsize < this.config.minFreeBytes / 2;
    let largest = null;
    for (const p of [...this.pods.values()]) {
      if (p.done || !p.started) continue;
      for (const v of p.disk) {
        const n = await used(v.path);
        if (v.limit && n > v.limit) { this.#evict(p, `Usage of volume "${v.name}" exceeds the limit "${v.shown}".`); break; }
        if (!largest || n > largest.n) largest = { n, p };
      }
    }
    if (full && largest && !largest.p.done) this.#evict(largest.p, "The node was low on resource: ephemeral-storage.");
  }

  #evict(p, message) {
    log(`pod ${p.name}: evicted: ${message}`);
    p.fail = { reason: "Evicted", message };
    void this.#killAll(p);
  }

  // ---- pods

  #name(o) {
    const name = o?.metadata?.name;
    if (typeof name !== "string" || !NAME.test(name)) throw invalid("metadata.name is not a name");
    if (o.metadata.namespace !== undefined && o.metadata.namespace !== this.config.namespace) throw invalid(`the namespace is ${this.config.namespace}`);
    return name;
  }

  createPod(pod) {
    if (this.stopped) throw new ApiError(503, "stopping");
    const name = this.#name(pod);
    if (this.pods.has(name)) throw new ApiError(409, `pods "${name}" already exists`);
    this.#check(pod);
    this.#room();
    const id = randomUUID().slice(0, 13);
    const spec = pod.spec;
    const p = {
      name, id, spec,
      dir: join(this.runDir, id), scratch: join(this.scratchDir, id), netns: `acpod-${id}`,
      cgroup: join(this.cgroup, "pods", id), cgroupFs: join(this.cgroupFs, "pods", id),
      claims: (spec.volumes ?? []).flatMap((v) => (v.persistentVolumeClaim ? [v.persistentVolumeClaim.claimName] : [])),
      request: requestOf(spec), mounts: [], disk: [], containers: new Map(), procs: new Set(), started: false, done: false, fail: null,
      object: {
        apiVersion: "v1", kind: "Pod",
        metadata: { ...pod.metadata, namespace: this.config.namespace, uid: randomUUID(), creationTimestamp: iso() },
        spec: { ...spec, nodeName: undefined },
        status: { phase: "Pending", conditions: [] },
      },
    };
    this.pods.set(name, p);
    log(`pod ${name}: created (${spec.containers.map((c) => c.image).join(", ")}; network ${pod.metadata.labels["craft.build/network"]})`);
    this.#schedule();
    return p.object;
  }

  /** Everything a pod may ask for here; anything else is refused rather than ignored. */
  #check(pod) {
    const spec = pod.spec ?? {};
    for (const k of ["hostNetwork", "hostPID", "hostIPC", "shareProcessNamespace", "serviceAccountName"]) if (spec[k]) throw invalid(`spec.${k} is not supported`);
    if (spec.restartPolicy !== "Never") throw invalid("only restartPolicy Never is supported");
    if (!Array.isArray(spec.containers) || !spec.containers.length) throw invalid("a pod needs containers");
    const network = pod.metadata.labels?.["craft.build/network"];
    if (!["none", "api", "fetch", "mirror"].includes(network)) throw invalid("the label craft.build/network must be none, api, fetch or mirror");
    const volumes = new Set();
    for (const v of spec.volumes ?? []) {
      const kind = Object.keys(v).filter((k) => k !== "name");
      if (!CONTAINER_NAME.test(v.name ?? "") || volumes.has(v.name)) throw invalid("a volume needs a name of its own");
      if (kind.length !== 1 || !["emptyDir", "persistentVolumeClaim", "configMap", "ephemeral"].includes(kind[0])) throw invalid(`volume ${v.name}: ${kind.join(", ")} is not supported`);
      volumes.add(v.name);
      if (v.emptyDir) quantity(v.emptyDir.sizeLimit);
    }
    const names = new Set();
    for (const c of [...(spec.initContainers ?? []), ...spec.containers]) {
      if (!CONTAINER_NAME.test(c.name ?? "") || names.has(c.name)) throw invalid("a container needs a name of its own");
      names.add(c.name);
      const image = Object.hasOwn(this.config.images, c.image) ? this.config.images[c.image] : null;
      if (!image) throw invalid(`container ${c.name}: there is no image ${c.image}`);
      // The api class reaches this host's loopback, so only AutoCraft's own programs get it.
      if (network === "api" && !image.trusted) throw invalid(`container ${c.name}: only AutoCraft's image may use the network class api`);
      if (c.securityContext?.privileged) throw invalid(`container ${c.name}: privileged`);
      processOf(this.config, image, c, envOf(image, c, pod.metadata.name));
      for (const r of [c.resources?.requests, c.resources?.limits]) for (const q of Object.values(r ?? {})) quantity(q);
      for (const m of c.volumeMounts ?? []) {
        if (!volumes.has(m.name)) throw invalid(`container ${c.name}: there is no volume ${m.name}`);
        if (!DEST.test(m.mountPath ?? "") || parts(m.mountPath.slice(1)).join("/") !== m.mountPath.slice(1)) throw invalid(`container ${c.name}: ${m.mountPath} is not a mount path`);
        if (/^\/(nix|proc|sys|dev)(\/|$)/.test(m.mountPath)) throw invalid(`container ${c.name}: nothing can be mounted at ${m.mountPath}`);
        parts(m.subPath ?? "");
      }
    }
    for (const h of spec.hostAliases ?? []) if (!/^[0-9a-f.:]+$/i.test(h.ip) || !h.hostnames.every((n) => /^[A-Za-z0-9.-]+$/.test(n))) throw invalid("hostAliases");
  }

  /** Starts the waiting pods that fit, oldest first. */
  #schedule() {
    if (this.stopped) return;
    const live = [...this.pods.values()].filter((p) => p.started && !p.done);
    let cpu = live.reduce((n, p) => n + p.request.cpu, 0), memory = live.reduce((n, p) => n + p.request.memory, 0);
    for (const p of this.pods.values()) {
      if (p.started || p.done || p.object.metadata.deletionTimestamp) continue;
      const missing = p.claims.find((c) => !this.pvcs.has(c) || this.pvcs.get(c).metadata.deletionTimestamp);
      const why = missing ? `persistentvolumeclaim "${missing}" not found`
        : memory + p.request.memory > this.config.memory ? "0/1 nodes are available: 1 Insufficient memory."
        : cpu + p.request.cpu > this.config.cpus ? "0/1 nodes are available: 1 Insufficient cpu." : null;
      const was = p.object.status.conditions.find((c) => c.type === "PodScheduled");
      if (why) {
        if (was?.message !== why) p.object.status.conditions = [{ type: "PodScheduled", status: "False", reason: "Unschedulable", message: why, lastTransitionTime: iso() }];
        continue;
      }
      cpu += p.request.cpu;
      memory += p.request.memory;
      p.started = true;
      p.object.spec.nodeName = this.config.node;
      p.object.status.startTime = iso();
      p.object.status.conditions = [{ type: "PodScheduled", status: "True", lastTransitionTime: iso() }];
      p.life = this.#live(p).catch((e) => {
        log(`pod ${p.name}: ${e.stack ?? e.message}`);
        p.fail ??= { reason: "Error", message: e.message };
      }).then(() => this.#finish(p));
    }
  }

  /** A pod from its volumes to the end of its last container. */
  async #live(p) {
    const { spec } = p, st = p.object.status;
    const deadline = Number(spec.activeDeadlineSeconds);
    if (deadline > 0) {
      p.deadline = setTimeout(() => {
        p.fail = { reason: "DeadlineExceeded", message: "Pod was active on the node longer than the specified deadline" };
        void this.#killAll(p);
      }, Math.min(deadline * 1000, 2 ** 31 - 1));
    }
    st.initContainerStatuses = (spec.initContainers ?? []).map((c) => ({ name: c.name, ready: false, state: { waiting: { reason: "PodInitializing" } } }));
    st.containerStatuses = spec.containers.map((c) => ({ name: c.name, ready: false, state: { waiting: { reason: "PodInitializing" } } }));
    mkdirSync(p.dir, { mode: 0o700 });
    mkdirSync(p.scratch, { mode: 0o700 });
    mkdirSync(p.cgroupFs);
    writeFileSync(join(p.cgroupFs, "cgroup.subtree_control"), "+cpu +memory +pids");
    await this.#network(p);
    await this.#volumes(p);
    for (const [i, c] of (spec.initContainers ?? []).entries()) {
      if (p.fail || p.ending) return;
      const running = this.#container(p, c, st.initContainerStatuses[i]);
      // A sidecar (restartPolicy Always) runs beside what follows and ends with the pod.
      if (c.restartPolicy === "Always") { await running.up; continue; }
      if ((await running.exit) !== 0) return void (p.fail ??= {});
    }
    if (p.fail || p.ending) return;
    const main = spec.containers.map((c, i) => this.#container(p, c, st.containerStatuses[i]));
    await Promise.all(main.map((m) => m.up));
    st.phase = "Running";
    const seenBy = CALL_LABEL in (p.object.metadata.labels ?? {}) ? Date.now() + SEEN_MS : 0;
    if ((await Promise.all(main.map((m) => m.exit))).some((code) => code !== 0)) p.fail ??= {};
    while (Date.now() < seenBy && !p.ending) await new Promise((r) => setTimeout(r, 50));
  }

  async #network(p) {
    const cls = p.object.metadata.labels["craft.build/network"];
    const ip = (...a) => run("ip", ["-n", p.netns, ...a]);
    await run("ip", ["netns", "add", p.netns]);
    await ip("link", "set", "lo", "up");
    p.hosts = [...(p.spec.hostAliases ?? [])];
    // `mirror` is a crate mirror's class, and nothing here is one: it gets no network either.
    if (cls === "none" || cls === "mirror") return;
    p.dns = DNS_IP;
    const args = [
      "--foreground", "--quiet", "--config-net", "--netns", `/run/netns/${p.netns}`, "--netns-only", "--runas", "0",
      // IPv4 alone: a pod with a network downloads packages or talks to this host, and one family is one set of rules.
      "--ipv4-only", "--address", POD_IP, "--netmask", "24", "--gateway", GATEWAY_IP, "--ns-ifname", "eth0",
      "--no-map-gw", "--dns-forward", DNS_IP, "-t", "none", "-u", "none", "-T", "none", "-U", "none",
      ...(cls === "api" ? ["--map-host-loopback", HOST_IP] : []),
    ];
    if (cls === "api") p.hosts.push({ ip: HOST_IP, hostnames: [this.config.hostAlias] });
    // It joins a namespace that root made, so it starts as root; it then gives up its capabilities,
    // its view of the filesystem and most system calls by itself, before it handles a packet.
    const net = spawn("pasta", args, { stdio: ["ignore", "ignore", "pipe"] });
    let err = "", gone = false;
    net.stderr.on("data", (d) => { err = (err + d).slice(-2000); });
    net.on("error", (e) => { err += e.message; gone = true; });
    net.on("exit", () => { gone = true; });
    p.net = net;
    for (let i = 0; ; i++) {
      if (JSON.parse((await ip("-j", "route", "show", "default")).stdout || "[]").length) break;
      if (gone || i > 100) throw new Error(`the pod's network did not start: ${err.trim() || "no route"}`);
      await new Promise((r) => setTimeout(r, 50));
    }
    // From here the pod reaches the gateway's other side and the addresses above, and is refused the
    // private ranges and this host's own addresses, which may be public.
    const own = JSON.parse((await run("ip", ["-j", "-4", "addr"])).stdout).flatMap((l) => l.addr_info.map((a) => `${a.local}/32`));
    const routes = [
      "flush table main",
      `add ${GATEWAY_IP}/32 dev eth0 scope link`,
      `add default via ${GATEWAY_IP} dev eth0`,
      ...[DNS_IP, ...(cls === "api" ? [HOST_IP] : [])].map((a) => `add ${a}/32 via ${GATEWAY_IP} dev eth0`),
      ...new Set([...PRIVATE, ...own]).values().map((r) => `add unreachable ${r}`),
    ];
    for (const r of routes) await ip("route", ...r.split(" "));
  }

  /** The directory behind each of the pod's volumes. */
  async #volumes(p) {
    p.volumes = new Map();
    const { uid } = this.config;
    for (const v of p.spec.volumes ?? []) {
      let path;
      if (v.persistentVolumeClaim) {
        const claim = v.persistentVolumeClaim.claimName;
        path = join(this.volumesDir, claim, "data");
        const size = this.pvcs.get(claim).spec?.resources?.requests?.storage;
        p.disk.push({ name: v.name, path, limit: quantity(size), shown: size });
      } else if (v.emptyDir?.medium === "Memory") {
        path = join(p.dir, `mem-${v.name}`);
        mkdirSync(path);
        await run("mount", ["-t", "tmpfs", "-o", `size=${Math.floor(quantity(v.emptyDir.sizeLimit) || 64 * 1024 ** 2)},mode=0777,nosuid,nodev`, "tmpfs", path]);
        p.mounts.push(path);
      } else if (v.configMap) {
        const cm = this.configMaps.get(v.configMap.name);
        if (!cm) throw new Error(`configmap "${v.configMap.name}" not found`);
        path = join(p.scratch, v.name);
        mkdirSync(path, { mode: 0o755 });
        for (const { key, path: to } of v.configMap.items ?? Object.keys(cm.data).map((key) => ({ key, path: key }))) {
          if (!Object.hasOwn(cm.data, key) || !/^[A-Za-z0-9._-]+$/.test(to) || to.startsWith("..")) throw new Error(`configmap "${v.configMap.name}" has no key ${key}`);
          writeFileSync(join(path, to), cm.data[key], { mode: 0o644 });
        }
      } else {
        // emptyDir on disk, or a claim that lives as long as the pod.
        path = join(p.scratch, v.name);
        mkdirSync(path, { mode: 0o777 });
        chmodSync(path, 0o777);
        chownSync(path, uid, uid);
        const size = v.emptyDir ? v.emptyDir.sizeLimit : v.ephemeral.volumeClaimTemplate?.spec?.resources?.requests?.storage;
        p.disk.push({ name: v.name, path, limit: quantity(size), shown: size });
      }
      p.volumes.set(v.name, path);
    }
  }

  /** Starts a container. `up` settles once it runs (or never will), `exit` with its exit code. */
  #container(p, c, status) {
    const id = `${p.id}-${c.name}`, dir = join(p.dir, c.name);
    const state = { id, running: false, process: null, log: join(p.scratch, `${c.name}.log`) };
    p.containers.set(c.name, state);
    let up;
    const isUp = new Promise((r) => { up = r; });
    const exit = (async () => {
      const image = this.config.images[c.image];
      mkdirSync(dir, { mode: 0o755 });
      // In memory, so that what is written to it counts as the container's.
      const terminationLog = join(dir, "end");
      writeFileSync(terminationLog, "", { mode: 0o666 });
      chmodSync(terminationLog, 0o666);
      const mounts = [];
      for (const [i, m] of (c.volumeMounts ?? []).entries()) {
        let source = p.volumes.get(m.name);
        if (m.subPath) {
          const fd = openBelow(source, m.subPath, this.config.uid);
          source = join(dir, `mount-${i}`);
          mkdirSync(source);
          try { await run("mount", ["--bind", `/proc/${process.pid}/fd/${fd}`, source]); } finally { closeSync(fd); }
          p.mounts.push(source);
        }
        mounts.push({ source, destination: m.mountPath, readOnly: m.readOnly === true });
      }
      state.process = writeBundle(this.config, dir, image, c, mounts, { hostname: p.name.slice(0, 63), hosts: p.hosts, dns: p.dns, netns: `/run/netns/${p.netns}`, cgroup: join(p.cgroup, c.name), terminationLog });
      const out = new Log(state.log);
      const pidFile = join(dir, "pid");
      const before = this.#oomKills(p);
      if (p.ending || p.fail) return -1;
      const child = spawn("crun", [...this.#crun(), "run", "--no-new-keyring", "--pid-file", pidFile, "--bundle", dir, id], { stdio: ["ignore", "pipe", "pipe"] });
      child.stdout.on("data", (d) => out.write(d));
      child.stderr.on("data", (d) => out.write(d));
      p.procs.add(child);
      const ended = new Promise((r) => { child.on("close", (code, sig) => r(code ?? (sig ? 137 : 1))); child.on("error", (e) => { out.write(Buffer.from(`${e.message}\n`)); r(1); }); });
      const poll = setInterval(() => {
        try { if (!readFileSync(pidFile, "utf8")) return; } catch { return; }
        clearInterval(poll);
        state.running = true;
        status.state = { running: { startedAt: iso() } };
        status.ready = true;
        up();
      }, 20);
      const startedAt = iso();
      const code = await ended;
      clearInterval(poll);
      p.procs.delete(child);
      state.running = false;
      await out.end();
      const oom = this.#oomKills(p) > before;
      status.ready = code === 0 && (p.spec.initContainers ?? []).includes(c);
      status.state = { terminated: { exitCode: code, reason: oom && code !== 0 ? "OOMKilled" : code === 0 ? "Completed" : "Error", message: head(terminationLog, 4096), startedAt, finishedAt: iso() } };
      return code;
    })().catch((e) => {
      log(`pod ${p.name}, container ${c.name}: ${e.message}`);
      status.state = { terminated: { exitCode: 128, reason: "StartError", message: e.message, startedAt: iso(), finishedAt: iso() } };
      return 128;
    }).finally(() => up());
    return { up: isUp, exit };
  }

  #crun() { return ["--root", join(this.runDir, "crun"), "--cgroup-manager", "cgroupfs"]; }

  /** The kernel's OOM kills in the pod so far; the count outlives its containers' own groups. */
  #oomKills(p) {
    try { return Number(/^oom_kill (\d+)$/m.exec(readFileSync(join(p.cgroupFs, "memory.events"), "utf8"))?.[1] ?? 0); } catch { return 0; }
  }

  /** Ends every process of the pod at once. */
  async #kill(p) {
    try { writeFileSync(join(p.cgroupFs, "cgroup.kill"), "1"); } catch { /* it has no group yet, or none any more */ }
  }

  /** Ends the pod's processes until it has ended: a container may be between its bundle and its first process. */
  async #killAll(p) {
    while (!p.done) {
      await this.#kill(p);
      await Promise.race([p.life, new Promise((r) => setTimeout(r, 200))]);
    }
  }

  /** Asks the pod's containers to end, and ends them after `grace` seconds. */
  async #end(p, grace) {
    if (p.ending) { if (grace <= 0) await this.#kill(p); return p.life; }
    p.ending = true;
    if (!p.started) return;
    if (!p.done && grace > 0) {
      await Promise.all([...p.containers.values()].filter((c) => c.running).map((c) => run("crun", [...this.#crun(), "kill", c.id, "TERM"]).catch(() => {})));
      await Promise.race([p.life, new Promise((r) => setTimeout(r, grace * 1000).unref())]);
    }
    await this.#killAll(p);
  }

  /** The pod's end: its phase, and everything but its logs and its claims' volumes goes. */
  async #finish(p) {
    clearTimeout(p.deadline);
    // Sidecars, and whatever a failed start left.
    while (p.procs.size) { await this.#kill(p); await new Promise((r) => setTimeout(r, 50)); }
    p.net?.kill("SIGKILL");
    const st = p.object.status;
    for (const s of [...(st.initContainerStatuses ?? []), ...(st.containerStatuses ?? [])]) if (s.state.waiting && p.fail?.reason) s.state = { waiting: { reason: "PodInitializing" } };
    st.phase = p.fail ? "Failed" : "Succeeded";
    if (p.fail?.reason) { st.reason = p.fail.reason; st.message = p.fail.message; }
    for (const m of p.mounts.reverse()) await run("umount", ["-l", m]).catch((e) => log(`pod ${p.name}: ${e.message}`));
    await run("ip", ["netns", "del", p.netns]).catch(() => {});
    rmSync(p.dir, { recursive: true, force: true });
    for (const d of readdirSync(p.scratch, { withFileTypes: true })) if (d.isDirectory()) await run("rm", ["-rf", "--", join(p.scratch, d.name)]).catch(() => {});
    for (let i = 0; i < 50; i++) { try { rmGroup(p.cgroupFs); break; } catch { await new Promise((r) => setTimeout(r, 50)); } }
    p.done = true;
    const codes = [...(st.initContainerStatuses ?? []), ...(st.containerStatuses ?? [])].flatMap((s) => (s.state.terminated ? [`${s.name} ${s.state.terminated.exitCode}${s.state.terminated.reason === "OOMKilled" ? " (out of memory)" : ""}`] : []));
    log(`pod ${p.name}: ${st.phase}${st.reason ? ` (${st.reason})` : ""}: ${codes.join(", ") || "nothing ran"}`);
    this.#schedule();
  }

  getPod(name) {
    const p = this.pods.get(name);
    if (!p) throw notFound("pods", name);
    return p;
  }

  listPods(selector, live) {
    return [...this.pods.values()].map((p) => p.object).filter((o) => matches(o.metadata.labels, selector) && !(live && ["Succeeded", "Failed"].includes(o.status.phase)));
  }

  deletePod(name, grace) {
    const p = this.getPod(name);
    if (!p.object.metadata.deletionTimestamp) log(`pod ${name}: deleted (grace ${grace} s)`);
    p.object.metadata.deletionTimestamp ??= iso();
    void this.#end(p, grace).then(async () => {
      if (p.started) await p.life;
      if (this.pods.get(name) !== p) return;
      this.pods.delete(name);
      rmSync(p.scratch, { recursive: true, force: true });
      this.#reapVolumes();
      this.#schedule();
    }).catch((e) => log(`pod ${name}: ${e.message}`));
  }

  resize(name, patch) {
    const p = this.getPod(name);
    for (const c of patch.spec?.containers ?? []) {
      const own = p.object.spec.containers.find((x) => x.name === c.name);
      const cpu = c.resources?.requests?.cpu;
      if (!own || cpu === undefined) throw invalid("a resize names a container and its CPU request");
      const n = quantity(cpu);
      own.resources = { ...own.resources, requests: { ...own.resources?.requests, cpu } };
      p.request = requestOf(p.object.spec);
      // The weight crun derives from the same shares (OCI's conversion to cgroup v2).
      const weight = Math.min(10000, Math.max(1, Math.round(1 + ((sharesOf(cpu) - 2) * 9999) / 262142)));
      if (n > 0 && p.containers.get(c.name)?.running) try { writeFileSync(join(p.cgroupFs, c.name, "cpu.weight"), String(weight)); } catch (e) { log(`pod ${name}: resize: ${e.message}`); }
    }
    this.#schedule();
    return p.object;
  }

  log(name, container, o) {
    const p = this.getPod(name);
    const c = p.containers.get(container);
    if (!c) throw new ApiError(400, `container "${container}" in pod "${name}" is waiting to start or does not exist`);
    return readLog(c.log, o);
  }

  /** Starts `argv` in a running container, with the container's own user, limits and restrictions. */
  exec(name, container, argv) {
    const p = this.getPod(name);
    const c = p.containers.get(container);
    if (!c?.running || p.ending) throw new ApiError(500, `container not found or not running ("${container}" in pod "${name}")`);
    const file = join(p.dir, `exec-${randomUUID()}.json`);
    writeFileSync(file, JSON.stringify({ ...c.process, args: argv }));
    const child = spawn("crun", [...this.#crun(), "exec", "--process", file, c.id], { stdio: ["pipe", "pipe", "pipe"] });
    child.on("close", () => rmSync(file, { force: true }));
    return child;
  }

  node() {
    const allocatable = { cpu: String(this.config.cpus), memory: String(Math.floor(this.config.memory)), "ephemeral-storage": String(Math.floor(statfsSync(this.config.stateDir).bavail * statfsSync(this.config.stateDir).bsize)), pods: "110" };
    return {
      metadata: { name: this.config.node, labels: { "kubernetes.io/hostname": this.config.node, "kubernetes.io/arch": process.arch === "arm64" ? "arm64" : "amd64" } },
      spec: {},
      status: { conditions: [{ type: "Ready", status: "True", lastTransitionTime: this.since ??= iso() }], allocatable, addresses: [{ type: "Hostname", address: this.config.node }] },
    };
  }
}

function head(file, n) {
  const fd = openSync(file, "r");
  try {
    const b = Buffer.alloc(n);
    return b.subarray(0, readSync(fd, b, 0, n, 0)).toString("utf8");
  } finally { closeSync(fd); }
}

/** Removes a control group and those below it; they hold no process any more. */
function rmGroup(dir) {
  let names;
  try { names = readdirSync(dir, { withFileTypes: true }); } catch (e) { if (e.code === "ENOENT") return; throw e; }
  for (const d of names) if (d.isDirectory()) rmGroup(join(dir, d.name));
  rmdirSync(dir);
}
