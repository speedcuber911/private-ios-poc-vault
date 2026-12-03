import assert from "node:assert/strict";
import { test } from "node:test";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

import {
  snsStringToSign,
  validateAwsSnsUrl,
  normalizeSnsNotification,
} from "../src/pager.js";
import { hashWakeToken } from "../src/power.js";
import {
  startTestApp,
  api,
  signIn,
  authed,
  makeNodeIdentity,
  TEST_ADMIN_TOKEN,
} from "./helpers.mjs";

const OPS_TOPIC = "arn:aws:sns:ap-south-1:507121383669:rocketizer-ops-alerts";
const MAYA_TOPIC = "arn:aws:sns:ap-south-1:507121383669:maya-ops-alerts";
const EAST_TOPIC = "arn:aws:sns:us-east-1:507121383669:rocketizer-assistant-health-alerts";
const COST_TOPIC = "arn:aws:sns:ap-south-1:507121383669:rocketizer-cost-guardrails";
const EVIL_TOPIC = "arn:aws:sns:ap-south-1:999999999999:evil-topic";

const CERT_URL_AP = "https://sns.ap-south-1.amazonaws.com/SimpleNotificationService-test.pem";
const CERT_URL_US = "https://sns.us-east-1.amazonaws.com/SimpleNotificationService-test.pem";
const ADMIN_EMAIL = "owner@example.com";
const MEMBER_EMAIL = "member@example.com";
const APNS_TOKEN_A = "a".repeat(64);
const APNS_TOKEN_B = "b".repeat(64);
const INSTANCE_ID = "i-0123456789abcdef0";
const WAKE_TOKEN = "w".repeat(64);

// Generate one real ephemeral RSA-2048 self-signed X.509 cert for SNS signature tests.
function makeSnsCertFixture() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sns-cert-"));
  const keyPath = path.join(dir, "sns.key.pem");
  const certPath = path.join(dir, "sns.cert.pem");
  try {
    execFileSync(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "rsa:2048",
        "-nodes",
        "-keyout",
        keyPath,
        "-out",
        certPath,
        "-days",
        "1",
        "-subj",
        "/CN=sns.amazonaws.com",
      ],
      { stdio: "ignore" },
    );
    return {
      privateKeyPem: fs.readFileSync(keyPath, "utf8"),
      certPem: fs.readFileSync(certPath, "utf8"),
    };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const SNS_CERT = makeSnsCertFixture();

function signSns(envelope, { version = "2", keyPem = SNS_CERT.privateKeyPem } = {}) {
  const full = {
    SignatureVersion: version,
    SigningCertURL: envelope.TopicArn?.includes(":us-east-1:") ? CERT_URL_US : CERT_URL_AP,
    Timestamp: "2026-12-03T08:00:00.000Z",
    MessageId: crypto.randomUUID(),
    ...envelope,
  };
  const str = snsStringToSign(full);
  assert.ok(str, "canonical string must build");
  const alg = version === "1" ? "RSA-SHA1" : "RSA-SHA256";
  const signer = crypto.createSign(alg);
  signer.update(str, "utf8");
  full.Signature = signer.sign(keyPem, "base64");
  return full;
}

function makeFakeSnsFetch({ certPem = SNS_CERT.certPem } = {}) {
  const fetched = [];
  const fn = async (url) => {
    fetched.push(url);
    if (url.endsWith(".pem")) {
      return { ok: true, status: 200, text: async () => certPem };
    }
    return { ok: true, status: 200, text: async () => "<ConfirmSubscriptionResponse/>" };
  };
  fn.fetched = fetched;
  return fn;
}

