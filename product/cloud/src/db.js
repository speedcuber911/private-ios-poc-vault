// Thin data-access layer over node:sqlite.
//
// The SQL below is deliberately portable: TEXT/INTEGER columns, no SQLite
// AUTOINCREMENT, ids generated in code (UUIDs), timestamps as INTEGER epoch
// milliseconds, binary blobs stored base64-encoded in TEXT. Swapping in
// Postgres later means re-pointing createDb at a pg client and translating
// `?` placeholders to `$n` — the registry API surface (registry.js) does not
// change.

import { DatabaseSync } from "node:sqlite";

const SCHEMA = `
CREATE TABLE IF NOT EXISTS accounts (
  id          TEXT PRIMARY KEY,
  apple_sub   TEXT UNIQUE,
  email       TEXT UNIQUE,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS devices (
  id           TEXT PRIMARY KEY,
  account_id   TEXT NOT NULL,
  apns_token   TEXT,
  platform     TEXT,
  name         TEXT,
  cert_serials TEXT NOT NULL DEFAULT '[]',
  created_at   INTEGER NOT NULL,
  updated_at   INTEGER NOT NULL
);

-- A node carries TWO distinct public keys that must never be interchanged:
--   pubkey     - ed25519 SPKI PEM. Verifies signatures on node-originated
--                requests/events (nodeauth.js) and the broker tunnel
--                handshake. Set by every node-creation path.
--   enc_pubkey - base64 of 32 raw X25519 bytes. The recipient key relayd's
--                seal.mjs (sealTo) encrypts handoff manifests/transcripts
--                to, so only the node's matching private key can open them.
--                Optional at registration (POST /v1/nodes), and null when
--                the caller offered none — such a node works for everything
--                except handoff, which has no recipient without it.
-- Using one where the other is expected is silent at write time and fails
-- much later — a signature check passing/failing for the wrong reason, or a
-- sealed handoff nobody can open — so name every local var and column that
-- holds either of these pubkey/encPubkey, never a bare "key".
CREATE TABLE IF NOT EXISTS nodes (
  id          TEXT PRIMARY KEY,
  account_id  TEXT NOT NULL,
  kind        TEXT NOT NULL,
  name        TEXT,
  pubkey      TEXT NOT NULL,
  enc_pubkey  TEXT,
  -- What this machine reports about its own relayd, on POST /v1/node/heartbeat.
  -- All three are nullable and stay null for every client that does not report
  -- them — the phone, and any relayd older than the release subscription — so
  -- "which machines are stale" is answerable without becoming a requirement.
  --   version         - the build actually running
  --   channel         - 'stable' or 'beta'; NULL means stable, which is what
  --                     makes a node that never reported one still get the
  --                     stable announcement rather than none
  --   pending_version - a staged update not yet applied, so a node stuck
  --                     mid-update is visible instead of silent
  version     TEXT,
  channel     TEXT,
  pending_version TEXT,
  last_seen   INTEGER,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS entitlements (
  account_id  TEXT NOT NULL,
  feature     TEXT NOT NULL,
  value       TEXT NOT NULL,
  PRIMARY KEY (account_id, feature)
);

-- Latest verified App Store state for Relay Hosted. Apple-signed transaction
-- ids are retained for entitlement reconciliation, not for analytics.
CREATE TABLE IF NOT EXISTS apple_subscriptions (
  account_id              TEXT PRIMARY KEY,
  product_id              TEXT NOT NULL,
  original_transaction_id TEXT NOT NULL UNIQUE,
  transaction_id          TEXT NOT NULL,
  app_account_token       TEXT NOT NULL UNIQUE,
  environment             TEXT NOT NULL,
  status                  TEXT NOT NULL,
  expires_at              INTEGER NOT NULL,
  signed_at               INTEGER NOT NULL,
  updated_at              INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_apple_subscriptions_expiry
  ON apple_subscriptions (status, expires_at);

CREATE TABLE IF NOT EXISTS waitlist (
  email       TEXT PRIMARY KEY,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS refresh_tokens (
  id          TEXT PRIMARY KEY,
  account_id  TEXT NOT NULL,
  token_hash  TEXT NOT NULL UNIQUE,
  cli_link_id TEXT,
  expires_at  INTEGER NOT NULL,
  revoked_at  INTEGER,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS magic_links (
  id          TEXT PRIMARY KEY,
  email       TEXT NOT NULL,
  token_hash  TEXT NOT NULL UNIQUE,
  expires_at  INTEGER NOT NULL,
  used_at     INTEGER,
  created_at  INTEGER NOT NULL
);

-- Pairing rendezvous (protocol v2). The cloud stores only sha256(authToken),
-- which is itself a one-way function of a secret the cloud never receives, and
-- the two opaque blobs with the MAC tags their SENDERS computed. Tags are
-- stored verbatim and never validated here — validating them would require
-- macKey, which the cloud cannot derive. Each slot is written at most once
-- (put-once, enforced by the WHERE ... IS NULL guards in registry.js) and the
-- blobs are deleted as soon as both have been read.
CREATE TABLE IF NOT EXISTS pairing_sessions (
  id              TEXT PRIMARY KEY,
  account_id      TEXT NOT NULL,
  kind            TEXT NOT NULL DEFAULT 'pair',
  auth_token_hash TEXT NOT NULL,
  node_blob       TEXT,
  node_tag        TEXT,
  node_read_at    INTEGER,
  device_blob     TEXT,
  device_tag      TEXT,
  device_read_at  INTEGER,
  closed_at       INTEGER,
  expires_at      INTEGER NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS node_events (
  id          TEXT PRIMARY KEY,
  node_id     TEXT NOT NULL,
  account_id  TEXT NOT NULL,
  job_id      TEXT,
  type        TEXT NOT NULL,
  ts          INTEGER NOT NULL,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS device_codes (
  id TEXT PRIMARY KEY,
  device_code_hash TEXT NOT NULL,
  user_code TEXT NOT NULL,
  account_id TEXT,
  cli_link_id TEXT,
  approved_at INTEGER,
  consumed_at INTEGER,
  expires_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  -- Trusted client IP (nginx's X-Real-IP, set to $remote_addr; the app binds
  -- 127.0.0.1, so nginx is the only possible peer and the header cannot be
  -- spoofed by the caller) at POST /v1/auth/device/start. NULL when the
  -- signal isn't available (direct-to-app callers, e.g. tests). Backs the
  -- per-IP live-code ceiling — see countLiveDeviceCodesForIp in registry.js
  -- and config.deviceCodeMaxLivePerIp. The global ceiling alone let one
  -- attacker holding DEVICE_CODE_MAX_LIVE codes deny every other login.
  client_ip TEXT,
  -- Advisory machine identity the CLI self-reports on /device/start. Shown
  -- on the phone confirm sheet before approve; never authenticated — the
  -- confirm copy carries the weight. Nullable so older rows and starts that
  -- omit the fields still work.
  machine_name TEXT,
  platform TEXT,
  client TEXT NOT NULL DEFAULT 'cli'
);
CREATE INDEX IF NOT EXISTS idx_device_codes_expires ON device_codes (expires_at);
CREATE UNIQUE INDEX IF NOT EXISTS idx_device_codes_user_code ON device_codes (user_code);
-- Backs countLiveDeviceCodesForIp, read on every unauthenticated
-- POST /v1/auth/device/start, for the same reason idx_device_codes_hash
-- exists: an unauthenticated write must not amplify into an unauthenticated
-- blocking table scan.
CREATE INDEX IF NOT EXISTS idx_device_codes_client_ip ON device_codes (client_ip, expires_at);
-- device_code_hash is read on EVERY /v1/auth/device/token poll. Unindexed it
-- is a full table scan, and node:sqlite's DatabaseSync is synchronous, so the
-- scan blocks the whole event loop: ~11.6 ms per poll at 500k rows. The row
-- count is attacker-influenced (POST /v1/auth/device/start is unauthenticated),
-- which made an unauthenticated write amplify into an unauthenticated blocking
-- read. Not UNIQUE: the value is sha256 of 256 bits of entropy, so uniqueness
-- is guaranteed by construction, and a UNIQUE index would turn any legacy
-- duplicate into a failure to open the database at boot.
CREATE INDEX IF NOT EXISTS idx_device_codes_hash ON device_codes (device_code_hash);

-- A Relay account may authorize exactly one handoff computer at a time.
-- The row is created when the phone approves a device code and becomes
-- connected only when that computer redeems the code. CLI session/refresh
-- credentials carry this row's id, so deleting it immediately invalidates
-- that computer without signing the phone out of its Better Auth session.
CREATE TABLE IF NOT EXISTS cli_computer_links (
  id           TEXT PRIMARY KEY,
  account_id   TEXT NOT NULL UNIQUE,
  machine_name TEXT,
  platform     TEXT,
  connected_at INTEGER,
  created_at   INTEGER NOT NULL,
  updated_at   INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_cli_computer_links_account
  ON cli_computer_links (account_id);

-- Browser cookie sessions the phone can list and revoke. better_auth_session_id
-- is null until mint completes; UNIQUE still allows multiple nulls. Cap is
-- enforced in registry.reserveBrowserSession, not here.
CREATE TABLE IF NOT EXISTS browser_sessions (
  id                      TEXT PRIMARY KEY,
  account_id              TEXT NOT NULL,
  better_auth_session_id  TEXT UNIQUE,
  display_name            TEXT,
  platform                TEXT,
  created_at              INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_browser_sessions_account
  ON browser_sessions (account_id);

-- A row is a durable owner-triggered revocation of the node data path. It is
-- deliberately separate from cli_computer_links: an account that explicitly
-- disconnects a computer must stay revoked across app reinstalls and service
-- restarts until a replacement computer is approved.
CREATE TABLE IF NOT EXISTS cli_computer_access_revocations (
  account_id  TEXT PRIMARY KEY,
  revoked_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS repos (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  full_name TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_repos_account_name ON repos (account_id, full_name);

CREATE TABLE IF NOT EXISTS handoffs (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  node_id TEXT NOT NULL,
  repo TEXT NOT NULL,
  branch TEXT NOT NULL,
  state TEXT NOT NULL,
  reason TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  delivered_at INTEGER,
  -- A poll response reaching res.end()'s write() is not proof it reached the
  -- node — a partitioned peer observes no FIN and the socket looks alive for
  -- the whole poll (Task 8 review, Finding 1 / IMPORTANT 1). GET
  -- /v1/node/handoffs therefore LEASES a pending row (state='leased') rather
  -- than delivering it; lease_token is the single-use capability
  -- POST /v1/node/handoffs/ack must present to confirm it, and
  -- lease_expires_at is when an unconfirmed lease becomes claimable again.
  -- Both are NULL outside the 'leased' state. See registry.js's
  -- leaseHandoffs/confirmHandoffDelivery/reclaimExpiredLeases.
  lease_token TEXT,
  lease_expires_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_handoffs_node_state ON handoffs (node_id, state);
CREATE INDEX IF NOT EXISTS idx_handoffs_account_repo ON handoffs (account_id, repo, created_at);

-- Credential-sync notices: how a node learns that "relay sync-auth" left a
-- sealed bundle in a rendezvous slot for it. Nothing lets a node discover a
-- pending pairing session on its own (there is no route that lists them, and
-- there must not be one), so the CLI announces one here and the node picks it
-- up over the node-authenticated handoff long-poll it already holds open.
--
-- pairing_secret is the rendezvous secret, NOT the derived auth token: the
-- node needs authTokenFor(secret) to authorize the slot GET *and*
-- macKeyFor(secret) to verify the x-pairing-tag its sender computed, and the
-- auth token is a one-way function of the secret so it cannot yield the MAC
-- key. This row therefore grants slot access, and nothing else: the bundle in
-- that slot is sealed to the node's X25519 key, so this table's contents can
-- never open a credential. Rows are short-lived (they die with their
-- rendezvous, plus a grace window) and are dropped with their node/account.
--
-- state/lease_token/lease_expires_at are the SAME delivery lease the handoffs
-- table documents: a poll leases, POST /v1/node/handoffs/ack is the only path
-- to 'delivered', and an unconfirmed lease expires so the row is claimable
-- again. See registry.js's leaseSyncNotices/confirmSyncNoticeDelivery.
CREATE TABLE IF NOT EXISTS sync_notices (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  node_id TEXT NOT NULL,
  pairing_id TEXT NOT NULL,
  pairing_secret TEXT NOT NULL,
  state TEXT NOT NULL,
  lease_token TEXT,
  lease_expires_at INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  delivered_at INTEGER,
  expires_at INTEGER NOT NULL
);
-- One rendezvous is one notice, however many times the CLI announces it.
CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_notices_pairing ON sync_notices (pairing_id);
CREATE INDEX IF NOT EXISTS idx_sync_notices_node_state ON sync_notices (node_id, state);
CREATE INDEX IF NOT EXISTS idx_sync_notices_expires ON sync_notices (expires_at);

CREATE INDEX IF NOT EXISTS idx_devices_account ON devices (account_id);
CREATE INDEX IF NOT EXISTS idx_nodes_account ON nodes (account_id);
CREATE INDEX IF NOT EXISTS idx_node_events_created ON node_events (created_at);
CREATE INDEX IF NOT EXISTS idx_pairing_expires ON pairing_sessions (expires_at);
CREATE INDEX IF NOT EXISTS idx_pairing_account ON pairing_sessions (account_id);

-- Machine power plane. Independent of accounts: a paired phone wakes a
-- stopped EC2 with a bearer the node minted, and the control plane only
-- learns node id, instance id, and sha256(wake token). First registration
-- is TOFU on the node's ed25519 identity; instance_id is unique so a second
-- node cannot bind an already-claimed box.
CREATE TABLE IF NOT EXISTS node_power (
  node_id         TEXT PRIMARY KEY,
  pubkey          TEXT NOT NULL,
  instance_id     TEXT NOT NULL UNIQUE,
  region          TEXT NOT NULL,
  wake_token_hash TEXT NOT NULL,
  created_at      INTEGER NOT NULL,
  updated_at      INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_node_power_wake_hash ON node_power (wake_token_hash);

-- The relayd release currently published per channel. One row per channel,
-- replaced on publish: this is current state, not a history log, because a
-- node reconciles against "what is announced now" and nothing ever reads a
-- superseded announcement.
--
-- sig is a detached Ed25519 signature over the 32 raw bytes of sha256, made
-- by a key that is deliberately NOT on this host (ops/release-relayd signs on
-- the operator's laptop). So a compromised control plane can withhold an
-- update, announce an old one, or point at a mirror; it cannot author code a
-- node will execute, because it cannot produce a signature the public key
-- baked into /opt/relayd will accept. Signing the digest rather than the URL
-- is what lets the artifact be re-hosted or moved behind a CDN without
-- re-signing. See
-- docs/superpowers/specs/2026-09-21-relayd-release-subscription.md.
CREATE TABLE IF NOT EXISTS relayd_releases (
  channel      TEXT PRIMARY KEY,
  version      TEXT NOT NULL,
  url          TEXT NOT NULL,
  sha256       TEXT NOT NULL,
  sig          TEXT NOT NULL,
  sig_alg      TEXT NOT NULL,
  min_version  TEXT NOT NULL,
  notes        TEXT,
  published_at INTEGER NOT NULL
);

-- One durable resize operation per registered node. The cloud resumes these
-- after a restart so the phone need not stay open during an EC2 stop/start.
CREATE TABLE IF NOT EXISTS node_resize (
  node_id       TEXT PRIMARY KEY REFERENCES node_power(node_id) ON DELETE CASCADE,
  target_type   TEXT NOT NULL,
  original_type TEXT NOT NULL,
  stage         TEXT NOT NULL,
  was_running   INTEGER NOT NULL,
  error         TEXT,
  started_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL
);

-- Phones that asked to hear about one machine's power, authorised by the
-- pairing wake token. A re-pair that rotates the token deletes them, so only
-- phones holding the current token are told anything. See
-- docs/superpowers/specs/2026-10-05-machine-power-notifications.md.
CREATE TABLE IF NOT EXISTS node_power_devices (
  node_id          TEXT NOT NULL REFERENCES node_power(node_id) ON DELETE CASCADE,
  apns_token       TEXT NOT NULL,
  apns_environment TEXT,
  created_at       INTEGER NOT NULL,
  updated_at       INTEGER NOT NULL,
  PRIMARY KEY (node_id, apns_token)
);

-- What the power watcher last saw per machine, so a cloud restart neither
-- re-announces a change nor forgets one is pending.
--   stop_requested_at    - a stop came through Relay; its stop stays silent
--   awaiting_ready_since - the machine is booting; the next relayd
--                          registration announces readiness
--   ready_fallback_sent_at - a fallback was sent; late readiness may replace it
CREATE TABLE IF NOT EXISTS node_power_watch (
  node_id              TEXT PRIMARY KEY REFERENCES node_power(node_id) ON DELETE CASCADE,
  state                TEXT NOT NULL,
  name                 TEXT,
  observed_at          INTEGER NOT NULL,
  stop_requested_at    INTEGER,
  awaiting_ready_since INTEGER,
  ready_fallback_sent_at INTEGER
);

-- On-call pager: direct AWS SNS HTTPS webhook deliveries, stateful incidents,
-- timeline events, registered pager push devices, silences, and severity overrides.
CREATE TABLE IF NOT EXISTS pager_sns_deliveries (
  sns_message_id     TEXT PRIMARY KEY,
  topic_arn          TEXT NOT NULL,
  event_fingerprint  TEXT NOT NULL,
  received_at        INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pager_sns_deliveries_fp
  ON pager_sns_deliveries (event_fingerprint);
CREATE INDEX IF NOT EXISTS idx_pager_sns_deliveries_received
  ON pager_sns_deliveries (received_at);

CREATE TABLE IF NOT EXISTS pager_incidents (
  id                TEXT PRIMARY KEY,
  dedup_key         TEXT NOT NULL,
  service           TEXT NOT NULL,
  source            TEXT NOT NULL,
  severity          TEXT NOT NULL,
  status            TEXT NOT NULL,
  title             TEXT NOT NULL,
  summary           TEXT NOT NULL,
  region            TEXT NOT NULL,
  alarm_name        TEXT,
  console_url       TEXT,
  runbook_path      TEXT,
  occurrence_count  INTEGER NOT NULL DEFAULT 1,
  last_fingerprint  TEXT NOT NULL,
  triggered_at      INTEGER NOT NULL,
  last_event_at     INTEGER NOT NULL,
  acked_at          INTEGER,
  acked_by          TEXT,
  snoozed_until     INTEGER,
  resolved_at       INTEGER,
  resolved_by       TEXT,
  escalation_step   INTEGER NOT NULL DEFAULT 0,
  next_page_at      INTEGER
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_pager_incidents_open_dedup
  ON pager_incidents (dedup_key) WHERE status IN ('triggered', 'acknowledged');
CREATE INDEX IF NOT EXISTS idx_pager_incidents_due
  ON pager_incidents (status, next_page_at);
CREATE INDEX IF NOT EXISTS idx_pager_incidents_triggered
  ON pager_incidents (triggered_at);

CREATE TABLE IF NOT EXISTS pager_incident_events (
  id           TEXT PRIMARY KEY,
  incident_id  TEXT NOT NULL REFERENCES pager_incidents(id) ON DELETE CASCADE,
  kind         TEXT NOT NULL,
  actor        TEXT,
  detail       TEXT,
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pager_incident_events_inc
  ON pager_incident_events (incident_id, created_at);

CREATE TABLE IF NOT EXISTS pager_devices (
  apns_token       TEXT PRIMARY KEY,
  apns_environment TEXT,
  label            TEXT,
  critical_alerts  INTEGER NOT NULL DEFAULT 0,
  owner_key        TEXT NOT NULL,
  created_at       INTEGER NOT NULL,
  updated_at       INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS pager_silences (
  id           TEXT PRIMARY KEY,
  match_prefix TEXT NOT NULL,
  reason       TEXT,
  starts_at    INTEGER NOT NULL,
  ends_at      INTEGER NOT NULL,
  created_by   TEXT NOT NULL,
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pager_silences_ends
  ON pager_silences (ends_at);

CREATE TABLE IF NOT EXISTS pager_severity_overrides (
  alarm_key   TEXT PRIMARY KEY,
  severity    TEXT NOT NULL,
  updated_at  INTEGER NOT NULL,
  updated_by  TEXT NOT NULL
);

-- Tracks latest CloudWatch StateChangeTime seen per dedup_key so out-of-order
-- SNS Standard deliveries (e.g. a delayed ALARM arriving after its OK) cannot
-- open a phantom incident.
CREATE TABLE IF NOT EXISTS pager_alarm_watermarks (
  dedup_key      TEXT PRIMARY KEY,
  last_state_at  INTEGER NOT NULL,
  last_action    TEXT NOT NULL
);
`;

