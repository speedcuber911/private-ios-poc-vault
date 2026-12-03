import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { freePort, waitForServer } from "./helpers/wait.mjs";

// Car mode's narrator on the machine: a daemon started from source and a fake
// `claude` that records how it was called. What the fake does is chosen by a
// word in the prompt:
//   (none)     answer with a line
//   FAIL       an error result and exit 1
//   OLD        refuse a flag, as a CLI too old for this would
//   SIGNEDOUT  the CLI's answer when it has no login
//   EMPTY      a success with no words
//   SLOW       answer after three seconds

const here = path.dirname(fileURLToPath(import.meta.url));
const serverEntry = path.join(here, "..", "src", "index.mjs");

function writeFakeClaude(dir) {
  const file = path.join(dir, "fake-claude-narration");
  const source = `#!/usr/bin/env node
const fs = require("node:fs");
const path = require("node:path");
const args = process.argv.slice(2);
let prompt = "";
process.stdin.on("data", (chunk) => { prompt += chunk; });
process.stdin.on("end", async () => {
  fs.writeFileSync(path.join(${JSON.stringify(dir)}, "call-" + process.pid + ".json"), JSON.stringify({
    args,
    prompt,
    cwd: process.cwd(),
    env: {
      HOME: process.env.HOME || "",
      MAX_THINKING_TOKENS: process.env.MAX_THINKING_TOKENS || "",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: process.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC || "",
      CLAUDE_CODE_USE_BEDROCK: process.env.CLAUDE_CODE_USE_BEDROCK || "",
      AWS_PROFILE: process.env.AWS_PROFILE || "",
      AWS_ACCESS_KEY_ID: process.env.AWS_ACCESS_KEY_ID || "",
      RELAY_JOB_ID: process.env.RELAY_JOB_ID || "",
    },
  }));
  const result = (text, isError = false) => JSON.stringify({ type: "result", subtype: isError ? "error" : "success", is_error: isError, result: text });
  if (prompt.includes("SLOW")) await new Promise((resolve) => setTimeout(resolve, 3000));
  if (prompt.includes("OLD")) { process.stderr.write("error: unknown option '--tools'\\n"); process.exit(1); }
  if (prompt.includes("SIGNEDOUT")) { process.stdout.write(result("Invalid API key · Please run /login", true)); process.exit(1); }
  if (prompt.includes("FAIL")) { process.stdout.write(result("API Error: 500 overloaded", true)); process.exit(1); }
  if (prompt.includes("EMPTY")) { process.stdout.write(result("")); process.exit(0); }
  process.stdout.write(result("Claude Code is fixing the rounding in the pricing code."));
});
`;
  fs.writeFileSync(file, source, { mode: 0o755 });
  return file;
}

function makeSandbox() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "relayd-narration-")));
  const workspace = path.join(root, "scratch");
  fs.mkdirSync(workspace, { recursive: true });
  fs.mkdirSync(path.join(root, "home"), { recursive: true });
  return { root, workspace, dataDir: path.join(root, "data"), home: path.join(root, "home"), claude: writeFakeClaude(root) };
}

function calls(sandbox) {
  return fs.readdirSync(sandbox.root)
    .filter((name) => name.startsWith("call-"))
    .map((name) => JSON.parse(fs.readFileSync(path.join(sandbox.root, name), "utf8")));
}

