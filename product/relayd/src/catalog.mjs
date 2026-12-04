// relayd catalog.mjs — extracted verbatim from relay-server/codex-api-deploy/server.mjs (W2-CORE, behavior-preserving).
import http from "node:http";
import https from "node:https";
import { execFile, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";

import { allowedThreadProviders, bedrockRegion, cleanDisplayName, cleanOptionalEndpoint, cleanOptionalFilePath, cleanEnvironmentVariableName, cleanOptionalAwsProfile, codexBin, kimiBin, antigravityBin, codexHome, runHome, workspaceBrowseRoot, retiredJobProviders } from "./config.mjs";
import { AppServerClient } from "./appserver-client.mjs";
import { claudeEffortLevels } from "./provider-help.mjs";
import { antigravityEffortLevels, providerEnv } from "./provider-help.mjs";
import { parseAntigravityModelsOutput } from "./adapters/antigravity.mjs";

const modelCatalog = loadModelCatalog();
let runtimeCodexModelsCache = { expiresAt: 0, models: null };
let runtimeCodexModelsRefresh = null;
let runtimeAntigravityModelsCache = { expiresAt: 0, models: null };
let runtimeAntigravityModelsRefresh = null;

function loadModelCatalog() {
  const configured = process.env.CODEX_MODEL_CATALOG
    ? JSON.parse(process.env.CODEX_MODEL_CATALOG)
    : defaultModelCatalog();
  if (!Array.isArray(configured)) {
    throw new Error("CODEX_MODEL_CATALOG must be a JSON array");
  }
  // A configured catalog written before Cursor was retired may still list it.
  return configured
    .filter((entry) => !retiredJobProviders.has(String(entry?.provider || "").trim().toLowerCase()))
    .map(cleanModelDescriptor);
}


function defaultModelCatalog() {
  // The harnesses. These are what a node actually runs, and they are the only
  // entries every install should advertise.
  //
  // The label here used to read "Claude Code (Bedrock/SigiQ)" — internal naming
  // carried over verbatim from the codex-api-deploy server this module was
  // extracted from. It leaked to every user of every node, describing a routing
  // detail that is not true of this product and means nothing to them. The
  // provider is the `claude` harness adapter; Bedrock was never involved.
  // Two kinds of entry, on purpose.
  //
  // The first of each provider carries NO taskModel: it runs the harness on
  // whatever model the CLI itself defaults to. That entry is the safety net —
  // it cannot break because of a model name this account is not entitled to,
  // and it is what a node advertised before named models existed here.
  //
  // The rest name a model via `taskModel`, which is what gives the app a model
  // list to choose from after picking a provider. A default install used to
  // advertise one row per harness and nothing else, so there was no model
  // choice at all and — for Codex, which had no effortLevels either — no
  // effort choice. The names mirror the personal install's CODEX_MODEL_CATALOG
  // (ops/init-install-config), because it is the same harness authenticated
  // with the same user's credentials; an install that needs a different set
  // still overrides the whole catalog through CODEX_MODEL_CATALOG.
  //
  // effortLevels is what the app renders as the effort picker
  // (RelayChatViewModel.availableEfforts). Codex had none, so its picker was
  // always empty.
  const catalog = [
    {
      id: "codex-cli",
      label: "Codex CLI",
      provider: "codex",
      modes: ["task"],
      effortLevels: ["low", "medium", "high", "xhigh", "max", "ultra"],
    },
    {
      id: "codex-gpt-5.6-sol",
      label: "Codex · GPT-5.6 Sol",
      provider: "codex",
      modes: ["task"],
      taskModel: "gpt-5.6-sol",
      effortLevels: ["low", "medium", "high", "xhigh", "max", "ultra"],
    },
    {
      id: "codex-gpt-5.6-terra",
      label: "Codex · GPT-5.6 Terra",
      provider: "codex",
      modes: ["task"],
      taskModel: "gpt-5.6-terra",
      effortLevels: ["low", "medium", "high", "xhigh", "max", "ultra"],
    },
    {
      id: "codex-gpt-5.6-luna",
      label: "Codex · GPT-5.6 Luna",
      provider: "codex",
      modes: ["task"],
      taskModel: "gpt-5.6-luna",
      effortLevels: ["low", "medium", "high", "xhigh", "max", "ultra"],
    },
    // Claude Code's effortLevels below are the FALLBACK. The served catalog
    // replaces them with what the installed CLI's help lists
    // (withInstalledClaudeEfforts), which is where xhigh and max come from.
    {
      id: "claude-code",
      label: "Claude Code",
      provider: "claude",
      modes: ["task"],
      effortLevels: ["low", "medium", "high"],
    },
    // `fable` is the name the app sends; config.mjs (claudeModelAliases) turns
    // it into the model id the CLI is given.
    {
      id: "claude-code-fable",
      label: "Claude Code · Fable",
      provider: "claude",
      modes: ["task"],
      taskModel: "fable",
      effortLevels: ["low", "medium", "high"],
    },
    {
      id: "claude-code-sonnet",
      label: "Claude Code · Sonnet",
      provider: "claude",
      modes: ["task"],
      taskModel: "sonnet",
      effortLevels: ["low", "medium", "high"],
    },
    {
      id: "claude-code-opus",
      label: "Claude Code · Opus",
      provider: "claude",
      modes: ["task"],
      taskModel: "opus",
      effortLevels: ["low", "medium", "high"],
    },
    {
      id: "claude-code-haiku",
      label: "Claude Code · Haiku",
      provider: "claude",
      modes: ["task"],
      taskModel: "haiku",
      effortLevels: ["low", "medium", "high"],
    },
  ];
  if (fs.existsSync(antigravityBin)) {
    const effortLevels = ["low", "medium", "high", "xhigh", "max"];
    catalog.push(
      {
        id: "antigravity-cli",
        label: "Antigravity",
        provider: "antigravity",
        modes: ["task"],
        effortLevels,
      },
      {
        id: "antigravity-gemini-4-neon-high",
        label: "Antigravity · Gemini 4 Neon (High)",
        provider: "antigravity",
        modes: ["task"],
        taskModel: "gemini-4-neon-high",
        effortLevels,
      },
      {
        id: "antigravity-gemini-4-carbon-medium",
        label: "Antigravity · Gemini 4 Carbon (Medium)",
        provider: "antigravity",
        modes: ["task"],
        taskModel: "gemini-4-carbon-medium",
        effortLevels,
      },
      {
        id: "antigravity-gemini-4-argon-medium",
        label: "Antigravity · Gemini 4 Argon (Medium)",
        provider: "antigravity",
        modes: ["task"],
        taskModel: "gemini-4-argon-medium",
        effortLevels,
      },
      {
        id: "antigravity-gemini-3.8-flash-high",
        label: "Antigravity · Gemini 3.8 Flash (High)",
        provider: "antigravity",
        modes: ["task"],
        taskModel: "gemini-3.8-flash-high",
        effortLevels,
      },
    );
  }
  if (fs.existsSync(kimiBin)) {
    catalog.push({
      id: "kimi-k3",
      label: "Kimi K3",
      provider: "kimi",
      modes: ["task"],
      taskModel: "kimi-code/k3",
      effortLevels: [],
    });
  }
  // Bedrock is opt-in, exactly like Azure below it. It was unconditional, so
  // every node advertised a "Claude Sonnet (Bedrock)" chat model that could
  // not work: Bedrock needs AWS credentials and a region that a machine set up
  // for direct subscriptions does not have. The old default id was a
  // hard-coded model arn, and `bedrockRegion` cannot serve as the gate because
  // it falls back to "us-east-1" whether or not anyone configured Bedrock.
  // Setting BEDROCK_CHAT_MODEL is the deliberate act that turns it on.
  if (process.env.BEDROCK_CHAT_MODEL) {
    catalog.unshift({
      id: process.env.BEDROCK_CHAT_MODEL,
      label: "Claude Sonnet (Bedrock)",
      provider: "bedrock",
      modes: ["chat"],
      defaultOptions: { temperature: 0.7, maxTokens: 4096 },
      effortLevels: ["low", "medium", "high"],
    });
  }
  if (process.env.AZURE_OPENAI_DEPLOYMENT) {
    catalog.push({
      id: process.env.AZURE_OPENAI_DEPLOYMENT,
      label: `${process.env.AZURE_OPENAI_DEPLOYMENT} (Azure)`,
      provider: "azure",
      modes: ["chat"],
      azureDeployment: process.env.AZURE_OPENAI_DEPLOYMENT,
      defaultOptions: { temperature: 0.7, maxTokens: 4096 },
    });
  }
  return catalog;
}


function cleanModelDescriptor(entry) {
  if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
    throw new Error("CODEX_MODEL_CATALOG entries must be objects");
  }
  const id = cleanRequiredModelId(entry.id, "model id");
  const provider = cleanModelProvider(entry.provider);
  const modes = cleanModelModes(entry.modes);
  const descriptor = {
    id,
    label: cleanDisplayName(entry.label || id, "model label", 120),
    provider,
    modes,
  };
  if (entry.azureDeployment !== undefined && entry.azureDeployment !== null && entry.azureDeployment !== "") {
    descriptor.azureDeployment = cleanRequiredModelId(entry.azureDeployment, "Azure deployment");
  }
  // Underlying model id/alias the app sends to createJob for task entries (e.g. "opus",
  // "gpt-5-codex"). Public — the client needs it to select the model.
  if (entry.taskModel !== undefined && entry.taskModel !== null && entry.taskModel !== "") {
    descriptor.taskModel = cleanRequiredModelId(entry.taskModel, "task model");
  }
  if (entry.azureBaseURL !== undefined && entry.azureBaseURL !== null && entry.azureBaseURL !== "") {
    descriptor.azureBaseURL = cleanOptionalEndpoint(entry.azureBaseURL);
    if (!descriptor.azureBaseURL) throw new Error("Azure base URL is invalid");
  }
  if (entry.azureApiKeyFile !== undefined && entry.azureApiKeyFile !== null && entry.azureApiKeyFile !== "") {
    descriptor.azureApiKeyFile = cleanOptionalFilePath(entry.azureApiKeyFile);
    if (!descriptor.azureApiKeyFile) throw new Error("Azure API key file is invalid");
  }
  if (entry.azureApiKeyEnv !== undefined && entry.azureApiKeyEnv !== null && entry.azureApiKeyEnv !== "") {
    descriptor.azureApiKeyEnv = cleanEnvironmentVariableName(entry.azureApiKeyEnv, "Azure API key environment variable");
  }
  if (entry.bedrockRegion !== undefined && entry.bedrockRegion !== null && entry.bedrockRegion !== "") {
    descriptor.bedrockRegion = cleanOptionalAwsProfile(entry.bedrockRegion);
    if (!descriptor.bedrockRegion) throw new Error("Bedrock region is invalid");
  }
  const defaultOptions = cleanChatOptions(entry.defaultOptions || {});
  if (Object.keys(defaultOptions).length > 0) descriptor.defaultOptions = defaultOptions;
  if (Array.isArray(entry.effortLevels)) {
    descriptor.effortLevels = entry.effortLevels
      .map((level) => (typeof level === "string" ? level.trim().toLowerCase() : ""))
      .filter((level) => ["low", "medium", "high", "xhigh", "max", "ultra"].includes(level));
  }
  return descriptor;
}


