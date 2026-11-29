// Antigravity (`agy`) slash commands and skills: `/swarm` and friends must reach
// agy as native slash commands at the very start of the message, and the phone's
// palette must list the skills agy itself would expand.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "relayd-agy-slash-"));
const workspace = path.join(dir, "workspace");
const home = path.join(dir, "home");
const agyHome = path.join(home, ".gemini", "antigravity-cli");
const agyConfig = path.join(home, ".gemini", "config");
fs.mkdirSync(workspace, { recursive: true });

process.env.CODEX_DATA_DIR = path.join(dir, "data");
process.env.CODEX_RUN_HOME = home;
process.env.CODEX_HOME = path.join(home, ".codex");
process.env.CODEX_WORKSPACE_BROWSE_ROOT = dir;
process.env.CODEX_WORKSPACES = JSON.stringify([{ id: "scratch", name: "Scratch", path: workspace }]);
process.env.ANTIGRAVITY_HOME = agyHome;
process.env.ANTIGRAVITY_CONFIG_DIR = agyConfig;
process.env.KIMI_BIN = path.join(dir, "no-kimi");
process.env.ANTIGRAVITY_BIN = path.join(dir, "no-agy");
after(() => fs.rmSync(dir, { recursive: true, force: true }));

const { buildAntigravityArgs } = await import("../src/adapters/antigravity.mjs");
const { buildJobPrompt, splitLeadingSlashCommands, skillsNewToThread, continueUnfinishedThreadPrompt } = await import("../src/jobs.mjs");
const { listProviderSkills, parseFrontmatter } = await import("../src/skills.mjs");
const { describeAntigravityTool, legacyAntigravityStepLine } = await import("../src/timeline-antigravity.mjs");

function writeSkill(root, folder, frontmatter, body = "Do the thing.\n") {
  const skillDir = path.join(root, folder);
  fs.mkdirSync(skillDir, { recursive: true });
  fs.writeFileSync(path.join(skillDir, "SKILL.md"), `---\n${frontmatter}\n---\n${body}`);
}

test("agy job runs keep slash command expansion on", () => {
  for (const dangerousMode of [true, false]) {
    for (const transport of ["stream", "print"]) {
      const args = buildAntigravityArgs({ prompt: "/swarm go" }, { transport, dangerousMode });
      assert.equal(args.includes("--disable-slash-commands"), false, `${transport} dangerous=${dangerousMode}`);
    }
  }
});

test("splitLeadingSlashCommands lifts typed commands but never paths", () => {
  assert.deepEqual(splitLeadingSlashCommands("/swarm fix the flaky tests"), { commands: ["/swarm"], rest: "fix the flaky tests" });
  assert.deepEqual(splitLeadingSlashCommands("  /swarm /chrome-devtools-plugin:troubleshooting\nwhy is it slow"), {
    commands: ["/swarm", "/chrome-devtools-plugin:troubleshooting"],
    rest: "why is it slow",
  });
  assert.deepEqual(splitLeadingSlashCommands("/swarm"), { commands: ["/swarm"], rest: "" });
  assert.deepEqual(splitLeadingSlashCommands("/Users/me/app/main.go is broken").commands, []);
  assert.deepEqual(splitLeadingSlashCommands("please /swarm this").commands, []);
  assert.deepEqual(splitLeadingSlashCommands("// TODO: tidy").commands, []);
});