async function startPagerApp(overrides = {}) {
  const snsFetch = overrides.snsFetch ?? makeFakeSnsFetch();
  const t = await startTestApp({
    env: {
      RELAY_ADMIN_EMAILS: ADMIN_EMAIL,
      RELAY_POWER_INSTANCE_ALLOWLIST: INSTANCE_ID,
      RELAY_PAGER_SNS_TOPIC_ARNS: [OPS_TOPIC, MAYA_TOPIC, EAST_TOPIC, COST_TOPIC].join(","),
      ...(overrides.env || {}),
    },
    snsFetch,
    clock: overrides.clock,
    apnsTransport: overrides.apnsTransport,
    pagerOptions: overrides.pagerOptions,
  });
  t.snsFetch = snsFetch;
  return t;
}

function postSns(baseUrl, envelope, { contentType = "text/plain; charset=UTF-8", headerType } = {}) {
  return api(baseUrl, "POST", "/webhooks/aws-sns", {
    raw: Buffer.from(JSON.stringify(envelope), "utf8"),
    headers: {
      "content-type": contentType,
      "x-amz-sns-message-type": headerType ?? envelope.Type,
    },
  });
}

function cwAlarmPayload(alarmName, state, extra = {}) {
  return JSON.stringify({
    AlarmName: alarmName,
    AlarmDescription: extra.description ?? `${alarmName} breached threshold.`,
    AWSAccountId: "507121383669",
    AlarmArn: `arn:aws:cloudwatch:${extra.region ?? "ap-south-1"}:507121383669:alarm:${alarmName}`,
    NewStateValue: state,
    NewStateReason: extra.reason ?? "Threshold Crossed: 1 datapoint >= 5.0",
    StateChangeTime: extra.stateChangeTime ?? "2026-12-03T08:00:00.123+0000",
    Region: extra.regionName ?? "Asia Pacific (Mumbai)",
    OldStateValue: state === "ALARM" ? "OK" : "ALARM",
  });
}

test("validateAwsSnsUrl blocks SSRF hosts, http, query strings on pem, and region mismatches", () => {
  assert.equal(
    validateAwsSnsUrl("https://sns.ap-south-1.amazonaws.com/SimpleNotificationService-123.pem", "ap-south-1", { requirePem: true }),
    "https://sns.ap-south-1.amazonaws.com/SimpleNotificationService-123.pem",
  );
  assert.equal(validateAwsSnsUrl("http://sns.ap-south-1.amazonaws.com/a.pem", "ap-south-1", { requirePem: true }), null);
  assert.equal(validateAwsSnsUrl("https://sns.us-east-1.amazonaws.com/a.pem", "ap-south-1", { requirePem: true }), null);
  assert.equal(validateAwsSnsUrl("https://sns.ap-south-1.amazonaws.com.evil.com/a.pem", "ap-south-1", { requirePem: true }), null);
  assert.equal(validateAwsSnsUrl("https://sns.ap-south-1.amazonaws.com/a.pem?x=1", "ap-south-1", { requirePem: true }), null);
  assert.equal(validateAwsSnsUrl("https://sns.ap-south-1.amazonaws.com/../a.pem", "ap-south-1", { requirePem: true }), null);
});

test("SNS webhook returns 503 when RELAY_PAGER_SNS_TOPIC_ARNS is unset", async () => {
  const t = await startTestApp();
  try {
    const res = await postSns(t.baseUrl, signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Message: "hi" }));
    assert.equal(res.status, 503);
    assert.equal(res.json.error, "pager_unconfigured");
  } finally {
    await t.close();
  }
});