function cleanModelProvider(value) {
  if (typeof value !== "string") {
    throw new Error("model provider is required");
  }
  const normalized = value.trim().toLowerCase();
  if (!allowedThreadProviders.has(normalized)) {
    throw new Error("model provider must be codex, claude, antigravity, kimi, azure, or bedrock");
  }
  return normalized;
}


function cleanModelModes(value) {
  if (!Array.isArray(value) || value.length === 0) {
    throw new Error("model modes must be a non-empty array");
  }
  const modes = [...new Set(value.map((mode) => (typeof mode === "string" ? mode.trim().toLowerCase() : "")))].filter(
    (mode) => mode === "chat" || mode === "task",
  );
  if (modes.length === 0) {
    throw new Error("model modes must include chat or task");
  }
  return modes;
}


function cleanRequiredModelId(value, label) {
  if (typeof value !== "string" || !/^[A-Za-z0-9._:/-]{1,180}$/.test(value.trim())) {
    throw new Error(`${label} is invalid`);
  }
  return value.trim();
}


function publicModelCatalog() {
  return modelCatalog.map((model) => {
    const {
      azureApiKeyFile,
      azureApiKeyEnv,
      azureBaseURL,
      bedrockRegion: _bedrockRegion,
      ...publicModel
    } = model;
    return publicModel;
  });
}

