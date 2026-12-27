// Opening a path on a volume that a pod may have written to. A pod can leave a symbolic link
// anywhere on its volume, and replace one while we look, so no path below a volume is ever given
// to mount or chown as text: each part is opened from the one before it with O_NOFOLLOW, and the
// open directory is then named through /proc/<pid>/fd.
import { chownSync, closeSync, constants, mkdirSync, openSync } from "node:fs";
import { invalid } from "./errors.mjs";

const DIR = constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW;

/** The parts of a relative path; refuses `..`, an absolute path and an empty part. */
export function parts(sub) {
  const p = sub.split("/").filter((x) => x !== "" && x !== ".");
  if (sub.startsWith("/") || p.includes("..") || sub.includes("\0")) throw invalid(`"${sub}" is not a path inside the volume`);
  return p;
}

/** An open directory `sub` below `root`, made (for `uid`) where it is missing. The caller closes it. */
export function openBelow(root, sub, uid) {
  let fd = openSync(root, DIR);
  try {
    for (const name of parts(sub)) {
      const at = `/proc/self/fd/${fd}/${name}`;
      let next;
      try {
        next = openSync(at, DIR);
      } catch (e) {
        if (e.code !== "ENOENT") throw invalid(`"${sub}" on the volume is not a directory (${e.code})`);
        try { mkdirSync(at, 0o755); } catch (x) { if (x.code !== "EEXIST") throw x; }
        next = openSync(at, DIR);
        chownSync(`/proc/self/fd/${next}`, uid, uid);
      }
      closeSync(fd);
      fd = next;
    }
    return fd;
  } catch (e) {
    closeSync(fd);
    throw e;
  }
}