test("SNS webhook enforces TopicArn allowlist, X.509 signatures (v1 & v2), and auto-confirms SubscriptionConfirmation", async () => {
  const t = await startPagerApp();
  try {
    // Disallowed topic rejected BEFORE any cert fetch.
    const evil = await postSns(t.baseUrl, signSns({ Type: "Notification", TopicArn: EVIL_TOPIC, Message: "hi" }));
    assert.equal(evil.status, 403);
    assert.equal(evil.json.error, "topic_not_allowed");
    assert.equal(t.snsFetch.fetched.length, 0);

    // Tampered signature rejected.
    const valid = signSns({
      Type: "SubscriptionConfirmation",
      TopicArn: OPS_TOPIC,
      Message: "You have chosen to subscribe to the topic...",
      SubscribeURL: "https://sns.ap-south-1.amazonaws.com/?Action=ConfirmSubscription&Token=abc",
    });
    const tampered = { ...valid, Message: "tampered" };
    const badSig = await postSns(t.baseUrl, tampered);
    assert.equal(badSig.status, 403);
    assert.equal(badSig.json.error, "invalid_sns_signature");

    // Valid SubscriptionConfirmation auto-confirms via SubscribeURL (accepting text/plain).
    const okConfirm = await postSns(t.baseUrl, valid);
    assert.equal(okConfirm.status, 200);
    assert.equal(okConfirm.json.confirmed, true);
    assert.ok(t.snsFetch.fetched.includes(valid.SubscribeURL));

    // SignatureVersion 1 (RSA-SHA1) also verifies cleanly (AWS SNS default).
    const v1Confirm = signSns(
      {
        Type: "SubscriptionConfirmation",
        TopicArn: EAST_TOPIC,
        Message: "You have chosen to subscribe...",
        SubscribeURL: "https://sns.us-east-1.amazonaws.com/?Action=ConfirmSubscription&Token=east",
      },
      { version: "1" },
    );
    const okV1 = await postSns(t.baseUrl, v1Confirm);
    assert.equal(okV1.status, 200);
    assert.equal(okV1.json.confirmed, true);
  } finally {
    await t.close();
  }
});

test("Dual-topic Maya CloudWatch alarm deduplicates to 1 incident, escalates on tick, stops on ack, and auto-resolves on OK", async () => {
  const clock = { t: Date.parse("2026-12-03T08:00:00Z") };
  const t = await startPagerApp({ clock });
  try {
    // Register an operator phone with Critical Alerts enabled (and default flag off first → time-sensitive).
    const reg = await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production", label: "Komal iPhone", criticalAlerts: true },
    });
    assert.equal(reg.status, 200);

    const stateTime = "2026-12-03T08:00:00.000+0000";
    const msgJson = cwAlarmPayload("maya-run-start-refused", "ALARM", { stateChangeTime: stateTime });

    // Delivery 1: rocketizer-ops-alerts
    const d1 = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Subject: "ALARM: maya-run-start-refused", Message: msgJson }),
    );
    assert.equal(d1.status, 200);
    assert.equal(d1.json.outcome, "triggered");
    assert.equal(d1.json.queued, 1);

    // Delivery 2: backup topic maya-ops-alerts (different SNS MessageId, same AlarmName+StateChangeTime)
    const d2 = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: MAYA_TOPIC, Subject: "ALARM: maya-run-start-refused", Message: msgJson }),
    );
    assert.equal(d2.status, 200);
    assert.equal(d2.json.outcome, "duplicate");
    assert.equal(d2.json.queued, 0);

    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 1);
    const firstPush = t.apnsTransport.requests[0];
    assert.equal(firstPush.host, "api.push.apple.com");
    assert.equal(firstPush.body.aps["interruption-level"], "time-sensitive");
    assert.equal(firstPush.body.aps.sound, "pager_alarm.caf");
    assert.equal(firstPush.body.aps.category, "RELAY_PAGER_INCIDENT");
    assert.equal(firstPush.body.aps.badge, 1);
    assert.equal(firstPush.body.relay.type, "pager.incident");
    assert.equal(firstPush.body.relay.severity, "p1");

    // Advance 2 minutes -> re-page step 1 fires with a fresh collapse-id!
    clock.t += 2 * 60_000;
    assert.equal(t.app.pager.tick(), 1);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 2);
    assert.notEqual(
      t.apnsTransport.requests[0].headers["apns-collapse-id"],
      t.apnsTransport.requests[1].headers["apns-collapse-id"],
    );
    assert.match(t.apnsTransport.requests[1].body.aps.alert.subtitle, /Reminder #1/);

    // Ack stops re-paging!
    const incidentId = d1.json.incidentId;
    const ack = await api(t.baseUrl, "POST", `/v1/pager/incidents/${incidentId}/ack`, {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
    });
    assert.equal(ack.status, 200);
    assert.equal(ack.json.incident.status, "acknowledged");

    clock.t += 10 * 60_000;
    assert.equal(t.app.pager.tick(), 0);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 2);

    // CloudWatch OK auto-resolves and sends one passive clear notification with badge=0.
    const okMsg = cwAlarmPayload("maya-run-start-refused", "OK", {
      stateChangeTime: "2026-12-03T08:15:00.000+0000",
    });
    const r1 = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Subject: "OK: maya-run-start-refused", Message: okMsg }),
    );
    assert.equal(r1.status, 200);
    assert.equal(r1.json.outcome, "resolved");

    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 3);
    const clearPush = t.apnsTransport.requests[2];
    assert.equal(clearPush.body.aps["interruption-level"], "passive");
    assert.equal(clearPush.body.aps.sound, undefined);
    assert.equal(clearPush.body.aps.badge, 0);
    assert.equal(clearPush.body.relay.type, "pager.resolved");
  } finally {
    await t.close();
  }
});

