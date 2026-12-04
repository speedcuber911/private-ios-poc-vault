# Relay Node API v1 — Contract Freeze (W0)

## Native runtime controls (implemented)

Relay uses the installed, signed-in provider CLIs on the linked computer. Provider
credentials never leave that computer. What a tool was given and what it returned
leave it only as steps in the job timeline (§2.11), over the same authenticated
routes as the job's logs.

- `GET /v1/codex/skills?provider=<codex|claude|antigravity|kimi>&workspaceId=<id>` returns sanitized
  metadata for real global and workspace skills/commands discovered on that runner.
- Codex jobs accept `approvalPolicy` (`on-request`, `untrusted`, or `never`). Claude
  jobs accept `permissionMode` (`manual`, legacy alias `default`, `acceptEdits`, `plan`,
  `dontAsk`, `auto`, or `bypassPermissions`). Current runners normalize `default` to
  `manual`.
- Bypass permissions: Claude's is `permissionMode: "bypassPermissions"`, passed to the
  CLI as `--permission-mode bypassPermissions`. Codex's is `approvalPolicy: "never"`
  with `sandbox: "danger-full-access"`, which is exactly what
  `--dangerously-bypass-approvals-and-sandbox` sets.
- Codex and Claude jobs accept catalog-advertised `model` and `reasoningEffort` values.
  Relay rejects provider/model/control mismatches instead of silently dropping fields;
  Claude effort is passed as `--effort` only when the installed CLI advertises it,
  and the levels on Claude Code rows are the ones that CLI's `--help` lists.
- Started jobs expose a sanitized `execution` receipt containing the provider, transport,
  binary/version, normalized model, effort, permission/approval policy, sandbox, and skill ids.
- `GET /v1/codex/approvals?status=pending&jobId=<id>` lists blocked runtime requests.
  `POST /v1/codex/approvals/:id/decision` accepts `accept`, `acceptForSession`,
  `decline`, or `cancel`.
  Claude's `AskUserQuestion` parks as `kind: "question"` with a `questions` list
  (`question`, `header`, `kind` choice|text|number, `multiSelect`, `options[]`
  of `label`/`description`). Accepting one requires `answers`, an object keyed by
  question text whose values are a label, the user's own text, or a list of
  labels for a multi-select; they reach Claude as the tool's `answers`. Deny
  tells Claude the user dismissed the questions.
- `POST /v1/codex/terminals` starts a sandboxed PTY in a registered workspace. The
  returned id supports `/stream`, `/input`, `/resize`, and `/close` subroutes.
- `POST /v1/codex/previews` turns an HTTP localhost URL returned by a specific job
  into a 30-minute preview URL. The node proxies only that loopback origin on an
  unprivileged port; preview subresources use an opaque scoped capability and run
  in a sandboxed iframe without same-origin access to the Relay API.

- Jobs record a **timeline**: the ordered prose and steps (commands, file reads and
  edits, searches, sub-agents, thinking) of one run. A job that has one reports
  `timelineEvents`; `GET /v1/codex/jobs/:id/stream?timeline=<n>` interleaves the events
  live, `GET /v1/codex/jobs/:id/timeline?since=<n>` pages them, and thread detail carries
  the same steps as history (`steps`, `trailingSteps`). See §2.11.

Approval responses omit provider request ids and raw tool payloads. Terminal sessions
are restricted to the selected workspace, have no network access, and do not source the
runner's login profile.

> Status: contract freeze, derived verbatim from
> `relay-server/codex-api-deploy/server.mjs` (7,296 lines) and validated
> against `relay-server/codex-api-deploy/server.test.mjs` (63 tests).
> All line numbers cite `server.mjs` unless noted. Domains and hosts are
> genericized (`<domain>`, `<node-id>`); no live endpoints appear here.
>
> Part 1 documents the EXISTING surface exactly as implemented. Part 2
> ("v1 ADDITIONS") specifies new endpoints/semantics that are designed but
> **not yet implemented**. Part 3 lists ambiguities found during the freeze.

---

## Part 1 — Existing contract

### 1.1 Transport, encoding, general conventions

- HTTP/1.1 JSON API plus Server-Sent Events (SSE) for chat and job streams.
- Transport depends on the listen mode. **Direct** mode terminates TLS in the
  daemon with a server certificate signed by the node's own CA, covering the
  names and IPs in `RELAYD_PUBLIC_HOST` (`RELAYD_DIRECT_TLS=0` reverts to plain
  HTTP behind your own proxy). **Tunneled** mode dials the broker, which routes
  on SNI and passes TLS through. Either way the daemon owns the certificate.
- All JSON responses are sent with `content-type: application/json`,
  `cache-control: no-store`, and explicit `content-length` (`sendJson`,
  1263–1271). HTML responses (`sendHtml`, 1273–1280) and raw bytes
  (`sendBytes`, 1282–1289) also carry `no-store`.
- SSE responses are opened with `content-type: text/event-stream`,
  `cache-control: no-cache, no-transform`, `connection: keep-alive`,
  `x-accel-buffering: no` (`initSse`, 1295–1302). Every event is exactly
  `event: <name>\n` + `data: <one-line JSON>\n\n` (`sendSse`, 1304–1307).
  No `id:` lines are emitted today (see Part 2 §2.1).
- Request JSON bodies are read whole and capped at `CODEX_MAX_BODY_BYTES`
  (default 30 MiB) — over-limit rejects 413 `request body too large`, invalid
  JSON rejects 400 `invalid JSON body` (`readBody`, 1309–1340). An empty body
  parses as `{}`.
- All text emitted in API payloads is scrubbed of ANSI escapes and C0
  control characters (`cleanApiText`/`stripAnsi`, 5106–5113).
- Trailing behavior: unmatched routes and **method mismatches** both return
  404 `not found` (1577). There is no 405 anywhere in the contract.
- Route params: job/thread/session ids must match `/^[a-f0-9-]{36}$/`
  (`isSafeJobId`, 1598–1600); artifact ids must match
  `/^artifact-[0-9]{3}$/` (`isSafeArtifactId`, 1602–1604). Non-matching ids
  return 404 before any lookup.

### 1.2 Auth model (device bearer token or mTLS, with local re-check)

`authorize`, applied to every route except `GET /healthz`. It tries four
things, in this order, and stops at the first that applies:

1. **Browser grant.** A bearer that is JWT-shaped, when a grant public key is
   configured, is verified as a short-lived read-only activity grant signed by
   the control plane (§ `product/cloud/README.md`, "Browser activity grants").
2. **Paired device.** A bearer whose SHA-256 matches a row in
   `device-tokens.mjs` authorizes as that device. This is what a
   QR-paired phone uses.
3. **Legacy single hash.** If `RELAYD_DEVICE_TOKEN_HASH_FILE` is set, the
   bearer is compared against that one hash. Kept so an existing install does
   not break.
4. **mTLS.** Otherwise the client-certificate path below.

The two modes coexist deliberately: adding QR pairing must not invalidate a
working certificate-based install.

**mTLS path.** The node either terminates TLS itself and reads the peer
certificate directly, or sits behind a TLS-terminating gateway that REQUIRES a
client certificate and forwards two headers:

- `X-SSL-Client-Verify` — must be exactly `SUCCESS`
- `X-SSL-Client-S-DN` — the client-cert subject DN

Forwarded `x-ssl-client-*` headers from the network are stripped and
re-derived from the actual TLS peer before anything reads them. The server
**re-checks** the subject against the allowlist
(`RELAYD_ALLOWED_CERT_SUBJECTS`, falling back to
`CODEX_ALLOWED_CERT_SUBJECTS` — see the format below).

- Missing/failed verify → **401** `client certificate is required`
- Verified but unlisted subject → **403**
  `client certificate subject is not allowed`

`CODEX_REQUIRE_MTLS=false` (default `true`) disables the check entirely; the
subject header, if present, is still propagated. The authorized subject is
threaded through as `certSubject` into job records, chat threads, audit log
lines, and echoed in job responses.

There is **no control-plane authorization gate.** A node the user owns does
not ask a control plane for permission to serve its owner, so the former
account-access lease check (`computeraccess.mjs`) is gone along with the
managed-node concept it enforced.

`POST /v1/pair` is **never routable on this listener** — it is refused with a
404 before `authorize` runs, so the data port does not even reveal that it
exists. Pairing has its own listener (§2.3).

#### Allowlist format (multi-RDN safe)

An RFC 2253 DN **contains commas** — `CN=device,OU=Devices,O=Relay` — so the
historical comma-split could only ever express *single-RDN* subjects. Any
realistic device DN was shredded into fragments and 403'd forever, in both
direct mode (the gateway forwards the full DN) and tunneled mode (the node
derives the same form from the peer certificate). Three input forms are now
accepted, disambiguated by the first character and by the presence of a
newline — neither can appear unescaped inside a DN:

| Form | Example | Multi-RDN? |
|---|---|---|
| **JSON array** (preferred) | `["CN=device,OU=Devices,O=Relay","CN=laptop,O=Relay"]` | yes |
| newline-separated | one complete DN per line | yes |
| legacy comma-separated | `CN=allowed,CN=other` | **no**, by construction |

The JSON form is the only one that survives a single-line systemd
`EnvironmentFile`, so it is the recommended one. The legacy comma form keeps
working unchanged for the single-RDN values already deployed; it cannot be
made to express a comma-bearing DN unambiguously, and no attempt is made to.
A value starting with `[` that is not valid JSON is a **startup error**, never
a silent fallback.

`RELAYD_ALLOWED_CERT_SUBJECTS` takes precedence when non-empty;
`CODEX_ALLOWED_CERT_SUBJECTS` remains supported so existing installs need no
change.

#### Auto-allowlisting a freshly paired device

`RELAYD_PAIRING_AUTOALLOW` (default **`true`**) adds the subject of the
certificate the node itself just minted during a **successfully authenticated**
pairing (§2.3) to the allowlist. Without it, a freshly paired phone receives a
valid certificate and is then 403'd forever until an operator edits the env
file and restarts — an onboarding dead end.

It is deliberately not silent:

- it is a named knob, and `relayd doctor` reports its state;
- it only ever admits a subject from a certificate **this node issued in this
  exchange** — it never widens to anything else, and never on tag-verification
  failure (no certificate exists to allowlist in that case);
- every addition is appended to `<dataDir>/allowed-cert-subjects.json`
  (mode 0600) as `{subject, reason:"paired", deviceId, addedAt}`, which is
  read back at startup and is reviewable/editable;
- every addition emits the audit event `cert_subject_allowlisted`.

Set `RELAYD_PAIRING_AUTOALLOW=false` for a frozen, operator-managed allowlist.
Revocation (§2.4) is unaffected: a revoked serial is rejected at the TLS layer
regardless of the subject allowlist.

### 1.3 Configuration knobs that shape the contract

All from env, parsed at 9–124. Contract-relevant defaults:

| Env var | Default | Effect |
|---|---|---|
| `CODEX_REQUIRE_MTLS` | `true` | forwarded-subject auth on/off |
| `RELAYD_ALLOWED_CERT_SUBJECTS` | (empty) | allowed client-cert DNs; JSON array / newline / legacy comma (§1.2) |
| `CODEX_ALLOWED_CERT_SUBJECTS` | (empty) | same, legacy name; used when the above is empty |
| `RELAYD_PAIRING_AUTOALLOW` | `true` | allowlist the subject of a freshly paired device (§1.2) |
| `RELAYD_PAIRING_ENABLED` | `true` | daemon serves the pairing listener (§2.3) |
| `RELAYD_PAIRING_HOST` | `127.0.0.1` | pairing listener bind address; deliberately NOT inherited from `CODEX_API_HOST` |
| `RELAYD_PAIRING_PORT` | `0` (kernel-chosen, persisted for `relayd pair` to read back) | pairing listener port; must differ from the data port |
| `RELAYD_PAIRING_ADVERTISE` | unset | public base URL `relayd pair` prints for the phone |
| `RELAYD_PUBLIC_HOST` | unset | hostname or IP the phone reaches this node on; goes into the server certificate's SANs, IP SANs included |
| `RELAYD_DIRECT_TLS` | `1` | in direct listen mode, terminate TLS here with a certificate signed by this node's own CA. Set `0` to serve plain HTTP behind your own proxy |
| `RELAYD_PAIR_LINK_BASE` | `https://get.openrelay.sh/pair` | origin of the universal link the QR encodes |
| `RELAYD_PAIR_API_ADVERTISE` | unset | overrides the `a=` data URL advertised in the QR, when the address the node sees is not the address the phone reaches |
| `RELAYD_GRANT_PUBLIC_KEY` | unset | Ed25519 public key (raw 32 bytes, base64url) for browser activity grants. Unset disables that path entirely — it used to arrive in the provisioner's `enroll.json`, which no longer exists |
| `RELAYD_TLS_CERT_FILE` / `RELAYD_TLS_KEY_FILE` | unset | an operator-supplied server certificate, used in preference to the node-signed one on both listeners |
| `CODEX_MAX_BODY_BYTES` | 30 MiB | JSON body cap (413) |
| `CODEX_MAX_CONCURRENT` | 1 | job slots; excess jobs queue FIFO |
| `CODEX_MAX_JOB_STREAMS` | 8 | concurrent job SSE cap (503) |
| `CODEX_JOB_STREAM_HEARTBEAT_MS` | 15000 | SSE heartbeat comment interval |
| `CODEX_MAX_OUTPUT_BYTES` | 5 MiB | log capture + stream replay bound |
| `CODEX_RESPONSE_OUTPUT_BYTES` | 64 KiB | per-field text in detail responses |
| `CODEX_LIST_OUTPUT_BYTES` | 4 KiB | per-field text in list responses |
| `CODEX_DEFAULT_TIMEOUT_MS` / `CODEX_MAX_TIMEOUT_MS` | 10 min / 4 hours | job timeout default/clamp |
| `CODEX_MAX_JOB_ATTACHMENTS` / `_BYTES` / `_TOTAL_BYTES` | 6 / 8 MiB / 18 MiB | attachment caps (413) |
| `CODEX_MAX_JOB_ARTIFACTS` / `CODEX_MAX_ARTIFACT_BYTES` / `_TOTAL_BYTES` | 12 / 1 MiB / 5 MiB | artifact extraction caps |
| `CODEX_MAX_JOB_SKILLS` / `CODEX_MAX_SKILL_PROMPT_BYTES` | 6 / 20 KiB | skill selection/injection caps |
| `CODEX_WORKSPACE_BROWSE_ROOT` | `/srv/codex-workspaces` | the jail root (realpath-resolved at boot, 67–69) |
| `CODEX_MAX_WORKSPACE_DIR_ENTRIES` | 100 | workspace-dirs listing cap |
| `CODEX_FS_MAX_LIST_ENTRIES` | 500 | fs/list page-size cap |
| `CODEX_FS_MAX_READ_BYTES` | 1 MiB | fs/file read window |
| `CODEX_FS_MAX_FILE_BYTES` | 25 MiB | fs/file absolute size cap (413) |
| `CODEX_FS_READ_DENYLIST` | see below | secret-file read denylist |
| `CODEX_MAX_TRANSCRIPTION_AUDIO_BYTES` | 25 MiB | transcription body cap |
| `CODEX_THREAD_SUMMARY_CHARACTERS` | 240 | summary text truncation |
| `CODEX_THREAD_MESSAGE_CHARACTERS` | 50000 | per-message limit in thread detail responses |
| `CODEX_WORKSPACES` | 3 seeded entries | static workspace registry (JSON array of `{id,name,path}`, 169–205) |
| `CODEX_MODEL_CATALOG` | built-in | fallback model catalog and non-Codex providers; app-server installs discover Codex models live |
| `CODEX_DANGEROUS_MODE` | `false` | legacy chat execution policy; task jobs always use `workspace-write` and their selected approval policy |
| `CODEX_PROXY_BASE_URL` (+ client cert/key paths) | unset | dev proxy mode (§1.20) |

Default secret denylist (77–80), matched case-insensitively against entry
**basenames**, `*` is the only wildcard (`compileDenyPattern`, 657–663):

```
.env*,*.pem,*.key,*.p12,*.pfx,*.crt,*.csr,*.der,*.jks,*.keystore,
*.mobileconfig,.netrc,.npmrc,credentials,credentials.json,
id_rsa,id_dsa,id_ecdsa,id_ed25519
```

### 1.4 Error taxonomy

Every error body is `{"error": "<message>"}` (`sendError`, 1291–1293).
Handlers throw `Error` objects with a `status` property; the top-level
catch maps unknown errors to 500 (6633–6638).

| Status | Used for (representative messages) |
|---|---|
| 400 | validation: `request body must be a JSON object`, `prompt is required and must be a non-empty string`, `workspaceId is not registered`, `workspace path must stay inside the workspace root`, `path must stay inside the workspace root`, `offset must be a non-negative integer`, `stream offset must be a non-negative integer`, `invalid JSON body`, `provider must be codex, claude, antigravity, or kimi`, `reasoningEffort must be low, medium, high, xhigh, max, or ultra`, `session not found in runner CODEX_HOME`, `session provider does not match requested provider`, `session does not belong to workspace`, `chat thread workspace does not match requested workspaceId`, `preview is only available for HTML and SVG files` |
| 401 | `client certificate is required` |
| 403 | `client certificate subject is not allowed`, `file matches the read denylist` |
| 404 | `not found`, `job not found`, `thread not found`, `artifact not found`, `artifact preview not available`, `workspace directory was not found`, `file was not found` |
| 409 | `workspace folder already exists`, `job is already finished`, `job is not active`, `thread has active jobs` |
| 413 | `request body too large`, `prompt is too large`, `attachment is too large`, `attachments are too large`, `audio body too large`, `file exceeds the maximum readable size`, `file exceeds the preview size limit`, `messages may include at most 80 entries`, `message content is too large` |
| 416 | fs/file unsatisfiable `Range` (empty body + `content-range: bytes */<size>`, 942–948) |
| 500 | unexpected errors; `directory could not be read`; `workspace folder could not be created` |
| 502 | Azure Speech upstream failure / empty transcript |
| 503 | `Azure Speech is not configured for transcription`, `too many concurrent job streams` |

Note: chat-provider configuration failures (`Azure OpenAI is not
configured`, `Bedrock chat is disabled because the SigiQ profile is not
configured`, `Codex chat requires a registered workspace`) are raised
**after** the SSE stream has opened, so they arrive as SSE `error` events
on an HTTP 200 stream, never as HTTP 503 (1717–1758; see §1.9).

### 1.5 `GET /healthz` — public liveness (1397–1399)

The only unauthenticated route. 200 with `healthPayload(false)`
(1580–1590):

```json
{
  "ok": true,
  "authenticated": false,
  "requireMtls": true,
  "queueLength": 0,
  "activeJobs": 0,
  "maxConcurrent": 1,
  "workspaceCount": 3
}
```

`workspaceCount` counts only statically registered workspaces, not dynamic
ones (1588; see ambiguity A1).

### 1.6 `GET /v1/codex/health` (1406–1408)

Same payload with `"authenticated": true`. Requires auth (i.e. doubles as
an mTLS probe).

### 1.7 `GET /v1/codex/ui` (1410–1412)

Serves an embedded single-file HTML thread browser
(`codexThreadUiHtml`, 5136–6631). Authenticated; `text/html`; not part of
the machine contract but frozen as an existing route.

### 1.8 `GET /v1/codex/models` (1414–1416)

200 `{"models": [ModelDescriptor…]}` — the server-side catalog
(`publicModelCatalog`, 352–363). Public descriptor fields (from
`cleanModelDescriptor`, 275–319):

```json
{
  "id": "gpt-4o",
  "label": "GPT-4o (Azure)",
  "provider": "azure",            // codex|claude|antigravity|kimi|azure|bedrock
  "modes": ["chat"],              // subset of ["chat","task"]
  "azureDeployment": "gpt-4o",    // optional
  "taskModel": "opus",            // optional: model id the app passes to POST /jobs
  "defaultOptions": {"temperature": 0.7, "maxTokens": 4096},  // optional
  "effortLevels": ["low","medium","high"]                      // optional
}
```

**Claude Code effort levels come from the installed CLI.** On every
`provider: "claude"` task row that offers effort, `effortLevels` is replaced
with the list in `claude --help` (the parenthesised list after
`--effort <level>`, e.g. `low, medium, high, xhigh, max`), filtered to
`low|medium|high|xhigh|max|ultra` in that order and cached with the rest of the
help for five minutes. When the help cannot be read, has no `--effort`, or has
no list relayd recognises, the row keeps the levels written in the catalog
(`low, medium, high` by default). A row configured with no effort levels keeps
none. `POST /jobs` validates `reasoningEffort` against this same served
catalog, so a level is accepted exactly when it is advertised.

**The built-in Claude Code rows name their model by alias.** `taskModel` is
`fable`, `sonnet`, `opus` or `haiku`, and that alias is what `POST /jobs`
accepts as `model`. Before starting the CLI, relayd replaces it with
`CLAUDE_FABLE_MODEL`, `CLAUDE_SONNET_MODEL`, `CLAUDE_OPUS_MODEL` or
`CLAUDE_HAIKU_MODEL`. Unset, `sonnet`, `opus` and `haiku` reach the CLI as its
own aliases, while `fable` becomes the full id `claude-fable-5-2`: what the CLI
makes of `fable` depends on its version (2.1.280 reads it as
`claude-fable-5-1`). The job's `model` is the replaced value, so a Fable job
reports `claude-fable-5-2`.

**Credential-bearing catalog fields are stripped** before serialization:
`azureBaseURL`, `azureApiKeyFile`, `azureApiKeyEnv`, `bedrockRegion`
(352–363). Verified by test `keeps OpenCode routing secrets out of the
public model catalog` (server.test.mjs:724).

### 1.9 `POST /v1/codex/chat` — SSE chat (1418–1421, 1717–1758)

Request body (`cleanChatRequest`, 1760–1782):

```json
{
  "provider": "codex",           // required: codex|azure|bedrock (1817–1826)
  "model": "codex-cli",          // required; must resolve in catalog with mode "chat"
  "threadId": "<uuid>",           // optional; server mints crypto.randomUUID() if absent
  "workspaceId": "scratch",      // optional; see continuation rules below
  "messages": [                    // required, 1..80 entries (1828–1852)
    {"role": "user", "content": "…"}   // role: user|assistant|system; content non-empty
  ],
  "options": {"temperature": 0.7, "maxTokens": 4096}  // optional; 0≤t≤2, 1≤maxTokens≤200000 (1854–1873)
}
```

Continuation rules (`resolveChatWorkspace`, 1788–1815): a `threadId` that
matches a stored chat thread must keep the same provider (400 on mismatch);
`workspaceId` is inherited from the stored thread when omitted and rejected
with 400 when it conflicts; a stored workspace that no longer resolves keeps
its identity with `path: null` (Codex chat then falls back to `scratch`).

Response: SSE stream. Event grammar (in order):

| event | data | notes |
|---|---|---|
| `meta` | `{"threadId","model","provider","workspaceId"}` | always first (1727–1732); `workspaceId` may be null |
| `delta` | `{"text": "…"}` | 0..n; Azure/Bedrock stream token deltas; **Codex sends the entire answer as one delta** (1962–1967) |
| `usage` | `{"inputTokens","outputTokens"}` | Bedrock only (2160–2166) |
| `done` | `{"stopReason": "stop"}` | Bedrock uses upstream `stopReason` or `end_turn` (2167–2169) |
| `error` | `{"code": "upstream", "message": "…"}` | on failure, **instead of** `done`; the stream then ends (1751–1756) |

Only request-validation failures from `cleanChatRequest` (400/413) are
plain JSON HTTP errors; once validation passes the server opens the SSE
stream (HTTP 200) and every later failure — including provider-not-
configured conditions — arrives as an SSE `error` event (1717–1758).
After a successful stream, the thread (messages + assistant reply + usage
+ `certSubject`) is persisted server-side under the data dir
(`persistChatThread`, 3708–3742) and appears in `/v1/codex/threads`.

Provider behavior: `codex` runs `codex exec` read-only (`-s read-only
--ephemeral --ignore-user-config --ignore-rules`) in the selected
workspace, or `scratch` when unscoped (1875–1973), with a 5-minute cap;
`azure` and `bedrock` call their upstream APIs server-side — API keys/AWS
credentials are read from server-side config/files and **never appear in
any response** (2077–2093, 2195–2276).

### 1.10 `GET /v1/codex/skills` (1427–1430)

Query: `provider` — optional, `codex|claude|antigravity|kimi` (400 otherwise; default
`codex`); `workspaceId` — optional registered workspace whose project-local
commands/skills should be included (400 when unknown). 200:

```json
{"provider": "codex", "skills": [
  {"id": "superpowers:brainstorming", "name": "brainstorming",
   "title": "Brainstorming", "provider": "codex",
   "group": "Superpowers", "kind": "skill", "description": "…"},
  {"id": "command:review", "name": "review", "title": "Review",
   "provider": "codex", "group": "Commands", "kind": "command",
   "description": "…"}
]}
```

Skills are discovered by scanning provider-specific roots for `SKILL.md`
files. Installed Claude command markdown under `.claude/commands` and Codex
prompt markdown under `.codex/prompts` are returned as `kind: "command"`;
workspace-local roots are included only when that `workspaceId` is requested.
Discovery remains bounded (depth ≤ 10, ≤
`CODEX_MAX_SKILL_DISCOVERY_FILES`; 2475–2558);
frontmatter `name`/`description` parsed with a minimal YAML reader that also
reads folded/literal block scalars (`description: >-`) (2586–2607). The on-disk
`file` path is internal and stripped by `publicSkill` (2646–2655).

Antigravity roots follow agy's own precedence: workspace `.agents/`, `.agent/`,
`_agents/`, `_agent/` skills; `ANTIGRAVITY_SKILL_DIRS`; the machine config
(`ANTIGRAVITY_CONFIG_DIR`, default `~/.gemini/config`: `skills/` and installed
`plugins/<name>/skills/`, returned as `<plugin>:<name>`); then the skills bundled
with the CLI under `<ANTIGRAVITY_HOME>/builtin/skills` (`group: "Built-in"`,
e.g. `swarm`, `automation`, `plugin`). Skills marked
`disable-slash-command: true` (the swarm's internal monitor/narrator/pane
skills) are not listed.

