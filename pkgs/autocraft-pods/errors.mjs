/** An error with the HTTP status the API answers. */
export class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}
export const notFound = (kind, name) => new ApiError(404, `${kind} "${name}" not found`);
export const invalid = (message) => new ApiError(422, message);

const UNITS = { "": 1, m: 1e-3, k: 1e3, M: 1e6, G: 1e9, T: 1e12, Ki: 1024, Mi: 1024 ** 2, Gi: 1024 ** 3, Ti: 1024 ** 4 };
/** A Kubernetes quantity as a number (cores or bytes); 0 when there is none. */
export function quantity(q) {
  if (q === undefined || q === null) return 0;
  const m = /^([0-9]+(?:\.[0-9]+)?)(m|k|M|G|T|Ki|Mi|Gi|Ti)?$/.exec(String(q));
  if (!m) throw invalid(`"${q}" is not a quantity`);
  return Number(m[1]) * UNITS[m[2] ?? ""];
}
