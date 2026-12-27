// The HTTPS server: the API paths upstream's client calls (src/build/kube-api.ts), a bearer token,
// and exec over WebSocket (v5.channel.k8s.io).
import { createHash, timingSafeEqual } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:https";
import { ApiError, notFound } from "./errors.mjs";
import { matches } from "./pods.mjs";

const PROTOCOL = "v5.channel.k8s.io";
const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const BODY_MAX = 4 * 1024 * 1024;
const FRAME_MAX = 4 * 1024 * 1024;

const digest = (s) => createHash("sha256").update(s).digest();
const list = (kind, items) => ({ apiVersion: "v1", kind, metadata: {}, items });

/** RFC 7386. */
function merge(target, patch) {
  if (patch === null || typeof patch !== "object" || Array.isArray(patch)) return patch;
  const out = target && typeof target === "object" && !Array.isArray(target) ? { ...target } : {};
  for (const [k, v] of Object.entries(patch)) {
    if (k === "__proto__") continue;
    if (v === null) delete out[k];
    else out[k] = merge(out[k], v);
  }
  return out;
}

export async function serve(config, pods) {
  const want = digest(`Bearer ${readFileSync(config.tokenFile, "utf8").trim()}`);
  const authorised = (req) => timingSafeEqual(digest(req.headers.authorization ?? ""), want);

  async function route(req, url, body) {
    const seg = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
    const path = seg.join("/"), q = url.searchParams, method = req.method;
    if (method === "GET" && path === "api/v1/nodes") return list("NodeList", [pods.node()]);
    if (method === "GET" && seg.length === 4 && path.startsWith("api/v1/nodes/")) {
      if (seg[3] !== config.node) throw notFound("nodes", seg[3]);
      return pods.node();
    }
    // Whoever has the token may do everything here, and there is nothing else to do.
    if (method === "POST" && path === "apis/authorization.k8s.io/v1/selfsubjectaccessreviews") return { ...body, status: { allowed: true } };
    // Upstream's warm build cache would announce itself in a namespace of its own; there is none.
    if (method === "GET" && /^api\/v1\/namespaces\/[^/]+\/configmaps$/.test(path) && seg[3] !== config.namespace) return list("ConfigMapList", []);
    if (seg[0] !== "api" || seg[1] !== "v1" || seg[2] !== "namespaces" || seg[3] !== config.namespace) throw new ApiError(404, "the server could not find the requested resource");
    const [, , , , kind, name, sub] = seg, selector = q.get("labelSelector") ?? "";
    if (kind === "resourcequotas" && method === "GET") return list("ResourceQuotaList", []);
    if (kind === "pods") {
      if (!name && method === "GET") return list("PodList", pods.listPods(selector, (q.get("fieldSelector") ?? "").includes("status.phase!=Succeeded")));
      if (!name && method === "POST") return pods.createPod(body);
      if (name && !sub && method === "GET") return pods.getPod(name).object;
      if (name && !sub && method === "DELETE") return void pods.deletePod(name, Number(q.get("gracePeriodSeconds") ?? 30)) ?? { kind: "Status", status: "Success" };
      if (sub === "resize" && method === "PATCH") return pods.resize(name, body);
      if (sub === "log" && method === "GET") {
        const since = q.get("sinceTime");
        return pods.log(name, q.get("container"), { limit: Number(q.get("limitBytes") ?? 10 * 1024 * 1024), timestamps: q.get("timestamps") === "true", ...(since ? { since: Date.parse(since) } : {}) });
      }
    }
    if (kind === "persistentvolumeclaims") {
      if (!name && method === "GET") return list("PersistentVolumeClaimList", pods.listPvcs(selector));
      if (!name && method === "POST") return void pods.createPvc(body) ?? { kind: "Status", status: "Success" };
      if (name && method === "DELETE") return void pods.deletePvc(name) ?? { kind: "Status", status: "Success" };
    }
    if (kind === "configmaps") {
      const all = pods.configMaps;
      if (!name && method === "GET") return list("ConfigMapList", [...all.values()].filter((c) => matches(c.metadata.labels, selector)));
      if (!name && method === "POST") {
        const n = body?.metadata?.name;
        if (all.has(n)) throw new ApiError(409, `configmaps "${n}" already exists`);
        all.set(n, { ...body, metadata: { ...body.metadata, resourceVersion: "1" } });
        return all.get(n);
      }
      if (name && !all.has(name)) throw notFound("configmaps", name);
      if (name && method === "GET") return all.get(name);
      if (name && method === "PATCH") {
        const was = all.get(name), next = merge(was, body);
        all.set(name, { ...next, metadata: { ...next.metadata, name, resourceVersion: String(Number(was.metadata.resourceVersion) + 1) } });
        return all.get(name);
      }
    }
    throw new ApiError(404, "the server could not find the requested resource");
  }

  const fail = (e) => {
    const status = e instanceof ApiError ? e.status : 500;
    if (!(e instanceof ApiError)) console.error(e);
    return [status, JSON.stringify({ kind: "Status", apiVersion: "v1", status: "Failure", message: e.message, code: status })];
  };

  const server = createServer({ key: readFileSync(config.keyFile), cert: readFileSync(config.certFile) }, async (req, res) => {
    try {
      if (!authorised(req)) throw new ApiError(401, "Unauthorized");
      const chunks = [];
      let n = 0;
      for await (const c of req) {
        if ((n += c.length) > BODY_MAX) throw new ApiError(413, "the request is too large");
        chunks.push(c);
      }
      let body;
      if (n) try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { throw new ApiError(400, "the body is not JSON"); }
      const out = await route(req, new URL(req.url, "https://localhost"), body);
      if (Buffer.isBuffer(out)) res.writeHead(200, { "content-type": "text/plain" }).end(out);
      else res.writeHead(req.method === "POST" ? 201 : 200, { "content-type": "application/json" }).end(JSON.stringify(out));
    } catch (e) {
      const [status, text] = fail(e);
      res.writeHead(status, { "content-type": "application/json" }).end(text);
    }
  });

  server.on("upgrade", (req, socket, head) => {
    socket.on("error", () => {});
    const refuse = (e) => {
      const [status, text] = fail(e);
      socket.end(`HTTP/1.1 ${status} Refused\r\ncontent-type: application/json\r\ncontent-length: ${Buffer.byteLength(text)}\r\nconnection: close\r\n\r\n${text}`);
    };
    try {
      if (!authorised(req)) throw new ApiError(401, "Unauthorized");
      const url = new URL(req.url, "https://localhost");
      const seg = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
      if (seg.length !== 7 || seg.slice(0, 5).join("/") !== `api/v1/namespaces/${config.namespace}/pods` || seg[6] !== "exec") throw new ApiError(404, "not an exec path");
      const key = req.headers["sec-websocket-key"];
      if (!key || !(req.headers["sec-websocket-protocol"] ?? "").split(",").map((s) => s.trim()).includes(PROTOCOL)) throw new ApiError(400, `exec needs the WebSocket protocol ${PROTOCOL}`);
      const argv = url.searchParams.getAll("command");
      if (!argv.length) throw new ApiError(400, "exec needs a command");
      const child = pods.exec(seg[5], url.searchParams.get("container"), argv);
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: ${createHash("sha1").update(key + GUID).digest("base64")}\r\nsec-websocket-protocol: ${PROTOCOL}\r\n\r\n`);
      stream(socket, head, child);
    } catch (e) {
      refuse(e);
    }
  });

  await new Promise((ok, no) => server.once("error", no).listen(config.port, config.host, ok));
  return server;
}

function frame(op, payload) {
  const n = payload.length, h = Buffer.alloc(n < 126 ? 2 : n < 65536 ? 4 : 10);
  h[0] = 0x80 | op;
  if (n < 126) h[1] = n;
  else if (n < 65536) { h[1] = 126; h.writeUInt16BE(n, 2); }
  else { h[1] = 127; h.writeBigUInt64BE(BigInt(n), 2); }
  return Buffer.concat([h, payload]);
}

/** Joins a command's streams to the socket: channel 0 its input, 1 and 2 its output, 3 its end, 255 closes a channel. */
function stream(socket, head, child) {
  let have = head, closed = false, finished = false;
  const message = (channel, data) => socket.write(frame(2, Buffer.concat([Buffer.from([channel]), data])));
  for (const [channel, out] of [[1, child.stdout], [2, child.stderr]]) {
    out.on("data", (d) => {
      if (closed) return;
      if (!message(channel, d)) { child.stdout.pause(); child.stderr.pause(); }
    });
  }
  socket.on("drain", () => { child.stdout.resume(); child.stderr.resume(); });
  child.stdin.on("error", () => {}); // the command ended without reading it all
  child.stdin.on("drain", () => socket.resume());
  const gone = () => {
    if (closed) return;
    closed = true;
    // The command may go on, as in a cluster; what it writes from here is dropped.
    child.stdin.destroy();
    child.stdout.resume();
    child.stderr.resume();
  };
  const end = (status) => {
    if (finished || closed) return;
    finished = true;
    message(3, Buffer.from(JSON.stringify(status)));
    socket.write(frame(8, Buffer.from([0x03, 0xe8])));
    setTimeout(() => socket.destroy(), 10_000).unref();
  };
  child.on("error", (e) => end({ status: "Failure", reason: "InternalError", message: e.message }));
  child.on("close", (code, signal) => {
    if (code === 0) return end({ status: "Success" });
    if (code === null) return end({ status: "Failure", reason: "InternalError", message: `the runtime ended on ${signal}` });
    end({ status: "Failure", reason: "NonZeroExitCode", message: `command terminated with non-zero exit code: ${code}`, details: { causes: [{ reason: "ExitCode", message: String(code) }] } });
  });

  // Frames from a client are always masked. The client sends whole messages; fragments are joined.
  let parts = [];
  const feed = (c) => {
    have = have.length ? Buffer.concat([have, c]) : c;
    for (;;) {
      if (have.length < 2) return;
      let len = have[1] & 0x7f, off = 2;
      if (len === 126) { if (have.length < 4) return; len = have.readUInt16BE(2); off = 4; }
      else if (len === 127) { if (have.length < 10) return; len = Number(have.readBigUInt64BE(2)); off = 10; }
      if (!(have[1] & 0x80) || len > FRAME_MAX) return void socket.destroy();
      if (have.length < off + 4 + len) return;
      const mask = have.subarray(off, off + 4), data = Buffer.from(have.subarray(off + 4, off + 4 + len));
      for (let i = 0; i < len; i++) data[i] ^= mask[i & 3];
      const op = have[0] & 0x0f, fin = (have[0] & 0x80) !== 0;
      have = have.subarray(off + 4 + len);
      if (op === 8) { if (!finished) socket.write(frame(8, data.subarray(0, 2))); socket.end(); return gone(); }
      if (op === 9) { socket.write(frame(10, data)); continue; }
      if (op === 10) continue;
      parts.push(data);
      if (!fin) continue;
      const m = parts.length === 1 ? parts[0] : Buffer.concat(parts);
      parts = [];
      if (m[0] === 0) { if (!child.stdin.write(m.subarray(1))) socket.pause(); }
      else if (m[0] === 255 && m[1] === 0) child.stdin.end();
    }
  };
  socket.on("data", feed);
  socket.on("close", gone);
  have = Buffer.alloc(0);
  if (head.length) feed(head);
}
