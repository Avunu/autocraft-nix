// Upstream's Kubernetes client and pod specs against autocraft-pods (tests/pods.nix).
// usage: node pods.mjs <the AutoCraft package's app directory> client|worker [nested]
// `client` needs AutoCraft's runner stopped: it ends pods it did not start. `worker` needs it
// running: the worker API is its.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const app = process.argv[2];
const load = (m) => import(`${app}/src/${m}`);
const { inClusterApi, KubeError } = await load("build/kube-api.ts");
const specs = await load("build/workspace-pods.ts");
const build = await load("build/pods.ts");
const api = inClusterApi();
assert(api, "AutoCraft does not see a cluster");

const NS = "autocraft", IMAGE = process.env.AUTOCRAFT_IMAGE, NODE = "autocraft-nix/node-24";
const s = {
  ...build.DEFAULT_SETTINGS, namespace: NS, workerUrl: "http://autocraft-worker-api:8981", workspacePriority: "cluster-default", workspaceCpuRequest: "250m", workspaceCpuLimit: "2", workspaceMemoryRequest: "512Mi", workspaceMemoryLimit: "512Mi",
  workspaceEphemeralLimit: "1Gi", workspaceStorage: "1Gi", storage: "1Gi", cpuRequest: "1", cpuLimit: "2", ephemeralLimit: "1Gi", toolchainImages: { "node-24": NODE },
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
/** One part of the test. A failure is told and the next part runs, so one run shows them all. */
const step = async (name, f) => {
  const t = Date.now();
  try { await f(); console.log(`ok   ${name} (${Date.now() - t} ms)`); } catch (e) { failed++; console.log(`FAIL ${name}: ${String(e.stack ?? e).slice(0, 1500).split("\n").filter((l) => !/node:internal|kube-api/.test(l)).join("\n")}`); }
};
const pod = async (name) => (await api.listPods(NS, "app.kubernetes.io/name")).find((p) => p.metadata.name === name);
// Every limit on a wait is far past what it takes: a shared CI runner can be many times slower, and a
// wait ends as soon as what it waits for is there.
async function until(name, ok, ms = 120_000) {
  for (const end = Date.now() + ms; ;) {
    const p = await pod(name);
    if (ok(p)) return p;
    if (Date.now() > end) throw new Error(`${name}: ${JSON.stringify(p?.status, null, 1)}`);
    await sleep(100);
  }
}
const running = (p) => { if (p && ended(p)) throw new Error(`${p.metadata.name} ended: ${JSON.stringify(p.status)}`); return p?.status.phase === "Running" && p.status.containerStatuses[0].ready; };
const ended = (p) => ["Succeeded", "Failed"].includes(p?.status.phase);
const exec = async (name, argv, o = {}) => {
  const r = await api.exec(NS, name, specs.WS_CONTAINER, argv, { maxOut: 4 << 20, timeoutMs: 180_000, ...o });
  return { ...r, out: r.stdout.toString(), err: r.stderr.toString() };
};
const ok = async (name, argv, o) => {
  const r = await exec(name, argv, o);
  assert.equal(r.exitCode, 0, `${argv.join(" ")}: ${JSON.stringify({ ...r, stdout: undefined, stderr: undefined })}`);
  return r.out;
};
const sh = (name, text, o) => ok(name, ["sh", "-c", text], o);
const refused = async (promise, status, what) => assert.rejects(promise, (e) => e instanceof KubeError && e.status === status, what);

const ctx = { s, envId: "pods", appImage: IMAGE, toolchainImage: NODE, toolchain: "node-24", limits: { deadlineSec: 600 } };
const W = "ws-1";

const one = (name, command, o = {}) => ({
  apiVersion: "v1", kind: "Pod", metadata: { name, namespace: NS, labels: { "app.kubernetes.io/name": "test", "craft.build/network": o.network ?? "none" } },
  spec: {
    restartPolicy: "Never", activeDeadlineSeconds: o.deadline ?? 180, terminationGracePeriodSeconds: 1,
    volumes: [{ name: "tmp", emptyDir: { sizeLimit: o.tmp ?? "64Mi" } }, ...(o.volumes ?? [])], initContainers: o.init ?? [],
    containers: o.containers ?? [{ name: "main", image: o.image ?? NODE, command: ["sh", "-c", command], resources: { limits: { memory: o.memory ?? "128Mi", cpu: "1" }, requests: { memory: o.request ?? "64Mi", cpu: "100m" } }, volumeMounts: [{ name: "tmp", mountPath: "/tmp" }, ...(o.mounts ?? [])] }],
  },
});
async function outcome(spec, ms) {
  await api.createPod(NS, spec);
  return until(spec.metadata.name, ended, ms);
}

const tree = mkdtempSync(join(tmpdir(), "tree-"));
writeFileSync(join(tree, "package.json"), '{"name":"example","scripts":{"test":"node test.js"}}\n');
writeFileSync(join(tree, "test.js"), 'console.log("the needle is here");\n');
const git = (...a) => execFileSync("git", ["-C", tree, "-c", "user.name=t", "-c", "user.email=t@example.test", ...a]);
git("init", "-q"); git("add", "."); git("commit", "-qm", "x");
const sha = git("rev-parse", "HEAD").toString().trim();

if (process.argv[3] === "worker") {
await step("the api class reaches the worker API and nothing private", async () => {
  // AutoCraft's own image; upstream's task pod fetches its task from here.
  const p = await outcome(one("t-api", "curl -s -o /dev/null -w '%{http_code}' http://autocraft-worker-api:8981/ ; echo; timeout 3 bash -c 'echo > /dev/tcp/10.99.0.1/22' && echo reached; timeout 3 bash -c 'echo > /dev/tcp/127.0.0.1/8981' && echo loopback; true", { network: "api", image: IMAGE }));
  const out = await api.podLog(NS, "t-api", "main", 1000);
  assert.equal(p.status.phase, "Succeeded", out);
  // 401: the worker API answered, and wants a key.
  assert.match(out, /^401$/m, out);
  assert.doesNotMatch(out, /reached|^loopback/m);
  await api.deletePod(NS, "t-api");
});

await step("the fetch class reaches public addresses only", async () => {
  // tests/pods.nix answers on the first three: another machine, a private address, and a public one that is this host's own unless it is a container.
  const get = (url) => `curl -s -m 3 -o /dev/null -w '%{http_code}\\n' ${url}`;
  await outcome(one("t-fetch", [get("http://203.0.113.1:8000/"), get("http://10.99.0.1:8000/"), get("http://198.51.100.1:8000/"), get("http://127.0.0.1:8981/"), get("http://169.254.53.54:8981/")].join("; "), { network: "fetch" }));
  assert.equal(await api.podLog(NS, "t-fetch", "main", 1000), `200\n000\n${process.argv[4] === "nested" ? "200" : "000"}\n000\n000\n`);
  await api.deletePod(NS, "t-fetch");
});

await step("upstream's task pod starts AutoCraft's worker", async () => {
  await api.createPvc(NS, build.pvcSpec(s, "pods", 77, "t-task"));
  const spec = build.taskPod({ s, envId: "pods", taskId: 77, name: "t-task", pvc: "t-task", stage: 0, deadlineSec: 180, node: null, lane: "background" }, IMAGE, "no-such-key");
  spec.metadata.labels["app.kubernetes.io/name"] = "test";
  const p = await outcome(spec);
  const out = await api.podLog(NS, "t-task", "task", 4000);
  // The server knows no such task, and says so: the worker ran and reached it.
  assert.equal(p.status.phase, "Failed");
  assert.match(out + p.status.containerStatuses[0].state.terminated.message, /40[134]|key|refused|unauthori[sz]ed|not found/i, out);
  await api.deletePod(NS, "t-task");
  await api.deletePvc(NS, "t-task");
});
await step("AutoCraft itself opens a workspace on a commit, works in it, builds in it and closes it", async () => {
  const { openDb } = await load("db/open.ts");
  const { createWorkspace, endWorkspace, getWorkspace } = await load("build/workspaces.ts");
  const { ownerOf, queueCall, awaitCall } = await load("build/agent-workspaces.ts");
  const { Git, fixupDir, exec: gitExec } = await load("github/git.ts");
  // The clone the server would have fetched from GitHub.
  const g = new Git(gitExec, fixupDir(), "example");
  await g.init();
  execFileSync("git", ["--git-dir", g.dir, "fetch", "--quiet", tree, "+HEAD:refs/workspace/base"]);
  const db = await openDb();
  await (await load("repos.ts")).trackRepo(db, "test", "Avunu/example");
  const id = await createWorkspace(db, { repo: "example", baseSha: sha, envId: "pods", limits: { deadlineSec: 3600 }, owner: ownerOf("alice") });
  const call = async (tool, args) => {
    const n = await queueCall(db, id, tool, args, "alice");
    const r = await awaitCall(db, id, n, { waitMs: 90_000 });
    if (!r) throw new Error(`${tool}: no answer; ${JSON.stringify(await getWorkspace(db, id))}`);
    return r;
  };
  const read = await call("read", { path: "test.js" });
  assert(!read.isError && /the needle is here/.test(read.text), read.text);
  const grep = await call("grep", { pattern: "needle" });
  assert(!grep.isError && /test\.js/.test(grep.text), grep.text);
  const write = await call("write", { path: "new.js", content: "console.log(6 * 7);\n" });
  assert(!write.isError, write.text);
  const shell = await call("shell", { command: "npm test && node new.js" });
  assert(!shell.isError && /the needle is here[^]*\b42\b/.test(shell.text), shell.text);
  await endWorkspace(db, id);
  for (let i = 0; (await api.listPods(NS, specs.workspaceSelector(id))).length || (await api.listPvcs(NS, "app.kubernetes.io/name")).length; i++) {
    assert(i < 900, "the workspace's pods or volume are left");
    await sleep(200);
  }
});
await step("AutoCraft runs a build task: source, a step that fetches, one that does not, and an artifact", async () => {
  const { openDb } = await load("db/open.ts");
  const { createTask, getTaskDetail } = await load("build/tasks.ts");
  const db = await openDb();
  const id = await createTask(db, {
    step: "smoke-test", repo: "example", headSha: sha, requires: { os: "linux", toolchains: ["node-24"] },
    plan: [
      { name: "fetch", cmd: ["sh", "-c", "curl -sf http://203.0.113.1:8000/ -o /cache/fetched"], network: "fetch", timeoutSec: 180 },
      { name: "test", cmd: ["sh", "-c", "test -s /cache/fetched && npm test > out.txt && ! curl -s -m 2 http://203.0.113.1:8000/"], network: "none", timeoutSec: 180, artifacts: ["out.txt"] },
    ],
  });
  for (let i = 0; ; i++) {
    const t = await db.fresh(() => getTaskDetail(db, id));
    if (["done", "failed", "lost", "cancelled"].includes(t.state)) {
      const told = JSON.stringify(t).slice(0, 1400);
      assert.equal(t.state, "done", told);
      assert(t.results.length >= 2 && t.results.every((r) => r.exitCode === 0 || r.ok), told);
      assert.match(JSON.stringify(t), /out\.txt/, told);
      return;
    }
    if (i > 600) throw new Error(`the task did not end: ${JSON.stringify(t).slice(0, 1400)}`);
    await sleep(500);
  }
});
process.exit(failed ? 1 : 0);
}

await step("the node, the quota and access", async () => {
  const [node] = await api.listNodes();
  assert.equal(node.status.allocatable.cpu, "2");
  assert.deepEqual(await api.getNode(node.metadata.name).then((n) => n.metadata), node.metadata);
  assert.equal(await api.getNode("other"), null);
  assert.deepEqual(await api.getQuota(NS), []);
  assert(await api.canI(NS, "create", "pods"));
});

await step("a wrong token is refused", async () => {
  const { kubeApi } = await load("build/kube-api.ts");
  const { readFileSync } = await import("node:fs");
  const bad = kubeApi({ host: "127.0.0.1", port: Number(process.env.KUBERNETES_SERVICE_PORT), token: "wrong", ca: readFileSync("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt") });
  await refused(bad.listNodes(), 401);
  await refused(bad.exec(NS, W, "workspace", ["true"], { maxOut: 1, timeoutMs: 1000 }), 401);
});

await step("upstream's workspace pod starts, with its volume", async () => {
  await api.createPvc(NS, specs.workspacePvcSpec(s, "pods", 1));
  await refused(api.createPvc(NS, specs.workspacePvcSpec(s, "pods", 1)), 409);
  await api.createPod(NS, specs.workspacePodSpec({ ...ctx, id: 1 }));
  await refused(api.createPod(NS, specs.workspacePodSpec({ ...ctx, id: 1 })), 409);
  await until(W, running);
  assert.equal((await api.listPods(NS, specs.workspaceSelector(1))).length, 1);
  assert.equal((await api.listPods(NS, specs.workspaceSelector(2))).length, 0);
});

await step("the helper takes a source tree, reads and searches it", async () => {
  const tar = git("archive", "--format=tar", sha);
  const { WS_POD_PATH } = await load("build/workspace.ts");
  const out = await ok(W, [WS_POD_PATH, "untar"], { stdin: tar });
  assert.match(out, /^WS ok /, out);
assert.match(await ok(W, [WS_POD_PATH, "read", "/work/src/test.js", "1", "10", "1024"]), /^WS ok text 1 \d+\n.*the needle is here/);
  assert.match(await ok(W, [WS_POD_PATH, "rg", "/work/src", "10", "50", "--", "-n", "-e", "needle"]), /^WS ok 0 1\n.*test\.js:1:/);
  assert.equal((await sh(W, "cd /work/src && git log --oneline | wc -l")).trim(), "1");
});

await step("exec: exit codes, both streams, input and large output", async () => {
  const r = await exec(W, ["sh", "-c", "echo out; echo err >&2; exit 7"]);
  assert.deepEqual([r.exitCode, r.out, r.err], [7, "out\n", "err\n"]);
  assert.equal((await exec(W, ["cat"])).exitCode, 0, "no input is an end of input");
  const big = Buffer.alloc(3_000_000, "0123456789abcdef");
  const sum = createHash("sha256").update(big).digest("hex");
  assert.match(await sh(W, "sha256sum", { stdin: big }), new RegExp(sum));
  assert.equal(createHash("sha256").update((await exec(W, ["cat"], { stdin: big })).stdout).digest("hex"), sum);
  let n = 0;
  await exec(W, ["head", "-c", "50000000", "/dev/zero"], { maxOut: 1000, onStdout: async (c) => { n += c.length; await sleep(1); } });
  assert.equal(n, 50_000_000);
  assert.equal((await exec(W, ["sleep", "30"], { timeoutMs: 500 })).error, "timed out");
  await assert.rejects(api.exec(NS, "none", "workspace", ["true"], { maxOut: 1, timeoutMs: 1000 }), KubeError);
});

await step("a pod has no privileges, no network and nothing of the host's", async () => {
  const status = await sh(W, "cat /proc/self/status");
  assert.match(status, /^Uid:\s+10001\s/m);
  assert.match(status, /^CapEff:\s+0+$/m);
  assert.match(status, /^CapBnd:\s+0+$/m);
  assert.match(status, /^NoNewPrivs:\s+1$/m);
  assert.match(status, /^Seccomp:\s+2$/m);
  for (const [what, cmd] of Object.entries({
    "writes its root": "echo x > /usr/x || echo x > /x || echo x > /etc/x", "writes the store": "touch /nix/store/x",
    "makes a user namespace": "unshare -Ur true", mounts: "mount -t tmpfs x /tmp", "reaches the host's loopback": "timeout 3 bash -c 'echo > /dev/tcp/127.0.0.1/3005'",
    "reaches the internet": "timeout 3 bash -c 'echo > /dev/tcp/1.1.1.1/443'", "changes the kernel": "echo 1 > /proc/sys/kernel/panic",
    "sees AutoCraft's database": "ls /var/lib/autocraft", "sees the token": "ls /run/secrets /run/autocraft-pods",
  })) assert.notEqual((await exec(W, ["sh", "-c", cmd])).exitCode, 0, what);
  assert.equal((await sh(W, "ls /proc | grep -c '^[0-9]'")).trim().length < 3, true, "the pod sees its own processes only");
  assert.equal((await sh(W, "ls /sys/class/net")).trim(), "lo");
});

await step("refused: other images, namespaces, volumes and classes", async () => {
  const spec = () => structuredClone(specs.workspacePodSpec({ ...ctx, id: 9 }));
  const bad = async (what, f) => { const p = spec(); f(p); await refused(api.createPod(NS, p), 422, what); };
  await bad("an unknown image", (p) => { p.spec.containers[0].image = "docker.io/library/alpine"; });
  await bad("a host path", (p) => { p.spec.volumes.push({ name: "h", hostPath: { path: "/" } }); });
  await bad("the host's network", (p) => { p.spec.hostNetwork = true; });
  await bad("a path that climbs", (p) => { p.spec.containers[0].volumeMounts[0].subPath = "../../x"; });
  await bad("the api class for a toolchain", (p) => { p.metadata.labels["craft.build/network"] = "api"; });
  await bad("a mount over the store", (p) => { p.spec.containers[0].volumeMounts[0].mountPath = "/nix/store"; });
});

await step("a build pod runs a command on the workspace's volume", async () => {
  const name = specs.buildPodName(W, 1);
  await sh(W, "mkdir -p /work/.ws/calls");
  await api.createPod(NS, specs.workspaceBuildPodSpec({
    ...ctx, id: 1, name, pvc: W, n: 1, limitSec: 60, cwd: "/work/src", command: "npm test && pnpm --version && echo done > /work/built", stdinFile: null,
    size: { cpuM: 500, cpuLimitM: 2000, memoryRequest: "512Mi", memoryLimit: "512Mi", threads: 2 },
  }));
  const p = await until(name, ended);
  assert.equal(p.status.phase, "Succeeded", JSON.stringify(p.status) + await api.podLog(NS, name, "build", 4096));
  assert.equal((await sh(W, "cat /work/built")).trim(), "done");
  assert.match(await sh(W, "cat /work/.ws/calls/1.log"), /the needle is here/);
  await api.deletePod(NS, name, { graceSec: 1 });
});

await step("ends: exit code, termination message, memory, time and disk", async () => {
  const [exit, oom, late, disk] = await Promise.all([
    outcome(one("t-exit", "echo why > /dev/termination-log; echo said; exit 3")),
    outcome(one("t-oom", "node -e 'const a=[];for(;;)a.push(Buffer.alloc(1<<24,1))'")),
    outcome(one("t-late", "sleep 60", { deadline: 2 })),
    // More memory than it writes: on a slow disk what is not written yet counts as its memory.
    outcome(one("t-disk", "head -c 200M /dev/zero > /tmp/x; sleep 80", { deadline: 90, memory: "384Mi" }), 80_000),
  ]);
  assert.equal(exit.status.phase, "Failed");
  assert.deepEqual([exit.status.containerStatuses[0].state.terminated.exitCode, exit.status.containerStatuses[0].state.terminated.message], [3, "why\n"]);
  assert.equal(await api.podLog(NS, "t-exit", "main", 1000), "said\n");
  assert.match(await api.podLog(NS, "t-exit", "main", 1000, { timestamps: true }), /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}Z said\n$/);
  assert.equal(await api.podLog(NS, "t-exit", "main", 1000, { sinceTime: "2100-01-01T00:00:00Z" }), "");
  assert.equal(oom.status.containerStatuses[0].state.terminated.reason, "OOMKilled", JSON.stringify(oom.status));
  assert.equal(late.status.reason, "DeadlineExceeded");
  assert.deepEqual([disk.status.phase, disk.status.reason], ["Failed", "Evicted"], JSON.stringify(disk.status));
});