test("Critical Alerts flag sends APNs critical interruption-level and critical sound object for opted-in devices", async () => {
  const t = await startPagerApp({ env: { RELAY_PAGER_CRITICAL_ALERTS: "1" } });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production", criticalAlerts: true },
    });
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_B, apnsEnvironment: "development", criticalAlerts: false },
    });

    const res = await api(t.baseUrl, "POST", "/v1/pager/test", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { severity: "p1" },
    });
    assert.equal(res.status, 201);
    await t.app.pager.drain();

    assert.equal(t.apnsTransport.requests.length, 2);
    const critPush = t.apnsTransport.requests.find((r) => r.path.endsWith(APNS_TOKEN_A));
    const tsPush = t.apnsTransport.requests.find((r) => r.path.endsWith(APNS_TOKEN_B));
    assert.equal(critPush.body.aps["interruption-level"], "critical");
    assert.deepEqual(critPush.body.aps.sound, { critical: 1, name: "pager_alarm.caf", volume: 1.0 });
    assert.equal(tsPush.body.aps["interruption-level"], "time-sensitive");
    assert.equal(tsPush.body.aps.sound, "pager_alarm.caf");
  } finally {
    await t.close();
  }
});

test("Normalizes all 4 live AWS SNS shapes: CloudWatch, EventBridge (quoted & raw), tool-health Lambda, and fallback", () => {
  const nowMs = Date.parse("2026-12-03T08:00:00Z");

  // 1. EventBridge Maya ECS crash (JSON-quoted template string, real live format)
  const eb = normalizeSnsNotification(
    {
      TopicArn: OPS_TOPIC,
      MessageId: "m-eb-1",
      Timestamp: "2026-12-03T08:00:00Z",
      Message: JSON.stringify(
        "Maya ECS task CRASHED - cluster rocketizer-assistant\n\nService   : service:maya-api\nReason    : Essential container exited\nConsole: https://ap-south-1.console.aws.amazon.com/ecs/v2/clusters/rocketizer-assistant/services?region=ap-south-1",
      ),
    },
    nowMs,
  );
  assert.equal(eb.source, "eventbridge");
  assert.equal(eb.service, "maya");
  assert.equal(eb.severity, "p1");
  assert.equal(eb.dedupKey, "eb:ap-south-1:maya-ecs-crash:service:maya-api");
  assert.match(eb.consoleUrl, /console\.aws\.amazon\.com/);

  // 2. maya-tool-health-check Lambda plaintext
  const th = normalizeSnsNotification(
    {
      TopicArn: OPS_TOPIC,
      MessageId: "m-th-1",
      Subject: "Maya tool failing: search_places",
      Timestamp: "2026-12-03T08:00:00Z",
      Message: "Tool calls failed at or above the alert line...",
    },
    nowMs,
  );
  assert.equal(th.source, "tool_health");
  assert.equal(th.service, "maya");
  assert.equal(th.severity, "p3");
  assert.equal(th.dedupKey, "lambda:ap-south-1:maya-tool-health:2026-12-03");

  // 3. us-east-1 Route 53 probe alarm
  const east = normalizeSnsNotification(
    {
      TopicArn: EAST_TOPIC,
      MessageId: "m-east-1",
      Timestamp: "2026-12-03T08:00:00Z",
      Message: cwAlarmPayload("maya-launch-api-readyz-probe", "ALARM", { region: "us-east-1" }),
    },
    nowMs,
  );
  assert.equal(east.region, "us-east-1");
  assert.equal(east.severity, "p1");
  assert.equal(east.service, "maya");

  // 4. Cost guardrail alarm
  const cost = normalizeSnsNotification(
    {
      TopicArn: COST_TOPIC,
      MessageId: "m-cost-1",
      Timestamp: "2026-12-03T08:00:00Z",
      Message: cwAlarmPayload("rocketizer-lambda-invocation-storm", "ALARM"),
    },
    nowMs,
  );
  assert.equal(cost.service, "cost");
  assert.equal(cost.severity, "p2");

  // 5. Unknown fallback never dropped
  const raw = normalizeSnsNotification(
    {
      TopicArn: OPS_TOPIC,
      MessageId: "m-raw-1",
      Subject: "Custom notice",
      Timestamp: "2026-12-03T08:00:00Z",
      Message: "Something unusual happened",
    },
    nowMs,
  );
  assert.equal(raw.source, "sns_raw");
  assert.equal(raw.severity, "p2");
  assert.equal(raw.title, "Custom notice");
});