async function startServer(sandbox, env = {}) {
  const port = await freePort();
  const baseUrl = `http://127.0.0.1:${port}`;
  const child = spawn(process.execPath, [serverEntry], {
    cwd: here,
    env: {
      ...process.env,
      CODEX_API_HOST: "127.0.0.1",
      CODEX_API_PORT: String(port),
      RELAYD_DIRECT_TLS: "false",
      RELAYD_PAIRING_ENABLED: "false",
      CODEX_REQUIRE_MTLS: "false",
      CODEX_DATA_DIR: sandbox.dataDir,
      CODEX_RUN_HOME: sandbox.home,
      CODEX_HOME: path.join(sandbox.home, ".codex"),
      CLAUDE_HOME: path.join(sandbox.home, ".claude"),
      CODEX_WORKSPACE_BROWSE_ROOT: sandbox.root,
      CODEX_WORKSPACES: JSON.stringify([{ id: "scratch", name: "Scratch", path: sandbox.workspace }]),
      CLAUDE_BIN: sandbox.claude,
      CODEX_BIN: path.join(sandbox.root, "no-codex"),
      KIMI_BIN: path.join(sandbox.root, "no-kimi"),
      ANTIGRAVITY_BIN: path.join(sandbox.root, "no-antigravity"),
      CLAUDE_CODE_USE_BEDROCK: "",
      CLAUDE_AWS_PROFILE: "",
      ...env,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let output = "";
  let exited = null;
  const capture = (chunk) => {
    output = (output + chunk).slice(-4000);
  };
  child.stdout.on("data", capture);
  child.stderr.on("data", capture);
  child.once("exit", (code, signal) => {
    exited = { code, signal };
  });
  await waitForServer(baseUrl, { exited: () => exited, output: () => output });
  return {
    baseUrl,
    async stop() {
      if (exited) return;
      child.kill("SIGTERM");
      await new Promise((resolve) => child.once("exit", resolve));
    },
  };
}

function narrate(server, body, headers = {}) {
  return fetch(`${server.baseUrl}/v1/codex/narration`, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

const instructions = "You are the voice of Claude Code. One or two short sentences.";

test("a line is written by Haiku through Claude Code, with nothing that could act or linger", async (t) => {
  const sandbox = makeSandbox();
  // What a careless environment could leak into a direct-subscription run.
  const server = await startServer(sandbox, {
    CLAUDE_CODE_USE_BEDROCK: "1",
    AWS_PROFILE: "someone-else",
    AWS_ACCESS_KEY_ID: "not-a-real-access-key",
  });
  t.after(() => server.stop());

  const response = await narrate(server, { instructions, prompt: "Notes on the work:\nIt is editing code." });
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.text, "Claude Code is fixing the rounding in the pricing code.");
  assert.equal(body.model, "haiku");
  assert.ok(Number.isInteger(body.durationMs));

  const [call] = calls(sandbox);
  const value = (flag) => call.args[call.args.indexOf(flag) + 1];
  assert.equal(call.args[0], "--print");
  assert.equal(value("--model"), "haiku");
  assert.equal(value("--output-format"), "json");
  assert.equal(value("--tools"), "");
  assert.equal(value("--setting-sources"), "");
  assert.deepEqual(JSON.parse(value("--mcp-config")), { mcpServers: {} });
  assert.equal(value("--system-prompt"), instructions);
  for (const flag of ["--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"]) {
    assert.ok(call.args.includes(flag), `${flag} is missing`);
  }
  // The notes go on stdin, never on the command line where `ps` shows them.
  assert.equal(call.prompt, "Notes on the work:\nIt is editing code.");
  assert.equal(call.args.some((arg) => arg.includes("Notes on the work")), false);

  assert.equal(call.cwd, path.join(fs.realpathSync(sandbox.dataDir), "narration"));
  assert.equal(call.env.HOME, sandbox.home);
  assert.equal(call.env.MAX_THINKING_TOKENS, "0");
  assert.equal(call.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC, "1");
  assert.equal(call.env.CLAUDE_CODE_USE_BEDROCK, "");
  assert.equal(call.env.AWS_PROFILE, "");
  assert.equal(call.env.AWS_ACCESS_KEY_ID, "");
  assert.equal(call.env.RELAY_JOB_ID, "");
});

test("a request without both parts, or too long to be a line's notes, never reaches Claude", async (t) => {
  const sandbox = makeSandbox();
  const server = await startServer(sandbox);
  t.after(() => server.stop());

  assert.equal((await narrate(server, { instructions })).status, 400);
  assert.equal((await narrate(server, { prompt: "Notes" })).status, 400);
  assert.equal((await narrate(server, { instructions, prompt: "x".repeat(12_001) })).status, 413);
  assert.equal(calls(sandbox).length, 0);
});

test("a failure says whether this machine can narrate at all", async (t) => {
  const sandbox = makeSandbox();
  const server = await startServer(sandbox);
  t.after(() => server.stop());

  const old = await narrate(server, { instructions, prompt: "OLD" });
  assert.equal(old.status, 503);
  assert.match((await old.json()).error, /too old/);

  const signedOut = await narrate(server, { instructions, prompt: "SIGNEDOUT" });
  assert.equal(signedOut.status, 503);
  assert.match((await signedOut.json()).error, /not signed in/);

  // One bad call is a miss, not a verdict on the machine.
  assert.equal((await narrate(server, { instructions, prompt: "FAIL" })).status, 502);
  assert.equal((await narrate(server, { instructions, prompt: "EMPTY" })).status, 502);
});

test("without Claude Code on the machine there is nothing to narrate with", async (t) => {
  const sandbox = makeSandbox();
  const server = await startServer(sandbox, { CLAUDE_BIN: path.join(sandbox.root, "no-claude") });
  t.after(() => server.stop());

  const response = await narrate(server, { instructions, prompt: "Notes" });
  assert.equal(response.status, 503);
  assert.match((await response.json()).error, /not installed/);
});

test("a line that comes too late is dropped, and the phone cannot pile calls up", async (t) => {
  const sandbox = makeSandbox();
  const server = await startServer(sandbox, { RELAYD_NARRATION_TIMEOUT_MS: "1000" });
  t.after(() => server.stop());

  const statuses = await Promise.all([
    narrate(server, { instructions, prompt: "SLOW one" }).then((r) => r.status),
    narrate(server, { instructions, prompt: "SLOW two" }).then((r) => r.status),
    new Promise((resolve) => setTimeout(resolve, 200))
      .then(() => narrate(server, { instructions, prompt: "SLOW three" }))
      .then((r) => r.status),
  ]);
  assert.deepEqual(statuses.sort(), [429, 504, 504]);
});

test("narration sits behind the same gate as chat", async (t) => {
  const sandbox = makeSandbox();
  const server = await startServer(sandbox, { CODEX_REQUIRE_MTLS: "true", CODEX_ALLOWED_CERT_SUBJECTS: "CN=allowed" });
  t.after(() => server.stop());

  const bare = await narrate(server, { instructions, prompt: "Notes" });
  const chat = await fetch(`${server.baseUrl}/v1/codex/chat`, { method: "POST", body: "{}" });
  assert.equal(bare.status, chat.status);
  assert.ok([401, 403].includes(bare.status), `expected the gate, got ${bare.status}`);
  assert.equal(calls(sandbox).length, 0);

  const allowed = await narrate(server, { instructions, prompt: "Notes" }, {
    "X-SSL-Client-Verify": "SUCCESS",
    "X-SSL-Client-S-DN": "CN=allowed",
  });
  assert.equal(allowed.status, 200);
});
