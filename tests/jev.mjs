// See jev.nix.
import assert from "node:assert/strict";
import { chmodSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";

const src = process.env.AUTOCRAFT_SRC;
const { askJev, exec } = await import(`${src}/classify/run.ts`);
const { jevEnv, jevFailure, jevInstalled, jevOutage, jevRetryAfterMs, jevStatus } = await import(`${src}/agents/jev.ts`);
const { JEV_ARGS, renderJev } = await import(`${src}/prompts/index.ts`);
const { openDb } = await import(`${src}/db/open.ts`);

const KEY = "ts-test-key";
const seen = [];
let reply;
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    seen.push({ method: req.method, url: req.url, auth: req.headers.authorization, body });
    res.writeHead(reply.status ?? 200, reply.headers);
    res.end(typeof reply.body === "string" ? reply.body : JSON.stringify(reply.body));
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const keyFile = `${process.cwd()}/key`;
writeFileSync(keyFile, `${KEY}\n`, { mode: 0o600 });
process.env.TYPESAFE_API_KEY_FILE = keyFile;
process.env.TYPESAFE_BASE_URL = base;

const item = { repo: "example", number: 1, kind: "issue", title: "Crash – “ü” 🎉", body: "x".repeat(200_000), lines_changed: null, files_changed: null, author_association: "NONE" };
const answers = { type: { type: "choice", choice: "bugfix", confidence: 0.9, probabilities: { bugfix: 0.9 } }, security: { type: "noul", noul: 0.1 } };
const good = { body: { model: "jev-1.14.0", answers, usage: { input_tokens: 12, output_tokens: 3 } } };
const run = async (r, env = {}, args = JEV_ARGS) => {
  reply = r;
  const p = await exec("jev", args, "{}", undefined, 30_000, { ...jevEnv(), ...env }, undefined, true);
  assert.ok(!`${p.stdout}${p.stderr}`.includes(KEY), "the key is never printed");
  return p;
};

assert.ok(jevInstalled(), "upstream finds the command");

// Upstream's own call: the request goes out unchanged, and the run is recorded as answered.
const db = await openDb();
reply = good;
const ok = await askJev("classify.jev", item, db);
assert.equal(ok.code, 0, ok.stderr);
assert.deepEqual(JSON.parse(ok.stdout), good.body);
const { body, ...request } = seen.at(-1);
assert.deepEqual(request, { method: "POST", url: "/v1/systemone", auth: `Bearer ${KEY}` });
assert.equal(body, renderJev("classify.jev", item));
assert.equal(await jevOutage(db), null);

// A rejected key is an outage, which hands the work to Haiku; an answer ends it.
reply = { status: 401, headers: { "x-typesafe-request-id": "req_1" }, body: { detail: "Invalid API key" } };
const rejected = await askJev("classify.jev", item, db);
assert.equal(rejected.stderr, "jev: API error status=401 request_id=req_1: Invalid API key\n");
assert.equal((await jevOutage(db))?.kind, "account");
reply = good;
await askJev("classify.jev", item, db);
assert.equal(await jevOutage(db), null);

// The other failures, as upstream reads them.
assert.equal(jevFailure(await run({ status: 402, body: { error: { message: "Payment required" } } }))?.reason, "out of credit");
assert.equal(jevFailure(await run({ status: 404, body: { message: "Unknown model: jev-0" } }))?.kind, "model");
for (const [headers, ms] of [[{ "retry-after": "7" }, 7000], [{ "retry-after-ms": "1500" }, 1500], [{}, null]]) {
  const limited = await run({ status: 429, headers, body: { error: "Too many requests" } });
  assert.equal(jevStatus(limited.stderr), "429");
  assert.equal(jevRetryAfterMs(limited.stderr), ms);
  assert.equal(jevFailure(limited), null);
}
const invalid = await run({ status: 422, body: { detail: [{ loc: ["body", "questions", "a"], msg: "Field required", input: "PRIVATE TEXT" }] } });
assert.equal(invalid.stderr, "jev: API error status=422: questions.a: Field required\n");
assert.equal(jevFailure(invalid), null);
const down = await run({ status: 503, body: `<html>\nno capacity ${KEY}</html>` });
assert.equal(jevStatus(down.stderr), "503");
assert.equal(jevFailure(down), null);

// Not a server's answer: a refused connection is one failed call, and a redirect is not followed.
const closed = createServer();
await new Promise((r) => closed.listen(0, "127.0.0.1", r));
const { port } = closed.address();
await new Promise((r) => closed.close(r));
const refused = await run(good, { TYPESAFE_BASE_URL: `http://127.0.0.1:${port}` });
assert.match(refused.stderr, /^jev: request failed: ECONNREFUSED/);
assert.equal(jevFailure(refused), null);
const before = seen.length;
assert.notEqual((await run({ status: 307, headers: { location: "/elsewhere" }, body: "" })).code, 0);
assert.equal(seen.length, before + 1);

// Nothing is sent without a usable key, over plain http, or for other arguments.
const count = seen.length;
chmodSync(keyFile, 0o640);
assert.equal(jevFailure(await run(good))?.reason, "key rejected");
chmodSync(keyFile, 0o600);
assert.equal(jevFailure(await run(good, { TYPESAFE_API_KEY_FILE: "/missing" }))?.reason, "key rejected");
writeFileSync(keyFile, "two\nkeys\n");
assert.equal(jevFailure(await run(good))?.reason, "key rejected");
writeFileSync(keyFile, KEY);
assert.match((await run(good, { TYPESAFE_BASE_URL: "http://example.test" })).stderr, /must be https/);
assert.match((await run(good, {}, ["ask"])).stderr, /^jev: usage/);
assert.equal(seen.length, count);

server.close();
process.exit(0);