await step("init containers run in order, a failed one stops the pod, and parallel ones end together", async () => {
  const c = (name, command) => ({ name, image: NODE, command: ["sh", "-c", command], resources: { limits: { memory: "64Mi" } }, volumeMounts: [{ name: "tmp", mountPath: "/tmp" }] });
  let p = await outcome(one("t-init", "cat /tmp/x", { init: [c("a", "echo 1 >> /tmp/x"), c("b", "echo 2 >> /tmp/x")] }));
  assert.equal(await api.podLog(NS, "t-init", "main", 100), "1\n2\n");
  p = await outcome(one("t-init-bad", "echo never", { init: [c("a", "exit 4")] }));
  assert.equal(p.status.phase, "Failed");
  assert.equal(p.status.initContainerStatuses[0].state.terminated.exitCode, 4);
  assert(p.status.containerStatuses[0].state.waiting);
  p = await outcome(one("t-both", "", { containers: [c("x", "sleep 1; exit 0"), c("y", "exit 5")] }));
  assert.equal(p.status.phase, "Failed");
  assert.deepEqual(p.status.containerStatuses.map((x) => x.state.terminated.exitCode), [0, 5]);
});

await step("a link a pod left on its volume leads nowhere", async () => {
  await sh(W, "ln -s /etc /work/trap && ln -s ../../../../../../etc /work/trap2");
  for (const sub of ["trap", "trap2", "trap/x"]) {
    const name = `t-link-${sub.replace("/", "-")}`;
    const p = await outcome(one(name, "ls /mnt/v", { volumes: [{ name: "v", persistentVolumeClaim: { claimName: W } }], mounts: [{ name: "v", mountPath: "/mnt/v", subPath: sub }] }));
    assert.equal(p.status.phase, "Failed", sub);
    assert.equal(p.status.containerStatuses[0].state.terminated.reason, "StartError");
  }
  const p = await outcome(one("t-sub", "echo x > /mnt/v/y && ls /mnt/v", { volumes: [{ name: "v", persistentVolumeClaim: { claimName: W } }], mounts: [{ name: "v", mountPath: "/mnt/v", subPath: "new/dir" }] }));
  assert.equal(p.status.phase, "Succeeded", JSON.stringify(p.status));
  assert.equal((await sh(W, "cat /work/new/dir/y")).trim(), "x");
});

