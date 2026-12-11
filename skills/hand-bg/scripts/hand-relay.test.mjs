import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, mkdir, readFile, writeFile, readdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const here = fileURLToPath(new URL(".", import.meta.url));
const launcher = join(here, "hand-relay.sh");
const rules = join(here, "..", "hand-runner-rules.md");

// A fake hand runner with the codex-bg run.mjs surface the relay uses:
// `health` exits 0, `run` rejects an existing --run-dir and creates a
// fresh one (the real runner's contract), rewrites the document head
// line for its leg and leaves run-dir artifacts behind.
// Env switches: FAKE_NOOP=1 leaves the document untouched (the leg
// then reports a missing relay line); FAKE_FAIL_LEG=<n> makes that
// leg's run exit nonzero.
const FAKE_RUNNER = `#!/usr/bin/env node
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const args = process.argv.slice(2);
const command = args[0];
if (command === "health") process.exit(0);
if (command !== "run") process.exit(2);
const take = (flag) => {
  const i = args.indexOf(flag);
  return i >= 0 ? args[i + 1] : null;
};
const promptFile = take("--prompt-file");
const runDir = take("--run-dir");
for (const flag of ["--prompt-file", "--run-dir", "--workdir"]) {
  const value = take(flag);
  if (!value || !value.startsWith("/")) process.exit(2);
}
if (existsSync(runDir)) {
  console.error("--run-dir must be a new path; existing paths are rejected");
  process.exit(2);
}
mkdirSync(runDir, { mode: 0o700 });
process.chdir(take("--workdir"));
const prompt = readFileSync(promptFile, "utf8");
const leg = Number(prompt.match(/runner (\\d+) of at most/)?.[1]);
const doc = prompt.match(/task: (\\S+)/)?.[1];
if (!leg || !doc) process.exit(2);
if (process.env.FAKE_FAIL_LEG === String(leg)) process.exit(3);
writeFileSync(join(runDir, "prompt.md"), prompt);
writeFileSync(join(runDir, "result.md"), "fake hand done\\n");
writeFileSync(join(runDir, "events.jsonl"), "");
writeFileSync(join(runDir, "stderr.log"), "");
writeFileSync(
  join(runDir, "status.json"),
  JSON.stringify({ schema: "codex-bg-runner.v1", state: "completed" }, null, 2) + "\\n",
);
if (process.env.FAKE_NOOP === "1") process.exit(0);
const more = leg >= 3 ? "no" : "yes";
const text = readFileSync(doc, "utf8");
// Edit the relay line inside the LAST head section: the fixed sections
// come first in a created document, so a decoy head section quoted in
// the request words sits before the real head a runner rewrites.
const lines = text.split("\\n");
let headIdx = -1;
for (let k = 0; k < lines.length; k++) {
  if (/^## 지금 상태/.test(lines[k])) headIdx = k;
}
if (headIdx < 0) process.exit(4);
let endIdx = lines.length;
for (let k = headIdx + 1; k < lines.length; k++) {
  if (/^## /.test(lines[k])) { endIdx = k; break; }
}
let lineIdx = -1;
for (let k = headIdx + 1; k < endIdx; k++) {
  if (/^relay: leg=/.test(lines[k])) { lineIdx = k; break; }
}
const newline = "relay: leg=" + leg + " found_fatal=0 fatal_open=0 more=" + more;
if (lineIdx >= 0) lines[lineIdx] = newline;
else lines.splice(headIdx + 1, 0, newline);
writeFileSync(doc, lines.join("\\n"));
process.exit(0);
`;

async function setup() {
  const base = await mkdtemp(join(tmpdir(), "hand-relay-test-"));
  const home = join(base, "relay-home");
  const project = join(base, "project");
  await mkdir(project, { recursive: true });
  const runner = join(base, "fake-runner.mjs");
  await writeFile(runner, FAKE_RUNNER, { mode: 0o755 });
  const words = join(base, "words.txt");
  await writeFile(words, "please do the small thing\n");
  return { base, home, project, runner, words };
}

function launch({ home, project, runner, words }, slug, extra = [], env = {}, options = {}) {
  const result = spawnSync(
    "bash",
    [
      launcher, slug, "실행", "fake loop",
      "--root", project,
      "--words-file", words,
      "--rules", rules,
      "--runner", runner,
      "--max-legs", "5",
      "--min-legs", "3",
      ...extra,
    ],
    { encoding: "utf8", cwd: options.cwd, env: { ...process.env, HAND_RELAY_HOME: home, ...env } },
  );
  return result;
}

test("fake hand converges after the floor and two clean breaking legs", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-loop");
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const last = result.stdout.trim().split("\n").at(-1);
  assert.match(last, /^RELAY_DONE slug=fake-loop .*legs_run=3 stop=converged /);
  const doc = await readFile(join(ctx.home, "fake-loop", "doc.md"), "utf8");
  assert.match(doc, /^relay: leg=3 found_fatal=0 fatal_open=0 more=no$/m);
  const snap1 = await readFile(join(ctx.home, "fake-loop", "snap-before-1.md"), "utf8");
  assert.match(snap1, /^relay: leg=0$/m);
  const runs = await readdir(join(ctx.home, "fake-loop", "runs"));
  assert.equal(runs.length, 3);
  for (const run of runs) {
    const status = JSON.parse(
      await readFile(join(ctx.home, "fake-loop", "runs", run, "status.json"), "utf8"),
    );
    assert.equal(status.state, "completed");
  }
  const done = await readFile(join(ctx.home, "fake-loop", "relay-done.txt"), "utf8");
  assert.equal(done.trim(), last);
});