test("Auth matrix: non-admin rejected (403), admin session allowed, signed-out allowlisted wake-token phone allowed", async () => {
  const t = await startPagerApp();
  try {
    // Unauthenticated -> 401
    const unauth = await api(t.baseUrl, "GET", "/v1/pager/status");
    assert.equal(unauth.status, 401);

    // Non-admin member -> 403
    const member = await signIn(t, { sub: "sub-member", email: MEMBER_EMAIL });
    const forbidden = await api(t.baseUrl, "GET", "/v1/pager/status", authed(member.sessionToken));
    assert.equal(forbidden.status, 403);

    // Admin account -> 200
    const admin = await signIn(t, { sub: "sub-admin", email: ADMIN_EMAIL });
    const adminRes = await api(t.baseUrl, "GET", "/v1/pager/status", authed(admin.sessionToken));
    assert.equal(adminRes.status, 200);
    assert.equal(adminRes.json.authorized, true);

    // Signed-out phone with allowlisted machine's wake token -> 200
    const node = makeNodeIdentity();
    t.app.db
      .prepare(
        `INSERT INTO node_power (node_id, pubkey, instance_id, region, wake_token_hash, created_at, updated_at)
         VALUES (?, ?, ?, 'ap-south-1', ?, ?, ?)`,
      )
      .run("node-komal", node.pubkeyPem, INSTANCE_ID, hashWakeToken(WAKE_TOKEN), Date.now(), Date.now());

    const wakeOk = await api(t.baseUrl, "GET", "/v1/pager/status", {
      headers: { authorization: `Bearer ${WAKE_TOKEN}`, "x-relay-node": "node-komal" },
    });
    assert.equal(wakeOk.status, 200);
    assert.equal(wakeOk.json.authorized, true);

    // Wrong wake token -> 401
    const wakeBad = await api(t.baseUrl, "GET", "/v1/pager/status", {
      headers: { authorization: `Bearer ${"x".repeat(64)}`, "x-relay-node": "node-komal" },
    });
    assert.equal(wakeBad.status, 401);
  } finally {
    await t.close();
  }
});

