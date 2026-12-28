// The model of each task prompt under this process's AUTOCRAFT_REVIEW_MODEL (tests/review-model.nix).
// usage: node review-model.mjs                    prints them
//        node review-model.mjs <model> <printed>  checks them against those without the variable
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const load = (m) => import(`${process.env.AUTOCRAFT_SRC}/${m}`);
const { TASK_PROMPTS } = await load("prompts/tasks.ts");
const { SETTINGS } = await load("data/control/settings.ts");
const [model, printed] = process.argv.slice(2);
const now = {
  models: Object.fromEntries(Object.entries(TASK_PROMPTS).map(([id, p]) => [id, p.models[0]])),
  variant: SETTINGS.reviewVariant.read(undefined),
};
// Their model is the variant's: the passes and the integrator of a full review that runs as several calls.
const VARIANTS = ["task.review.find", "task.review.integrate"];

if (!model) console.log(JSON.stringify(now));
else {
  const before = JSON.parse(readFileSync(printed, "utf8"));
  const reviews = Object.keys(now.models).filter((id) => id.startsWith("task.review.") && !VARIANTS.includes(id));
  assert(reviews.length >= 7, `reviews: ${reviews}`);
  for (const [id, m] of Object.entries(now.models)) assert.equal(m, reviews.includes(id) ? model : before.models[id], id);
  // A full review on another model starts no reviewers of its own.
  assert.equal(now.variant, model === "opus" ? "auto" : "baseline");
  console.log(`ok ${model}: ${reviews.join(" ")}`);
}