test("Antigravity skills picked on the phone become native /commands, not pasted SKILL.md text", () => {
  const skillFile = path.join(dir, "swarm-SKILL.md");
  fs.writeFileSync(skillFile, "---\nname: swarm\n---\nYou are the swarm coordinator.\n");
  const swarm = { id: "swarm", name: "swarm", file: skillFile, kind: "skill" };
  const devtools = { id: "chrome-devtools-plugin:troubleshooting", name: "troubleshooting", file: skillFile, kind: "skill" };

  const picked = buildJobPrompt("Split the refactor across workers.", "antigravity", [swarm, devtools], []);
  assert.equal(picked, "/swarm /troubleshooting Split the refactor across workers.");
  assert.doesNotMatch(picked, /swarm coordinator|Selected Antigravity skills/);

  // Typed and picked: typed first, no duplicates.
  assert.equal(buildJobPrompt("Split it.", "antigravity", [swarm], [], ["/swarm"]), "/swarm Split it.");

  // Command only.
  assert.equal(buildJobPrompt("", "antigravity", [swarm], []), "/swarm");

  // Attachments follow the task; the command stays first.
  const withFile = buildJobPrompt("Look at this.", "antigravity", [swarm], [
    { filename: "shot.png", contentType: "image/png", bytes: 3, path: "/runner/attachments/shot.png" },
  ]);
  assert.match(withFile, /^\/swarm Look at this\.\n\nAttached files from the phone/);
  assert.match(withFile, /shot\.png/);

  // Other providers keep their behavior.
  assert.match(buildJobPrompt("Review.", "claude", [swarm], []), /^Selected Claude skills/);
});

test("a typed /swarm stays first even when relayd re-sends an unfinished instruction", () => {
  const sessionId = "40007a0f-474f-41fb-a456-465030964bcc";
  const history = [
    { id: "a", provider: "antigravity", sessionId, resumeSessionId: null, status: "failed", prompt: "Port the parser", createdAt: "2026-11-27T00:00:00Z" },
  ];
  const typed = "/swarm Go on, split it up";
  const { commands, rest } = splitLeadingSlashCommands(typed);
  const runnerPrompt = continueUnfinishedThreadPrompt(sessionId, rest, history);
  assert.match(runnerPrompt, /^Previous instruction in this thread/);
  const sent = buildJobPrompt(runnerPrompt, "antigravity", [], [], commands);
  assert.match(sent, /^\/swarm Previous instruction in this thread/);
  assert.match(sent, /Port the parser/);
  assert.match(sent, /Go on, split it up$/);
});

test("a typed /swarm is lifted out of the phone's own follow-up wrapper", () => {
  // Same text RelayChatViewModel.followUpTaskPrompt sends after a stopped run.
  const phone = [
    "Previous instruction in this thread (the last run stopped before it finished):",
    "",
    "Port the parser",
    "",
    "Continue that work. The user now says:",
    "",
    "/swarm split it across two workers",
  ].join("\n");
  const { commands, rest } = splitLeadingSlashCommands(phone);
  assert.deepEqual(commands, ["/swarm"]);
  assert.match(rest, /^Previous instruction in this thread/);
  assert.match(rest, /The user now says:\n\nsplit it across two workers$/);
  assert.equal(buildJobPrompt(rest, "antigravity", [], [], commands).startsWith("/swarm Previous instruction"), true);

  // Nothing typed: the wrapper is left alone.
  const plain = phone.replace("/swarm ", "");
  assert.deepEqual(splitLeadingSlashCommands(plain).commands, []);
});

test("a skill still selected on the phone is sent once per Antigravity thread", () => {
  const thread = "40007a0f-474f-41fb-a456-465030964bcc";
  const other = "50007a0f-474f-41fb-a456-465030964bcc";
  const swarm = { id: "swarm", name: "swarm" };
  const notes = { id: "release-notes", name: "release-notes" };
  const history = [
    { provider: "antigravity", sessionId: thread, skills: ["swarm"] },
    { provider: "antigravity", sessionId: other, skills: ["release-notes"] },
  ];
  // New conversation: everything picked goes.
  assert.deepEqual(skillsNewToThread(null, [swarm, notes], history), [swarm, notes]);
  // Resumed thread that already ran /swarm: only the new pick goes.
  assert.deepEqual(skillsNewToThread(thread, [swarm, notes], history), [notes]);
  // A different thread is unaffected.
  assert.deepEqual(skillsNewToThread(other, [swarm, notes], history), [swarm]);
});