### 1.11 Workspace registry & directory browser

**`GET /v1/codex/workspaces`** (1432–1440) — 200
`{"workspaces": [{"id","name","path"}…]}`, name-sorted union of the static
registry and dynamic (browsed/selected) workspaces (207–213).

**`GET /v1/codex/workspace-dirs`** (1442–1451,
`workspaceDirectoryResponse` 534–550) — legacy directory browser.
Query: `path` (absolute or root-relative; must realpath inside the browse
root), `q` (case-insensitive name search; searching recurses to depth 8).
Response (golden-tested byte-identical, server.test.mjs:2996):

```json
{
  "rootPath": "/srv/codex-workspaces",
  "currentPath": "/srv/codex-workspaces/sigiq",
  "relativePath": "sigiq",
  "parentPath": "/srv/codex-workspaces",   // null at root
  "selectedWorkspace": {"id","name","path"},// null at root / unknown
  "entries": [
    {"name": "ai-tutor", "path": "/srv/codex-workspaces/sigiq/ai-tutor",
     "relativePath": "sigiq/ai-tutor", "workspaceId": "dir-sigiq-ai-tutor",
     "workspaceName": "SigiQ / ai-tutor", "hasGit": true,
     "isRegistered": false}
  ]
}
```

Directories only; dotfiles skipped; symlinks resolved and rejected if they
escape the root (601–608). Capped at `CODEX_MAX_WORKSPACE_DIR_ENTRIES`
(100) with **no truncation flag** (see ambiguity A3). Errors: 404
`workspace directory was not found`, 400 escape.

**`POST /v1/codex/workspaces/select`** (1461–1464, 1028–1041) — body
`{"path": "…"}` (root itself not selectable → 400). Materializes a dynamic
workspace (`id` = `dir-<slug>`, 432–446) and returns 200
`{"id","name","path"}`.

**`POST /v1/codex/workspaces/create`** (1466–1469, 1043–1088) — body
`{"parentPath": "…", "name": "…"}` (`path` accepted as alias for
`parentPath`). Name rules: 1–80 chars, `^[A-Za-z0-9][A-Za-z0-9._ -]*$`, no
leading dot, no separators. Leading/trailing whitespace is trimmed; after
validation, runs of spaces become one hyphen (`this is a test` →
`this-is-a-test`). Existing directory paths are preserved. A normalized name
that already exists returns 409. Creates the directory (mode 0755,
non-recursive) and returns **201** `{"id","name","path"}`. Errors: 400
invalid name/escape, 409 `workspace folder already exists`, 500.

### 1.12 Files API (read-only, jailed)

**`GET /v1/codex/fs/list`** (1453–1455, `fsListResponse` 792–815) — one
directory level. Query: `path` (default root), `offset` ≥ 0, `limit`
1..`CODEX_FS_MAX_LIST_ENTRIES` (default page = max = 500). Response:

```json
{
  "rootPath": "/srv/codex-workspaces",
  "path": "sigiq",                    // relative ("" at root)
  "absolutePath": "/srv/codex-workspaces/sigiq",
  "parentPath": "/srv/codex-workspaces",  // null at root
  "workspace": {"id","name","path"},      // null at root / unknown
  "offset": 0, "limit": 500, "total": 42,
  "truncated": false,                  // offset+returned < total (812)
  "entries": [
    {"name": "src", "kind": "dir", "path": "sigiq/src",
     "absolutePath": "…", "modifiedAt": "2026-…Z",
     "workspaceId": "dir-sigiq-src", "workspaceName": "SigiQ / src",
     "hasGit": false, "isRegistered": false},
    {"name": "notes.md", "kind": "file", "path": "sigiq/notes.md",
     "absolutePath": "…", "size": 1234, "modifiedAt": "2026-…Z",
     "mime": "text/markdown; charset=utf-8", "isText": true,
     "readDenied": false}
  ]
}
```

Ordering: directories first, then files, each name-sorted (817–837).
Dotfiles ARE listed. Secret-pattern files stay listed with
`readDenied: true` (889) so clients can render but not fetch them. Symlinks
are realpath-resolved and dropped if they escape the jail (843–850). MIME
is a conservative extension-based hint, never content-sniffed (756–772).

**`GET|HEAD /v1/codex/fs/file`** (1457–1459, `serveFsFile` 919–998) —
bounded raw read. Query: `path` (required), `download=1` forces attachment,
`preview=1` requests the sandboxed HTML/SVG preview.

Guard order (jail → type → denylist → size):
1. Realpath containment via `resolveBrowsePath(kind:"file")` (1103–1147):
   escapes → 400 `path must stay inside the workspace root` — including
   **missing paths that are lexically outside**, so probing can't
   distinguish existing outside files (1126–1133); missing inside path →
   404; non-regular file → 400.
2. Denylist basename match → 403 `file matches the read denylist`
   (922–924). Applies to reads only, never listings.
3. `size > CODEX_FS_MAX_FILE_BYTES` → 413 (925–927).

Serving semantics (935–998):
- Responses always carry `cache-control: no-store`,
  `x-content-type-options: nosniff`, `accept-ranges: bytes`, and a
  `content-disposition` (inline only for non-active text and png/jpeg/gif/
  webp; everything else, including HTML/SVG, downloads as attachment).
- Single `Range: bytes=…` supported → 206 with `content-range`; malformed/
  unsatisfiable → 416. Range windows are additionally capped to
  `CODEX_FS_MAX_READ_BYTES` per response.
- A file larger than the read window served without `Range` returns **206
  with the first window** so clients know to continue with ranges (953–957).
- `HEAD` returns headers only.
- `preview=1` (1002–1026): HTML/SVG only (else 400); size ≤ read window
  (else 413); returns the same sandboxed `srcdoc`+CSP wrapper as artifact
  previews (§1.17).

**`GET /v1/codex/fs/git`** — branch and working-tree line counts for one jailed
file or directory. Query: `path` (same jail rules as `fs/file` / `fs/list`;
empty means the browse root). 200:

```json
{"git": true, "branch": "main", "detached": false, "added": 12, "deleted": 3,
 "binary": false, "size": 1234, "modifiedAt": "2026-09-22T12:00:00.000Z",
 "addedLines": [[10, 12]], "removedAt": [40]}
```

`size` and `modifiedAt` are present for files only, including a file that
is not inside a repository, so a client can reload bytes when the file is
saved without treating a quiet poll as an edit. `added` / `deleted` compare
the work tree with `HEAD` and include untracked lines. A file also returns
`addedLines` (`[[start, end], ...]`, 1-based, inclusive) and `removedAt`
(1-based new-file lines a deletion sits on). Those are line numbers only;
the response never includes paths, diff bodies, or git stderr. A path that
is not inside a repository returns `{"git": false}` plus the file stamp.
Read-denied files are 403, the same as `fs/file`. A stuck `git` is 503.

### 1.13 Sessions & threads

**`POST /v1/codex/session-imports/plan`** — compares up to 500 repo-scoped
Codex session descriptors with the daemon's direct-sync ledger. Body:

```json
{"v":1,"workspaceId":"poc-vault","workspacePath":"/srv/codex-workspaces/poc-vault","sessions":[
  {"id":"<uuid>","sha256":"<hex>","sizeBytes":123,"createdAt":"…","updatedAt":"…"}
]}
```

Each result is `upload`, `current`, or `conflict`. A conflict means a native
rollout already existed outside direct sync, disappeared after import, or was
continued on the Relay machine. Active sessions also conflict.
`workspacePath` lets relayd safely rematerialize a dynamic workspace after a
daemon restart; the resolved path must remain inside the configured browse root
and must derive the supplied workspace id.

**`POST /v1/codex/session-imports`** — imports one planned Codex or Claude
Code transcript. (Cursor, retired 2026-10-07: a plan answers each Cursor
session `conflict` / `harness_not_supported` instead of failing the plan.) The
request carries `workspaceId`, the exact `sourceCwd` recorded by the rollout,
and a `session` with `id`, timestamps, SHA-256, and a base64 transcript. Inline
transcripts are capped at 20 MiB; their hash, native session id, and source cwd are
verified before the hardened session importer rewrites the cwd and installs it
under `CODEX_HOME/sessions`. Returns 201 for `imported`/`updated`, 200 for an
already-current retry, and 409 rather than overwriting a remotely changed or
active session.

Larger rollouts, up to 256 MiB, use
`POST /v1/codex/session-imports/uploads`, repeated authenticated
`POST /uploads/:id/chunks` calls with exact byte offsets, and
`POST /uploads/:id/complete`. Chunks are capped at 4 MiB. Completion verifies
the declared total size and SHA-256 before entering the same native importer.

**`GET /v1/codex/sessions`** (1471–1476, `listWorkspaceSessions`
3401–3459) — provider CLI sessions found under the runner's
`CODEX_HOME/sessions` (`*.jsonl` with a `session_meta` line, 3365–3395),
and Claude Code transcripts under `CODEX_RUN_HOME/.claude/projects/<slug>/<id>.jsonl`,
merged with in-memory job sessions. Stored jobs of a retired harness (Cursor)
are not loaded at all. Query: `workspaceId` (400 if not registered), `provider` (any of
`codex|claude|antigravity|kimi|azure|bedrock`), `limit` (default 50, clamp 1–200;
`clampLimit` 1592–1596). Sessions whose cwd lies outside every workspace are
excluded. 200:

```json
{"sessions": [{"id": "<uuid>", "provider": "codex",
  "workspaceId": "scratch", "workspaceName": "Scratch",
  "cwd": "/srv/codex-workspaces/scratch",   // null for job-only sessions
  "timestamp": "…", "updatedAt": "…"}]}
```

**`GET /v1/codex/threads`** (1478–1483, `listWorkspaceThreads`
3461–3512) — the inbox: task threads (sessions ∪ jobs grouped by session
id) plus persisted chat threads. Live threads (`live` or `activeJobCount`)
sort ahead of idle ones, then `updatedAt` desc, then the list is sliced
to `limit`. Same query params as sessions. Thread summary shape
(task: `threadSummary` 3852–3879; chat: `chatThreadSummary` 3786–3811):

```json
{
  "id": "<session-uuid>", "sessionId": "<session-uuid>",
  "mode": "task",                    // "task" | "chat"
  "provider": "codex",
  "model": null,                     // chat threads only
  "workspaceId": "scratch", "workspaceName": "Scratch",
  "cwd": "/…",                        // null when no session file
  "timestamp": "…", "updatedAt": "…",
  "jobCount": 3, "activeJobCount": 0,
  "live": false,                     // true while a job is non-terminal, or a native transcript was written in the last 3 minutes and is newer than any finished Relay job
  "lastJobId": "<uuid>", "lastJobStatus": "succeeded",
  "title": "…",                       // synced native title or stable first prompt
  "lastPrompt": "…",                  // ≤ CODEX_THREAD_SUMMARY_CHARACTERS, "…"-suffixed
  "lastResult": "…", "lastError": null,
  "hasSessionFile": true,
  "isSmokeTest": false                // smoke-prompt heuristic (4006–4014)
}
```

**`GET /v1/codex/threads/:id`** (1485–1493, `threadDetailResponse`
3524–3593) — `:id` is URI-decoded then validated by `isSafeJobId`. Query:
`provider` filter. 200:

```json
{
  "thread": { …thread summary… },
  "messages": [{"role": "user|assistant", "timestamp": "…", "text": "…"}],
  "jobs": [ …compact job responses, newest first… ]
}
```

For task threads, `messages` contains the newest 120 human/assistant turns from
the complete rollout. Each message preserves line breaks and is bounded
independently by `CODEX_THREAD_MESSAGE_CHARACTERS`; injected Codex app/context
turns are omitted. Chat threads return their stored messages with role
`user|assistant|status` and `"jobs": []` (3813–3826). Unknown id → 404
`thread not found`.

