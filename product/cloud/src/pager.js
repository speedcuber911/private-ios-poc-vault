// Relay On-Call Pager: ingests AWS SNS HTTPS webhooks directly (CloudWatch
// alarms, EventBridge rules, Lambda summaries) and pages operator phones over
// APNs even when dev EC2 instances are stopped.
//
// Security boundaries:
//   - POST /webhooks/aws-sns is authenticated strictly by AWS SNS X.509 RSA
//     signature verification + exact TopicArn allowlist + anti-SSRF
//     SigningCertURL / SubscribeURL host validation.
//   - /v1/pager/* is operator-only: ADMIN_TOKEN, an admin Relay account
//     (RELAY_ADMIN_EMAILS / Better Auth role=admin), or an allowlisted paired
//     machine's wake token (so signed-out operator phones work while EC2 is off).

import { createHash, createVerify, randomUUID } from "node:crypto";
import { apnsCollapseId, APNS_OUTCOME } from "./apns.js";
import { listBetterAuthUsers, isRelayAdmin } from "./better-auth.js";

const SNS_TOPIC_ARN_RE = /^arn:aws:sns:([a-z]{2}-[a-z]+-\d+):(\d{12}):([A-Za-z0-9._-]+)$/;
const CW_ALARM_ARN_RE = /^arn:aws:cloudwatch:([a-z]{2}-[a-z]+-\d+):(\d{12}):alarm:/;
const APNS_TOKEN_RE = /^[0-9a-f]{64,200}$/;
const SEVERITIES = new Set(["p1", "p2", "p3"]);
const RULE_SEVERITIES = new Set(["p1", "p2", "p3", "ignore"]);
const SNS_TYPES = new Set([
  "SubscriptionConfirmation",
  "Notification",
  "UnsubscribeConfirmation",
]);

const CERT_CACHE_MAX = 16;
const CERT_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
const SNS_FETCH_TIMEOUT_MS = 5_000;
const FANOUT_CONCURRENCY = 4;
const IST_OFFSET_MS = 5.5 * 60 * 60 * 1000;
// If an operator acks an alert and forgets to resolve it, a fresh trigger after
// these windows re-opens the incident so a new outage days later is never swallowed.
const STALE_ACK_STATELESS_MS = 2 * 60 * 60 * 1000;
const STALE_ACK_AUTO_RESOLVE_MS = 4 * 60 * 60 * 1000;
// Coalesce P2/P3 alert storms (>10 pushes in 60s) into 1 summary per 5m; P1 always pages immediately.
const STORM_WINDOW_MS = 60_000;
const STORM_THRESHOLD = 10;
const STORM_SUMMARY_COOLDOWN_MS = 5 * 60_000;
const DEFAULT_APNS_RETRY_DELAY_MS = 15_000;
const DEFAULT_APNS_MAX_RETRIES = 2;
const TRANSIENT_APNS_OUTCOMES = new Set([
  APNS_OUTCOME.UNAVAILABLE,
  APNS_OUTCOME.TIMEOUT,
  APNS_OUTCOME.ERROR,
]);

function sleepUnref(ms) {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    timer.unref?.();
  });
}

// Cumulative offsets from triggered_at for escalation steps 0..N.
// Step 0 fires immediately on trigger; subsequent steps fire on pager.tick()
// until the incident is acknowledged, snoozed, silenced, or resolved.
export const ESCALATION_OFFSETS_MS = {
  p1: [
    0,
    2 * 60_000,
    5 * 60_000,
    10 * 60_000,
    20 * 60_000,
    30 * 60_000,
    45 * 60_000,
    60 * 60_000,
  ],
  p2: [0, 10 * 60_000, 30 * 60_000],
  p3: [0],
};

// Default severity classification for live alarms in account 507121383669.
// Operators can override any exact alarm name or prefix via /v1/pager/rules.
const DEFAULT_P1_ALARMS = new Set([
  "maya-safety-alert",
  "maya-launch-api-readyz-probe",
  "maya-launch-api-readyz-no-healthy-targets",
  "maya-run-start-refused",
  "maya-release-check-failed",
  "rocketizer-golive-postgres-unreachable",
  "rocketizer-golive-ecs-api-below-desired",
  "relay-control-plane-healthz-probe",
  "relay-poc-ec2-system-status-recover",
  "relay-poc-ec2-instance-status-failed",
]);

const DEFAULT_P3_ALARMS = new Set([
  "maya-tool-health-check-errors",
  "maya-schedule-paused",
  "maya-launch-late-scheduled-send",
  "maya-launch-person-timed-quiet-hours",
  "maya-launch-run-continue-salvage",
  "rocketizer-windows-tally-auto-recover",
]);

const RUNBOOK_BY_PREFIX = [
  ["maya-launch-", "docs/hermes/launch-wave-2026-10-12/hosting-runbook.md"],
  ["maya-tool-health", "docs/hermes/alerts.md#maya-tool-health"],
  ["maya-db-", "docs/hermes/alerts.md#maya-db-cpu-high-and-maya-db-load-high"],
  ["maya-", "docs/hermes/alerts.md"],
];

function sha256Hex(value) {
  return createHash("sha256").update(String(value), "utf8").digest("hex");
}

function cleanText(value, max) {
  if (typeof value !== "string") return "";
  const cleaned = value.replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, "").trim();
  if (!cleaned) return "";
  return cleaned.length > max ? `${cleaned.slice(0, max - 1)}…` : cleaned;
}

function bannerSafe(value, max) {
  if (typeof value !== "string") return "";
  const cleaned = value.replace(/\p{C}/gu, " ").replace(/\s+/g, " ").trim();
  if (!cleaned) return "";
  return cleaned.length > max ? `${cleaned.slice(0, max - 1)}…` : cleaned;
}

function parseTopicArn(arn) {
  if (typeof arn !== "string") return null;
  const match = SNS_TOPIC_ARN_RE.exec(arn.trim());
  if (!match) return null;
  return { arn: arn.trim(), region: match[1], accountId: match[2], topicName: match[3] };
}

// Strict SSRF guard for AWS SNS SigningCertURL and SubscribeURL.
export function validateAwsSnsUrl(rawUrl, expectedRegion, { requirePem = false } = {}) {
  if (typeof rawUrl !== "string" || !rawUrl.trim()) return null;
  const trimmed = rawUrl.trim();
  if (/(?:^|\/)\.\.(?:\/|$)|%2e/i.test(trimmed)) return null;
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:") return null;
  if (parsed.username || parsed.password || parsed.port) return null;
  if (parsed.hostname !== `sns.${expectedRegion}.amazonaws.com`) return null;
  if (parsed.pathname.includes("..") || parsed.pathname.includes("//")) return null;
  if (requirePem) {
    if (!parsed.pathname.endsWith(".pem") || parsed.search || parsed.hash) return null;
  }
  return parsed.href;
}

// Exact AWS SNS canonical signing string (alphabetical key order, Key\nValue\n).
export function snsStringToSign(msg) {
  const keys =
    msg.Type === "Notification"
      ? ["Message", "MessageId", "Subject", "Timestamp", "TopicArn", "Type"]
      : ["Message", "MessageId", "SubscribeURL", "Timestamp", "TopicArn", "Type"];
  let out = "";
  for (const key of keys) {
    if (key === "Subject" && (msg.Subject === undefined || msg.Subject === null)) {
      continue;
    }
    if (typeof msg[key] !== "string") return null;
    out += `${key}\n${msg[key]}\n`;
  }
  return out;
}

function istDateString(epochMs) {
  const d = new Date(epochMs + IST_OFFSET_MS);
  const yyyy = d.getUTCFullYear();
  const mm = String(d.getUTCMonth() + 1).padStart(2, "0");
  const dd = String(d.getUTCDate()).padStart(2, "0");
  return `${yyyy}-${mm}-${dd}`;
}