test("Antigravity palette lists workspace, config, plugin and built-in skills the way agy expands them", () => {
  const builtin = path.join(agyHome, "builtin", "skills");
  writeSkill(builtin, "native_swarm", [
    "name: swarm",
    "description: >-",
    "  (Preview & Quota Heavy) Run a swarm: several agents working in parallel",
    "  on one task.",
    "disable-model-invocation: true",
    "metadata:",
    "  icon: hub",
  ].join("\n"));
  writeSkill(builtin, "swarm_monitor", "name: swarm_monitor\ndescription: Stall monitor.\ndisable-slash-command: true");
  writeSkill(builtin, "automation", "name: automation\ndescription: Create a scheduled automation.");
  writeSkill(path.join(agyConfig, "skills"), "release-notes", "name: release-notes\ndescription: Draft release notes.");
  writeSkill(path.join(agyConfig, "plugins", "chrome-devtools-plugin", "skills"), "troubleshooting", "name: troubleshooting\ndescription: Debug with DevTools.");
  writeSkill(path.join(workspace, "_agents", "skills"), "deploy-check", "name: deploy-check\ndescription: Verify deploy.");
  // Workspace wins over a built-in of the same name, like agy.
  writeSkill(path.join(workspace, ".agents", "skills"), "automation", "name: automation\ndescription: Project automation.");

  const skills = listProviderSkills("antigravity", workspace);
  const byId = new Map(skills.map((skill) => [skill.id, skill]));

  const swarm = byId.get("swarm");
  assert.ok(swarm, "built-in /swarm is listed");
  assert.equal(swarm.name, "swarm");
  assert.equal(swarm.group, "Built-in");
  assert.equal(swarm.description, "(Preview & Quota Heavy) Run a swarm: several agents working in parallel on one task.");

  assert.equal(byId.has("swarm_monitor"), false, "disable-slash-command skills are hidden");
  assert.equal(byId.get("automation").description, "Project automation.");
  assert.equal(byId.get("release-notes").group, "Personal");
  assert.equal(byId.get("deploy-check").name, "deploy-check");

  const plugin = byId.get("chrome-devtools-plugin:troubleshooting");
  assert.ok(plugin, "installed plugin skills are listed");
  assert.equal(plugin.name, "troubleshooting");
  assert.equal(plugin.group, "Chrome Devtools Plugin");

  // Other providers never see agy's internals.
  assert.equal(listProviderSkills("claude", workspace).some((skill) => skill.id === "swarm"), false);
});

test("parseFrontmatter reads YAML folded and literal block scalars", () => {
  const fields = parseFrontmatter([
    "name: swarm",
    "description: >-",
    "  one",
    "  two",
    "notes: |",
    "  first",
    "  second",
    "tail: done",
  ].join("\n"));
  assert.equal(fields.description, "one two");
  assert.equal(fields.notes, "first\nsecond");
  assert.equal(fields.tail, "done");
  assert.equal(parseFrontmatter("description: \"quoted: text\"").description, "quoted: text");
});

test("swarm coordinator tools get readable timeline steps", () => {
  const add = describeAntigravityTool("swarm", { action: "add", name: "worker", model: "gemini-3.8-flash-low", brief: "Write hello.txt", workspace: "inherit" });
  assert.equal(add.kind, "tool");
  assert.equal(add.title, "Swarm: Add Worker");
  assert.equal(add.summary, "worker · gemini-3.8-flash-low");
  assert.equal(add.input.brief, "Write hello.txt");
  assert.equal(legacyAntigravityStepLine(add), "Using Swarm: Add Worker");

  assert.equal(describeAntigravityTool("swarm", { action: "kill", name: "worker" }).summary, "worker");
  assert.equal(describeAntigravityTool("swarm", { action: "status" }).title, "Swarm: Status");
  assert.equal(describeAntigravityTool("swarm", { action: "rename" }).title, "Swarm: Rename");
  assert.equal(describeAntigravityTool("post_message", { text: "@worker go\nmore" }).summary, "@worker go");
  assert.equal(describeAntigravityTool("read_board", { since: 3 }).summary, "after #3");
  assert.equal(describeAntigravityTool("swarm_wait", { since: 4, mentions_only: true }).title, "Swarm: Wait");
  // Unrelated tools are untouched.
  assert.equal(describeAntigravityTool("run_command", { CommandLine: "ls" }).kind, "command");
});