async function publicRuntimeModelCatalog() {
  const configured = publicModelCatalog();
  // Discovery is independent of whether jobs run through exec or app-server.
  // Share refreshes across phone requests and task validation.
  const refreshes = [];
  if (runtimeCodexModelsCache.expiresAt <= Date.now()) {
    if (!runtimeCodexModelsRefresh) {
      runtimeCodexModelsRefresh = refreshRuntimeCodexModels().finally(() => {
        runtimeCodexModelsRefresh = null;
      });
    }
    refreshes.push(runtimeCodexModelsRefresh);
  }
  const wantsAntigravity = fs.existsSync(antigravityBin)
    && configured.some((entry) => entry.provider === "antigravity");
  if (wantsAntigravity && runtimeAntigravityModelsCache.expiresAt <= Date.now()) {
    if (!runtimeAntigravityModelsRefresh) {
      runtimeAntigravityModelsRefresh = refreshRuntimeAntigravityModels().finally(() => {
        runtimeAntigravityModelsRefresh = null;
      });
    }
    refreshes.push(runtimeAntigravityModelsRefresh);
  }
  if (refreshes.length > 0) await Promise.all(refreshes);

  let merged = runtimeCodexModelsCache.models
    ? mergeRuntimeCodexModels(configured, runtimeCodexModelsCache.models)
    : configured;
  if (wantsAntigravity && runtimeAntigravityModelsCache.models) {
    merged = mergeRuntimeAntigravityModels(merged, runtimeAntigravityModelsCache.models);
  }
  return withInstalledClaudeEfforts(withInstalledAntigravityEfforts(merged));
}