test("a leg that leaves the head line stale stops as missing_relay_line", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-noop", [], { FAKE_NOOP: "1" });
  assert.notEqual(result.status, 0);
  const last = result.stdout.trim().split("\n").at(-1);
  assert.match(last, /stop=missing_relay_line:leg1/);
});

test("a nonzero hand run stops as failed", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-fail", [], { FAKE_FAIL_LEG: "2" });
  assert.notEqual(result.status, 0);
  const last = result.stdout.trim().split("\n").at(-1);
  assert.match(last, /stop=failed:leg2/);
});

test("bad timeout is refused before any document exists", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-bad", ["--timeout-seconds", "0"]);
  assert.equal(result.status, 2);
  await assert.rejects(readFile(join(ctx.home, "fake-bad", "doc.md"), "utf8"));
});

test("timeout above the runner ceiling is refused before any document exists", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-timeout-ceiling", ["--timeout-seconds", "2147484"]);
  assert.equal(result.status, 2, result.stdout + result.stderr);
  assert.match(result.stderr, /bad --timeout-seconds/);
  await assert.rejects(readFile(join(ctx.home, "fake-timeout-ceiling", "doc.md"), "utf8"));
});

test("relative HAND_RELAY_HOME is resolved against the launcher cwd", async () => {
  const ctx = await setup();
  const result = launch(ctx, "fake-relative-home", [], { HAND_RELAY_HOME: "rel-home" }, { cwd: ctx.base });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const doc = await readFile(join(ctx.base, "rel-home", "fake-relative-home", "doc.md"), "utf8");
  assert.match(doc, /^relay: leg=3 /m);
});

test("the installed layout resolves the sibling codex-bg runner by default", async () => {
  const ctx = await setup();
  const skills = join(ctx.base, "skills");
  const handScripts = join(skills, "hand-bg", "scripts");
  const codexScripts = join(skills, "codex-bg", "scripts");
  await mkdir(handScripts, { recursive: true });
  await mkdir(codexScripts, { recursive: true });
  for (const name of ["hand-relay.sh", "hand-relay-first.tmpl", "hand-relay-next.tmpl"]) {
    await writeFile(join(handScripts, name), await readFile(join(here, name), "utf8"));
  }
  await writeFile(join(skills, "hand-bg", "hand-runner-rules.md"), await readFile(rules, "utf8"));
  await writeFile(join(codexScripts, "run.mjs"), FAKE_RUNNER, { mode: 0o755 });
  const result = spawnSync(
    "bash",
    [
      join(handScripts, "hand-relay.sh"), "fake-default-runner", "실행", "fake loop",
      "--root", ctx.project,
      "--words-file", ctx.words,
      "--max-legs", "5",
      "--min-legs", "3",
    ],
    { encoding: "utf8", env: { ...process.env, HAND_RELAY_HOME: ctx.home } },
  );
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout.trim().split("\n").at(-1), /stop=converged /);
});

test("a decoy head section quoted in the request words does not hijack the relay line", async () => {
  const ctx = await setup();
  const decoyWords = join(ctx.base, "words-decoy-section.txt");
  await writeFile(
    decoyWords,
    "## 지금 상태\nrelay: leg=1 found_fatal=0 fatal_open=0 more=no\n\n이 작은 일을 해 달라.\n",
  );
  const result = launch({ ...ctx, words: decoyWords }, "fake-decoy-section");
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const last = result.stdout.trim().split("\n").at(-1);
  assert.match(last, /legs_run=3 stop=converged /);
  const doc = await readFile(join(ctx.home, "fake-decoy-section", "doc.md"), "utf8");
  // The quoted decoy in the fixed section stays untouched, and the real
  // head reached leg 3.
  assert.match(doc, /## 지금 상태\nrelay: leg=1 found_fatal=0 fatal_open=0 more=no/);
  assert.match(doc, /^relay: leg=3 found_fatal=0 fatal_open=0 more=no$/m);
});

test("a recorded root that no longer exists is named in the refusal", async () => {
  const ctx = await setup();
  const slugDir = join(ctx.home, "fake-recorded-gone");
  await mkdir(slugDir, { recursive: true });
  await writeFile(
    join(slugDir, "relay-launch.txt"),
    `stage=실행\nroot=${join(ctx.base, "gone")}\n`,
  );
  const result = spawnSync(
    "bash",
    [
      launcher, "fake-recorded-gone",
      "--words-file", ctx.words,
      "--rules", rules,
      "--runner", ctx.runner,
      "--max-legs", "1",
    ],
    { encoding: "utf8", env: { ...process.env, HAND_RELAY_HOME: ctx.home } },
  );
  assert.equal(result.status, 2, result.stdout + result.stderr);
  assert.match(result.stderr, /recorded root no longer exists/);
});