export function createDb(path = ":memory:") {
  const db = new DatabaseSync(path);
  db.exec("PRAGMA journal_mode = WAL;");
  // Wait up to 5s on concurrent writers (e.g. backup-sqlite.sh checkpoints)
  // instead of immediately failing SNS webhooks with SQLITE_BUSY.
  db.exec("PRAGMA busy_timeout = 5000;");
  db.exec("PRAGMA foreign_keys = ON;");
  migratePairingSessions(db);
  db.exec(SCHEMA);
  migrateCliComputerLinks(db);
  migratePowerWatch(db);
  return db;
}

// Protocol v1 stored a `secret_hash` of a secret the CLOUD generated. v2 never
// receives a secret at all, so the column is gone and the table shape changed
// incompatibly. Pairing sessions are ephemeral (15-minute TTL) and carry no
// user data, so the correct migration is to drop the v1 table outright — any
// in-flight v1 pairing simply has to be restarted.
function migratePairingSessions(db) {
  let columns;
  try {
    columns = db.prepare("PRAGMA table_info(pairing_sessions)").all();
  } catch {
    return;
  }
  if (columns.length === 0) return; // fresh database
  if (!columns.some((column) => column.name === "auth_token_hash")) {
    db.exec("DROP TABLE pairing_sessions;");
    return;
  }
  if (!columns.some((column) => column.name === "kind")) {
    db.exec("DROP TABLE pairing_sessions");
  }
}

// CREATE TABLE IF NOT EXISTS does not add columns to an existing SQLite
// table. These nullable link ids are backwards-compatible with credentials
// and in-flight device codes issued before single-computer linking existed.
function migrateCliComputerLinks(db) {
  const addColumnIfMissing = (table, column, declaration) => {
    const columns = db.prepare(`PRAGMA table_info(${table})`).all();
    if (!columns.some((entry) => entry.name === column)) {
      db.exec(`ALTER TABLE ${table} ADD COLUMN ${declaration}`);
    }
  };
  addColumnIfMissing("refresh_tokens", "cli_link_id", "cli_link_id TEXT");
  addColumnIfMissing("device_codes", "cli_link_id", "cli_link_id TEXT");
  addColumnIfMissing("device_codes", "client", "client TEXT NOT NULL DEFAULT 'cli'");
}

function migratePowerWatch(db) {
  const columns = db.prepare("PRAGMA table_info(node_power_watch)").all();
  if (!columns.some((column) => column.name === "ready_fallback_sent_at")) {
    db.exec("ALTER TABLE node_power_watch ADD COLUMN ready_fallback_sent_at INTEGER");
  }
}
