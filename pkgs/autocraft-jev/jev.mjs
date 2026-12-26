// `jev --compact ask`: the command AutoCraft runs for TypeSafe's Jev model
// (README.md, src/classify/run.ts askJev). Upstream does not publish the one it uses.
//
// stdin   the whole request, `{ model, state, questions }`, which is the body that
//         TypeSafe's POST /v1/systemone takes, so it is sent as it came
// stdout  the reply, `{ answers, usage, ... }`
// stderr  on a failure, one line in the form src/agents/jev.ts reads:
//         `jev: API error status=<N> request_id=<id>: <message> (retry-after: <s>)`
//         or, without a status, `jev: <message>`
//
// The key is in the file TYPESAFE_API_KEY_FILE names, or in TYPESAFE_API_KEY.
// TYPESAFE_BASE_URL replaces the API's address. AutoCraft hands a `jev` child only the
// TYPESAFE_*, JEV_* and a few general variables.
//
// It never retries: AutoCraft does, and it counts the rate limits it is told of.
import { readFileSync, statSync } from "node:fs";
import { text } from "node:stream/consumers";

// AutoCraft kills the command at the prompt's own limit; this only ends one it left.
const TIMEOUT_MS = 10 * 60_000;

class Failure extends Error {}

function apiKey(env) {
  const path = env.TYPESAFE_API_KEY_FILE?.trim();
  if (!path) {
    const key = env.TYPESAFE_API_KEY?.trim();
    if (!key) throw new Failure("no api key: set TYPESAFE_API_KEY_FILE");
    return key;
  }
  let key;
  try {
    if (statSync(path).mode & 0o077) throw new Failure("api key file is open to group or others; chmod 600 it");
    key = readFileSync(path, "utf8").trim();
  } catch (e) {
    throw e instanceof Failure ? e : new Failure(`api key file cannot be read (${e.code})`);
  }
  if (!key) throw new Failure("api key file is empty");
  // Anything else cannot go into a header, and fetch's error would quote it.
  if (!/^[\x21-\x7e]+$/.test(key)) throw new Failure("api key file does not hold one key");
  return key;
}

function endpoint(env) {
  let url;
  try {
    url = new URL(env.TYPESAFE_BASE_URL?.trim() || "https://api.typesafe.ai");
  } catch {
    throw new Failure("TYPESAFE_BASE_URL is not a URL");
  }
  const loopback = ["127.0.0.1", "[::1]", "localhost"].includes(url.hostname);
  if (url.protocol !== "https:" && !(url.protocol === "http:" && loopback)) throw new Failure("TYPESAFE_BASE_URL must be https");
  return `${url.origin}${url.pathname.replace(/\/+$/, "")}/v1/systemone`;
}

/** The message in an error body, where TypeSafe's SDK looks for it. */
function errorMessage(body) {
  let j;
  try { j = JSON.parse(body); } catch { return body; }
  if (typeof j === "string") return j;
  const { error, message, detail } = j ?? {};
  for (const m of [error, error?.message, message, detail, detail?.message]) if (typeof m === "string") return m;
  // A validation error: its `input` would repeat the request, so only where and what.
  if (Array.isArray(detail)) return detail.filter((d) => typeof d?.msg === "string").map((d) => `${(d.loc ?? []).filter((l) => l !== "body").join(".")}: ${d.msg}`).join("; ");
  return "";
}

/** ` (retry-after: <seconds or date>)`, or "": AutoCraft waits that long after a 429. */
function retryAfter(headers) {
  const ms = Number(headers.get("retry-after-ms") || NaN);
  const value = ms >= 0 ? String(ms / 1000) : headers.get("retry-after");
  return value ? ` (retry-after: ${value.slice(0, 80)})` : "";
}

async function ask(env) {
  const key = apiKey(env), url = endpoint(env);
  const body = await text(process.stdin);
  let res, reply;
  try {
    res = await fetch(url, {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json", Accept: "application/json", "User-Agent": "autocraft-nix-jev" },
      body,
      // The key goes to this address only.
      redirect: "error",
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    reply = await res.text();
  } catch (e) {
    throw new Failure(`request failed: ${e.cause?.code ?? e.name}`);
  }
  if (res.ok) return reply;
  const id = res.headers.get("x-typesafe-request-id");
  const message = errorMessage(reply).replaceAll(key, "***").replace(/\s+/g, " ").slice(0, 200) || res.statusText;
  throw new Failure(`API error status=${res.status}${id ? ` request_id=${id}` : ""}: ${message}${retryAfter(res.headers)}`);
}

const args = process.argv.slice(2).join(" ");
try {
  if (args !== "--compact ask") throw new Failure(`usage: jev --compact ask < request.json (got: ${args.slice(0, 80)})`);
  process.stdout.write(`${(await ask(process.env)).trim()}\n`);
} catch (e) {
  if (!(e instanceof Failure)) throw e;
  process.stderr.write(`jev: ${e.message}\n`);
  process.exitCode = 1;
}