test("Silences suppress pushes and severity overrides can promote, demote, or ignore alarms", async () => {
  const clock = { t: Date.parse("2026-12-03T08:00:00Z") };
  const t = await startPagerApp({ clock });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    // Silence maya-db-* for 30 minutes
    const sil = await api(t.baseUrl, "POST", "/v1/pager/silences", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { matchPrefix: "maya-db-", durationMinutes: 30, reason: "planned resize" },
    });
    assert.equal(sil.status, 201);

    const silencedAlarm = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-db-cpu-high", "ALARM"),
      }),
    );
    assert.equal(silencedAlarm.status, 200);
    assert.equal(silencedAlarm.json.outcome, "silenced");
    assert.equal(silencedAlarm.json.queued, 0);

    // Ignore rule drops rocketizer-golive-* cleanly
    const rule = await api(t.baseUrl, "PUT", "/v1/pager/rules", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { alarmKey: "rocketizer-golive-", severity: "ignore" },
    });
    assert.equal(rule.status, 200);

    const ignored = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("rocketizer-golive-chat-errors", "ALARM"),
      }),
    );
    assert.equal(ignored.status, 200);
    assert.equal(ignored.json.outcome, "ignored_by_rule");

    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 0);
  } finally {
    await t.close();
  }
});

test("410 Unregistered removes dead pager token while 400 BadDeviceToken preserves it", async () => {
  const t = await startPagerApp();
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    // 400 BadDeviceToken must NOT drop the token.
    t.apnsTransport.respondWith({ status: 400, body: JSON.stringify({ reason: "BadDeviceToken" }) });
    await api(t.baseUrl, "POST", "/v1/pager/test", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { severity: "p3" },
    });
    await t.app.pager.drain();
    assert.equal(
      t.app.db.prepare("SELECT COUNT(*) AS c FROM pager_devices").get().c,
      1,
    );

    // 410 Unregistered MUST remove the token.
    t.apnsTransport.respondWith({ status: 410, body: JSON.stringify({ reason: "Unregistered" }) });
    await api(t.baseUrl, "POST", "/v1/pager/test", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { severity: "p3" },
    });
    await t.app.pager.drain();
    assert.equal(
      t.app.db.prepare("SELECT COUNT(*) AS c FROM pager_devices").get().c,
      0,
    );
  } finally {
    await t.close();
  }
});

test("Out-of-order SNS Standard CloudWatch ALARM arriving after newer OK is dropped as stale_out_of_order", async () => {
  const clock = { t: Date.parse("2026-12-03T08:16:00Z") };
  const t = await startPagerApp({ clock });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    // Newer OK arrives first (08:15)
    const okFirst = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-run-start-refused", "OK", {
          stateChangeTime: "2026-12-03T08:15:00.000+0000",
        }),
      }),
    );
    assert.equal(okFirst.status, 200);
    assert.equal(okFirst.json.outcome, "already_resolved");

    // Delayed older ALARM (08:00) arrives afterwards -> must NOT open a phantom incident!
    const staleAlarm = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-run-start-refused", "ALARM", {
          stateChangeTime: "2026-12-03T08:00:00.000+0000",
        }),
      }),
    );
    assert.equal(staleAlarm.status, 200);
    assert.equal(staleAlarm.json.outcome, "stale_out_of_order");
    assert.equal(staleAlarm.json.queued, 0);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 0);

    // Genuine newer ALARM (08:20) opens and pages normally.
    const freshAlarm = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-run-start-refused", "ALARM", {
          stateChangeTime: "2026-12-03T08:20:00.000+0000",
        }),
      }),
    );
    assert.equal(freshAlarm.status, 200);
    assert.equal(freshAlarm.json.outcome, "triggered");
    assert.equal(freshAlarm.json.queued, 1);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 1);
  } finally {
    await t.close();
  }
});