await step("a pod that does not fit waits for room", async () => {
  await api.createPod(NS, one("t-big", "echo ran", { request: "2800Mi", memory: "2800Mi" }));
  await sleep(500);
  const cond = (await pod("t-big")).status.conditions.find((c) => c.type === "PodScheduled");
  assert.deepEqual([cond.status, cond.reason], ["False", "Unschedulable"]);
  await api.deletePod(NS, "t-big");
  await until("t-big", (p) => !p);
});

await step("parked and resumed: a new pod on the same volume", async () => {
  await api.resizePodCpu(NS, W, specs.WS_CONTAINER, "500m");
  assert.equal((await pod(W)).spec.containers[0].resources.requests.cpu, "500m");
  await api.deletePod(NS, W);
  await until(W, (p) => !p);
  await api.createPod(NS, specs.workspacePodSpec({ ...ctx, id: 1, pod: "ws-1-b", pvc: W }));
  await until("ws-1-b", running);
  assert.match(await sh("ws-1-b", "cat /work/src/test.js"), /needle/);
});

await step("all of it goes", async () => {
  for (const p of await api.listPods(NS, "app.kubernetes.io/name")) await api.deletePod(NS, p.metadata.name, { graceSec: 0 });
  await api.deletePvc(NS, W);
  await until("ws-1-b", (p) => !p);
  for (let i = 0; (await api.listPods(NS, "app.kubernetes.io/name")).length || (await api.listPvcs(NS, "app.kubernetes.io/name")).length; i++) {
    assert(i < 600, "pods or volumes are left");
    await sleep(100);
  }
  await api.deletePod(NS, "ws-1-b"); // gone counts as deleted
});
process.exit(failed ? 1 : 0);