// Claude Code rows offer the effort levels the INSTALLED CLI accepts, read from
// its own help (provider-help.mjs caches that). The list written on a row is only the
// fallback for a CLI whose help cannot be read or parsed: a longer static list
// would offer an older CLI a level it rejects, and the job would fail.
//
// The CLI takes every level it lists on every model (haiku, sonnet and opus
// were each run with xhigh or max on 2.1.280 and none refused), so the same
// list goes on every row. Fable has not been run that way; the API documents
// low through max for it. A row with no effort levels at all stays that way:
// that is how a configured catalog says "no effort choice here".
//
// Both the catalog the phone reads and job validation come through
// publicRuntimeModelCatalog, so what is offered is exactly what is accepted.
function withInstalledClaudeEfforts(catalog, readLevels = claudeEffortLevels) {
  const offersEffort = (entry) =>
    entry.provider === "claude"
    && Array.isArray(entry.modes) && entry.modes.includes("task")
    && Array.isArray(entry.effortLevels) && entry.effortLevels.length > 0;
  if (!catalog.some(offersEffort)) return catalog;
  const levels = readLevels();
  if (!Array.isArray(levels) || levels.length === 0) return catalog;
  return catalog.map((entry) => (offersEffort(entry) ? { ...entry, effortLevels: [...levels] } : entry));
}

function withInstalledAntigravityEfforts(catalog, readLevels = antigravityEffortLevels) {
  const offersEffort = (entry) =>
    entry.provider === "antigravity"
    && Array.isArray(entry.modes) && entry.modes.includes("task")
    && Array.isArray(entry.effortLevels) && entry.effortLevels.length > 0;
  if (!catalog.some(offersEffort)) return catalog;
  const levels = readLevels();
  if (!Array.isArray(levels) || levels.length === 0) return catalog;
  return catalog.map((entry) => (offersEffort(entry) ? { ...entry, effortLevels: [...levels] } : entry));
}

