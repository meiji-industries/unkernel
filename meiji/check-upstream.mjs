#!/usr/bin/env node
// Query upstream GitHub PR status for every entry in meiji/stack.json.
// Usage: node meiji/check-upstream.mjs
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const dir = path.dirname(fileURLToPath(import.meta.url));
const stackPath = path.join(dir, "stack.json");
const stack = JSON.parse(fs.readFileSync(stackPath, "utf8"));
const repo = stack.upstreamRepo || "pithings/unkernel";

console.log(`Upstream repo: ${repo}`);
console.log(`Stacked on:    ${stack.upstreamBase}`);
console.log("");

for (const e of stack.entries) {
  let state = "UNKNOWN";
  let head = "?";
  try {
    const raw = execFileSync(
      "gh",
      ["pr", "view", String(e.pr), "-R", repo, "--json", "state,headRefOid,mergedAt"],
      { encoding: "utf8" }
    );
    const info = JSON.parse(raw);
    state = info.state;
    head = info.headRefOid?.slice(0, 10) || "?";
  } catch (err) {
    state = `ERR(${err.status ?? "?"})`;
  }
  const shaChanged =
    head !== "?" && !e.headSha.startsWith(head) && !head.startsWith(e.headSha)
      ? ` [MOVED -> ${head}]`
      : "";
  const action =
    e.decision !== "KEEP"
      ? "-"
      : state === "MERGED"
      ? "FOLD/DROP (now in upstream/main)"
      : state === "CLOSED"
      ? "REVIEW (closed upstream)"
      : shaChanged
      ? "RE-VERIFY (upstream updated)"
      : "KEEP";
  console.log(
    `#${String(e.pr).padEnd(4)} | ${e.decision.padEnd(10)} | upstream=${state.padEnd(7)} | sha=${e.headSha.slice(0, 10)}${shaChanged} | ${action} | ${e.title}`
  );
}