test("Forgotten acknowledged stateless crash re-opens and re-pages after 2h, while crash-loops cap timeline rows", async () => {
  const clock = { t: Date.parse("2026-12-03T08:00:00Z") };
  const t = await startPagerApp({ clock });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    const crashMsg = (n) =>
      JSON.stringify(
        `Maya ECS task CRASHED - cluster rocketizer-assistant\nService: service:maya-api\nReason: OOMKilled #${n}`,
      );

    // Initial crash opens P1 and pages
    const first = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Message: crashMsg(1) }),
    );
    assert.equal(first.status, 200);
    assert.equal(first.json.outcome, "triggered");
    const incidentId = first.json.incidentId;
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 1);

    // Crash-loop: 14 more crashes inside 10m group silently and cap retriggered event rows
    for (let i = 2; i <= 15; i += 1) {
      clock.t += 30_000;
      const g = await postSns(
        t.baseUrl,
        signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Message: crashMsg(i) }),
      );
      assert.equal(g.status, 200);
      assert.equal(g.json.outcome, "grouped");
      assert.equal(g.json.queued, 0);
    }
    const retriggerEvents = t.app.db
      .prepare("SELECT COUNT(*) AS c FROM pager_incident_events WHERE incident_id = ? AND kind = 'retriggered'")
      .get(incidentId).c;
    assert.equal(retriggerEvents, 9, "only occurrences 2..10 logged, 11..15 skipped until #25");

    // Operator acks at ~08:07
    const ack = await api(t.baseUrl, "POST", `/v1/pager/incidents/${incidentId}/ack`, {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
    });
    assert.equal(ack.status, 200);

    // 1h later: still within 2h ack window -> groups silently
    clock.t += 60 * 60_000;
    const withinAck = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Message: crashMsg(16) }),
    );
    assert.equal(withinAck.json.outcome, "grouped");
    assert.equal(withinAck.json.queued, 0);

    // Another 65m later (>2h since ack): forgotten ack re-opens and pages again!
    clock.t += 65 * 60_000;
    const reopened = await postSns(
      t.baseUrl,
      signSns({ Type: "Notification", TopicArn: OPS_TOPIC, Message: crashMsg(17) }),
    );
    assert.equal(reopened.status, 200);
    assert.equal(reopened.json.outcome, "reopened");
    assert.equal(reopened.json.incidentId, incidentId);
    assert.equal(reopened.json.queued, 1);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 2);

    // Fresh escalation schedule runs again 2m after re-open
    clock.t += 2 * 60_000;
    assert.equal(t.app.pager.tick(), 1);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 3);
  } finally {
    await t.close();
  }
});

test("SQLite write failure during SNS webhook sends emergency fallback APNs push and returns 500 for SNS retry", async () => {
  const t = await startPagerApp();
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    // Simulate read-only / full disk DB failure
    t.app.db.exec("PRAGMA query_only = ON;");
    const res = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-safety-alert", "ALARM"),
      }),
    );
    assert.equal(res.status, 500);
    assert.equal(res.json.error, "pager_db_unavailable");
    assert.equal(res.json.fallbackPushed, 1);

    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 1);
    const push = t.apnsTransport.requests[0];
    assert.match(push.body.aps.alert.title, /maya-safety-alert/);
    assert.match(push.body.aps.alert.title, /DB error/);
    assert.equal(push.body.relay.fallback, true);
  } finally {
    t.app.db.exec("PRAGMA query_only = OFF;");
    await t.close();
  }
});