**`DELETE /v1/codex/threads/:id`** (1495–1503, `deleteThread` 3595–3658)
— query `workspaceId`, `provider` act as guards: the thread is only
deleted when it matches the filters (a mismatched filter yields 404 — see
test at server.test.mjs:1342). Deletes matched jobs (their JSON, logs,
attachments, artifacts — all rm'd only if inside the data dir, 3660–3697)
and the session transcript (only if inside `CODEX_HOME/sessions`). Chat
threads are handled by the same route (3828–3850); legacy null-workspace
chats are deletable only without a workspace filter. 200:

```json
{"deleted": true, "threadId": "<uuid>", "workspaceId": "scratch",
 "deletedJobs": 2, "deletedSessionFile": true,
 "deletedChatThread": true}   // present only for chat threads
```

Errors: 404 `thread not found`, 409 `thread has active jobs`.

### 1.14 `POST /v1/codex/transcriptions` (1505–1514, `transcribeAudio` 3159–3222)

Raw binary audio body (NOT multipart), capped at
`CODEX_MAX_TRANSCRIPTION_AUDIO_BYTES` (413; empty → 400 `audio body is
required`, 1342–1368). Request headers: `content-type` (allowlisted audio
types, else coerced to `audio/wav`, 3250–3266) and optional
`x-audio-filename` (sanitized basename, default `phone-prompt.wav`,
3268–3272). The server forwards to the configured Azure Speech endpoint
server-side (key never exposed). 200:

```json
{"text": "…", "provider": "azure-speech", "model": "mai-transcribe-1",
 "audioBytes": 123456, "durationMilliseconds": 4200}
```

Errors: 503 `Azure Speech is not configured for transcription`, 502 for
upstream failure or empty transcript. Note: this is the ONLY `/v1/codex/*`
route excluded from dev-proxy forwarding (1627–1634).

### 1.15 Jobs

Job lifecycle statuses: `queued → running → succeeded | failed |
cancelled | timeout` (terminal set at 82). On boot, persisted `running`
jobs are marked `failed` with error `service restarted while job was
running` (1179–1215). Queue is FIFO by `createdAt` with
`CODEX_MAX_CONCURRENT` slots (4134–4141). Queue position is **not**
exposed (gap; see Part 2 §2.8).

**`GET /v1/codex/jobs`** (1516–1529) — query `workspaceId` (400 if
unknown), `provider` (`codex|claude|antigravity|kimi`), `limit` (default 50, clamp
1–200). Non-terminal jobs sort ahead of finished ones, then by `updatedAt`
(falling back to `createdAt`), then the list is sliced. Each entry is a
**compact** job response (4 KiB text fields). No offset/cursor (ambiguity A2).
200 `{"jobs": [ …job responses… ]}`.

**`POST /v1/codex/jobs`** (1531–1540, `createJob` 2329–2413) — request:

```json
{
  "workspaceId": "scratch",          // required, must resolve (static or dynamic)
  "prompt": "…",                      // required non-empty; ≤ body cap
  "provider": "codex",               // optional codex|claude|antigravity|kimi (default codex)
  "model": "gpt-5-codex",            // optional provider model id; slashes are allowed for ids such as kimi-code/k3
  "reasoningEffort": "high",         // optional; codex, claude, or antigravity when advertised by the selected task model
  "permissionMode": "acceptEdits",   // optional; claude only; acceptEdits|auto|bypassPermissions|default|manual|dontAsk|plan; default normalizes to manual (87)
  "approvalPolicy": "on-request",    // optional; codex only; untrusted|on-failure|on-request|never
  "timeoutMs": 600000,                // optional; >0; clamped to [1000, CODEX_MAX_TIMEOUT_MS]
  "resumeSessionId": "<uuid>",        // optional; session must exist, match provider AND workspace (2349–2361)
  "skills": ["superpowers:tdd"],     // optional; ≤6; each must exist for provider (2681–2710)
  "attachments": [                    // optional; ≤6 files, ≤8 MiB each, ≤18 MiB total
    {"filename": "shot.png", "contentType": "image/png",
     "dataBase64": "…"}               // std or url-safe base64
  ]
}
```

Response: **202** with a preview-shaped job response (§1.16). Effects:
attachments are written under the data dir and their runner-local paths
appended to the prompt manifest (2781–2787). Selected skill bodies are inlined
for Claude, Kimi, and the legacy Codex exec transport; Codex app-server jobs
receive one structured skill input instead, avoiding duplicate instructions.
Antigravity jobs are never sent skill text: each selected skill becomes a
native `/<name>` at the very start of the message for agy to expand (the only
way to reach `disable-model-invocation` skills such as `/swarm`, whose tools agy
mounts on expansion). Slash commands the user typed at the start of the prompt
stay first, ahead of any "Previous instruction in this thread" preamble, the
phone's or relayd's. On a resumed thread a selected skill already sent earlier
in that thread is not sent again; a typed command always is.
The job is then persisted and queued; audit `job_created`.

Before any job record or attachment is created, relayd validates the model,
effort, and provider-specific control fields against the advertised task catalog,
then probes the selected provider under the same isolated `HOME`/`CODEX_HOME`
used by the runner. A
missing binary or confirmed signed-out session returns **503** with the
provider-specific recovery action. Claude effort additionally requires the exact
installed CLI's `--help` output to advertise `--effort`, and the level must be
one that help lists (see the model catalog above); otherwise **400**
`reasoningEffort <level> is not supported by claude model <model>`.

Provider invocation (contract-relevant): prompt is delivered on **stdin**
for codex/claude/antigravity, as an argv for kimi. Codex app-server jobs send `model`,
`effort`, `approvalPolicy`, `approvalsReviewer=user`, and `sandbox=workspace-write`
on thread/turn requests. The compatibility exec transport uses
`-a <approvalPolicy> --sandbox workspace-write` as top-level Codex flags and
never adds the bypass flag. Placing them before `exec` keeps the controls valid
for both new jobs and `exec resume` jobs.
Claude runs `claude --print --model … --effort … --permission-mode …` with the
native `default` permission mode for Relay's `manual` approval policy and the
Relay approval MCP and a server-minted `--session-id`; antigravity runs `agy
--input-format stream-json --output-format stream-json` with slash expansion
left on (wrapped by `src/antigravity-job-runner.mjs`, resuming with `--conversation` and
recording the job timeline); kimi runs `kimi --model kimi-code/k3 --prompt …
--output-format stream-json` and resumes with `--session`. AWS/Bedrock
credentials are scrubbed from the child env for direct claude/antigravity/kimi jobs.

Claude transport (`RELAYD_CLAUDE_TRANSPORT`, default `stream`): the invocation
above gains `--output-format stream-json --verbose --include-partial-messages`
and is wrapped by `src/claude-job-runner.mjs`, which records the job timeline
(§2.11), streams the assistant's prose to stdout and one `[relay-step] …` line
per step to stderr, and writes the final answer to the result file. `print`
runs the invocation above exactly as written, with no timeline and the answer
taken from stdout. Either way `result` is the final answer only.

Session-id semantics: claude = server-minted upfront; antigravity = read from `agy`'s `init`/`result` `conversation_id` (UUID); kimi = read from Kimi's session index/result events; codex = discovered post-run by diffing the workspace's session
files (exactly one new file, 4769–4773); resume jobs keep the resumed id.

**`GET /v1/codex/jobs/:id`** (1560–1569) — 200 job response. Shape:
`preview` by default; `full` when `?full=1|true|yes|on` or
`?include=fullLogs` (1616–1625). 404 on unknown/unsafe id.

**`POST /v1/codex/jobs/:id/messages`** — send a text follow-up to a running
Relay-owned Codex app-server or Claude stream job. Uses the job's existing
authentication boundary. Request: `{id, text, mode}`, where `id` is a stable
client message ID, `text` is nonempty and at most 32,000 UTF-8 bytes, and `mode`
is `queue` or `now`. Returns **202** with the job, including `acceptsInput` and
`inputMessages` (`id`, `text`, `mode`, `status`, optional `error`). Status is
`queued`, `sending`, `sent`, or `failed`; `sent` requires provider acknowledgement.
A failed acknowledgement can leave delivery uncertain; clients should show the
error and must not automatically resend with a new ID.

`queue` waits for the current turn to finish. `now` uses Codex `turn/steer`
with its expected turn ID, or Claude's stream-input interrupt followed by a
user message in the same process/session. Posting the same ID with `mode: now`
promotes a queued message. Retries with the same ID/text are idempotent; changing
its text is **409**. Model, permissions, skills and attachments are fixed for
the run. Unsupported, stopping, or ended runs return **409**; invalid input is
**400**. At most 100 follow-ups are retained per job.

The daemon persists messages and the runner owns delivery, so closing the phone
does not stop the queue. A runner exit or daemon restart marks unconfirmed
messages failed. An externally owned desktop session has no input channel here.
Compact job lists omit follow-up text; detail and action responses carry it.
Follow-ups also appear in the job timeline as `user` events with
`id`, `text`, and `status`; later events with the same ID patch delivery status
without moving the message or counting its text as assistant output.

**`POST /v1/codex/jobs/:id/cancel`** (1571–1574, `cancelJob` 4100–4132)
— queued job: immediately `cancelled` (error `job cancelled before
start`, durationMs 0). Running job: sets error `cancellation requested`,
SIGTERM then SIGKILL after 5 s; terminal state becomes `cancelled` with
error `job cancelled`. Response **202** with the (possibly still
`running`) job response. Errors: 409 `job is already finished`, 409 `job
is not active`, 404.

### 1.16 Job response shape (`toJobResponse`, 4787–4855)

Returned by job GET/POST/cancel, job lists, thread details, and the SSE
`done` event. Text fields are shaped per response mode
(`responseShape`, 1606–1614): `full` = entire log (`byteLimit` for
preview fields), `preview` = 64 KiB, `compact` = 4 KiB. stdout/stderr are
**suffix** slices; result is a prefix slice (4793–4815).

```json
{
  "id": "<uuid>", "status": "succeeded",
  "provider": "codex",
  "workspaceId": "scratch", "workspaceName": "Scratch",
  "prompt": "…",                       // original prompt, unbounded (A5)
  "attachments": [{"filename","contentType","bytes","path"}],
  "artifacts": [ …public artifacts, §1.17… ],
  "createdAt": "…", "updatedAt": "…", "startedAt": "…", "finishedAt": "…",
  "durationMs": 5120,                  // live-computed while running (4830)
  "exitCode": 0, "timedOut": false,
  "logsIncluded": "preview",          // "full" | "preview" | "compact"
  "stdout": "…", "stdoutPreview": "…", "stdoutBytes": 123, "stdoutTruncated": false,
  "stderr": "…", "stderrPreview": "…", "stderrBytes": 0,  "stderrTruncated": false,
  "result": "…", "resultPreview": "…", "resultBytes": 456, "resultTruncated": false,
  "error": "",                         // cleaned; "" when none (A6)
  "certSubject": "CN=allowed",
  "model": null, "reasoningEffort": null, "permissionMode": null, "approvalPolicy": "on-request",
  "skills": [],
  "execution": {
    "provider": "codex", "transport": "app-server",
    "binary": "codex", "binaryVersion": "codex-cli 0.142.2",
    "model": null, "reasoningEffort": null,
    "permissionMode": null, "approvalPolicy": "on-request",
    "sandbox": "workspace-write", "skills": [], "launchedAt": "…"
  },
  "resumeSessionId": null,
  "sessionId": "<uuid>"                // null until discovered
}
```

Failure semantics (4626–4693): non-zero exit → `failed` with `error` =
stderr, else the provider's stdout, else `"<provider> exited with code
<n>[ and signal <sig>]"`; claude/antigravity/kimi exiting 0 with empty output →
`failed` with `"<Provider> exited successfully without producing
output."`; timeout → `timeout` / `job timed out`; spawn failure → `failed`
with the spawn error message.

`attachments[].path` intentionally exposes the runner-local path (the
prompt references it); artifact paths are NOT exposed (A7).

### 1.17 Artifacts

On success, fenced code blocks in the result are extracted to files
(≤ 12 artifacts, ≤ 1 MiB each, ≤ 5 MiB total; 2813–2853). Filenames from
fence info are sanitized; path separators/`..`/dotfiles/secret-suffix
names (`.env,.pem,.key,.p12,.crt,.csr,.mobileconfig`) fall back to
`artifact-NNN.<ext>` (2940–2957). When HTML + CSS/JS blocks coexist, an
assembled `preview.html` artifact is appended (3102–3128).

Public artifact shape (in job responses; `publicArtifactResponses`,
4897–4909):

```json
{"id": "artifact-001", "kind": "code",          // code|staticPreview|document
 "filename": "index.html", "title": "index.html",
 "language": "html", "contentType": "text/html; charset=utf-8",
 "bytes": 2048,
 "rawURL": "/v1/codex/jobs/<jobId>/artifacts/artifact-001/raw",
 "previewURL": "/v1/codex/jobs/<jobId>/artifacts/artifact-001/preview"}  // null unless html/svg/markdown
```

**`GET /v1/codex/jobs/:id/artifacts/:artifactId/raw`** (1542–1549,
4918–4941) — bytes with the artifact contentType,
`content-disposition: attachment`, nosniff.

**`GET …/preview`** — sandboxed HTML wrapper: outer chrome +
`<iframe sandbox="allow-scripts" referrerpolicy="no-referrer" srcdoc=…>`
with an injected CSP `default-src 'none'; img-src data: blob:; style-src
'unsafe-inline'; script-src 'unsafe-inline'; font-src data:` (4947–4990).
Markdown renders as escaped `<pre>`; non-previewable artifacts → 404
`artifact preview not available`.

Persisted artifact metadata is re-sanitized on every load, and any artifact
whose stored path is not inside that job's artifact directory is dropped
(4869–4916).

### 1.18 `GET /v1/codex/jobs/:id/stream` — job SSE (1551–1558, 4440–4493)

Query: `stdoutOffset`, `stderrOffset` — byte offsets into the persisted
log files (≥ 0, else 400). Concurrency cap: `CODEX_MAX_JOB_STREAMS`
simultaneous streams process-wide, else 503 `too many concurrent job
streams`.

Event grammar:

| event | data | notes |
|---|---|---|
| `status` | `jobStatusPayload` (below) | immediately on connect, and on every state transition (4487, 4613–4624) |
| `stdout` | `{"offset": 0, "text": "…"}` | replay from requested offset, then live follow; `offset` is the real byte offset of this chunk's first byte |
| `stderr` | `{"offset": 0, "text": "…"}` | same semantics |
| `done` | full **preview** job response | terminal; the server then closes the stream (4565–4582) |
| *(comment)* | `: heartbeat` | every `CODEX_JOB_STREAM_HEARTBEAT_MS` (4471–4483) |

`jobStatusPayload` (4406–4420):

```json
{"id","status","provider","workspaceId","createdAt","startedAt",
 "finishedAt","updatedAt","exitCode","timedOut","error"}
```

Guarantees:
- Chunks are ≤ 64 KiB and split on UTF-8 code-point boundaries
  (4372, 4386–4404); `offset + byteLength(text)` = next chunk's offset —
  clients resume with `?stdoutOffset=&stderrOffset=` and receive **no
  duplicate bytes** (tested at server.test.mjs:3779).
- Initial replay is bounded to the last `CODEX_MAX_OUTPUT_BYTES` per
  channel; skipped bytes are visible via the first event's offset
  (4498–4510).
- Connecting to an already-terminal job replays then closes with `done`.
- Events only fire after bytes are flushed to the persisted log
  (4188–4198), so offsets are always consistent with later replays.
- There are **no SSE `id:` lines and no `Last-Event-ID` support** today —
  resume is via query offsets only (extended in Part 2 §2.1).

### 1.19 Audit log (not an HTTP surface, frozen behavior)

Append-only `audit.jsonl` in the data dir (1236–1251): `{ts, event,
jobId, status, workspaceId, certSubject, …extra}`. Events include
`job_created/started/finished/cancelled/cancel_requested/timeout_requested`,
`stale_running_marked_failed`, `thread_deleted`, `chat_completed`,
`transcription_created`, `artifact_extraction_failed`,
`job_stdin_write_failed`, `load_job_failed`, `remove_path_failed`,
`runtime_cache_prune_failed`. No prompt/result content is logged.

### 1.20 Dev proxy mode (1627–1695)

When `CODEX_PROXY_BASE_URL` is set, GET/POST requests to `/v1/codex/*`
**except** `/v1/codex/transcriptions` are forwarded to the remote base URL
(with optional client cert/key from `CODEX_PROXY_CLIENT_CERT/KEY`), after
local auth. SSE responses are piped unbuffered. Routes matched before the
proxy check are still served locally: `health`, `ui`, `models`, `chat`
(1406–1421 vs 1423). DELETE (threads) is never proxied. This is a local
development convenience, not part of the product surface.

---

## Part 2 — v1 ADDITIONS (specified, NOT yet implemented)

Everything below is new surface designed for relayd v1. Conventions carried
over: camelCase JSON, `{"error": "…"}` failures, `sendSse` event grammar,
bounded lists with `limit` + `truncated`, ISO-8601 UTC timestamps,
UUID ids, the same node data-path auth described in §1.2. New route namespaces
drop the legacy `/codex` segment;
existing `/v1/codex/*` routes remain frozen as-is.

### 2.1 Resumable SSE via `Last-Event-ID`

Applies to `GET /v1/codex/jobs/:id/stream`, `POST /v1/codex/chat`
responses, and the new `/v1/events` feed.

- Every SSE event gains an `id:` line before `event:`.
- **Job stream** event id encodes replay state:
  `"<stdoutOffset>:<stderrOffset>:<seq>"` where the offsets are the byte
  offsets *after* applying the event and `seq` is a per-connection
  monotonic counter (heartbeat comments carry no id). On reconnect the
  client sends header `Last-Event-ID: <id>`; the server parses the two
  offsets and treats them exactly like `?stdoutOffset=&stderrOffset=`.
  Precedence: `Last-Event-ID` > query offsets. A malformed header → 400
  `last-event-id is invalid`.
- **Events feed** ids are the integer event cursor (§2.2);
  `Last-Event-ID: <n>` is equivalent to `?since=<n>`.
- **Chat** streams get `id: <n>` sequence numbers but replay is NOT
  supported (chat is regenerative); a reconnect with `Last-Event-ID` on
  chat returns 409 `chat streams cannot be resumed`. Declared via
  capability `resumableSse: {"jobs": true, "events": true, "chat": false}`.

### 2.2 `GET /v1/events?since=<cursor>` — node event feed (SSE)

One stream for the whole node (the app's inbox/push-sync backbone; the
same bus feeds cloud push fanout with minimal payloads).

- Query: `since` — the last processed integer cursor (or
  `Last-Event-ID`). Omitted/0 = "now" (no replay). Retention is bounded
  (target: 7 days or 10,000 events, whichever is smaller); a `since` older
  than retention triggers an immediate `reset` event telling the client to
  resync via the list endpoints, then live follow.
- Events are strictly ordered by cursor; each carries `id: <cursor>`.

| event | data |
|---|---|
| `hello` | `{"cursor": 1234, "nodeTime": "…Z"}` — first event, current cursor |
| `reset` | `{"reason": "retention", "cursor": 1234}` |
| `job.state` | `jobStatusPayload` (§1.18) + `{"queuePosition": n\|null}` |
| `job.needs_input` | needs-input payload (§2.7) |
| `job.silence` | `{"id","workspaceId","silentForMs"}` — long-running job with no output (threshold server-configured) |
| `node.health` | `healthPayload` (§1.5) + `{"diskFreeBytes": n}` |
| `node.pressure` | `{"kinds": ["cpu"|"memory"|"disk", ...]}` — sustained host pressure |
| `device.paired` / `device.revoked` | public device record (§2.4) |
| `pairing.rejected` | `{"sessionId","slot","reason"}` — a pairing blob failed its MAC check; no certificate was issued (§2.3) |
| `harness.changed` | harness status record (§2.5) |
| *(comment)* | `: heartbeat` every heartbeat interval |

Errors: 400 `since must be a non-negative integer`; 503 stream cap shared
with job streams.

### 2.2a `GET /v1/machine/stats` — host usage

Authenticated snapshot of the machine `relayd` is running on. The phone
reads this directly; the control plane never sees the numbers. The
daemon samples on a 15 s interval (override `RELAYD_HOST_SAMPLE_MS`).
`GET` also takes a fresh reading when the last one is older than 2 s
(override `RELAYD_HOST_FRESH_MS`), so a phone that is sitting on Usage
does not stay pinned to the first snapshot if the interval hiccups.

```json
{
  "ok": true,
  "sampledAt": "2026-09-19T10:00:00.000Z",
  "host": { "hostname": "box-1", "platform": "linux", "arch": "x64", "uptimeSec": 86400 },
  "cpu": {
    "usedPercent": 12.4, "count": 4, "load1": 0.3, "load5": 0.4, "load15": 0.5,
    "cores": [31.0, 12.5, 4.1, 2.0],
    "coreHistory": [[28.2, 31.0], [10.9, 12.5], [3.3, 4.1], [1.0, 2.0]]
  },
  "memory": { "usedPercent": 41.2, "usedBytes": 1, "totalBytes": 2, "availableBytes": 1 },
  "disk": { "usedPercent": 67.0, "usedBytes": 1, "totalBytes": 2, "freeBytes": 1, "path": "/" },
  "jobs": { "active": 0, "queued": 0 },
  "network": { "rxBytesPerSec": 1200, "txBytesPerSec": 300 },
  "io": { "readBytesPerSec": 4096, "writeBytesPerSec": 512, "readOpsPerSec": 2, "writeOpsPerSec": 1 },
  "processes": [
    { "pid": 4121, "name": "claude", "cpuPercent": 18.2, "memBytes": 499122176, "history": [15.1, 18.2] }
  ],
  "alerts": [{ "kind": "cpu", "state": "ok" }],
  "history": [{
    "ts": "…Z",
    "cpuPercent": 12.4,
    "memoryUsedPercent": 41.2,
    "diskUsedPercent": 67.0,
    "netRxBytesPerSec": 1200,
    "netTxBytesPerSec": 300,
    "diskReadBytesPerSec": 4096,
    "diskWriteBytesPerSec": 512
  }]
}
```

History is bounded (override `RELAYD_HOST_HISTORY`; default 720, about
24 minutes at the live 2 s cadence and longer at the background cadence).
Network and disk I/O rates are Linux `/proc` counters; other platforms
leave those fields null.

`cpu.cores` is each core's busy percentage over the last sample interval
(`null` on the very first reading); `cpu.coreHistory` holds the last 30 of
those per core. `processes` is the five busiest processes by share of the
whole machine, read from Linux `/proc/<pid>/stat`, each with its last 12 CPU
readings. Only the kernel task name (`comm`, at most 15 bytes) is reported —
never the command line, whose arguments can carry tokens or paths. Non-Linux
hosts, and the first reading on Linux, send `processes: null`.

#### `GET /v1/machine/stats/stream` — live host usage (SSE)

The Usage screen opens this authenticated stream only while it is visible and
the iOS app is active. The first `snapshot` event has the same payload as
`GET /v1/machine/stats`, including bounded history. Each later `sample` event
contains the current fields plus only the newest history point, and omits
`cpu.coreHistory` (the phone appends each sample's `cpu.cores`), keeping stream
bandwidth and phone-side JSON/chart work constant over time. A comment
heartbeat is sent when there is no newer sample.

The stream samples at the freshness cadence (2 s by default), closes when the
screen leaves, and shares the existing bounded SSE slot pool with job and node
event streams. Errors: 503 `too many concurrent job streams`.

Sustained CPU/memory ≥ 90% or disk ≥ 90% / under 1 GB free posts
`node.pressure` (content-free) to the control plane when the node is
registered. A 2-minute `POST /v1/node/heartbeat` keeps `last_seen`
fresh so the cloud can page `node.unreachable` if the machine goes quiet.

### 2.3 Pairing — protocol v2

Trust model per product plan §4.3: the node owns a CA and issues the device
certificate. Two blob variants exist — a CSR the caller generated, and a
"mint" request for callers with no CSR stack — and in neither does a private
key cross a channel in the clear.

This is the primary way a phone gets access to a machine. Everything else in
this document assumes it already happened.

#### Roles

The **node** originates the pairing secret — a 24-byte token, rendered as a QR
code and printed as a link by `relayd pair`. The **phone** receives that token
out of band (QR scan, or pasted from the link) and POSTs straight to the node.
The **cloud** is not involved at all in the direct path; when the phone cannot
reach the node, it relays two opaque blobs and is told only a derived
`authToken` — never the secret.

`relayd pair` also prints a short eight-character code, but **it is not a
credential and cannot redeem a session**. Every key in this protocol — `macKey`,
`p12pass`, `deviceTok` — is derived from the token, so a caller holding only the
code cannot produce a device-blob tag the node will accept. Making the code
redeemable would mean deriving `macKey` from roughly 40 bits, and a single
captured `{blob, tag}` pair would then be brute-forcible offline, which is the
entire integrity argument below. The code is a **numeric-comparison
confirmation** in the Bluetooth sense: the node returns it in the node blob as
`verificationCode`, the app displays it, and the human checks it against the
terminal. Posting it as `code` returns **400** with a message saying so.

#### The QR payload

`relayd pair` renders exactly this URL as an ANSI QR block:

```
https://get.openrelay.sh/pair#v=1&n=<nodeId>&m=<nodeName>&t=<token>
                              &p=<base64url(pairEndpointUrl)>
                              &a=<base64url(apiBaseUrl)>
                              &f=<base64url(sha256(node CA SubjectPublicKeyInfo))>
```

| Field | Meaning |
|---|---|
| `v` | payload version, `1` |
| `n` | node id |
| `m` | node name, for the confirmation screen |
| `t` | the long pairing token — the credential |
| `p` | where to POST `/v1/pair`, base64url of the full URL |
| `a` | the data base URL to use after pairing, base64url |
| `f` | SHA-256 of the node CA's SubjectPublicKeyInfo, base64url |

Everything after `#` is a fragment: a browser never puts it in a request line,
so it cannot reach a server log. A generic camera app offers a tappable
universal link; the in-app scanner parses the same string directly and never
opens a browser.

`a` is required. Without it the phone knows how to pair but not where to work
afterwards. `RELAYD_PAIR_LINK_BASE` overrides the origin,
`RELAYD_PAIR_API_ADVERTISE` overrides `a`.

#### Why `f` is in the payload

A node signs its own server certificate, so the phone's first request — the
pairing POST, which carries the token — arrives at a certificate it has no
prior reason to trust. Serving that endpoint over plain HTTP loses the token
to any listener on the path, who can then redeem it first; single-use makes
replay useless but does not win a race. Disabling TLS validation for the first
call ships an app that will talk to anything.

The QR came off the user's own terminal, so it is already an authenticated
out-of-band channel, and it carries the pin. The phone requires the pairing
connection's chain to terminate in a CA whose SPKI SHA-256 equals `f`, and
after pairing it checks the delivered `caPem` against the same value. The CA is
pinned rather than the leaf, so the node can rotate its server certificate
without invalidating a code that is already printed. This is the SSH
host-key-in-the-QR pattern.

#### Key derivation (both peers; the cloud cannot perform it)

```
secret     = the long pairing token (>= 24 random bytes, base64url)
authToken  = base64url( sha256( "relay-pair-auth-v1" || 0x00 || secret ) )
macKey     =           hmac-sha256( key = secret, msg = "relay-pair-mac-v1" )
p12pass    = hex( hmac-sha256( key = secret, msg = "relay-trial-p12-v1" ) )
deviceTok  = hex( hmac-sha256( key = secret, msg = "relay-device-token-v1" ) )
```

The label strings are wire values shared with the Swift implementation. Do not
rename them, including `relay-trial-p12-v1`, whose name outlived the feature it
was written for.

The cloud is given only `authToken` and stores only `sha256(authToken)` at
rest, so it possesses neither `secret` nor `macKey`.

#### Blob integrity

Each relayed blob carries a tag computed by its **sender** and verified by the
receiving **peer**:

```
tag = base64( hmac-sha256( key = macKey, msg = slotName || 0x00 || blob ) )
slotName ∈ { "device-blob", "node-blob" }   // exact strings; binds the direction
```

Tags are compared with `crypto.timingSafeEqual` over the decoded 32 bytes.
The cloud stores `{blob, tag}` verbatim, treats both as opaque, and validates
neither — it cannot.

**Why this exists.** Before v2 the cloud generated the pairing secret and
handed out the plaintext, and blobs had no integrity tag, no put-once and no
binding. A compromised control plane could overwrite the stored device-blob
with **its own CSR** before the node read it; the node's CA signed it and
returned a valid mTLS client certificate — full read/write access to the
user's files and job submission. The cloud never minted the certificate
itself, it *induced the node to mint one*. An adversarial audit ran exactly
that attack. Opacity is a privacy property; the MAC is the integrity property,
and only the MAC makes the substitution detectable by the peers without
trusting the cloud.

**Failure behavior on the node (mandatory).** If the device-blob tag does not
verify — wrong tag, missing tag, flipped byte, blob substituted in transit —
then, *before the CSR is parsed and before anything is issued*:

- the pairing session is **consumed** (a failed exchange burns the code, so an
  attacker cannot retry against it),
- the audit event `pairing_blob_auth_failed` is written and
  `pairing.rejected` is emitted on the event feed,
- **no certificate is issued**, no device row is created, no subject is
  allowlisted, and no node-blob is produced,
- the caller gets **403** `pairing blob authentication failed`.

#### `POST /v1/pair`

The ONE endpoint not authenticated by a client certificate. It is served on
its **own listener** owned by the daemon (`RELAYD_PAIRING_*`) and is **never**
routable on the mTLS data listener — the data router refuses `/v1/pair` with a
404 before `authorize` runs. Authentication is the single-use pairing secret
plus the blob tag.

```json
// request — envelope is identical for both blob variants
{"v": 2,
 "code": "<token>",            // the long token from the QR/link — ONLY the token redeems
 "blob": "<base64 device blob>",
 "tag":  "<base64 tag over "device-blob">"}
```

**CSR variant** — the caller generated a keypair and wants it signed. Used by
CLI and desktop callers.

```json
// device blob bytes = UTF-8 JSON
{"csrPem": "-----BEGIN CERTIFICATE REQUEST-----…",
 "deviceName": "<device-name>",
 "platform": "ios"}            // ios|macos|cli|other

// node blob bytes = UTF-8 JSON (byte-for-byte the v1 201 body)
{"deviceId": "<uuid>",
 "certificatePem": "-----BEGIN CERTIFICATE-----…",
 "caPem": "-----BEGIN CERTIFICATE-----…",   // the node CA to pin
 "nodeId": "<node-id>", "nodeName": "<node-name>",
 "certSerial": "…", "notAfter": "…Z",
 "apiBaseUrl": "https://…",
 "verificationCode": "WXYZ-1234",           // show it; the terminal shows the same
 "pubkey": "-----BEGIN PUBLIC KEY-----…",   // node ed25519 identity, SPKI PEM
 "encPubkey": "<base64 32 bytes>",          // node X25519 key, for sealed handoff
 "wakeToken": "<hex hmac>"}                 // control-plane start/stop; not the data-path bearer
```

**Mint variant** — the caller has no CSR stack, so the node generates the
keypair. This is what the iOS scanner sends.

```json
// device blob bytes = UTF-8 JSON
{"mint": "p12",
 "deviceName": "<device-name>",
 "platform": "ios"}

// node blob bytes = UTF-8 JSON
{"deviceId": "<uuid>",
 "p12": "<base64 PKCS#12, encrypted with p12pass>",
 "caPem": "-----BEGIN CERTIFICATE-----…",   // must hash to the QR's `f`
 "nodeId": "<node-id>", "nodeName": "<node-name>",
 "certSerial": "…", "notAfter": "…Z",
 "apiBaseUrl": "https://…",
 "verificationCode": "WXYZ-1234",
 "pubkey": "-----BEGIN PUBLIC KEY-----…",
 "encPubkey": "<base64 32 bytes>",
 "wakeToken": "<hex hmac>"}
```

The p12 passphrase is `hex(hmac-sha256(key = secret, msg =
"relay-trial-p12-v1"))` — derived from the same pairing secret, so it never
crosses the wire and both sides can compute it. The label string is retained
verbatim from the earlier implementation because it is a cross-language wire
value; it no longer has anything to do with trials.

The device bearer token the phone then uses is
`hex(hmac-sha256(key = secret, msg = "relay-device-token-v1"))`. The node
stores only its SHA-256 in `device-tokens.mjs`, so a copy of the node's
database yields no usable credential.

A blob with neither `csrPem` nor `mint` is **400**.

```json
// 201 response — same shape for both variants
{"v": 2,
 "blob": "<base64 node blob>",
 "tag":  "<base64 tag over "node-blob">"}
```

The phone MUST verify the node-blob tag before parsing or trusting the
contents. The response carries no private key material of any kind — the
device private key never leaves the device.

`pubkey` and `encPubkey` are carried by **both** variants. Deleting trial
enrolment removed the only publisher of the node's X25519 key, and `relay
handoff` seals a session to it, so pairing is now the only way a phone learns
it — a signed-in user later registers the machine with `POST /v1/nodes`.

`wakeToken` is also carried by both variants. It is `hex(hmac-sha256(key =
wake.secret, msg = "relay-wake-token-v1"))` — a node-held secret, not the
pairing secret, so already-paired phones can fetch the same value later with
authenticated `GET /v1/power/credential`. The phone presents it to the control
plane (`POST /v1/power/:nodeId/start`) to boot a stopped EC2. The control
plane stores `sha256(wakeToken)` only and never sees the data-path bearer.

Rules: the token is single-use and expiring, with a 15-minute TTL (403
`pairing token is invalid or expired`; **a used token is indistinguishable from
an expired one**); redemption is **atomic**, so two concurrent attempts on one
token cannot both succeed — exactly one gets 201, the other 403; CSR key type
must be P-256/Ed25519 (400 `csr is unsupported`); malformed input is 400
(`code is required`, `blob is required`, `tag is required`, `blob is
invalid`); issuance is rate-limited (429 `too many pairing attempts`, 10
attempts per 5-minute window). Audit: `pairing_session_created`,
`device_paired`, `pairing_blob_auth_failed`, `cert_subject_allowlisted`.

#### Session storage (why `relayd pair` works on a systemd install)

Pairing sessions are **persisted in the store**, not held in a process-local
map. `relayd pair` runs in a short-lived CLI process and exits; the daemon
that serves `POST /v1/pair` is a different process. Both backends implement an
atomic single-winner claim:

- `json` — one file per session under `<dataDir>/pairing/` (dir 0700, files
  0600); the claim is `unlink()`, and the loser of a race gets `ENOENT`
- `sqlite` — a `pairing_sessions` row; the claim is a single-row `DELETE`, and
  the loser sees `changes === 0`

Consumption deletes the record, so a used token cannot be replayed after a
daemon restart. Expired sessions are pruned at daemon start and on every
`createPairingSession`.

#### Cloud rendezvous (`product/cloud`, when the phone cannot reach the node)

`POST /v1/pairing/sessions` (control-plane session bearer) takes
`{"authToken"}` from the caller and returns `{"pairingId","expiresAt"}` — the
cloud never generates a secret and returns nothing secret. Blob slots are
addressed by `/v1/pairing/sessions/:id/{device-blob,node-blob}`, authenticated
with `X-Pairing-Auth: <authToken>`, with the tag in `X-Pairing-Tag`. Each slot
is **put-once** (409 `slot_already_written`; never an overwrite); once both
slots have been read the session is closed and the blobs are deleted rather
than lingering for the rest of the TTL; blobs are capped at 64 KiB (413) and a
per-account cap bounds live sessions (429 `too_many_pairing_sessions`).

#### CLI contract

`relayd pair` prints, on stdout:

```
  <ANSI QR block encoding the link below>

Scan the QR above with the Relay app, or paste the Link below.

Confirmation code — check the app shows exactly this:

    WXYZ-1234

This code is not typed in anywhere. It is single use and expires in 15 minutes.

  Pair at: https://<node-address>:8788/v1/pair
  Machine: https://<node-address>:8787
  Link:    https://get.openrelay.sh/pair#v=1&n=<node-id>&m=<node-name>&t=<token>
                                        &p=<b64url>&a=<b64url>&f=<b64url>
  otpauth: otpauth://relay-pair/<node-name>?secret=<token>&issuer=relayd&node=<node-id>
  CA pin:  <base64url sha256 of the CA SPKI>
  Expires: <iso8601>
```

The QR is the intended path; pasting the Link (or the `t=` token out of it) is
the fallback for a phone that cannot scan. The eight-character code is for
comparison only — see Roles above.

`--no-qr` suppresses the symbol; so does a non-TTY stdout, and a terminal
narrower than the rendered block (a wrapped QR has broken finder patterns and
no camera can lock onto it).

The token is the one deliberate secret the CLI prints — it *is* the credential
the user carries to the phone, single-use with a 15-minute TTL. No key material
is ever printed. The session is redeemable by the already-running daemon, so the
command does not need to stay open.

### 2.4 Device list / revoke

Data-path routes. Any paired device may manage devices — the "handled from
another paired device" recovery path.

**`GET /v1/devices`** → 200

```json
{"devices": [{"id": "<uuid>", "name": "<device-name>",
  "platform": "ios", "certSerial": "…",
  "createdAt": "…Z", "lastSeenAt": "…Z",
  "revoked": false, "revokedAt": null,
  "isCaller": true}]}                 // matches the requesting cert
```

**`POST /v1/devices/:id/revoke`** — body optional `{"force": true}`.
Adds the cert serial to the node CRL; the TLS layer rejects it from the
next handshake. 200 `{"id","revoked":true,"revokedAt"}`. Errors: 404;
409 `device is already revoked`; 409 `revoking the last device would lock
out this node` unless `force:true` (recovery then requires `relayd pair`
on the box). Audit: `device_revoked`. Emits `device.revoked` on the event
feed.

### 2.5 Harness manager

**`GET /v1/harness`** → detect installed CLIs, versions, login state,
capability flags (the catalog honesty rules extended):

```json
{"harnesses": [{
  "provider": "claude",              // codex|claude|antigravity|kimi
  "installed": true, "version": "2.1.0",
  "loggedIn": true, "authKind": "subscription",   // subscription|api|unknown
  "supportsApprovals": true, "supportsResume": true, "supportsChat": false,
  "taskControls": {
    "model": true, "reasoningEffort": true,
    "permissionModes": ["manual", "acceptEdits", "plan", "dontAsk", "auto", "bypassPermissions"],
    "approvalPolicies": []
  },
  "lastSmoke": {"status": "succeeded", "finishedAt": "…Z", "jobId": "<uuid>"}  // or null
}]}
```

Long-running harness actions are modeled as **operations**, not jobs
(jobs stay workspace-scoped agent tasks):

- **`POST /v1/harness/:provider/install`** → 202 `{op}`
- **`POST /v1/harness/:provider/login`** → 202 `{op}` — relayd spawns
  the CLI's device-code flow headlessly and parses the verification
  URL/code out of its output; credentials never transit the API — the
  URL/code are the provider's own public device-code artifacts.
- **`POST /v1/harness/:provider/smoke`** → 202 `{op}` — runs the smoke
  matrix entry and updates `lastSmoke`.
- **`GET /v1/harness/ops/:id`** → 200 `{op}`; **`GET /v1/harness/ops`**
  → recent ops, bounded (`limit` clamp 1–200).

Direct login from the phone — three op-scoped actions let the app finish
a login with no laptop in the loop. Login children are spawned with stdin
piped (not ignored) so paste-back prompts can be answered remotely:

- **`POST /v1/harness/ops/:id/input`** `{text}` → 200 `{op}` — writes one
  line to an ACTIVE login op's stdin: the code the provider's sign-in
  page shows after browser auth (Claude-style paste-back). `text` is
  trimmed, single-line, ≤ 4 KiB, no control characters (400 otherwise).
  It is a credential: relayd writes it to the child and nowhere else —
  never `op.log`, never the audit record (which carries op id + provider
  only).
- **`POST /v1/harness/ops/:id/callback`** `{url}` → 200
  `{op, upstreamStatus}` — replays the provider's localhost OAuth
  callback on the node. `codex login` binds a login server on
  `localhost:1455` and the browser is redirected there with the
  authorization code; on the phone nothing listens, so the app's in-app
  browser captures that redirect and hands the URL here. relayd
  validates it hard — active login op only; `http:` on
  `localhost`/`127.0.0.1`; the port configured for the op's provider
  (default `{"codex": 1455}`, override
  `RELAYD_HARNESS_CALLBACK_PORTS='{"codex":1455,…}'`; providers without
  an entry → 400); path exactly `/auth/callback` — then GETs it against
  `127.0.0.1:<port>`, following ≤ 3 same-origin redirects so the CLI's
  callback → success chain runs exactly as in a local browser. The query
  string carries the authorization code: forwarded to loopback and never
  logged/audited. Unreachable login server → 502.
- **`POST /v1/harness/ops/:id/cancel`** → 200 `{op}` — SIGTERMs an
  active op's child and finishes it as `cancelled`; frees the
  provider's one-active-op slot immediately. Finished op → 409.


Operation shape:

```json
{"id": "<uuid>", "provider": "codex",
 "action": "login",                  // install|login|smoke
 "status": "waiting_for_user",       // queued|running|waiting_for_user|succeeded|failed|expired|cancelled
 "verificationUrl": "https://…",     // login only, while waiting_for_user
 "userCode": "ABCD-EFGH",            // login only
 "expiresAt": "…Z",
 "createdAt": "…Z", "updatedAt": "…Z", "finishedAt": null,
 "error": null, "logTail": "…"}      // bounded like job logs
```

`logTail` is raw provider-CLI stdout/stderr, so it is passed through a
credential-redaction filter before it leaves the node: well-known secret
shapes (`sk-…`, `ghp_/gho_/github_pat_…`, `xox?-…`, `AKIA…`, `Bearer
<token>`, and PEM `PRIVATE KEY` blocks) are replaced with `[redacted]`.
The device-code artifacts (`verificationUrl`, `userCode`) are parsed
from the unredacted stream and are never affected.

Errors: 400 unknown provider; 409 `a <action> operation is already
running for <provider>`. Transitions emit `harness.changed` events.

### 2.6 `needs_input` job state + respond endpoint

New **non-terminal** job status `needs_input` (extends the §1.15 set;
only reachable when the provider adapter has `supportsApprovals` and the
job was created with `"interactive": true` — full-auto-in-the-jail stays
the default). While blocked, the job's `timeoutMs` clock is suspended;
a separate `inputTimeoutMs` (default: none — pause indefinitely) can
auto-deny.

Job responses and `jobStatusPayload` gain:

```json
"pendingInput": {                    // null unless status == "needs_input"
  "id": "<uuid>",                     // request id
  "kind": "approval",                // approval|question
  "prompt": "Claude wants to run: rm -rf node_modules",
  "toolName": "Bash",                // optional
  "options": [{"id": "allow", "label": "Allow"},
              {"id": "deny", "label": "Deny"}],   // empty for free-text questions
  "requestedAt": "…Z", "expiresAt": null
}
```

The login probe runs inside the exact provider environment used by jobs. For
Codex and Claude, a confirmed signed-out state directs the operator to run
`relay sync-auth` on the linked Mac; Relay's phone UI only reports readiness
and never collects provider credentials.

**`POST /v1/codex/jobs/:id/respond`**

```json
{"requestId": "<uuid>", "optionId": "allow"}   // or {"requestId": …, "text": "use pnpm instead"}
```

→ 202 with the job response (status returns to `running`). Errors:
404 job; 409 `job is not awaiting input`; 400 `requestId does not match
the pending request` (stale approvals must not apply to a newer prompt);
400 `optionId is not one of the offered options`; 400 `text is required
for question inputs`.

SSE: the job stream emits `needs_input` (payload above) and subsequent
`status` events; the events feed emits `job.needs_input` (drives the
actionable push). Cancel remains valid from `needs_input`.

### 2.7 `GET /v1/meta` — capability negotiation

Authenticated. The app's first call after connect; everything optional is
discoverable here so older/newer app+node pairs degrade gracefully.

```json
{
  "api": "relay-node",
  "apiVersion": 1,                   // contract major (this document)
  "version": "1.0.3",                // relayd build
  "nodeId": "<node-id>", "nodeName": "my-box",
  "listenMode": "tunneled",          // direct|tunneled
  "capabilities": {
    "chat": true, "jobs": true, "threads": true, "fs": true,
    "workspaces": true, "skills": true, "artifacts": true,
    "transcriptions": false,          // false when Azure Speech absent (replaced by on-device transcription in the product app)
    "events": true,
    "resumableSse": {"jobs": true, "events": true, "chat": false},
    "needsInput": true,
    "pairing": true, "devices": true, "harness": true,
    "worktreeHandoff": false
  },
  "providers": [ …same records as GET /v1/harness… ],
  "limits": {
    "maxBodyBytes": 31457280, "maxJobAttachments": 6,
    "maxJobAttachmentBytes": 8388608, "maxJobAttachmentTotalBytes": 18874368,
    "maxTimeoutMs": 14400000, "defaultTimeoutMs": 600000,
    "maxFsReadBytes": 1048576, "maxFsFileBytes": 26214400,
    "maxFsListEntries": 500, "maxJobStreams": 8,
    "responseOutputBytes": 65536, "listOutputBytes": 4096
  }
}
```

Unknown capability keys must be ignored by clients; absent keys mean
`false`. `GET /v1/meta` on a legacy node 404s — the app treats 404 as
"frozen v1 surface only, no additions".

### 2.8 Queue position (small compatible extension)

`jobStatusPayload`, job responses, and `job.state` events gain
`"queuePosition": n` (1-based) while `status == "queued"`, `null`
otherwise — the product plan's "queue with visible position" without a new
endpoint. Additive field; frozen clients ignore it.

### 2.9 `GET /v1/export.tar` — whole-jail workspace export

Implemented (`relayd/src/fsapi.mjs:392`, `serveExportTar`; routed in
`src/additions.mjs`). Streams every readable file under
`workspaceBrowseRoot` as a single tar archive. Any node exposes it; it is the
mechanism behind "export my files".

Auth: the same `authorize()` gate as the rest of the data path (applied
before `handleAdditionRoutes` dispatches to this route, `server.mjs:60`,
`:240`) — no separate credential.

Response: `200`, `content-type: application/x-tar`,
`cache-control: no-store`, `x-content-type-options: nosniff`,
`content-disposition: attachment; filename="relay-workspaces.tar"`. No
`Range` support — the whole archive streams as one response.

Entry selection mirrors `fs/list`'s jail-safe walk (`fsEntryForDirent`):
symlinks that escape `workspaceBrowseRoot` are dropped, and any file that
matches the secret read-denylist (§1.3) is excluded from the archive
**before** `tar` ever sees it — the export can never surface a file that
`fs/file` would 403 on. Only files are added (directories are walked, not
archived as entries).

Size bound: `maxExportBytes` = 512 MiB. The total is computed from `stat()`
sizes and checked **before any response header is written**, so an
oversized jail fails cleanly with `413 export_too_large` instead of dying
partway through an already-started stream.

**Security note — `--null` is load-bearing, not stylistic.** The archive is
built by spawning `tar -cf - -C <workspaceBrowseRoot> --null -T -` and
writing the entry list to the child's stdin (not argv — a large jail can
list more files than a platform's `ARG_MAX` allows). The list is
**NUL-separated**, never newline-separated: both bsdtar and GNU tar treat a
bare `-C` line inside a `-T` file list as a live "change directory"
directive, and workspace filenames are attacker-controlled (only `/` is
illegal in a POSIX filename, so a name can contain an embedded newline).
A newline-joined list lets a crafted filename inject a `-C\n..\n<target>`
directive and walk `tar` outside the jail. `--null` disables that directive
parsing entirely, closing the escape. `--null` alone is not sufficient,
though: a list field that is literally `..` still escapes `-C` on both tar
implementations. What actually makes this safe is that every field is
`entry.path`, derived from an already jail-realpath-contained path — if this
list ever accepts a less-trusted path source, restoring that containment,
not the `--null` flag, is the invariant to re-establish. Do not "simplify"
this to a plain newline-joined list.

Failure handling: a spawn failure or an empty jail can close the tar
child's stdin pipe before the list finishes writing; that surfaces as
`EPIPE`, which is swallowed rather than crashing the daemon (mirrors the
job-stdin guard in `jobs.mjs`). If the client disconnects mid-stream, the
still-running `tar` child is killed.

---

### 2.10 `POST /v1/exec` — run a command on the node

Implemented (`relayd/src/exec.mjs`, `serveExec`; routed in
`src/additions.mjs`). Runs a shell command on the node and returns its
output. Behind the same mTLS `authorize()` gate as the rest of the data
path.

Request: `{"command": "git status", "cwd": "/srv/relay-workspaces/x",
"timeoutMs": 30000}` — `cwd` and `timeoutMs` optional.

Response `200`:

```json
{ "exitCode": 0, "signal": null, "stdout": "...", "stderr": "",
  "truncated": false, "timedOut": false, "durationMs": 84 }
```

A non-zero exit is **not** an HTTP error — the command ran and its result is
the payload. Errors: `400 command is required`, `400 cwd is outside the
workspace root`, `429 too many concurrent commands`.

**Security note — this route is not jailed, and must not be described as if
it were.** The workspace jail (`fsapi`, `workspaces.mjs`) is a *path
containment check*: it resolves a requested path and refuses one that
escapes `workspaceBrowseRoot`. That works because every `fsapi` caller
reaches the filesystem through those helpers. A shell does not. Once the
process exists it can `cd /` and read anything the runtime user can read,
and validating the **starting** directory changes nothing about that. Real
confinement is OS-level — mount namespaces, bubblewrap, a container per
command — and nothing here ships them.

So the boundary here is **authentication**, not the jail:

- A caller reaching this route holds a device certificate issued by this
  node's CA. There is no weaker path in, and there must never be one.
- The blast radius is the runtime user. relayd runs as the non-root `relay`
  user, so a command reaches that user's workspaces and harness
  credentials — not root, not another tenant.
- The `cwd` check is a usability guard that stops a caller *accidentally*
  operating on the wrong tree. It does not stop a determined one leaving it.

Bounds, which are about keeping one command from taking the node down:
`EXEC_MAX_TIMEOUT_MS` 300 s (default 30 s), `EXEC_MAX_OUTPUT_BYTES` 1 MiB
(truncation is reported in `truncated`, never silent), `EXEC_MAX_CONCURRENT`
4 (429 past it — a phone with a stuck retry loop is otherwise a fork bomb).

Two implementation details that are load-bearing:

- **`detached: true`** puts the child in its own process group so the
  timeout kill can target `-pid` and take the whole tree. Without it,
  `bash -c 'sleep 60 & wait'` survives the kill as an orphan holding node
  resources indefinitely.
- **Output past the cap is read and discarded, not unpiped.** A child whose
  stdout blocks on a full pipe never exits, so unpiping would make every
  large-output command report a timeout that did not happen.

Audit (`exec`) records the cwd, the command truncated to 200 characters, its
length, exit code, timeout flag and duration. Output is never audited — it
is the one field guaranteed to contain repository content.

### 2.11 Job timeline (implemented)

Additive. Part 1 shapes are unchanged: everything here is a new optional
field, a new query parameter, a new SSE event name or a new route. A client
that knows none of it sees exactly the Part 1 surface. The normative
description of the events is
`docs/superpowers/specs/2026-10-06-chat-composer-and-transcript.md`, Part 1;
this section is the node's side of it.

**What a timeline is.** The ordered record of one job: the prose the agent
wrote and the steps it took. Stored per job at
`<dataDir>/logs/<jobId>.timeline.ndjson`, append-only, one JSON event per
line. An event's **sequence number** (`seq`) is its 1-based line number. The
file is deleted wherever the job's logs are deleted. Claude Code jobs on the
`stream` transport write one; Kimi and `print`-transport Claude jobs
do not. The runner is told where to write by `RELAY_TIMELINE_PATH` in its
environment.

**Events.** `type` selects the shape. Readers MUST ignore unknown `type`
values and unknown fields.

| `type` | Fields | Meaning |
|---|---|---|
| `text` | `id`, `delta` | Assistant prose. Deltas with one `id` append in order; a new `id` starts after any step. Top-level prose only. |
| `step` | `id`, then any of `kind`, `title`, `summary`, `status`, `parent`, `startedAt`, `endedAt`, `input`, `output`, `outputTruncated`, `exitCode`, `error` | Creates the step on first sight of `id`, then merges field by field. `input` is always sent whole. |
| `step.delta` | `id`, `output` | Appends to a running step's `output`. A later `step` carrying `output` replaces the accumulated text. |
| `usage` | `inputTokens`, `outputTokens` | At most a few per job. |

`kind` is one of `command`, `read`, `edit`, `write`, `search`, `fetch`,
`tool`, `agent`, `reasoning`, `todo` (render an unknown kind as `tool`).
`status` is `running`, `done`, `failed` or `cancelled`. A step still
`running` when its job is terminal was cut short: read it as `cancelled`
(job cancelled or timed out) or `failed` (job failed). `parent` is the `id`
of the enclosing `agent` step. Caps: `summary` 200 characters;
`input.command`, `input.prompt`, `input.diff`, `input.json` 8 KiB each;
`output` 32 KiB per step counting deltas, head and tail kept, with
`outputTruncated: true`. Every string passes the same cleaning as job logs
(ANSI escapes and control characters removed) on its way out.

**Discovery: `timelineEvents`.** The job response (§1.16) in every shape
(`full`, `preview`, `compact`, the `done` SSE payload, and the compact jobs
inside thread detail) gains optional integer `timelineEvents`, the number of
events so far. It is omitted when the job has no timeline; treat absent and
`0` alike and fall back to the log rendering. The count grows while the job
runs, is final once the job is terminal, and survives a daemon restart.

**Live: `GET /v1/codex/jobs/:id/stream?timeline=<n>`.** New optional query
parameter on §1.18: the number of timeline events the client already holds
(`0` for all). Only when it is present, the stream also carries

```
event: timeline
data: {"seq":<n>,"event":{…}}
```

for every event with `seq > n`: first what is already on disk, then each new
event as it is written, in order, all of them before `done`. These messages
have **no `id:` line** and do not advance the stream's event counter, so
`Last-Event-ID` (§2.1) keeps its three-part meaning and describes the log
channels alone; a client resuming a stream sends both `Last-Event-ID` and
`timeline=<last seq it holds>`. There is no page size on the stream. Without
the parameter the stream is byte for byte the §1.18 stream. Errors: 400
`stream offset must be a non-negative integer` for a malformed value.

**Fetch: `GET /v1/codex/jobs/:id/timeline?since=<n>`.** Same auth as every
other job route; 404 `job not found` likewise.

```json
{"jobId":"…","events":[{"seq":41,"event":{"type":"step","id":"s3","status":"done"}}],"next":41,"complete":true}
```

`since` defaults to `0`. `events` are those with `seq > since`, at most 2,000
events or 1 MiB per response; `next` is the cursor for the following request.
`complete` is true when the job is terminal and nothing follows `next`. A job
with no timeline answers `{"events":[],"next":0,"complete":<terminal>}`. A
`since` past the end answers no events and `next` at the end. Errors: 400
`stream offset must be a non-negative integer`.

**History: thread detail (§1.13).** Each message in
`GET /v1/codex/threads/:id` gains optional `steps`: the complete `step`
objects (same fields, `"type":"step"`, no deltas) that happened since the
previous returned message, in order, a sub-agent's steps directly after
their `agent` step with `parent` set. The response gains optional
`trailingSteps` for steps after the last message. Both are omitted when
empty. They are read from the harness's own session transcript, so they
cover turns that did not run through Relay. In history `output` and the
capped `input` fields are cut to 4 KiB, a message carries at most its latest
200 steps, steps beyond the newest 1.5 MiB of detail keep only their row
fields (no `output`, no capped `input` fields; `outputTruncated: true`), step ids are stable across requests but are **not** the ids the
live timeline used for the same turn, and a step whose result the transcript
never recorded is `cancelled` (a later prompt followed it) or `running` (the
transcript ends there).

**Claude Code mapping.** `text_delta` → `text`; a `thinking` block → a
`reasoning` step (Claude Code usually withholds the thought text, so the
step often has no `output`); `tool_use` → a `running` step as soon as the
block opens, updated with `summary` and `input` once the input is complete,
closed by its `tool_result` (`done`, or `failed` on `is_error`); `Agent` or
`Task` → kind `agent`, and every tool call whose `parent_tool_use_id` is
that tool's id is a child step (a sub-agent's prose and thinking are not
emitted; its report is the agent step's `output`); `TodoWrite`, `TaskCreate`
and `TaskUpdate` → `todo`; `mcp__<server>__<tool>` → `tool` with a readable
`title`. `exitCode` is `0` for a foreground command that returned normally
and the code Claude Code reports (`Exit code N`) otherwise; a command that
was refused or blocked has `error` and no `exitCode`.

**Legacy channels.** For a timeline job, stdout is the assistant's prose
(blocks separated by a blank line) and stderr is one `[relay-step] <text>`
line per step (`Running <command>`, `Reading <file>`, `Editing <file>`,
`Writing <file>`, `Searching <pattern>`, `Fetching <url>`, `Agent:
<description>`, `Using <tool>`), plus anything the CLI itself printed.

### 2.12 Git inspection, actions, and persistent worktrees

All routes below validate `path` / `projectPath` through `resolveBrowsePath(..., { kind: "dir" })`
against `CODEX_WORKSPACE_BROWSE_ROOT`, run `git` / `gh` via `execFile` without a shell, and
exclude files matching `CODEX_FS_READ_DENYLIST` from status/diff/discard.

- `GET /v1/codex/git/status?path=<abs-dir>` — returns `{ isGitRepo, repoRoot, branch, baseBranch, ahead, behind, dirty, added, deleted, files, pr }`. Non-git directories inside the jail return `{ isGitRepo: false, repoRoot: null, branch: null, baseBranch: null, ahead: 0, behind: 0, dirty: false, added: 0, deleted: 0, files: [], pr: null }`. `pr` is best-effort via `gh pr view` (2s timeout, cached 30s per repo+branch) and `null` when unavailable.
- `GET /v1/codex/git/diff?path=<abs-dir>&mode=uncommitted|committed|all&file=<rel-path>` — structured unified diff (`{ mode, branch, baseBranch, totalAdded, totalDeleted, truncated, files }`) with hunks/lines capped at 2 MiB / 8,000 lines; `uncommitted` and `all` include synthetic diffs for untracked text files up to 256 KiB (skipping read-denied and binary files).
- `GET /v1/codex/git/commits?path=<abs-dir>&limit=30` — recent commits (`{ branch, commits: [{ sha, shortSha, subject, author, relativeDate, committedAt }] }`).
- `GET /v1/codex/git/commit-diff?path=<abs-dir>&sha=<hex>` — structured diff for one commit (`mode: "commit"`, `sha`). Rejects non-hex SHAs with 400 and unknown commits with 404.
- `GET /v1/codex/git/branches?path=<abs-dir>` — `{ current, baseBranch, branches: [{ name, isCurrent, isRemote, upstream }] }`.
- `POST /v1/codex/git/checkout` (`{ path, branch, create? }`) — validates `branch` (no leading `-`, passes `git check-ref-format --branch`), switches or creates+switches, returns `{ ok: true, branch }`.
- `POST /v1/codex/git/discard` (`{ path, files }`) — restores tracked files or removes untracked files inside `repoRoot`; refuses read-denied (403) or escaping/`..`/`.git` (400) paths before mutating anything. Returns `{ ok: true, discarded }`.
- `POST /v1/codex/git/commit` (`{ path, message, stageAll?, push? }`) — stages all by default, commits (using a fallback identity only when `user.name`/`user.email` are unset), optionally pushes without `--force`, returns `{ ok: true, sha, shortSha, branch, pushed }`.
- `GET /v1/codex/worktrees?path=<abs-dir>` — parses `git worktree list --porcelain`, filters to entries inside the browse root, returns `{ repoRoot, worktrees: [{ path, name, head, branch, isMain, isManaged, dirty, added, deleted }] }`.
- `POST /v1/codex/worktrees` (`{ projectPath, name?, branch?, baseBranch?, action?: "branch-off"|"checkout" }`) — creates a persistent managed worktree under `<repoRoot>/.relay/worktrees/<slug>` with pre-mutation symlink containment verification and post-creation realpath verification. Returns `201 { worktree: { path, name, branch, isMain: false, isManaged: true } }`.
- `DELETE /v1/codex/worktrees` and `POST /v1/codex/worktrees/remove` (`{ path, force? }`) — removes a managed worktree and prunes git metadata. Refuses the main checkout and any path outside `<repoRoot>/.relay/worktrees/` (403); refuses dirty worktrees unless `force: true` (409). Returns `{ ok: true, removed }`.

### 2.13 `POST /v1/codex/narration` — car mode's spoken lines (implemented)

Car mode decides when to speak and gathers the facts; this writes the words
(`src/narration.mjs`). Same gate as chat. Request:

```json
{
  "instructions": "You are the voice of Claude Code…",  // required, ≤ 4,000 chars: the system prompt
  "prompt": "Notes on the work: …"                      // required, ≤ 12,000 chars: notes and the ask
}
```

`200 {"text": "…", "model": "haiku", "durationMs": 1400}`; `text` is at most
600 characters. Errors: 400 (a part missing), 413 (too long), 429 (two lines
already being written), 502 (one failed call), 503 (this machine cannot
narrate: Claude Code missing, signed out, or too old for the flags below),
504 (no line within `RELAYD_NARRATION_TIMEOUT_MS`, default 15 s). A node
without the route answers the generic 404; the app then uses its own words.

Each line is one `claude --print --model haiku --output-format json` on the
user's subscription, in the runner home with a Claude job's environment (so
no Bedrock), with `--tools ""`, `--strict-mcp-config` and no servers,
`--setting-sources ""`, `--disable-slash-commands`,
`--no-session-persistence` and the instructions as `--system-prompt`, in an
empty `<CODEX_DATA_DIR>/narration` folder. The notes go on stdin. Thinking is
off (`MAX_THINKING_TOKENS=0`) and non-essential startup traffic skipped: with
both on, a line took about 11 s rather than 1.5 s. `RELAYD_NARRATION_MODEL`
overrides the model. Each line appends a `narration_written` audit row with
its model and duration, never its words.

---

## Part 3 — Ambiguities & inconsistencies found during the freeze

- **A1 — `workspaceCount` undercounts.** `healthPayload` reports
  `workspaces.size` (static registry only, 1588), while
  `GET /v1/codex/workspaces` returns static ∪ dynamic. A client comparing
  the two sees a mismatch after any `workspaces/select`.
- **A2 — job list has no pagination.** `GET /v1/codex/jobs` supports only
  `limit` (max 200) with no offset/cursor and no `truncated` flag —
  history beyond the newest 200 jobs is unreachable via the API (contrast
  with `fs/list`, which has offset/limit/total/truncated).
- **A3 — `workspace-dirs` truncates silently.** The listing stops at
  `CODEX_MAX_WORKSPACE_DIR_ENTRIES` (100) and search recursion at depth 8
  with no indicator in the response (552–596). `fs/list` is the corrected
  design; `workspace-dirs` is frozen for the legacy client (golden test).
- **A4 — method mismatch = 404, never 405.** e.g. `DELETE
  /v1/codex/jobs/:id` or `GET …/cancel` fall through to `not found`
  (1560–1577). Frozen as-is; the conformance suite should assert 404.
- **A5 — `prompt` is unbounded in every job response shape,** including
  `compact` list entries (4823): a 30 MiB prompt echoes back in
  `GET /v1/codex/jobs`. Log fields are bounded; the prompt is not.
- **A6 — `error` field inconsistency.** `toJobResponse.error` is `""`
  when absent (4846) while `jobStatusPayload.error` is `null` (4418);
  thread summaries use `null`. Clients must accept both.
- **A7 — path exposure asymmetry.** `attachments[].path` exposes
  runner-local paths (deliberate — the prompt manifest references them,
  2781–2787) while `artifacts[]` strips `path` from public responses
  (4897–4909). Worth an explicit statement in v1 docs rather than an
  accident.
- **A8 — `isSafeJobId` is looser than UUID.** `/^[a-f0-9-]{36}$/`
  (1598) accepts any 36-char hex/hyphen arrangement. Harmless (ids are
  server-minted) but the conformance suite should not assert stricter.
- **A9 — chat error grammar.** On upstream failure mid-stream the server
  emits `error` and ends without `done` (1751–1757); on abort it emits
  nothing. Clients must treat stream close without `done` as failure.
- **A10 — codex chat is not incremental.** The whole answer arrives as
  one `delta` (1962–1967). Grammar-compatible with streaming clients but
  worth documenting so UX doesn't assume token streaming.
- **A11 — dev proxy split-brain.** In proxy mode `health/ui/models/chat`
  are served locally while the rest forwards (route order 1406–1425), and
  DELETE is never forwarded — thread deletion hits the local instance.
  Acceptable for a dev tool; must not survive into the relayd router.
- **A12 — `POST /v1/codex/jobs/:id` (no action) is unreachable** by the
  `jobMatch` regex path since only GET (detail) and POST+cancel are
  handled; a bare POST 404s. Fine, but the regex accepting `(?:\/(cancel))?`
  invites accidental widening in a port — the conformance suite pins it.
- **A13 — timeout clamp is silent.** `timeoutMs` below 1000 or above
  `CODEX_MAX_TIMEOUT_MS` is clamped, not rejected (2370); only
  non-positive/non-numeric values 400. Freeze as-is.
- **A14 — `GET /v1/codex/sessions` vs threads overlap.** Threads is a
  strict superset (sessions ∪ jobs ∪ chats). The iOS app uses threads;
  sessions survives for the legacy UI. Candidate for deprecation in v2,
  kept frozen in v1.

---

## Conformance notes

- Baseline suite: `relay-server/codex-api-deploy/server.test.mjs` —
  63 `node:test` tests spawning the real server on a loopback port with
  fake harness binaries. W0 promotes this file into an
  implementation-agnostic suite (parameterize the base URL; keep the fake
  binaries) so the Node relayd and the later Go port run identically
  against this document.
- Anything in Part 1 is frozen: a change that alters any documented shape,
  status code, header, ordering, bound, or SSE grammar is a breaking
  change and requires a v2 route, not an edit here.
- Part 2 additions are additive-only: new routes, new event names, new
  optional fields. Frozen clients must keep working against a node that
  implements all of Part 2.
