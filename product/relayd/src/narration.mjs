// relayd narration.mjs — the words car mode speaks, written by Claude Haiku.
//
// The phone decides when to speak and gathers the facts (RelayCarNarration in
// RelayCarModeView.swift); this only turns its notes into a short spoken line.
// The phone owns the prompts because they also feed Apple's on-device model and
// its fixed sentences, its fallbacks when this machine is slow or away.
//
// One Claude Code call per line, on the user's own subscription in the runner
// home. The environment is a Claude job's (buildJobEnv), so the no-Bedrock rule
// holds here too. Everything that could act or linger is off: no tools, no MCP
// servers, no settings (so no hooks), no slash commands, nothing saved (so no
// thread), and an empty folder to run in.
//
// Thinking is off and non-essential startup traffic skipped. With both on, a
// two-sentence line took about 11 s: 1,000 thinking tokens plus a 2 s config
// fetch at startup. Without them it takes about 1.5 s.
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

import { claudeBin, dataDir } from "./config.mjs";
import { buildJobEnv, appendBounded } from "./jobs.mjs";
import { cleanApiText } from "./util.mjs";
import { appendAudit } from "./audit.mjs";

const narrationModel = process.env.RELAYD_NARRATION_MODEL?.trim() || "haiku";
// A line later than this is no longer news; the phone has moved on to its own words.
const narrationTimeoutMs = (() => {
  const value = Number.parseInt(process.env.RELAYD_NARRATION_TIMEOUT_MS || "", 10);
  return Number.isInteger(value) && value >= 100 && value <= 60_000 ? value : 15_000;
})();
const maxInstructionsChars = 4_000;
const maxPromptChars = 12_000;
const maxTextChars = 600;
// Car mode asks for a line at a time; more than this at once is a phone bug.
const maxInFlight = 2;
let inFlight = 0;

function httpError(status, message) {
  return Object.assign(new Error(message), { status });
}

function cleanNarrationRequest(body) {
  const instructions = typeof body?.instructions === "string" ? body.instructions.trim() : "";
  const prompt = typeof body?.prompt === "string" ? body.prompt.trim() : "";
  if (!instructions || !prompt) throw httpError(400, "instructions and prompt are required");
  if (instructions.length > maxInstructionsChars || prompt.length > maxPromptChars) {
    throw httpError(413, "narration request is too long");
  }
  return { instructions, prompt };
}

function narrationArgs(instructions) {
  return [
    "--print",
    "--model", narrationModel,
    "--output-format", "json",
    "--tools", "",
    "--strict-mcp-config", "--mcp-config", JSON.stringify({ mcpServers: {} }),
    "--setting-sources", "",
    "--disable-slash-commands",
    "--no-session-persistence",
    "--system-prompt", instructions,
  ];
}

function narrationEnv() {
  const env = buildJobEnv({ provider: "claude" });
  // A line, not a job: nothing for a job runner to find.
  for (const key of Object.keys(env)) {
    if (key.startsWith("RELAY_")) delete env[key];
  }
  env.MAX_THINKING_TOKENS = "0";
  env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
  return env;
}

function narrationDir() {
  const dir = path.join(dataDir, "narration");
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  return dir;
}

// Why a call failed, in words the phone can act on: 503 means this machine
// cannot narrate at all (the phone stops asking for the drive), anything else
// is one miss.
function classifyFailure(detail) {
  if (/unknown option|unrecognized option/i.test(detail)) {
    return httpError(503, "Claude Code on this machine is too old to narrate");
  }
  if (/not logged in|please run \/login|invalid api key|authentication|unauthori[sz]ed|oauth token/i.test(detail)) {
    return httpError(503, "Claude Code is not signed in on this machine");
  }
  const tail = detail.trim().slice(-300);
  return httpError(502, `narration failed${tail ? `: ${tail}` : ""}`);
}

function runClaude(args, prompt, { spawnImpl, timeoutMs }) {
  return new Promise((resolve, reject) => {
    let stdout = "";
    let stderr = "";
    let settled = false;
    let child;
    try {
      child = spawnImpl(claudeBin, args, {
        cwd: narrationDir(),
        env: narrationEnv(),
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (error) {
      reject(error);
      return;
    }
    const finish = (callback) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      callback();
    };
    const timer = setTimeout(() => {
      if (child.exitCode === null) {
        child.kill("SIGTERM");
        setTimeout(() => {
          if (child.exitCode === null) child.kill("SIGKILL");
        }, 2000).unref();
      }
      finish(() => reject(httpError(504, "narration timed out")));
    }, timeoutMs);
    timer.unref();

    child.stdout.on("data", (chunk) => {
      stdout = appendBounded(stdout, chunk);
    });
    child.stderr.on("data", (chunk) => {
      stderr = appendBounded(stderr, chunk);
    });
    child.once("error", (error) => finish(() => reject(error)));
    child.once("close", (code) => finish(() => resolve({ code, stdout, stderr })));
    child.stdin.on("error", () => {});
    child.stdin.end(prompt);
  });
}

async function writeNarration(body, { certSubject = null, spawnImpl = spawn, timeoutMs = narrationTimeoutMs } = {}) {
  const request = cleanNarrationRequest(body);
  if (inFlight >= maxInFlight) throw httpError(429, "narration is busy");
  inFlight += 1;
  const startedAt = Date.now();
  try {
    let run;
    try {
      run = await runClaude(narrationArgs(request.instructions), request.prompt, { spawnImpl, timeoutMs });
    } catch (error) {
      if (error?.code === "ENOENT") throw httpError(503, "Claude Code is not installed on this machine");
      throw error;
    }

    let result = null;
    try {
      result = JSON.parse(run.stdout);
    } catch {
      // Not the JSON result: the CLI failed before answering.
    }
    if (run.code !== 0 || !result || result.is_error) {
      const said = typeof result?.result === "string" ? result.result : "";
      throw classifyFailure(cleanApiText(`${said}\n${run.stderr}\n${result ? "" : run.stdout}`));
    }

    const text = cleanApiText(typeof result.result === "string" ? result.result : "").trim().slice(0, maxTextChars);
    if (!text) throw httpError(502, "narration came back empty");

    const durationMs = Date.now() - startedAt;
    appendAudit(
      "narration_written",
      { id: null, status: "succeeded", workspaceId: null, certSubject },
      { provider: "claude", model: narrationModel, durationMs },
    );
    return { text, model: narrationModel, durationMs };
  } finally {
    inFlight -= 1;
  }
}

export {
  writeNarration,
  narrationArgs,
  narrationModel,
};