async function refreshRuntimeAntigravityModels() {
  try {
    const stdout = await new Promise((resolve, reject) => {
      const child = execFile(antigravityBin, ["models"], {
        encoding: "utf8",
        timeout: 10000,
        env: providerEnv("antigravity"),
        cwd: runHome,
      }, (error, out) => {
        if (error) reject(error);
        else resolve(out || "");
      });
      child.stdin?.end();
    });
    const parsed = parseAntigravityModelsOutput(stdout);
    const models = parsed.map((entry) => runtimeAntigravityDescriptor(entry)).filter(Boolean);
    if (!models.length) throw new Error("Empty Antigravity model list");
    runtimeAntigravityModelsCache = { models, expiresAt: Date.now() + 60 * 1000 };
  } catch {
    runtimeAntigravityModelsCache.expiresAt = Date.now() + 30 * 1000;
  }
}

function runtimeAntigravityDescriptor(entry, effortLevels = ["low", "medium", "high", "xhigh", "max"]) {
  if (!entry || typeof entry.slug !== "string") return null;
  const taskModel = entry.slug.trim();
  if (!/^[A-Za-z0-9._:/-]{1,180}$/.test(taskModel)) return null;
  const display = cleanDisplayName(entry.label || taskModel, "model label", 120);
  return {
    id: `antigravity-${taskModel}`,
    label: `Antigravity · ${display}`,
    provider: "antigravity",
    modes: ["task"],
    taskModel,
    effortLevels: [...effortLevels],
  };
}

function mergeRuntimeAntigravityModels(configured, runtimeModels) {
  if (!Array.isArray(runtimeModels) || runtimeModels.length === 0) return configured;
  const defaultEntry = configured.find((model) => model.provider === "antigravity" && !model.taskModel);
  const firstIndex = configured.findIndex((model) => model.provider === "antigravity");
  const antigravityEntries = [...(defaultEntry ? [defaultEntry] : []), ...runtimeModels];
  if (firstIndex === -1) {
    return [...configured.filter((model) => model.provider !== "antigravity"), ...antigravityEntries];
  }
  const before = configured.slice(0, firstIndex).filter((model) => model.provider !== "antigravity");
  const after = configured.slice(firstIndex).filter((model) => model.provider !== "antigravity");
  return [...before, ...antigravityEntries, ...after];
}

async function refreshRuntimeCodexModels() {
  let client;
  try {
    client = new AppServerClient({
      codexBin,
      cwd: workspaceBrowseRoot,
      env: { ...process.env, HOME: runHome, CODEX_HOME: codexHome },
      requestTimeoutMs: 5000,
    });
    await client.start();
    const models = new Map();
    const cursors = new Set();
    let cursor;
    do {
      const response = await client.request("model/list", { limit: 100, includeHidden: false, ...(cursor ? { cursor } : {}) });
      if (!Array.isArray(response?.data)) throw new Error("Invalid Codex model list");
      for (const entry of response.data) {
        const model = runtimeCodexDescriptor(entry);
        if (model) models.set(model.taskModel, model);
      }
      cursor = response.nextCursor;
      if (cursor && (typeof cursor !== "string" || cursors.has(cursor) || cursors.size >= 100)) {
        throw new Error("Invalid Codex model list cursor");
      }
      if (cursor) cursors.add(cursor);
    } while (cursor);
    if (!models.size) throw new Error("Empty Codex model list");
    runtimeCodexModelsCache = { models: [...models.values()], expiresAt: Date.now() + 60 * 1000 };
  } catch {
    // Keep the last successful discovery on transient failures, and back off
    // instead of spawning a failing CLI for every request.
    runtimeCodexModelsCache.expiresAt = Date.now() + 30 * 1000;
  } finally {
    client?.stop();
  }
}

function runtimeCodexDescriptor(model) {
  if (!model || model.hidden === true) return null;
  const taskModel = model.model ?? model.id;
  if (typeof taskModel !== "string" || !/^[A-Za-z0-9._:/-]{1,180}$/.test(taskModel)) return null;
  const efforts = Array.isArray(model.supportedReasoningEfforts)
    ? model.supportedReasoningEfforts.map((entry) => entry?.reasoningEffort).filter((value) => ["low", "medium", "high", "xhigh", "max", "ultra"].includes(value))
    : [];
  return {
    id: `codex-${taskModel}`,
    label: `Codex · ${cleanDisplayName(model.displayName || model.name || taskModel, "model label", 120)}`,
    provider: "codex",
    modes: ["task"],
    taskModel,
    effortLevels: efforts,
  };
}