function extractConsoleUrl(text) {
  const match = /https:\/\/[a-z0-9.-]*console\.aws\.amazon\.com\/[^\s"']+/i.exec(text || "");
  return match ? match[0] : null;
}

function extractServiceLine(text) {
  const match = /(?:^|\n)\s*(?:Family\/Service|Service)\s*:\s*([^\n"]+)/i.exec(text || "");
  if (match && match[1].trim()) {
    return match[1].trim().replace(/[^A-Za-z0-9._:/-]/g, "").slice(0, 64) || "unknown";
  }
  const paren = /CRASHED\s*\(([^)]+)\)/i.exec(text || "");
  if (paren && paren[1].trim()) {
    return paren[1].trim().replace(/[^A-Za-z0-9._:/-]/g, "").slice(0, 64) || "unknown";
  }
  return "unknown";
}

function classifyCloudWatchService(alarmName, topicName) {
  const lower = alarmName.toLowerCase();
  if (lower.startsWith("maya-")) return "maya";
  if (
    topicName === "rocketizer-cost-guardrails" ||
    lower.includes("lambda-concurrency") ||
    lower.includes("lambda-invocation") ||
    lower.includes("-ses-")
  ) {
    return "cost";
  }
  if (lower.startsWith("rocketizer-") || lower.startsWith("rocketizerconsolealerts-")) {
    return "rocketizer";
  }
  return "other";
}

function defaultSeverityForAlarm(alarmName) {
  if (DEFAULT_P1_ALARMS.has(alarmName)) return "p1";
  if (DEFAULT_P3_ALARMS.has(alarmName)) return "p3";
  return "p2";
}

function runbookForAlarm(alarmName) {
  for (const [prefix, path] of RUNBOOK_BY_PREFIX) {
    if (alarmName.startsWith(prefix)) return path;
  }
  return null;
}

// Normalizes all 4 live SNS notification shapes into one canonical incident event.
export function normalizeSnsNotification(envelope, nowMs) {
  const topic = parseTopicArn(envelope.TopicArn);
  const topicRegion = topic?.region || "ap-south-1";
  const topicName = topic?.topicName || "unknown";
  const subject = typeof envelope.Subject === "string" ? envelope.Subject.trim() : "";
  const rawMessage = typeof envelope.Message === "string" ? envelope.Message : "";
  const envelopeTs = Date.parse(envelope.Timestamp || "");
  const fallbackTs = Number.isFinite(envelopeTs) ? envelopeTs : nowMs;

  let parsed = null;
  try {
    parsed = JSON.parse(rawMessage);
  } catch {
    parsed = null;
  }

  // Shape 1: CloudWatch Metric / Composite Alarm JSON
  if (
    parsed &&
    typeof parsed === "object" &&
    !Array.isArray(parsed) &&
    typeof parsed.AlarmName === "string" &&
    typeof parsed.NewStateValue === "string"
  ) {
    const alarmName = cleanText(parsed.AlarmName, 160);
    const state = String(parsed.NewStateValue).toUpperCase();
    const action = state === "ALARM" ? "trigger" : state === "OK" ? "resolve" : "ignore";
    const arnRegion =
      typeof parsed.AlarmArn === "string" ? CW_ALARM_ARN_RE.exec(parsed.AlarmArn)?.[1] : null;
    const region = arnRegion || topicRegion;
    const stateChangeRaw = typeof parsed.StateChangeTime === "string" ? parsed.StateChangeTime.trim() : "";
    const stateChangeMs = Date.parse(stateChangeRaw);
    const occurredAt = Number.isFinite(stateChangeMs) ? stateChangeMs : fallbackTs;
    const dedupKey = `cw:${region}:${alarmName}`;
    // Keyed on AlarmName + action + StateChangeTime so dual-topic Maya alarms
    // (rocketizer-ops-alerts + maya-ops-alerts / launch-alerts) collapse to 1.
    const fingerprint = sha256Hex(
      `cw|${region}|${alarmName}|${action}|${stateChangeRaw || envelope.MessageId || occurredAt}`,
    );
    const desc = cleanText(parsed.AlarmDescription || "", 500);
    const reason = cleanText(parsed.NewStateReason || "", 800);
    const summary = [desc, reason].filter(Boolean).join("\n") || `${alarmName} is ${state}.`;
    const consoleUrl = `https://${region}.console.aws.amazon.com/cloudwatch/home?region=${region}#alarmsV2:alarm/${encodeURIComponent(alarmName)}`;
    return {
      dedupKey,
      fingerprint,
      action,
      service: classifyCloudWatchService(alarmName, topicName),
      source: "cloudwatch",
      severity: defaultSeverityForAlarm(alarmName),
      title: alarmName,
      summary: cleanText(summary, 1600),
      region,
      alarmName,
      consoleUrl,
      runbookPath: runbookForAlarm(alarmName),
      occurredAt,
      // In account 507121383669 only maya-* and relay-* CloudWatch alarms configure OKActions;
      // rocketizer-golive-*, RocketizerConsoleAlerts-*, and cost alarms do not emit OK.
      autoResolves:
        alarmName.toLowerCase().startsWith("maya-") ||
        alarmName.toLowerCase().startsWith("relay-"),
    };
  }

  // EventBridge InputTransformer text templates can arrive JSON-string-wrapped.
  const text = typeof parsed === "string" ? parsed.trim() : rawMessage.trim();

  // Shape 2: EventBridge plain text (all 5 live rules)
  if (/Maya API deploy FAILED or ROLLED BACK/i.test(text)) {
    return {
      dedupKey: `eb:${topicRegion}:maya-api-deploy`,
      fingerprint: sha256Hex(`eb|${envelope.MessageId || text}`),
      action: "trigger",
      service: "maya",
      source: "eventbridge",
      severity: "p1",
      title: "Maya API deploy failed / rolled back",
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "maya-api-deployment-failed",
      consoleUrl: extractConsoleUrl(text),
      runbookPath: "docs/hermes/alerts.md",
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }
  if (/Maya worker deploy FAILED or ROLLED BACK/i.test(text)) {
    return {
      dedupKey: `eb:${topicRegion}:maya-worker-deploy`,
      fingerprint: sha256Hex(`eb|${envelope.MessageId || text}`),
      action: "trigger",
      service: "maya",
      source: "eventbridge",
      severity: "p1",
      title: "Maya worker deploy failed / rolled back",
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "maya-worker-deployment-failed",
      consoleUrl: extractConsoleUrl(text),
      runbookPath: "docs/hermes/alerts.md",
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }
  if (/Maya ECS task CRASHED/i.test(text)) {
    const svc = extractServiceLine(text);
    return {
      dedupKey: `eb:${topicRegion}:maya-ecs-crash:${svc}`,
      fingerprint: sha256Hex(`eb|${envelope.MessageId || text}`),
      action: "trigger",
      service: "maya",
      source: "eventbridge",
      severity: "p1",
      title: svc !== "unknown" ? `Maya ECS task crashed (${svc})` : "Maya ECS task crashed",
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "maya-ecs-task-crashed",
      consoleUrl: extractConsoleUrl(text),
      runbookPath: "docs/hermes/alerts.md",
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }
  if (/ECS task CRASHED/i.test(text)) {
    const svc = extractServiceLine(text);
    return {
      dedupKey: `eb:${topicRegion}:rocketizer-ecs-crash:${svc}`,
      fingerprint: sha256Hex(`eb|${envelope.MessageId || text}`),
      action: "trigger",
      service: "rocketizer",
      source: "eventbridge",
      severity: "p2",
      title: svc !== "unknown" ? `Rocketizer ECS task crashed (${svc})` : "Rocketizer ECS task crashed",
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "rocketizer-ecs-task-stopped",
      consoleUrl: extractConsoleUrl(text),
      runbookPath: null,
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }
  if (/CodePipeline FAILED/i.test(text)) {
    return {
      dedupKey: `eb:${topicRegion}:rocketizer-pipeline-failed`,
      fingerprint: sha256Hex(`eb|${envelope.MessageId || text}`),
      action: "trigger",
      service: "rocketizer",
      source: "eventbridge",
      severity: "p2",
      title: "CodePipeline failed (rocketizer-deploy)",
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "rocketizer-pipeline-failed",
      consoleUrl: extractConsoleUrl(text),
      runbookPath: null,
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }

  // Shape 3: maya-tool-health-check Lambda plain text
  if (/^Maya tools? failing:/i.test(subject)) {
    const day = istDateString(fallbackTs);
    return {
      dedupKey: `lambda:${topicRegion}:maya-tool-health:${day}`,
      fingerprint: sha256Hex(`tool_health|${envelope.MessageId || subject}`),
      action: "trigger",
      service: "maya",
      source: "tool_health",
      severity: "p3",
      title: cleanText(subject, 160),
      summary: cleanText(text, 1600),
      region: topicRegion,
      alarmName: "maya-tool-health-check",
      consoleUrl: null,
      runbookPath: "docs/hermes/alerts.md#maya-tool-health",
      occurredAt: fallbackTs,
      autoResolves: false,
    };
  }

  // Shape 4: Unknown / fallback SNS notification from an allowlisted topic.
  // Never drop silently: page as P2 so newly added alarms still reach you.
  const fallbackService =
    topicName === "rocketizer-cost-guardrails"
      ? "cost"
      : topicName.startsWith("maya-") || topicName.startsWith("rocketizer-assistant-")
        ? "maya"
        : "other";
  const bucket = Math.floor(fallbackTs / (15 * 60_000));
  const title = cleanText(subject || `AWS alert (${topicName})`, 160);
  const hash = sha256Hex(`${subject}|${text.slice(0, 160)}`).slice(0, 12);
  return {
    dedupKey: `sns:${topicRegion}:${topicName}:${hash}:${bucket}`,
    fingerprint: sha256Hex(`sns|${envelope.MessageId || `${topicName}|${hash}|${fallbackTs}`}`),
    action: "trigger",
    service: fallbackService,
    source: "sns_raw",
    severity: "p2",
    title,
    summary: cleanText(text || subject || "AWS SNS notification received.", 1600),
    region: topicRegion,
    alarmName: null,
    consoleUrl: extractConsoleUrl(text),
    runbookPath: null,
    occurredAt: fallbackTs,
    autoResolves: false,
  };
}

export function createPager({
  db,
  registry,
  config,
  apns = null,
  now = () => Date.now(),
  fetchImpl = globalThis.fetch,
  log = (msg) => console.warn(msg),
  apnsRetryDelayMs = DEFAULT_APNS_RETRY_DELAY_MS,
  apnsMaxRetries = DEFAULT_APNS_MAX_RETRIES,
} = {}) {
  const pagerConfig = config.pager || {
    allowedTopicArns: [],
    allowedNodeIds: [],
    allowPowerNodes: true,
    ignoredAlarmPrefixes: [],
    criticalAlertsEnabled: false,
    retentionDays: 30,
    snsMaxBytes: 256 * 1024,
    alarmSound: "pager_alarm.caf",
  };
  const allowedTopics = new Set(pagerConfig.allowedTopicArns || []);
  const allowedNodeIds = new Set(pagerConfig.allowedNodeIds || []);
  const powerInstanceAllowlist = new Set(config.power?.allowlist || []);
  const ignoredPrefixes = (pagerConfig.ignoredAlarmPrefixes || []).map((p) => p.toLowerCase());
  const certCache = new Map(); // url -> { pem, fetchedAt }
  const certInflight = new Map(); // url -> Promise<string>
  const inflight = new Set();
  // In-memory snapshot of target APNs devices so even if SQLite goes read-only
  // or disk fills up, we still fire an emergency APNs push before returning 500.
  let cachedDevices = [];
  // Sliding window for P2/P3 alert-storm coalescing (P1 is never throttled).
  let nonP1PushTimestamps = [];
  let stormSummaryLastSentAt = 0;

  function enabled() {
    return allowedTopics.size > 0;
  }

  function isNodeAllowedForPager(powerRow) {
    if (!powerRow) return false;
    if (allowedNodeIds.size > 0) {
      return allowedNodeIds.has(powerRow.node_id);
    }
    if (!pagerConfig.allowPowerNodes) return false;
    return powerInstanceAllowlist.has(String(powerRow.instance_id || "").toLowerCase());
  }

  // ── SNS certificate fetch + signature verification ──────────────────────
  async function getSigningCertPem(certUrl) {
    const t = now();
    const cached = certCache.get(certUrl);
    if (cached && t - cached.fetchedAt < CERT_CACHE_TTL_MS) {
      return cached.pem;
    }
    const existing = certInflight.get(certUrl);
    if (existing) {
      return existing;
    }
    const pending = (async () => {
      const res = await fetchImpl(certUrl, {
        method: "GET",
        redirect: "error",
        signal: AbortSignal.timeout(SNS_FETCH_TIMEOUT_MS),
      });
      if (!res.ok) {
        throw new Error(`cert_fetch_http_${res.status}`);
      }
      const pem = await res.text();
      if (!pem.includes("BEGIN CERTIFICATE")) {
        throw new Error("cert_invalid_pem");
      }
      if (certCache.size >= CERT_CACHE_MAX) {
        const oldestKey = certCache.keys().next().value;
        if (oldestKey) certCache.delete(oldestKey);
      }
      certCache.set(certUrl, { pem, fetchedAt: now() });
      return pem;
    })();
    certInflight.set(certUrl, pending);
    try {
      return await pending;
    } finally {
      certInflight.delete(certUrl);
    }
  }

  async function verifySnsEnvelope(msg, headerType) {
    if (!msg || typeof msg !== "object" || Array.isArray(msg)) {
      return { error: "invalid_json", status: 400 };
    }
    if (typeof msg.Type !== "string" || !SNS_TYPES.has(msg.Type)) {
      return { error: "unsupported_sns_type", status: 400 };
    }
    if (!headerType || headerType !== msg.Type) {
      return { error: "sns_type_mismatch", status: 400 };
    }
    const topic = parseTopicArn(msg.TopicArn);
    if (!topic || !allowedTopics.has(topic.arn)) {
      return { error: "topic_not_allowed", status: 403 };
    }
    const certUrl = validateAwsSnsUrl(msg.SigningCertURL, topic.region, { requirePem: true });
    if (!certUrl) {
      return { error: "invalid_signing_cert_url", status: 403 };
    }
    const version = String(msg.SignatureVersion || "");
    const algorithm = version === "1" ? "RSA-SHA1" : version === "2" ? "RSA-SHA256" : null;
    if (!algorithm) {
      return { error: "unsupported_signature_version", status: 403 };
    }
    const stringToSign = snsStringToSign(msg);
    if (!stringToSign || typeof msg.Signature !== "string" || !msg.Signature) {
      return { error: "invalid_sns_fields", status: 400 };
    }
    let pem;
    try {
      pem = await getSigningCertPem(certUrl);
    } catch (err) {
      log(`pager sns cert fetch failed: ${err?.message || err}`);
      return { error: "cert_unavailable", status: 502 };
    }
    let verified = false;
    try {
      const verifier = createVerify(algorithm);
      verifier.update(stringToSign, "utf8");
      verified = verifier.verify(pem, Buffer.from(msg.Signature, "base64"));
    } catch {
      verified = false;
    }
    if (!verified) {
      return { error: "invalid_sns_signature", status: 403 };
    }
    return { ok: true, topic };
  }

  // ── Rules & silences helpers ──────────────────────────────────────────
  function resolveSeverity(alert) {
    const key = (alert.alarmName || alert.title || "").trim();
    const lowerKey = key.toLowerCase();
    const overrides = db.prepare("SELECT alarm_key, severity FROM pager_severity_overrides").all();
    let bestMatch = null;
    for (const row of overrides) {
      const k = row.alarm_key.toLowerCase();
      if (lowerKey === k || lowerKey.startsWith(k)) {
        if (!bestMatch || k.length > bestMatch.len) {
          bestMatch = { severity: row.severity, len: k.length };
        }
      }
    }
    if (bestMatch) return bestMatch.severity;
    if (ignoredPrefixes.some((prefix) => lowerKey.startsWith(prefix))) {
      return "ignore";
    }
    return alert.severity;
  }

  function findActiveSilence(alertOrIncident, nowMs) {
    const active = db
      .prepare("SELECT * FROM pager_silences WHERE starts_at <= ? AND ends_at > ? ORDER BY ends_at DESC")
      .all(nowMs, nowMs);
    if (active.length === 0) return null;
    const target = String(alertOrIncident.alarmName ?? alertOrIncident.alarm_name ?? alertOrIncident.title ?? "").toLowerCase();
    const service = String(alertOrIncident.service || "").toLowerCase();
    for (const silence of active) {
      const prefix = String(silence.match_prefix || "").trim().toLowerCase();
      if (prefix === "*" || prefix === service || (prefix && target.startsWith(prefix))) {
        return silence;
      }
    }
    return null;
  }

  // ── Device registry & APNs fanout ─────────────────────────────────────
  function registerDevice({ apnsToken, apnsEnvironment, label, criticalAlerts, ownerKey }) {
    const token = typeof apnsToken === "string" ? apnsToken.trim().toLowerCase() : "";
    if (!APNS_TOKEN_RE.test(token)) return { status: 400, body: { error: "invalid_apns_token" } };
    const envRaw = typeof apnsEnvironment === "string" ? apnsEnvironment.trim().toLowerCase() : "";
    const env = envRaw === "production" || envRaw === "development" ? envRaw : null;
    const cleanLabel = cleanText(label || "", 80) || null;
    const critical = criticalAlerts ? 1 : 0;
    const t = now();
    db.prepare(
      `INSERT INTO pager_devices (apns_token, apns_environment, label, critical_alerts, owner_key, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(apns_token) DO UPDATE SET
         apns_environment = excluded.apns_environment,
         label = COALESCE(excluded.label, pager_devices.label),
         critical_alerts = excluded.critical_alerts,
         owner_key = excluded.owner_key,
         updated_at = excluded.updated_at`,
    ).run(token, env, cleanLabel, critical, ownerKey, t, t);
    try {
      collectTargetDevices();
    } catch {
      // ignore cache warm failure
    }
    return { status: 200, body: { ok: true } };
  }

  function unregisterDevice({ apnsToken }) {
    const token = typeof apnsToken === "string" ? apnsToken.trim().toLowerCase() : "";
    if (!APNS_TOKEN_RE.test(token)) return { status: 400, body: { error: "invalid_apns_token" } };
    db.prepare("DELETE FROM pager_devices WHERE apns_token = ?").run(token);
    try {
      collectTargetDevices();
    } catch {
      // ignore cache warm failure
    }
    return { status: 200, body: { ok: true } };
  }

  // Collects every unique operator APNs token:
  //   1. Explicit pager_devices registrations (preferred — carries critical_alerts flag)
  //   2. Devices on Relay admin accounts (RELAY_ADMIN_EMAILS / Better Auth admin)
  //   3. node_power_devices on allowlisted operator nodes (works signed out!)
  function collectTargetDevices() {
    const byToken = new Map();

    const explicit = db
      .prepare("SELECT apns_token, apns_environment, critical_alerts FROM pager_devices")
      .all();
    for (const row of explicit) {
      const token = String(row.apns_token || "").toLowerCase();
      if (!token) continue;
      byToken.set(token, {
        apnsToken: token,
        apnsEnvironment: row.apns_environment || null,
        criticalAlerts: Boolean(row.critical_alerts),
        source: "pager_devices",
      });
    }

    // Admin Better Auth users' registered devices
    try {
      const users = listBetterAuthUsers(db, { limit: 200, offset: 0 });
      for (const user of users) {
        const account = registry.getAccount(user.id) || { id: user.id, email: user.email };
        if (!isRelayAdmin(user, account, config)) continue;
        for (const dev of registry.listPushDevices(user.id)) {
          const token = String(dev.apnsToken || "").toLowerCase();
          if (!token || byToken.has(token)) continue;
          byToken.set(token, {
            apnsToken: token,
            apnsEnvironment: dev.apnsEnvironment || null,
            criticalAlerts: false,
            source: "admin_device",
            deviceId: dev.id,
          });
        }
      }
    } catch {
      // Better Auth tables may not exist in minimal unit-test DBs.
    }

    // Legacy / email-pinned accounts in accounts table (if not in Better Auth)
    if (Array.isArray(config.adminEmails) && config.adminEmails.length > 0) {
      for (const email of config.adminEmails) {
        const account = registry.findAccountByEmail(email);
        if (!account) continue;
        for (const dev of registry.listPushDevices(account.id)) {
          const token = String(dev.apnsToken || "").toLowerCase();
          if (!token || byToken.has(token)) continue;
          byToken.set(token, {
            apnsToken: token,
            apnsEnvironment: dev.apnsEnvironment || null,
            criticalAlerts: false,
            source: "admin_device",
            deviceId: dev.id,
          });
        }
      }
    }

    // Allowlisted power-plane nodes (signed-out operator phones)
    const powerRows = db.prepare("SELECT * FROM node_power").all();
    for (const prow of powerRows) {
      if (!isNodeAllowedForPager(prow)) continue;
      const pdevs = db
        .prepare("SELECT apns_token, apns_environment FROM node_power_devices WHERE node_id = ?")
        .all(prow.node_id);
      for (const dev of pdevs) {
        const token = String(dev.apns_token || "").toLowerCase();
        if (!token || byToken.has(token)) continue;
        byToken.set(token, {
          apnsToken: token,
          apnsEnvironment: dev.apns_environment || null,
          criticalAlerts: false,
          source: "power_device",
          nodeId: prow.node_id,
        });
      }
    }

    const devices = [...byToken.values()];
    cachedDevices = devices;
    return devices;
  }

  function countStats() {
    const rows = db
      .prepare("SELECT status, severity, COUNT(*) AS c FROM pager_incidents GROUP BY status, severity")
      .all();
    let triggered = 0;
    let acknowledged = 0;
    let resolved = 0;
    let p1Open = 0;
    for (const row of rows) {
      const c = Number(row.c || 0);
      if (row.status === "triggered") triggered += c;
      else if (row.status === "acknowledged") acknowledged += c;
      else if (row.status === "resolved") resolved += c;
      if ((row.status === "triggered" || row.status === "acknowledged") && row.severity === "p1") {
        p1Open += c;
      }
    }
    return { triggered, acknowledged, resolved, open: triggered + acknowledged, p1Open };
  }

  function appendEvent(incidentId, kind, actor, detail) {
    db.prepare(
      `INSERT INTO pager_incident_events (id, incident_id, kind, actor, detail, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    ).run(randomUUID(), incidentId, kind, actor || null, detail ? cleanText(detail, 500) : null, now());
  }

  function track(promise) {
    const guarded = promise.catch((err) => {
      log(`pager push fanout failed: ${err?.message || err}`);
    });
    inflight.add(guarded);
    guarded.finally(() => inflight.delete(guarded));
  }

  async function drain() {
    while (inflight.size > 0) {
      await Promise.all([...inflight]);
    }
  }

  function serviceDisplayName(service) {
    return service === "maya"
      ? "Maya"
      : service === "rocketizer"
        ? "Rocketizer"
        : service === "cost"
          ? "AWS Cost"
          : "AWS";
  }

  // Zero-DB emergency fallback push: if SQLite is read-only, full, or corrupt
  // when an SNS alert arrives, still wake the operator's phone using the last
  // cached device list before returning HTTP 500 so SNS will retry later.
  function emergencyFallbackPush(alert, err) {
    if (!apns || cachedDevices.length === 0) return 0;
    const devices = [...cachedDevices];
    const sevLabel = String(alert.severity || "p1").toUpperCase();
    const banner = {
      title: bannerSafe(`[${sevLabel}] ${alert.title} (DB error)`, 120),
      subtitle: bannerSafe(`${serviceDisplayName(alert.service)} · ${alert.region} · Relay DB failed`, 80),
      body:
        bannerSafe(alert.summary, 200) ||
        bannerSafe(`Relay DB error: ${err?.message || "write failed"}`, 200),
    };
    const payload = {
      type: "pager.incident",
      incidentId: null,
      severity: alert.severity || "p1",
      service: alert.service || "other",
      dedupKey: alert.dedupKey || "",
      fallback: true,
      ts: now(),
    };
    const collapseId = apnsCollapseId("pager-fallback", alert.dedupKey || alert.title);
    const job = (async () => {
      const tally = {};
      for (const device of devices) {
        const useCritical =
          alert.severity === "p1" && pagerConfig.criticalAlertsEnabled && device.criticalAlerts;
        const result = await apns.send({
          deviceToken: device.apnsToken,
          kind: "mutable",
          category: "RELAY_PAGER_INCIDENT",
          payload,
          collapseId,
          banner,
          apnsEnvironment: device.apnsEnvironment,
          interruptionLevel: useCritical ? "critical" : "time-sensitive",
          sound: useCritical
            ? { critical: 1, name: pagerConfig.alarmSound, volume: 1.0 }
            : pagerConfig.alarmSound,
          threadId: "pager-fallback",
        });
        tally[result.outcome] = (tally[result.outcome] ?? 0) + 1;
      }
      const summary = Object.entries(tally)
        .map(([k, v]) => `${k}=${v}`)
        .join(" ");
      log(`pager emergency fallback push ${alert.severity}: devices=${devices.length} ${summary || "none"}`);
    })();
    track(job);
    return devices.length;
  }

  function dispatchIncidentPush(incident, { kind, step = 0 }) {
    if (!apns) return 0;
    const devices = collectTargetDevices();
    if (devices.length === 0) return 0;
    const counts = countStats();
    const nowMs = now();
    const isResolved = kind === "resolved";

    // Alert-storm coalescing for P2/P3 alerts: record every incident in SQLite,
    // but if >10 non-P1 incident pushes fire inside 60s, send at most 1 storm
    // summary per 5 minutes. P1 alerts are NEVER throttled or coalesced.
    if (!isResolved && incident.severity !== "p1" && incident.source !== "test") {
      nonP1PushTimestamps = nonP1PushTimestamps.filter((ts) => nowMs - ts < STORM_WINDOW_MS);
      if (nonP1PushTimestamps.length >= STORM_THRESHOLD) {
        try {
          appendEvent(
            incident.id,
            "coalesced",
            "control_plane",
            "Push coalesced into P2/P3 alert-storm summary",
          );
        } catch {
          // ignore
        }
        if (nowMs - stormSummaryLastSentAt < STORM_SUMMARY_COOLDOWN_MS) {
          return 0;
        }
        stormSummaryLastSentAt = nowMs;
        const stormBanner = {
          title: "[Alert Storm] Multiple P2/P3 alarms firing",
          subtitle: `${counts.open} open · ${counts.triggered} firing`,
          body: "Excess P2/P3 pushes coalesced for 5m. Open Relay for all incidents; P1 alerts still page immediately.",
        };
        const stormPayload = {
          type: "pager.incident",
          incidentId: incident.id,
          severity: "p2",
          service: incident.service,
          storm: true,
          ts: nowMs,
        };
        const stormCollapseId = apnsCollapseId("pager-storm");
        const stormJob = (async () => {
          for (const device of devices) {
            await apns.send({
              deviceToken: device.apnsToken,
              kind: "mutable",
              category: "RELAY_PAGER_INCIDENT",
              payload: stormPayload,
              collapseId: stormCollapseId,
              banner: stormBanner,
              apnsEnvironment: device.apnsEnvironment,
              interruptionLevel: "time-sensitive",
              sound: "default",
              threadId: "pager-storm",
              badge: counts.triggered,
            });
          }
          log(`pager alert-storm summary sent: devices=${devices.length} open=${counts.open}`);
        })();
        track(stormJob);
        return devices.length;
      }
      nonP1PushTimestamps.push(nowMs);
    }

    const sevLabel = incident.severity.toUpperCase();
    const serviceLabel = serviceDisplayName(incident.service);
    const stepSuffix = !isResolved && step > 0 ? ` · Reminder #${step}` : "";
    const banner = isResolved
      ? {
          title: bannerSafe(`Resolved: ${incident.title}`, 120),
          subtitle: bannerSafe(`${serviceLabel} · ${incident.region}`, 80),
          body: "Alarm returned to OK.",
        }
      : {
          title: bannerSafe(`[${sevLabel}] ${incident.title}`, 120),
          subtitle: bannerSafe(`${serviceLabel} · ${incident.region}${stepSuffix}`, 80),
          body: bannerSafe(incident.summary, 220) || "Open Relay to inspect and acknowledge.",
        };
    const payload = {
      type: isResolved ? "pager.resolved" : "pager.incident",
      incidentId: incident.id,
      severity: incident.severity,
      service: incident.service,
      dedupKey: incident.dedup_key,
      step,
      ts: nowMs,
    };
    const category = isResolved ? "RELAY_PAGER_RESOLVED" : "RELAY_PAGER_INCIDENT";
    // Distinct collapseId per escalation step so iOS rings loudly on each re-page,
    // while sharing threadId so Notification Center stacks them neatly.
    const collapseId = isResolved
      ? apnsCollapseId("pager", incident.id, "resolved")
      : apnsCollapseId("pager", incident.id, "step", String(step));
    const threadId = `pager-${incident.id}`;

    const job = (async () => {
      const tally = {};
      let pendingDevices = devices;
      let attempt = 0;

      while (pendingDevices.length > 0) {
        if (attempt > 0) {
          await sleepUnref(apnsRetryDelayMs);
          if (!isResolved) {
            try {
              const cur = db.prepare("SELECT status FROM pager_incidents WHERE id = ?").get(incident.id);
              if (cur && cur.status !== "triggered") break;
            } catch {
              // Do not cancel retry if DB read fails transiently.
            }
          }
        }

        const batch = pendingDevices;
        const retryNext = [];
        let idx = 0;
        const worker = async () => {
          while (idx < batch.length) {
            const device = batch[idx++];
            let interruptionLevel;
            let sound;
            if (isResolved) {
              interruptionLevel = "passive";
              sound = undefined;
            } else if (
              incident.severity === "p1" &&
              pagerConfig.criticalAlertsEnabled &&
              device.criticalAlerts
            ) {
              interruptionLevel = "critical";
              sound = { critical: 1, name: pagerConfig.alarmSound, volume: 1.0 };
            } else if (incident.severity === "p1" || incident.severity === "p2") {
              interruptionLevel = "time-sensitive";
              sound = pagerConfig.alarmSound;
            } else {
              interruptionLevel = "active";
              sound = "default";
            }

            const result = await apns.send({
              deviceToken: device.apnsToken,
              kind: "mutable",
              category,
              payload,
              collapseId,
              banner,
              apnsEnvironment: device.apnsEnvironment,
              interruptionLevel,
              sound,
              threadId,
              badge: counts.triggered,
            });
            tally[result.outcome] = (tally[result.outcome] ?? 0) + 1;
            if (result.outcome === APNS_OUTCOME.UNREGISTERED) {
              try {
                if (device.source === "pager_devices") {
                  db.prepare("DELETE FROM pager_devices WHERE apns_token = ?").run(device.apnsToken);
                } else if (device.source === "admin_device" && device.deviceId) {
                  registry.clearApnsToken(device.deviceId, device.apnsToken);
                } else if (device.source === "power_device" && device.nodeId) {
                  db.prepare("DELETE FROM node_power_devices WHERE node_id = ? AND apns_token = ?").run(
                    device.nodeId,
                    device.apnsToken,
                  );
                }
              } catch {
                // ignore cleanup failure
              }
            } else if (TRANSIENT_APNS_OUTCOMES.has(result.outcome)) {
              retryNext.push(device);
            }
          }
        };
        await Promise.all(
          Array.from({ length: Math.min(FANOUT_CONCURRENCY, batch.length) }, worker),
        );
        if (retryNext.length === 0 || attempt >= apnsMaxRetries) break;
        pendingDevices = retryNext;
        attempt += 1;
      }

      const summary = Object.entries(tally)
        .map(([k, v]) => `${k}=${v}`)
        .join(" ");
      log(
        `pager push ${kind} ${incident.severity} step=${step}: devices=${devices.length} attempts=${attempt + 1} ${summary || "none"}`,
      );
      if (!isResolved) {
        try {
          appendEvent(
            incident.id,
            "paged",
            "control_plane",
            `step=${step} devices=${devices.length} ${summary}`,
          );
        } catch {
          // ignore timeline write failure after push already went out
        }
      }
    })();

    track(job);
    return devices.length;
  }

  // ── Core incident transitions ─────────────────────────────────────────
  function nextPageTimeFor(severity, triggeredAt, nextStep) {
    const schedule = ESCALATION_OFFSETS_MS[severity] || ESCALATION_OFFSETS_MS.p2;
    if (nextStep >= schedule.length) return null;
    return triggeredAt + schedule[nextStep];
  }

  // Pure DB state transition (runs inside BEGIN IMMEDIATE ... COMMIT on SNS webhook).
  // Returns { outcome, incident, pushSpec } so APNs pushes only fire AFTER commit.
  function applyNormalizedAlertDb(alert) {
    if (alert.action === "ignore") {
      return { outcome: "ignored", incident: null, pushSpec: null };
    }
    const effectiveSeverity = resolveSeverity(alert);
    if (effectiveSeverity === "ignore") {
      return { outcome: "ignored_by_rule", incident: null, pushSpec: null };
    }
    const effectiveAlert = { ...alert, severity: effectiveSeverity };
    const nowMs = now();

    // Cross-topic dedup: same alarm + state + StateChangeTime arriving on two SNS topics.
    const dupFp = db
      .prepare("SELECT 1 FROM pager_sns_deliveries WHERE event_fingerprint = ? LIMIT 1")
      .get(effectiveAlert.fingerprint);
    if (dupFp) {
      return { outcome: "duplicate", incident: null, pushSpec: null };
    }

    // Out-of-order SNS Standard protection for CloudWatch alarms: if an older
    // ALARM arrives after a newer OK (or vice versa), ignore it cleanly instead
    // of opening a phantom P1 incident.
    if (
      effectiveAlert.source === "cloudwatch" &&
      (effectiveAlert.action === "trigger" || effectiveAlert.action === "resolve")
    ) {
      const wm = db
        .prepare("SELECT last_state_at, last_action FROM pager_alarm_watermarks WHERE dedup_key = ?")
        .get(effectiveAlert.dedupKey);
      if (wm && effectiveAlert.occurredAt < Number(wm.last_state_at)) {
        return { outcome: "stale_out_of_order", incident: null, pushSpec: null };
      }
      db.prepare(
        `INSERT INTO pager_alarm_watermarks (dedup_key, last_state_at, last_action)
         VALUES (?, ?, ?)
         ON CONFLICT(dedup_key) DO UPDATE SET
           last_state_at = excluded.last_state_at,
           last_action = excluded.last_action`,
      ).run(effectiveAlert.dedupKey, effectiveAlert.occurredAt, effectiveAlert.action);
    }

    const open = db
      .prepare(
        "SELECT * FROM pager_incidents WHERE dedup_key = ? AND status IN ('triggered', 'acknowledged')",
      )
      .get(effectiveAlert.dedupKey);

    if (effectiveAlert.action === "resolve") {
      if (!open) return { outcome: "already_resolved", incident: null, pushSpec: null };
      db.prepare(
        `UPDATE pager_incidents
         SET status = 'resolved', resolved_at = ?, resolved_by = 'cloudwatch_ok',
             last_event_at = ?, last_fingerprint = ?, next_page_at = NULL
         WHERE id = ?`,
      ).run(nowMs, effectiveAlert.occurredAt, effectiveAlert.fingerprint, open.id);
      appendEvent(open.id, "resolved", "cloudwatch_ok", effectiveAlert.summary.slice(0, 300));
      const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(open.id);
      return {
        outcome: "resolved",
        incident: publicIncident(updated),
        pushSpec: { incidentRow: updated, opts: { kind: "resolved", step: 0 } },
      };
    }

    // action === "trigger"
    if (open) {
      const nextOcc = Number(open.occurrence_count || 1) + 1;
      const staleAckMs = effectiveAlert.autoResolves
        ? STALE_ACK_AUTO_RESOLVE_MS
        : STALE_ACK_STATELESS_MS;
      const isStaleAck =
        open.status === "acknowledged" &&
        open.acked_at != null &&
        nowMs - Number(open.acked_at) >= staleAckMs;

      if (isStaleAck) {
        const silence = findActiveSilence(effectiveAlert, nowMs);
        const nextPageAt = silence ? null : nextPageTimeFor(effectiveAlert.severity, nowMs, 1);
        db.prepare(
          `UPDATE pager_incidents
           SET status = 'triggered',
               severity = ?,
               occurrence_count = ?,
               summary = ?,
               triggered_at = ?,
               last_event_at = ?,
               last_fingerprint = ?,
               acked_at = NULL,
               acked_by = NULL,
               snoozed_until = NULL,
               escalation_step = 0,
               next_page_at = ?
           WHERE id = ?`,
        ).run(
          effectiveAlert.severity,
          nextOcc,
          effectiveAlert.summary,
          nowMs,
          effectiveAlert.occurredAt,
          effectiveAlert.fingerprint,
          nextPageAt,
          open.id,
        );
        appendEvent(
          open.id,
          "reopened",
          effectiveAlert.source,
          `Re-triggered after stale ack (occurrence #${nextOcc})`,
        );
        const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(open.id);
        if (silence) {
          appendEvent(open.id, "silenced", "silence", `Suppressed by silence (${silence.match_prefix})`);
          return { outcome: "silenced", incident: publicIncident(updated), pushSpec: null };
        }
        return {
          outcome: "reopened",
          incident: publicIncident(updated),
          pushSpec: { incidentRow: updated, opts: { kind: "triggered", step: 0 } },
        };
      }

      db.prepare(
        `UPDATE pager_incidents
         SET occurrence_count = ?,
             summary = ?, last_event_at = ?, last_fingerprint = ?
         WHERE id = ?`,
      ).run(nextOcc, effectiveAlert.summary, effectiveAlert.occurredAt, effectiveAlert.fingerprint, open.id);
      // Bound timeline growth during crash-loops (keep first 10, then every 25th).
      if (nextOcc <= 10 || nextOcc % 25 === 0) {
        appendEvent(
          open.id,
          "retriggered",
          effectiveAlert.source,
          `occurrence #${nextOcc}`,
        );
      }
      const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(open.id);
      return { outcome: "grouped", incident: publicIncident(updated), pushSpec: null };
    }

    const silence = findActiveSilence(effectiveAlert, nowMs);
    const id = randomUUID();
    const nextPageAt = silence ? null : nextPageTimeFor(effectiveAlert.severity, nowMs, 1);

    db.prepare(
      `INSERT INTO pager_incidents (
         id, dedup_key, service, source, severity, status, title, summary, region,
         alarm_name, console_url, runbook_path, occurrence_count, last_fingerprint,
         triggered_at, last_event_at, escalation_step, next_page_at
       ) VALUES (?, ?, ?, ?, ?, 'triggered', ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, 0, ?)`,
    ).run(
      id,
      effectiveAlert.dedupKey,
      effectiveAlert.service,
      effectiveAlert.source,
      effectiveAlert.severity,
      effectiveAlert.title,
      effectiveAlert.summary,
      effectiveAlert.region,
      effectiveAlert.alarmName ?? null,
      effectiveAlert.consoleUrl ?? null,
      effectiveAlert.runbookPath ?? null,
      effectiveAlert.fingerprint,
      nowMs,
      effectiveAlert.occurredAt,
      nextPageAt,
    );
    appendEvent(id, "triggered", effectiveAlert.source, effectiveAlert.summary.slice(0, 300));

    const created = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    if (silence) {
      appendEvent(id, "silenced", "silence", `Suppressed by silence (${silence.match_prefix})`);
      return { outcome: "silenced", incident: publicIncident(created), pushSpec: null };
    }

    return {
      outcome: "triggered",
      incident: publicIncident(created),
      pushSpec: { incidentRow: created, opts: { kind: "triggered", step: 0 } },
    };
  }

  // ── Public HTTP handler for POST /webhooks/aws-sns ────────────────────
  async function handleSnsWebhook(rawBody, headers = {}) {
    if (!enabled()) {
      return { status: 503, body: { error: "pager_unconfigured" } };
    }
    let msg;
    try {
      msg = JSON.parse(rawBody.toString("utf8"));
    } catch {
      return { status: 400, body: { error: "invalid_json" } };
    }

    const headerType = String(headers["x-amz-sns-message-type"] || "");
    const verified = await verifySnsEnvelope(msg, headerType);
    if (!verified.ok) {
      return { status: verified.status, body: { error: verified.error } };
    }

    if (msg.Type === "SubscriptionConfirmation") {
      const subscribeUrl = validateAwsSnsUrl(msg.SubscribeURL, verified.topic.region, {
        requirePem: false,
      });
      if (!subscribeUrl) {
        return { status: 403, body: { error: "invalid_subscribe_url" } };
      }
      try {
        const res = await fetchImpl(subscribeUrl, {
          method: "GET",
          redirect: "error",
          signal: AbortSignal.timeout(SNS_FETCH_TIMEOUT_MS),
        });
        if (!res.ok) {
          log(`pager sns confirm failed: topic=${verified.topic.arn} status=${res.status}`);
          return { status: 502, body: { error: "subscribe_confirm_failed" } };
        }
      } catch (err) {
        log(`pager sns confirm threw: ${err?.message || err}`);
        return { status: 502, body: { error: "subscribe_confirm_failed" } };
      }
      log(`pager sns subscription confirmed: ${verified.topic.arn}`);
      return { status: 200, body: { ok: true, confirmed: true, topicArn: verified.topic.arn } };
    }

    if (msg.Type === "UnsubscribeConfirmation") {
      log(`pager sns unsubscribed: ${verified.topic.arn}`);
      return { status: 200, body: { ok: true, unsubscribed: true } };
    }

    // Type === "Notification"
    const messageId = typeof msg.MessageId === "string" ? msg.MessageId : "";
    if (!messageId) {
      return { status: 400, body: { error: "missing_message_id" } };
    }

    // Normalize BEFORE touching SQLite so emergency fallback pushes still carry
    // the human-readable alert title & summary if the database fails.
    const alert = normalizeSnsNotification(msg, now());

    let txResult;
    let inTx = false;
    try {
      db.exec("BEGIN IMMEDIATE");
      inTx = true;

      const existing = db
        .prepare("SELECT 1 FROM pager_sns_deliveries WHERE sns_message_id = ?")
        .get(messageId);
      if (existing) {
        db.exec("COMMIT");
        inTx = false;
        return { status: 200, body: { ok: true, duplicate: true } };
      }

      txResult = applyNormalizedAlertDb(alert);

      // Record SNS MessageId + fingerprint atomically with the incident update.
      db.prepare(
        `INSERT OR IGNORE INTO pager_sns_deliveries (sns_message_id, topic_arn, event_fingerprint, received_at)
         VALUES (?, ?, ?, ?)`,
      ).run(messageId, verified.topic.arn, alert.fingerprint, now());

      db.exec("COMMIT");
      inTx = false;
    } catch (err) {
      if (inTx) {
        try {
          db.exec("ROLLBACK");
        } catch {
          // ignore rollback error when DB itself failed
        }
      }
      log(`pager db write failed on sns webhook: ${err?.message || err}`);
      const fallbackPushed = alert.action === "trigger" ? emergencyFallbackPush(alert, err) : 0;
      return {
        status: 500,
        body: { error: "pager_db_unavailable", fallbackPushed },
      };
    }

    const queued = txResult.pushSpec
      ? dispatchIncidentPush(txResult.pushSpec.incidentRow, txResult.pushSpec.opts)
      : 0;

    return {
      status: 200,
      body: {
        ok: true,
        outcome: txResult.outcome,
        incidentId: txResult.incident?.id ?? null,
        queued,
      },
    };
  }

  // ── Background escalation tick (called every ~30s in main.js) ─────────
  function tick() {
    const nowMs = now();
    const due = db
      .prepare(
        `SELECT * FROM pager_incidents
         WHERE status = 'triggered'
           AND next_page_at IS NOT NULL
           AND next_page_at <= ?
           AND (snoozed_until IS NULL OR snoozed_until <= ?)
         ORDER BY triggered_at ASC
         LIMIT 50`,
      )
      .all(nowMs, nowMs);

    let pagedCount = 0;
    for (const incident of due) {
      const silence = findActiveSilence(incident, nowMs);
      if (silence) {
        db.prepare("UPDATE pager_incidents SET next_page_at = ? WHERE id = ?").run(
          silence.ends_at,
          incident.id,
        );
        continue;
      }
      const nextStep = Number(incident.escalation_step || 0) + 1;
      const followingAt = nextPageTimeFor(incident.severity, incident.triggered_at, nextStep + 1);
      // Advance state BEFORE sending push so a crash or slow APNs call never double-pages.
      db.prepare(
        `UPDATE pager_incidents
         SET escalation_step = ?, next_page_at = ?, snoozed_until = NULL
         WHERE id = ? AND status = 'triggered'`,
      ).run(nextStep, followingAt, incident.id);
      const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(incident.id);
      if (updated) {
        dispatchIncidentPush(updated, { kind: "repage", step: nextStep });
        pagedCount += 1;
      }
    }
    return pagedCount;
  }

  // ── Retention sweep (called in server.runSweeps) ──────────────────────
  function sweep() {
    const cutoff = now() - pagerConfig.retentionDays * 24 * 60 * 60 * 1000;
    const wmCutoff = now() - Math.max(pagerConfig.retentionDays, 90) * 24 * 60 * 60 * 1000;
    db.prepare("DELETE FROM pager_sns_deliveries WHERE received_at < ?").run(cutoff);
    db.prepare("DELETE FROM pager_incidents WHERE status = 'resolved' AND resolved_at < ?").run(cutoff);
    db.prepare("DELETE FROM pager_silences WHERE ends_at < ?").run(now() - 24 * 60 * 60 * 1000);
    db.prepare("DELETE FROM pager_alarm_watermarks WHERE last_state_at < ?").run(wmCutoff);
  }

  // ── Operator API methods (/v1/pager/*) ────────────────────────────────
  function status() {
    const counts = countStats();
    const nowMs = now();
    const activeSilences = db
      .prepare("SELECT * FROM pager_silences WHERE starts_at <= ? AND ends_at > ? ORDER BY ends_at ASC")
      .all(nowMs, nowMs)
      .map(publicSilence);
    return {
      enabled: enabled(),
      authorized: true,
      counts,
      activeSilences,
      deviceCount: collectTargetDevices().length,
      criticalAlertsEnabled: Boolean(pagerConfig.criticalAlertsEnabled),
      allowedTopicsCount: allowedTopics.size,
    };
  }

  function listIncidents({ statusFilter = "open", serviceFilter = "all", limit = 50 } = {}) {
    const safeLimit = Math.max(1, Math.min(200, Number(limit) || 50));
    const where = [];
    const params = [];
    if (statusFilter === "open") {
      where.push("status IN ('triggered', 'acknowledged')");
    } else if (["triggered", "acknowledged", "resolved"].includes(statusFilter)) {
      where.push("status = ?");
      params.push(statusFilter);
    }
    if (serviceFilter && serviceFilter !== "all" && ["maya", "rocketizer", "cost", "other"].includes(serviceFilter)) {
      where.push("service = ?");
      params.push(serviceFilter);
    }
    const sql = `SELECT * FROM pager_incidents ${where.length ? `WHERE ${where.join(" AND ")}` : ""}
      ORDER BY CASE status WHEN 'triggered' THEN 0 WHEN 'acknowledged' THEN 1 ELSE 2 END,
               CASE severity WHEN 'p1' THEN 0 WHEN 'p2' THEN 1 ELSE 2 END,
               last_event_at DESC
      LIMIT ?`;
    params.push(safeLimit);
    const incidents = db.prepare(sql).all(...params).map(publicIncident);
    return { incidents, counts: countStats() };
  }

  function getIncidentDetail(id) {
    const row = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    if (!row) return null;
    const events = db
      .prepare("SELECT * FROM pager_incident_events WHERE incident_id = ? ORDER BY created_at DESC LIMIT 100")
      .all(id)
      .map((e) => ({
        id: e.id,
        kind: e.kind,
        actor: e.actor,
        detail: e.detail,
        createdAt: e.created_at,
      }));
    return { incident: publicIncident(row), events };
  }

  function ackIncident(id, actor) {
    const row = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    if (!row) return { status: 404, body: { error: "unknown_incident" } };
    if (row.status === "resolved") {
      return { status: 200, body: { incident: publicIncident(row), counts: countStats() } };
    }
    const t = now();
    db.prepare(
      `UPDATE pager_incidents
       SET status = 'acknowledged', acked_at = COALESCE(acked_at, ?), acked_by = COALESCE(acked_by, ?),
           next_page_at = NULL, snoozed_until = NULL
       WHERE id = ?`,
    ).run(t, actor, id);
    appendEvent(id, "acked", actor, "Acknowledged by operator");
    const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    return { status: 200, body: { incident: publicIncident(updated), counts: countStats() } };
  }

  function snoozeIncident(id, minutes, actor) {
    const mins = Number(minutes);
    if (!Number.isFinite(mins) || mins < 1 || mins > 24 * 60) {
      return { status: 400, body: { error: "invalid_snooze_minutes" } };
    }
    const row = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    if (!row) return { status: 404, body: { error: "unknown_incident" } };
    if (row.status === "resolved") {
      return { status: 200, body: { incident: publicIncident(row), counts: countStats() } };
    }
    const until = now() + Math.round(mins * 60_000);
    db.prepare(
      `UPDATE pager_incidents
       SET status = 'triggered', snoozed_until = ?, next_page_at = ?
       WHERE id = ?`,
    ).run(until, until, id);
    appendEvent(id, "snoozed", actor, `Snoozed for ${Math.round(mins)}m`);
    const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    return { status: 200, body: { incident: publicIncident(updated), counts: countStats() } };
  }

  function resolveIncident(id, actor) {
    const row = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    if (!row) return { status: 404, body: { error: "unknown_incident" } };
    const t = now();
    db.prepare(
      `UPDATE pager_incidents
       SET status = 'resolved', resolved_at = COALESCE(resolved_at, ?),
           resolved_by = COALESCE(resolved_by, ?), next_page_at = NULL, snoozed_until = NULL
       WHERE id = ?`,
    ).run(t, actor, id);
    appendEvent(id, "resolved", actor, "Resolved by operator");
    const updated = db.prepare("SELECT * FROM pager_incidents WHERE id = ?").get(id);
    return { status: 200, body: { incident: publicIncident(updated), counts: countStats() } };
  }

  function listSilences() {
    const nowMs = now();
    return db
      .prepare("SELECT * FROM pager_silences WHERE ends_at > ? ORDER BY ends_at ASC")
      .all(nowMs)
      .map(publicSilence);
  }

  function createSilence({ matchPrefix = "*", durationMinutes = 60, reason = "" }, actor) {
    const prefix = cleanText(String(matchPrefix || "*"), 120);
    if (!prefix) return { status: 400, body: { error: "invalid_match_prefix" } };
    const mins = Number(durationMinutes);
    if (!Number.isFinite(mins) || mins < 1 || mins > 7 * 24 * 60) {
      return { status: 400, body: { error: "invalid_duration" } };
    }
    const t = now();
    const id = randomUUID();
    const endsAt = t + Math.round(mins * 60_000);
    const cleanReason = cleanText(String(reason || ""), 200) || null;
    db.prepare(
      `INSERT INTO pager_silences (id, match_prefix, reason, starts_at, ends_at, created_by, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
    ).run(id, prefix, cleanReason, t, endsAt, actor, t);
    const row = db.prepare("SELECT * FROM pager_silences WHERE id = ?").get(id);
    return { status: 201, body: { silence: publicSilence(row) } };
  }

  function deleteSilence(id) {
    const res = db.prepare("DELETE FROM pager_silences WHERE id = ?").run(id);
    if (Number(res.changes) === 0) return { status: 404, body: { error: "unknown_silence" } };
    return { status: 200, body: { ok: true } };
  }

  function listRules() {
    return db
      .prepare("SELECT alarm_key, severity, updated_at, updated_by FROM pager_severity_overrides ORDER BY alarm_key")
      .all()
      .map((r) => ({
        alarmKey: r.alarm_key,
        severity: r.severity,
        updatedAt: r.updated_at,
        updatedBy: r.updated_by,
      }));
  }

  function upsertRule({ alarmKey, severity }, actor) {
    const key = cleanText(String(alarmKey || ""), 160);
    const sev = String(severity || "").toLowerCase();
    if (!key) return { status: 400, body: { error: "invalid_alarm_key" } };
    if (!RULE_SEVERITIES.has(sev)) return { status: 400, body: { error: "invalid_severity" } };
    const t = now();
    db.prepare(
      `INSERT INTO pager_severity_overrides (alarm_key, severity, updated_at, updated_by)
       VALUES (?, ?, ?, ?)
       ON CONFLICT(alarm_key) DO UPDATE SET severity = excluded.severity, updated_at = excluded.updated_at, updated_by = excluded.updated_by`,
    ).run(key, sev, t, actor);
    return { status: 200, body: { rule: { alarmKey: key, severity: sev, updatedAt: t, updatedBy: actor } } };
  }

  function deleteRule(alarmKey) {
    const res = db.prepare("DELETE FROM pager_severity_overrides WHERE alarm_key = ?").run(alarmKey);
    if (Number(res.changes) === 0) return { status: 404, body: { error: "unknown_rule" } };
    return { status: 200, body: { ok: true } };
  }

  function triggerTestPage({ severity = "p1", title, summary } = {}, actor) {
    const sev = SEVERITIES.has(String(severity).toLowerCase()) ? String(severity).toLowerCase() : "p1";
    const t = now();
    const id = randomUUID();
    const alert = {
      dedupKey: `test:${id}`,
      fingerprint: sha256Hex(`test|${id}`),
      action: "trigger",
      service: "maya",
      source: "test",
      severity: sev,
      title: cleanText(title || `Relay test page (${sev.toUpperCase()})`, 140),
      summary: cleanText(
        summary || `Synthetic ${sev.toUpperCase()} pager alert triggered by ${actor} to verify push delivery and lock-screen actions.`,
        600,
      ),
      region: "ap-south-1",
      alarmName: "relay-pager-test",
      consoleUrl: null,
      runbookPath: null,
      occurredAt: t,
      autoResolves: false,
    };
    const result = applyNormalizedAlertDb(alert);
    const queued = result.pushSpec
      ? dispatchIncidentPush(result.pushSpec.incidentRow, result.pushSpec.opts)
      : 0;
    return {
      status: 201,
      body: {
        ok: true,
        incident: result.incident,
        queued,
        counts: countStats(),
      },
    };
  }

  // Warm the in-memory device cache at startup so an emergency fallback push
  // still has operator tokens even if SQLite goes read-only before any alert arrives.
  try {
    collectTargetDevices();
  } catch {
    // ignore in minimal unit-test setups
  }

  return {
    enabled,
    isNodeAllowedForPager,
    handleSnsWebhook,
    tick,
    sweep,
    drain,
    status,
    listIncidents,
    getIncidentDetail,
    ackIncident,
    snoozeIncident,
    resolveIncident,
    registerDevice,
    unregisterDevice,
    listSilences,
    createSilence,
    deleteSilence,
    listRules,
    upsertRule,
    deleteRule,
    triggerTestPage,
  };
}

function publicIncident(row) {
  return {
    id: row.id,
    dedupKey: row.dedup_key,
    service: row.service,
    source: row.source,
    severity: row.severity,
    status: row.status,
    title: row.title,
    summary: row.summary,
    region: row.region,
    alarmName: row.alarm_name,
    consoleUrl: row.console_url,
    runbookPath: row.runbook_path,
    occurrenceCount: Number(row.occurrence_count || 1),
    triggeredAt: row.triggered_at,
    lastEventAt: row.last_event_at,
    ackedAt: row.acked_at,
    ackedBy: row.acked_by,
    snoozedUntil: row.snoozed_until,
    resolvedAt: row.resolved_at,
    resolvedBy: row.resolved_by,
    escalationStep: Number(row.escalation_step || 0),
    nextPageAt: row.next_page_at,
  };
}

function publicSilence(row) {
  return {
    id: row.id,
    matchPrefix: row.match_prefix,
    reason: row.reason,
    startsAt: row.starts_at,
    endsAt: row.ends_at,
    createdBy: row.created_by,
    createdAt: row.created_at,
  };
}