test("Concurrent cold-start SNS webhooks coalesce PEM certificate fetch to a single network call", async () => {
  const fetched = [];
  const slowCertFetch = async (url) => {
    fetched.push(url);
    await new Promise((r) => setTimeout(r, 25));
    return { ok: true, status: 200, text: async () => SNS_CERT.certPem };
  };
  const t = await startPagerApp({ snsFetch: slowCertFetch });
  try {
    const payloads = Array.from({ length: 5 }, (_, i) =>
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload(`maya-cold-test-${i}`, "ALARM"),
      }),
    );
    const results = await Promise.all(payloads.map((env) => postSns(t.baseUrl, env)));
    for (const res of results) {
      assert.equal(res.status, 200);
    }
    assert.equal(fetched.filter((u) => u.endsWith(".pem")).length, 1);
  } finally {
    await t.close();
  }
});

test("Transient APNs 503 failure fast-retries the failed device and succeeds", async () => {
  let calls = 0;
  const requests = [];
  const flakyApns = async ({ host, path, headers, body }) => {
    calls += 1;
    requests.push({ host, path, headers, body: JSON.parse(body) });
    if (calls === 1) {
      return { status: 503, headers: {}, body: JSON.stringify({ reason: "ServiceUnavailable" }) };
    }
    return { status: 200, headers: {}, body: "" };
  };
  flakyApns.requests = requests;

  const t = await startPagerApp({
    apnsTransport: flakyApns,
    pagerOptions: { apnsRetryDelayMs: 5, apnsMaxRetries: 2 },
  });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    const res = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-tool-health-check-errors", "ALARM"),
      }),
    );
    assert.equal(res.status, 200);
    await t.app.pager.drain();
    assert.equal(calls, 2, "retried once after 503 and stopped on 200");
  } finally {
    await t.close();
  }
});

test("P2/P3 alert storm coalesces excess pushes into 1 summary while P1 always pages immediately", async () => {
  const clock = { t: Date.parse("2026-12-03T08:00:00Z") };
  const t = await startPagerApp({ clock });
  try {
    await api(t.baseUrl, "PUT", "/v1/pager/device", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
      body: { apnsToken: APNS_TOKEN_A, apnsEnvironment: "production" },
    });

    // Fire 15 distinct P2 alarms inside 15 seconds
    for (let i = 1; i <= 15; i += 1) {
      clock.t += 1_000;
      const r = await postSns(
        t.baseUrl,
        signSns({
          Type: "Notification",
          TopicArn: OPS_TOPIC,
          Message: cwAlarmPayload(`rocketizer-golive-storm-${i}`, "ALARM"),
        }),
      );
      assert.equal(r.status, 200);
      assert.equal(r.json.outcome, "triggered");
    }
    await t.app.pager.drain();
    // 10 normal P2 pushes + 1 storm summary = 11 total pushes (alarms 12..15 coalesced)
    assert.equal(t.apnsTransport.requests.length, 11);
    assert.match(t.apnsTransport.requests[10].body.aps.alert.title, /Alert Storm/);
    assert.equal(t.apnsTransport.requests[10].body.relay.storm, true);

    // Every incident was still persisted in SQLite
    const list = await api(t.baseUrl, "GET", "/v1/pager/incidents?status=open", {
      headers: { authorization: `Bearer ${TEST_ADMIN_TOKEN}` },
    });
    assert.equal(list.json.incidents.length, 15);

    // A P1 arriving in the middle of the storm MUST still page immediately!
    const p1 = await postSns(
      t.baseUrl,
      signSns({
        Type: "Notification",
        TopicArn: OPS_TOPIC,
        Message: cwAlarmPayload("maya-safety-alert", "ALARM"),
      }),
    );
    assert.equal(p1.status, 200);
    assert.equal(p1.json.queued, 1);
    await t.app.pager.drain();
    assert.equal(t.apnsTransport.requests.length, 12);
    assert.match(t.apnsTransport.requests[11].body.aps.alert.title, /\[P1\] maya-safety-alert/);
  } finally {
    await t.close();
  }
});