function mergeRuntimeCodexModels(configured, runtimeModels) {
  const defaultEntry = configured.find((model) => model.provider === "codex" && !model.taskModel);
  const otherProviders = configured.filter((model) => model.provider !== "codex");
  return [...runtimeModels, ...(defaultEntry ? [defaultEntry] : []), ...otherProviders];
}

function findCatalogModel({ provider, model, mode }) {
  return modelCatalog.find(
    (entry) => entry.provider === provider && entry.id === model && entry.modes.includes(mode),
  );
}


function validateTaskSelectionFromCatalog(catalog, { provider, model, reasoningEffort }) {
  const taskEntries = catalog.filter(
    (entry) => entry.provider === provider && Array.isArray(entry.modes) && entry.modes.includes("task"),
  );
  if (taskEntries.length === 0) {
    throw Object.assign(new Error(`${provider} is not available for task execution`), { status: 400 });
  }

  const modelEntries = model
    ? taskEntries.filter((entry) => entry.taskModel === model)
    : taskEntries.filter((entry) => !entry.taskModel);
  if (model && modelEntries.length === 0) {
    throw Object.assign(new Error(`model is not available for ${provider}: ${model}`), { status: 400 });
  }

  if (reasoningEffort) {
    // A catalog without an explicit default row still has a provider default at
    // the CLI layer (Claude is the common case). In that case the union of the
    // provider's advertised task rows is the only honest default capability.
    const effortEntries = model ? modelEntries : (modelEntries.length ? modelEntries : taskEntries);
    const supported = effortEntries.some(
      (entry) => Array.isArray(entry.effortLevels) && entry.effortLevels.includes(reasoningEffort),
    );
    if (!supported) {
      const label = model || "the provider default model";
      throw Object.assign(
        new Error(`reasoningEffort ${reasoningEffort} is not supported by ${provider} model ${label}`),
        { status: 400 },
      );
    }
  }

  return { model, reasoningEffort };
}


function validateConfiguredTaskSelection(selection) {
  return validateTaskSelectionFromCatalog(publicModelCatalog(), selection);
}


async function validateRuntimeTaskSelection(selection) {
  return validateTaskSelectionFromCatalog(await publicRuntimeModelCatalog(), selection);
}


function cleanChatOptions(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  const options = {};
  if (value.temperature !== undefined && value.temperature !== null && value.temperature !== "") {
    const temperature = Number(value.temperature);
    if (!Number.isFinite(temperature) || temperature < 0 || temperature > 2) {
      throw Object.assign(new Error("temperature must be between 0 and 2"), { status: 400 });
    }
    options.temperature = temperature;
  }
  const maxTokens = value.maxTokens ?? value.max_tokens;
  if (maxTokens !== undefined && maxTokens !== null && maxTokens !== "") {
    const parsed = Number(maxTokens);
    if (!Number.isInteger(parsed) || parsed < 1 || parsed > 200000) {
      throw Object.assign(new Error("maxTokens must be a positive integer"), { status: 400 });
    }
    options.maxTokens = parsed;
  }
  return options;
}


export {
  modelCatalog,
  loadModelCatalog,
  defaultModelCatalog,
  cleanModelDescriptor,
  cleanModelProvider,
  cleanModelModes,
  cleanRequiredModelId,
  publicModelCatalog,
  publicRuntimeModelCatalog,
  withInstalledClaudeEfforts,
  withInstalledAntigravityEfforts,
  runtimeCodexDescriptor,
  mergeRuntimeCodexModels,
  parseAntigravityModelsOutput,
  runtimeAntigravityDescriptor,
  mergeRuntimeAntigravityModels,
  findCatalogModel,
  validateTaskSelectionFromCatalog,
  validateConfiguredTaskSelection,
  validateRuntimeTaskSelection,
  cleanChatOptions,
};
