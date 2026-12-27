// Docker's default seccomp profile, which a cluster's RuntimeDefault is too, as a container without
// capabilities gets it: from its format (rules with conditions) to the OCI runtime's. Podman's
// allows new user namespaces, which nothing in a pod needs. usage: seccomp.mjs <default.json>
import { readFileSync } from "node:fs";

const p = JSON.parse(readFileSync(process.argv[2], "utf8"));
const ARCH = "amd64";
const applies = (r) => {
  const i = r.includes ?? {}, e = r.excludes ?? {};
  if (i.caps?.length || (i.arches?.length && !i.arches.includes(ARCH))) return false;
  // A container here has no capability, so a rule that a capability takes away stays.
  return !e.arches?.includes(ARCH);
};
const syscalls = p.syscalls.filter(applies).map((r) => ({
  names: r.names, action: r.action,
  ...(r.errnoRet !== undefined && r.errnoRet !== null ? { errnoRet: Number(r.errnoRet) } : {}),
  ...(r.args?.length ? { args: r.args.map(({ index, value, valueTwo, op }) => ({ index, value, ...(valueTwo ? { valueTwo } : {}), op })) } : {}),
}));
if (syscalls.length < 5 || syscalls.some((r) => r.action === "SCMP_ACT_ALLOW" && r.names.some((n) => ["unshare", "mount", "setns", "bpf"].includes(n))) || p.defaultAction !== "SCMP_ACT_ERRNO") throw new Error("not the profile this script knows");
console.log(JSON.stringify({ defaultAction: p.defaultAction, defaultErrnoRet: p.defaultErrnoRet ?? 1, architectures: ["SCMP_ARCH_X86_64", "SCMP_ARCH_X86", "SCMP_ARCH_X32"], syscalls }));
