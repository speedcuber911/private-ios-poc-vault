import Foundation

enum CodexClientError: Error, LocalizedError {
    case httpFailure(Int, String?)
    case emptyResponse
    case invalidEndpoint(URL)

    var statusCode: Int? {
        guard case .httpFailure(let statusCode, _) = self else {
            return nil
        }
        return statusCode
    }

    /// A plain 404 from the server's route fallback, rather than a resource-specific
    /// error such as "job not found" or "preview not found". This lets newer apps
    /// remain usable while a linked computer is still running an older Relay API.
    var isGenericRouteNotFound: Bool {
        guard case .httpFailure(404, let message) = self else { return false }
        return relaySharedContract.isGenericRouteNotFound(statusCode: 404, message: message)
    }

    var errorDescription: String? {
        switch self {
        case .httpFailure(let statusCode, let message):
            if let message, !message.isEmpty {
                return "Codex request failed with HTTP \(statusCode): \(message)"
            }
            return "Codex request failed with HTTP \(statusCode)."
        case .emptyResponse:
            return "Codex returned an empty response."
        case .invalidEndpoint(let url):
            return "Codex endpoint is invalid: \(url.absoluteString)"
        }
    }
}

struct CodexChatMessage: Codable, Hashable {
    let role: String
    let content: String
}

struct CodexChatRequest: Encodable {
    let provider: String
    let model: String
    let threadId: String?
    let messages: [CodexChatMessage]
    let options: CodexModelOptions?
    /// Folder scope for workspace-scoped chat. Encoded only when non-nil (synthesized
    /// Encodable omits nil optionals) so existing global-chat behavior is unchanged.
    let workspaceId: String?

    init(
        provider: String,
        model: String,
        threadId: String?,
        messages: [CodexChatMessage],
        options: CodexModelOptions?,
        workspaceId: String? = nil
    ) {
        self.provider = provider
        self.model = model
        self.threadId = threadId
        self.messages = messages
        self.options = options
        self.workspaceId = workspaceId
    }
}

enum CodexChatEvent: Hashable {
    case meta(threadId: String, model: String?, provider: String?)
    case delta(String)
    case usage(input: Int?, output: Int?)
    case done(String?)
    case error(String)
}

enum RelayMachineStatsStreamEvent {
    case snapshot(RelayMachineStats)
    case sample(RelayMachineStats)
}

/// Incremental SSE line parser. The decode step is injected so the same accumulation
/// logic serves both the chat stream (`CodexChatEvent`) and the job stream
/// (`CodexJobStreamEvent`). A decode returning nil drops the event (unknown/heartbeat).
///
/// An event is dispatched by the blank line that ends it. The parser must be fed
/// every line, blank ones included: `URLSession.AsyncBytes.lines` drops blank
/// lines, so a stream read through it only learns an event is complete when the
/// next one starts, and the newest event — the step running right now — stays
/// hidden. Streams go through `CodexSSEDecoder`, which splits lines itself.
struct CodexSSELineParser<Event> {
    private var event = ""
    private var data = ""
    private let decode: (String, String) -> Event?

    init(decode: @escaping (String, String) -> Event?) {
        self.decode = decode
    }

    mutating func ingest(_ line: String) -> [Event] {
        if line.isEmpty {
            return flush()
        }

        if line.hasPrefix("event:") {
            let pending = flush()
            event = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            return pending
        }

        if line.hasPrefix("data:") {
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if data.isEmpty {
                data = payload
            } else {
                data += "\n\(payload)"
            }
        }

        return []
    }

    mutating func finish() -> [Event] {
        flush()
    }

    private mutating func flush() -> [Event] {
        guard !event.isEmpty else {
            data = ""
            return []
        }
        let decoded = decode(event, data)
        event = ""
        data = ""
        guard let decoded else { return [] }
        return [decoded]
    }
}

/// Splits a byte stream into lines and keeps the blank ones, which is the whole
/// point: a blank line is what ends an SSE event. Accepts LF, CRLF and CR.
struct CodexSSELineSplitter {
    private var buffer: [UInt8] = []
    private var lastWasCarriageReturn = false

    /// The line this byte completed, or nil while one is still being read.
    mutating func ingest(_ byte: UInt8) -> String? {
        switch byte {
        case 0x0A:
            if lastWasCarriageReturn {
                lastWasCarriageReturn = false
                return nil
            }
            return take()
        case 0x0D:
            lastWasCarriageReturn = true
            return take()
        default:
            lastWasCarriageReturn = false
            buffer.append(byte)
            return nil
        }
    }

    /// A final line the stream ended without terminating.
    mutating func finish() -> String? {
        buffer.isEmpty ? nil : take()
    }

    private mutating func take() -> String {
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: true)
        return line
    }
}

/// Bytes in, events out: each event is returned by the byte that completes it.
struct CodexSSEDecoder<Event> {
    private var splitter = CodexSSELineSplitter()
    private var parser: CodexSSELineParser<Event>

    init(decode: @escaping (String, String) -> Event?) {
        parser = CodexSSELineParser(decode: decode)
    }

    mutating func ingest(_ byte: UInt8) -> [Event] {
        guard let line = splitter.ingest(byte) else { return [] }
        return parser.ingest(line)
    }

    mutating func ingest<Bytes: Sequence>(_ bytes: Bytes) -> [Event] where Bytes.Element == UInt8 {
        var events: [Event] = []
        for byte in bytes {
            events.append(contentsOf: ingest(byte))
        }
        return events
    }

    mutating func finish() -> [Event] {
        var events: [Event] = []
        if let line = splitter.finish() {
            events.append(contentsOf: parser.ingest(line))
        }
        events.append(contentsOf: parser.finish())
        return events
    }
}

extension CodexSSELineParser where Event == CodexChatEvent {
    /// Chat-stream parser with the original chat decode step.
    init() {
        self.init(decode: { CodexClient.decodeSSE(event: $0, data: $1) })
    }
}

enum CodexDiagnostics {
    /// An error as its domain and code: enough to tell a timeout from a lost
    /// connection, without a page of user-info in every log line.
    static func brief(_ error: Error) -> String {
        if case CodexClientError.httpFailure(let status, _) = error { return "http \(status)" }
        let underlying = error as NSError
        return "\(underlying.domain) \(underlying.code)"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static func log(_ event: String, fields: [String: String] = [:]) {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }

        let url = documentsURL.appendingPathComponent("codex-diagnostics.jsonl")
        var payload = fields
        payload["event"] = event
        payload["timestamp"] = ISO8601DateFormatter().string(from: Date())

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")

        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }
}

/// A latency budget for one list request that must not hold a screen.
///
/// Every existing call passes none and keeps the client's defaults: a 45-second
/// request timeout and, when the machine looks unreachable, the wake cycle
/// (power on, wait for AWS, wait for `/healthz` — up to two and a half
/// minutes). A list that polls every few seconds wants neither: a machine that
/// has gone quiet should fail that call in seconds so the screen can say so,
/// and a poll should never be what powers a machine on.
struct CodexRequestBudget: Equatable {
    /// Seconds the request may sit idle before URLSession fails it.
    var timeout: TimeInterval
    /// Whether an unreachable machine starts the wake cycle before the call
    /// gives up.
    var allowsMachineWake: Bool

    /// Background list polls (the Chats list and the completion monitor).
    static let listPoll = CodexRequestBudget(timeout: 12, allowsMachineWake: false)
    /// Status a screen loads just by being opened (Settings' agent list).
    static let statusRead = CodexRequestBudget(timeout: 12, allowsMachineWake: false)
}

final class CodexClient: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    /// The node this client talks to. Mutable so adopting a trial machine can
    /// repoint every store that already holds this client (chat, status feed,
    /// browser) without rebuilding them and losing in-flight state; guarded by a
    /// lock because requests are issued from arbitrary tasks.
    var baseURL: URL {
        baseURLLock.lock()
        defer { baseURLLock.unlock() }
        return storedBaseURL
    }

    private var storedBaseURL: URL
    private let baseURLLock = NSLock()
    private let identityStore: ClientIdentityStore
    private let powerClient: RelayMachinePowering
    private let encoder = JSONEncoder()
    private let decoder = CodexClient.makeDecoder()
    private let wakeLock = NSLock()
    private var wakeTask: Task<Void, Error>?
    /// Called with `true` when a request finds the machine down and starts it,
    /// and with `false` when that wake is over. The power switch is drawn from
    /// a model that did not issue this start, and EC2 goes on answering
    /// `stopped` for its first seconds, so without this it would show Off for
    /// a machine the app itself is bringing up. Set once, at launch.
    var onMachineWake: (@Sendable (Bool) -> Void)?
    private var didFetchPowerCredential = false
    /// EC2 says the machine is off or starting (the app's power model, via
    /// `setMachineKnownDown`). Guarded by `wakeLock`.
    private var machineKnownDown = false

    /// A request that may wake the machine then goes straight to the wake
    /// cycle, instead of first spending its whole timeout on a machine that
    /// cannot answer.
    func setMachineKnownDown(_ isDown: Bool) {
        wakeLock.lock()
        machineKnownDown = isDown
        wakeLock.unlock()
    }

    private var isMachineKnownDown: Bool {
        wakeLock.lock()
        defer { wakeLock.unlock() }
        return machineKnownDown
    }

    /// The exact decoder every node response goes through. Exposed so tests can
    /// decode fixtures the way the client will, instead of keeping a second
    /// configuration that can silently drift from this one.
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }

            let value = try container.decode(String.self)
            if let date = CodexClientDateParser.parse(value) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected an ISO-8601 date, got \(value)."
            )
        }
        return decoder
    }

    private lazy var session: URLSession = makeSession(resourceTimeout: 60)

    /// How long one event stream may stay open. `timeoutIntervalForResource` is a
    /// wall-clock cap on the whole response, so the 60 seconds that suit a
    /// request also cut every stream at one minute, however lively it is. A
    /// stream is bounded by its idle timeout instead (the machine heartbeats),
    /// and by this, which only has to outlast the longest run.
    static let streamResourceTimeout: TimeInterval = 24 * 60 * 60

    /// Event streams (chat, job, terminal, machine stats) get their own session
    /// so they can outlive a minute. It is built by the same factory with the
    /// same delegate, so server trust is pinned and the client identity is
    /// offered exactly as on every other request.
    private lazy var streamSession: URLSession = makeSession(resourceTimeout: Self.streamResourceTimeout)

    private func makeSession(resourceTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // TLS 1.2 ceiling, and it is mTLS that needs it — not a downgrade for
        // its own sake.
        //
        // A trial machine requires a client certificate. Against TLS 1.3 the
        // phone held exactly the right identity (`trial-device`, issued by the
        // CA the machine names as its only acceptable one) and URLSession never
        // asked for it: the ONLY challenge delivered was
        // NSURLAuthenticationMethodServerTrust, and the handshake then died
        // with -1200 — the same failure the machine gives a client that sends
        // no certificate at all (verified against it: no certificate resets
        // immediately, a wrong-CA certificate hangs; the phone reset in ~1s).
        //
        // The difference is where the certificate request sits in the
        // handshake. In TLS 1.2 it arrives before the server is done, so
        // URLSession has a point at which it can ask the delegate. In TLS 1.3
        // it arrives in the server's final flight and the client must answer
        // straight away — and no client-certificate challenge is raised.
        //
        // TLS 1.2 with a pinned CA and a required client certificate is what
        // this app has always used against a personal install; the security
        // property is unchanged, and mTLS is still enforced by the machine.
        // No TLS ceiling. One was set while chasing the missing
        // client-certificate challenge, on the theory that TLS 1.3 delivers
        // the certificate request too late for URLSession to ask the delegate.
        // That was wrong — the challenge was suppressed by answering server
        // trust with `.useCredential`, not by the protocol version — so the
        // cap fixed nothing and left a constraint nobody had reason to want.
        // URLSession's 60-second default is far too long for a machine that is
        // simply not there. Losing a trial (sign-out, or the server answering
        // `no_trial`) reverts the app to the personal install's configured base
        // URL — which for a trial-only user can be a host that no longer
        // exists. That produced a spinner that sat for a full minute before
        // saying "the request timed out", with no indication of which machine
        // was being waited on. Fifteen seconds is well past a slow mobile
        // round-trip to a live node and short enough to report rather than
        // hang. `timeoutIntervalForResource` still bounds long file listings.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = resourceTimeout
        // Needed so `registerClientCredential` has somewhere to put the
        // identity that this session will actually consult. An ephemeral
        // configuration gets its own private store, which nothing outside the
        // session can reach, and `session.configuration` hands back a copy —
        // so a credential registered after the session exists would go
        // nowhere.
        configuration.urlCredentialStorage = URLCredentialStorage.shared
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    init(
        baseURL: URL,
        identityStore: ClientIdentityStore,
        powerClient: RelayMachinePowering? = nil
    ) {
        self.storedBaseURL = baseURL
        self.identityStore = identityStore
        self.powerClient = powerClient ?? RelayPowerClient(baseURL: AppConfiguration.authBaseURL)
        super.init()
        CodexDiagnostics.log("codex_client_init", fields: [
            "baseURL": baseURL.absoluteString,
            "hasClientIdentity": String(identityStore.hasStoredIdentity)
        ])
        registerClientCredential(for: baseURL)
    }

    /// Pre-registers the client identity for a machine, instead of waiting to
    /// be asked for it.
    ///
    /// A trial machine requires a client certificate, and against one iOS never
    /// raises `NSURLAuthenticationMethodClientCertificate` at all: the only
    /// challenge delivered is the server-trust one, and once that is answered
    /// with `.useCredential` — which pinning a private CA requires — the
    /// handshake ends with -1200, the machine's signature for a client that
    /// sent no certificate. The same build against a publicly-trusted host,
    /// where trust is left to `.performDefaultHandling`, does get the
    /// client-certificate challenge. Waiting to be asked therefore cannot work
    /// wherever the CA is pinned.
    ///
    /// A default credential on the protection space is the supported way to
    /// supply one unprompted. The challenge handler stays exactly as it is:
    /// it remains correct for hosts that do ask, and this is scoped to one
    /// host and port, so no other server can be handed this identity.
    private func registerClientCredential(for baseURL: URL) {
        guard let host = baseURL.host, let credential = identityStore.credential() else {
            CodexDiagnostics.log("codex_client_credential_registration", fields: [
                "host": baseURL.host ?? "",
                "registered": "false"
            ])
            return
        }
        let port = baseURL.port ?? (baseURL.scheme == "http" ? 80 : 443)
        let space = URLProtectionSpace(
            host: host,
            port: port,
            protocol: baseURL.scheme,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodClientCertificate
        )
        URLCredentialStorage.shared.setDefaultCredential(credential, for: space)
        CodexDiagnostics.log("codex_client_credential_registration", fields: [
            "host": host,
            "port": String(port),
            "registered": "true",
            "identity": identityStore.storedIdentityDescription
        ])
    }

    /// Repoints this client at another node (trial adoption, or reverting to the
    /// personal install when a trial is deleted). The `URLSession` is kept: it is
    /// ephemeral and per-host, so nothing from the previous node leaks into the
    /// new one, and no store holding this client has to be rebuilt.
    func retarget(baseURL: URL) {
        baseURLLock.lock()
        let didChange = storedBaseURL != baseURL
        storedBaseURL = baseURL
        baseURLLock.unlock()

        guard didChange else { return }
        CodexDiagnostics.log("codex_client_retarget", fields: [
            "baseURL": baseURL.absoluteString
        ])
        registerClientCredential(for: baseURL)
    }

    var hasClientIdentity: Bool {
        identityStore.hasStoredIdentity
    }

    func fetchModels(budget: CodexRequestBudget? = nil) async throws -> [CodexModelDescriptor] {
        let data = try await perform(path: "/v1/codex/models", timeout: budget?.timeout,
                                     allowWake: budget?.allowsMachineWake ?? true)
        return try decoder.decode(CodexListEnvelope<CodexModelDescriptor>.self, from: data).values
    }

    /// Provider installation and authentication state from the linked computer.
    /// relayd evaluates this under the same HOME/CODEX_HOME used for real tasks.
    func fetchHarnesses() async throws -> [RelayHarnessStatus] {
        try await fetchHarnesses(budget: nil)
    }

    /// `budget` is for a screen that only reports on the machine (Settings):
    /// reading which agents are signed in must not be what powers it on.
    func fetchHarnesses(budget: CodexRequestBudget?) async throws -> [RelayHarnessStatus] {
        let data = try await perform(
            path: "/v1/harness",
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        return try decoder.decode(CodexListEnvelope<RelayHarnessStatus>.self, from: data).values
    }

    // MARK: Direct provider login (harness login ops)

    /// Start the provider CLI's own login flow on the machine
    /// (`POST /v1/harness/:provider/login`). The returned op surfaces the
    /// provider's public sign-in URL (and user code, when the provider uses
    /// one) as the CLI prints them; poll `fetchHarnessOp` for progress.
    func startHarnessLogin(provider: CodexProvider) async throws -> RelayHarnessOp {
        let data = try await perform(
            path: "/v1/harness/\(Self.pathComponent(provider.rawValue))/login",
            method: "POST",
            body: Data("{}".utf8)
        )
        return try decoder.decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    func fetchHarnessOp(id: String) async throws -> RelayHarnessOp {
        let data = try await perform(path: "/v1/harness/ops/\(Self.pathComponent(id))")
        return try decoder.decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    func fetchHarnessOps(limit: Int = 50) async throws -> [RelayHarnessOp] {
        let data = try await perform(
            path: "/v1/harness/ops",
            queryItems: [URLQueryItem(name: "limit", value: String(limit))]
        )
        return try decoder.decode(CodexListEnvelope<RelayHarnessOp>.self, from: data).values
    }

    /// Deliver the code the user pasted from the provider's sign-in page to
    /// the login CLI's stdin. The text is a credential: relayd writes it to
    /// the CLI and keeps it out of logs on both sides.
    func sendHarnessLoginInput(id: String, text: String) async throws -> RelayHarnessOp {
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        let data = try await perform(path: "/v1/harness/ops/\(Self.pathComponent(id))/input", method: "POST", body: body)
        return try decoder.decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    /// Replay the provider's localhost OAuth callback — captured by the in-app
    /// sign-in browser — against the CLI's login server on the machine, where
    /// that server actually listens.
    func forwardHarnessLoginCallback(id: String, url: URL) async throws -> RelayHarnessOp {
        let body = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString])
        let data = try await perform(path: "/v1/harness/ops/\(Self.pathComponent(id))/callback", method: "POST", body: body)
        return try decoder.decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    func cancelHarnessOp(id: String) async throws -> RelayHarnessOp {
        let data = try await perform(path: "/v1/harness/ops/\(Self.pathComponent(id))/cancel", method: "POST", body: Data("{}".utf8))
        return try decoder.decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    /// Registered workspaces on the machine. The direct-login fallback needs one
    /// only as the mount point for a terminal session; any registered id works.
    func fetchCodexWorkspaces(budget: CodexRequestBudget? = nil) async throws -> [CodexWorkspace] {
        let data = try await perform(path: "/v1/codex/workspaces", timeout: budget?.timeout,
                                     allowWake: budget?.allowsMachineWake ?? true)
        return try decoder.decode(CodexListEnvelope<CodexWorkspace>.self, from: data).values
    }

    /// One bounded command on the machine (`POST /v1/exec`). Used by the
    /// direct-login fallback to replay a captured localhost OAuth callback and
    /// to clear stale login processes on machines that predate the harness
    /// login-op input/callback routes.
    func execCommand(_ command: String, timeoutMs: Int? = nil) async throws -> CodexExecResult {
        var payload: [String: Any] = ["command": command]
        if let timeoutMs { payload["timeoutMs"] = timeoutMs }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await perform(path: "/v1/exec", method: "POST", body: body)
        return try decoder.decode(CodexExecResult.self, from: data)
    }

    /// One line for car mode to say, written on the machine by Claude Haiku
    /// (`POST /v1/codex/narration`). Never wakes a sleeping machine: a line is
    /// only worth having now, and car mode has its own words to fall back on.
    func narrate(instructions: String, prompt: String, timeout: TimeInterval = 10) async throws -> String {
        struct Narration: Decodable { let text: String }
        let body = try JSONSerialization.data(withJSONObject: ["instructions": instructions, "prompt": prompt])
        let data = try await perform(
            path: "/v1/codex/narration",
            method: "POST",
            body: body,
            timeout: timeout,
            allowWake: false
        )
        return try decoder.decode(Narration.self, from: data).text
    }

    /// Discover the skills actually installed for one harness on the linked computer.
    /// The endpoint is provider-scoped so a Claude skill can never leak into a Codex run
    /// (or vice versa), and the returned descriptor contains no runner-local paths.
    func fetchSkills(provider: CodexProvider, workspaceID: String? = nil) async throws -> [CodexSkillDescriptor] {
        var queryItems = [URLQueryItem(name: "provider", value: provider.rawValue)]
        if let workspaceID = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines), !workspaceID.isEmpty {
            queryItems.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        let data = try await perform(
            path: "/v1/codex/skills",
            queryItems: queryItems
        )
        return try decoder.decode(CodexListEnvelope<CodexSkillDescriptor>.self, from: data).values
    }

    func fetchWorkspaceDirectories(path: String? = nil, query: String? = nil) async throws -> CodexWorkspaceDirectoryListing {
        var queryItems: [URLQueryItem] = []
        if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            queryItems.append(URLQueryItem(name: "path", value: path))
        }
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            queryItems.append(URLQueryItem(name: "q", value: query))
        }

        let data = try await perform(path: "/v1/codex/workspace-dirs", queryItems: queryItems)
        return try decoder.decode(CodexWorkspaceDirectoryListing.self, from: data)
    }

    /// Bounded listing of one directory in the workspace jail (`GET /v1/codex/fs/list`).
    /// Returns dirs first then files, with pagination metadata (`offset`/`limit`/`total`/`truncated`).
    func fetchDirectory(path: String? = nil, offset: Int? = nil, limit: Int? = nil) async throws -> CodexWorkspaceDirectoryListing {
        var queryItems: [URLQueryItem] = []
        if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            queryItems.append(URLQueryItem(name: "path", value: path))
        }
        if let offset {
            queryItems.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        if let limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }

        let data = try await perform(path: "/v1/codex/fs/list", queryItems: queryItems)
        return try decoder.decode(CodexWorkspaceDirectoryListing.self, from: data)
    }

    /// Raw bytes of one file in the workspace jail (`GET /v1/codex/fs/file`), optionally a
    /// byte range. `truncated` comes from the 206 status / `Content-Range` response header,
    /// never from byte-count inference.
    func fetchFile(
        path: String,
        range: ClosedRange<Int64>? = nil
    ) async throws -> (data: Data, contentType: String?, truncated: Bool) {
        var headers: [String: String] = [:]
        if let range {
            headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound)"
        }

        let (data, response) = try await performWithResponse(
            path: "/v1/codex/fs/file",
            queryItems: [URLQueryItem(name: "path", value: path)],
            accept: "*/*",
            additionalHeaders: headers
        )

        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.trimmedNonEmpty
        let truncated = response.statusCode == 206
            || response.value(forHTTPHeaderField: "Content-Range")?.trimmedNonEmpty != nil
        return (data, contentType, truncated)
    }

    /// Absolute URL of the raw-file endpoint for one jail file, used when a document is
    /// rendered by the authenticated web view (PDF/HTML) instead of fetched as bytes.
    /// Same `/v1/codex/fs/file` route as `fetchFile`; the web view supplies the client
    /// identity through its own certificate-challenge handler.
    /// Branch and `+`/`−` line counts for a jailed file or folder
    /// (`GET /v1/codex/fs/git`). An empty path asks about the browse root.
    func fetchGitStatus(path: String?) async throws -> RelayGitStatus {
        var queryItems: [URLQueryItem] = []
        if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            queryItems.append(URLQueryItem(name: "path", value: path))
        }
        let data = try await perform(path: "/v1/codex/fs/git", queryItems: queryItems)
        return try decoder.decode(RelayGitStatus.self, from: data)
    }

    func fileWebViewURL(path: String) -> URL? {
        let url = endpoint(
            path: "/v1/codex/fs/file",
            queryItems: [URLQueryItem(name: "path", value: path)]
        )
        guard url.scheme != nil, url.host != nil else { return nil }
        return url
    }

    func selectWorkspace(path: String) async throws -> CodexWorkspace {
        let body = try encoder.encode(CodexSelectWorkspaceRequest(path: path))
        let data = try await perform(path: "/v1/codex/workspaces/select", method: "POST", body: body)
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexWorkspace.self, from: data)
    }

    func createWorkspace(parentPath: String, name: String) async throws -> CodexWorkspace {
        let body = try encoder.encode(CodexCreateWorkspaceRequest(parentPath: parentPath, name: name))
        let data = try await perform(path: "/v1/codex/workspaces/create", method: "POST", body: body)
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexWorkspace.self, from: data)
    }

    /// `budget` is for list polls that must not hold a screen (Chats); nil keeps
    /// the client defaults every other caller relies on.
    func fetchJobs(
        provider: CodexProvider? = nil,
        workspaceID: String? = nil,
        limit: Int = 50,
        budget: CodexRequestBudget? = nil
    ) async throws -> [CodexJob] {
        var queryItems = [
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let workspaceID, !workspaceID.isEmpty {
            queryItems.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        appendProvider(provider, to: &queryItems)

        let data = try await perform(
            path: "/v1/codex/jobs",
            queryItems: queryItems,
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        return try decoder.decode(CodexListEnvelope<CodexJob>.self, from: data).values
    }

    /// `budget` is for list polls that must not hold a screen (Chats); nil keeps
    /// the client defaults every other caller relies on.
    func fetchThreads(
        provider: CodexProvider? = nil,
        workspaceID: String? = nil,
        limit: Int = 50,
        budget: CodexRequestBudget? = nil
    ) async throws -> [CodexThread] {
        var queryItems = [
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let workspaceID, !workspaceID.isEmpty {
            queryItems.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        appendProvider(provider, to: &queryItems)

        let data = try await perform(
            path: "/v1/codex/threads",
            queryItems: queryItems,
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        return try decoder.decode(CodexListEnvelope<CodexThread>.self, from: data).values
    }

    func fetchThreadDetail(
        sessionID: String,
        workspaceID: String? = nil,
        provider: CodexProvider? = nil
    ) async throws -> CodexThreadDetail {
        var queryItems: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty {
            queryItems.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        appendProvider(provider, to: &queryItems)

        let data = try await perform(path: "/v1/codex/threads/\(Self.pathComponent(sessionID))", queryItems: queryItems)
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexThreadDetail.self, from: data)
    }

    func fetchSubagentDetail(parentSessionID: String, agentID: String, provider: CodexProvider) async throws -> CodexThreadDetail {
        let data = try await perform(
            path: "/v1/codex/threads/\(Self.pathComponent(parentSessionID))/subagents/\(Self.pathComponent(agentID))",
            queryItems: [URLQueryItem(name: "provider", value: provider.rawValue)]
        )
        guard !data.isEmpty else { throw CodexClientError.emptyResponse }
        return try decoder.decode(CodexThreadDetail.self, from: data)
    }

    func deleteThread(sessionID: String, workspaceID: String?, provider: CodexProvider? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let workspaceID, !workspaceID.isEmpty {
            queryItems.append(URLQueryItem(name: "workspaceId", value: workspaceID))
        }
        appendProvider(provider, to: &queryItems)

        _ = try await perform(
            path: "/v1/codex/threads/\(Self.pathComponent(sessionID))",
            method: "DELETE",
            queryItems: queryItems
        )
    }

    func createJob(_ request: CodexCreateJobRequest) async throws -> CodexCreateJobResponse {
        try await createJob(request, expectedBaseURL: nil)
    }

    /// A companion command must stay on the machine whose catalog it displayed,
    /// even if the phone retargets while the async call is being scheduled.
    func createJob(_ request: CodexCreateJobRequest, expectedBaseURL: URL?) async throws -> CodexCreateJobResponse {
        let data = try encoder.encode(request)
        let responseData = try await perform(path: "/v1/codex/jobs", method: "POST", body: data, expectedBaseURL: expectedBaseURL)
        guard !responseData.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexCreateJobResponse.self, from: responseData)
    }

    func fetchApprovals(
        jobID: String? = nil,
        pendingOnly: Bool = false,
        budget: CodexRequestBudget? = nil
    ) async throws -> [CodexApproval] {
        var query: [URLQueryItem] = []
        if let jobID { query.append(URLQueryItem(name: "jobId", value: jobID)) }
        if pendingOnly { query.append(URLQueryItem(name: "status", value: "pending")) }
        let data = try await perform(
            path: "/v1/codex/approvals",
            queryItems: query,
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        return try decoder.decode(CodexListEnvelope<CodexApproval>.self, from: data).values
    }

    /// Approval inboxes were added after the first Relay job API. An older linked
    /// computer answers its route fallback with a generic 404; that means there is
    /// no inbox to show, not that loading the otherwise-valid Sessions screen failed.
    func fetchPendingApprovalsIfSupported(budget: CodexRequestBudget? = nil) async throws -> [CodexApproval] {
        do {
            return try await fetchApprovals(pendingOnly: true, budget: budget)
        } catch let error as CodexClientError where error.isGenericRouteNotFound {
            return []
        }
    }

    func decideApproval(
        id: String,
        decision: CodexApprovalDecision,
        message: String? = nil,
        answers: [String: String]? = nil
    ) async throws -> CodexApproval {
        try await decideApproval(id: id, decision: decision, message: message, answers: answers, expectedBaseURL: nil)
    }

    /// `answers` is keyed by question text and only applies to a question.
    func decideApproval(
        id: String,
        decision: CodexApprovalDecision,
        message: String? = nil,
        answers: [String: String]? = nil,
        expectedBaseURL: URL?
    ) async throws -> CodexApproval {
        let payload = CodexApprovalDecisionRequest(decision: decision.rawValue, message: message, answers: answers)
        let data = try await perform(
            path: "/v1/codex/approvals/\(Self.pathComponent(id))/decision",
            method: "POST",
            body: try JSONEncoder().encode(payload),
            expectedBaseURL: expectedBaseURL
        )
        return try decoder.decode(CodexApprovalEnvelope.self, from: data).approval
    }

    /// A notification's Approve cannot carry answers, so a question is left
    /// parked for the app to open on.
    func decideFirstPendingApproval(jobID: String, decision: CodexApprovalDecision) async throws {
        guard let approval = try await fetchApprovals(jobID: jobID, pendingOnly: true).first,
              !approval.isQuestion || decision != .accept else { return }
        _ = try await decideApproval(id: approval.id, decision: decision)
    }

    func createTerminal(workspaceID: String, cols: Int = 80, rows: Int = 24) async throws -> CodexTerminal {
        let body = try JSONSerialization.data(withJSONObject: ["workspaceId": workspaceID, "cols": cols, "rows": rows])
        let data = try await perform(path: "/v1/codex/terminals", method: "POST", body: body)
        return try decoder.decode(CodexTerminalEnvelope.self, from: data).terminal
    }

    func sendTerminalInput(id: String, text: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        _ = try await perform(path: "/v1/codex/terminals/\(Self.pathComponent(id))/input", method: "POST", body: body)
    }

    func closeTerminal(id: String) async throws {
        _ = try await perform(path: "/v1/codex/terminals/\(Self.pathComponent(id))/close", method: "POST", body: Data("{}".utf8))
    }

    func terminalEvents(id: String) -> AsyncThrowingStream<CodexTerminalStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let url = endpoint(path: "/v1/codex/terminals/\(Self.pathComponent(id))/stream", queryItems: [])
                    var request = URLRequest(url: url)
                    applyDeviceToken(to: &request, url: url)
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        throw CodexClientError.httpFailure((response as? HTTPURLResponse)?.statusCode ?? 0, nil)
                    }
                    var decoder = CodexSSEDecoder<CodexTerminalStreamEvent> {
                        Self.decodeTerminalEvent(event: $0, data: $1)
                    }
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        for event in decoder.ingest(byte) {
                            continuation.yield(event)
                        }
                    }
                    for event in decoder.finish() {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `terminal` is read as an object before it is re-encoded: handed a null
    /// or a string, `JSONSerialization.data` raises an Objective-C exception
    /// that `try?` does not catch.
    static func decodeTerminalEvent(event: String, data: String) -> CodexTerminalStreamEvent? {
        guard let payload = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return nil }
        if event == "output", let text = payload["text"] as? String { return .output(text) }
        let decoder = makeDecoder()
        if event == "snapshot", let output = payload["output"] as? String,
           let terminal = payload["terminal"] as? [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: terminal),
           let decoded = try? decoder.decode(CodexTerminal.self, from: bytes) { return .snapshot(terminal: decoded, output: output) }
        if event == "done", let terminal = payload["terminal"] as? [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: terminal),
           let decoded = try? decoder.decode(CodexTerminal.self, from: bytes) { return .done(decoded) }
        return nil
    }

    func fetchJob(id: String, includeFullLogs: Bool = false) async throws -> CodexJob {
        let data = try await perform(
            path: "/v1/codex/jobs/\(Self.pathComponent(id))",
            queryItems: includeFullLogs ? [URLQueryItem(name: "include", value: "fullLogs")] : []
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexJob.self, from: data)
    }

    /// One page of a job's timeline, from the count of events already held.
    /// The polling path next to the job stream, and how a job opened from
    /// history gets its steps. A machine that predates timelines has no such
    /// route and answers 404, which the caller treats as "no timeline". A poll
    /// must never be what powers a machine on, so this does not wake it.
    func fetchTimeline(jobID: String, since: Int) async throws -> RelayTimelinePage {
        let data = try await perform(
            path: "/v1/codex/jobs/\(Self.pathComponent(jobID))/timeline",
            queryItems: [URLQueryItem(name: "since", value: String(max(0, since)))],
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: 15,
            allowWake: false
        )
        return try JSONDecoder().decode(RelayTimelinePage.self, from: data)
    }

    func resolvedArtifactURL(_ value: String?) -> URL? {
        Self.resolvedArtifactURL(value, baseURL: baseURL)
    }

    static func resolvedArtifactURL(_ value: String?, baseURL: URL) -> URL? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        let candidate: URL?
        if let absolute = URL(string: value), absolute.scheme != nil {
            candidate = absolute
        } else if var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            components.path = value.hasPrefix("/") ? value : "/\(value)"
            components.query = nil
            components.fragment = nil
            candidate = components.url
        } else {
            candidate = URL(string: value, relativeTo: baseURL)?.absoluteURL
        }

        guard let candidate, isTrustedArtifactURL(candidate, baseURL: baseURL) else {
            return nil
        }
        return candidate
    }

    /// Authenticated binary URLs authored by relayd. Keep them on the configured
    /// Relay origin and on the exact artifact/attachment routes so a compromised
    /// or malformed payload cannot turn the client into a fetcher for another host.
    static func isTrustedArtifactURL(_ url: URL, baseURL: URL) -> Bool {
        guard
            url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
            url.host?.lowercased() == baseURL.host?.lowercased(),
            effectivePort(for: url) == effectivePort(for: baseURL),
            url.user == nil,
            url.password == nil,
            url.query == nil,
            url.fragment == nil
        else {
            return false
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count == 10, parts[0] == "v1", parts[1] == "codex", parts[2] == "threads",
           !parts[3].isEmpty, parts[4] == "subagents", ["codex", "claude"].contains(parts[5]),
           !parts[6].isEmpty, parts[7] == "attachments", !parts[8].isEmpty, parts[9] == "raw" {
            return true
        }
        guard parts.count == 7, parts[0] == "v1", parts[1] == "codex", !parts[3].isEmpty, !parts[5].isEmpty, parts[6] == "raw" || parts[6] == "preview" else {
            return false
        }
        if parts[2] == "jobs", parts[4] == "artifacts" {
            return true
        }
        if parts[6] != "raw" {
            return false
        }
        if parts[2] == "jobs", parts[4] == "attachments" {
            return true
        }
        if parts[2] == "threads", parts[4] == "attachments" {
            return true
        }
        return false
    }

    private static func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Fetches artifact bytes through the same pinned/mTLS or device-token session as the
    /// rest of Relay. The URL must first pass `isTrustedArtifactURL` above.
    func fetchArtifact(_ value: String?) async throws -> (data: Data, contentType: String?) {
        guard let url = resolvedArtifactURL(value) else {
            throw CodexClientError.invalidEndpoint(baseURL)
        }
        let (data, response) = try await performWithResponse(
            path: url.path,
            accept: "*/*"
        )
        return (
            data,
            response.value(forHTTPHeaderField: "Content-Type")?.trimmedNonEmpty
        )
    }

    /// Turns a localhost URL returned by one job into a short-lived preview URL on
    /// the linked machine. The returned URL stays on the configured Relay origin;
    /// relayd owns the loopback hop and never asks the phone to resolve localhost.
    func createPreview(jobID: String, sourceURL: URL) async throws -> (lease: CodexPreviewLease, url: URL) {
        let body = try encoder.encode(CodexCreatePreviewRequest(
            jobId: jobID,
            url: sourceURL.absoluteString
        ))
        let data = try await perform(path: "/v1/codex/previews", method: "POST", body: body)
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        let lease = try decoder.decode(CodexPreviewLease.self, from: data)
        guard let url = resolvedPreviewURL(lease.url) else {
            throw CodexClientError.invalidEndpoint(baseURL)
        }
        return (lease, url)
    }

    func resolvedPreviewURL(_ value: String?) -> URL? {
        Self.resolvedPreviewURL(value, baseURL: baseURL)
    }

    static func resolvedPreviewURL(_ value: String?, baseURL: URL) -> URL? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        let candidate: URL?
        if let absolute = URL(string: value), absolute.scheme != nil {
            candidate = absolute
        } else if var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            components.path = value.hasPrefix("/") ? value : "/\(value)"
            components.query = nil
            components.fragment = nil
            candidate = components.url
        } else {
            candidate = URL(string: value, relativeTo: baseURL)?.absoluteURL
        }

        guard let candidate,
              candidate.scheme?.lowercased() == baseURL.scheme?.lowercased(),
              candidate.host?.lowercased() == baseURL.host?.lowercased(),
              Self.effectivePort(for: candidate) == Self.effectivePort(for: baseURL),
              candidate.user == nil,
              candidate.password == nil,
              candidate.query == nil,
              candidate.fragment == nil else {
            return nil
        }
        let parts = candidate.pathComponents.filter { $0 != "/" }
        guard parts.count == 4,
              parts[0] == "v1",
              parts[1] == "codex",
              parts[2] == "previews",
              parts[3].range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil else {
            return nil
        }
        return candidate
    }

    @discardableResult
    func cancelJob(id: String) async throws -> CodexJob? {
        try await cancelJob(id: id, expectedBaseURL: nil)
    }

    func sendJobInput(id: String, request: RelayJobInputRequest) async throws -> CodexJob {
        let data = try await perform(path: "/v1/codex/jobs/\(Self.pathComponent(id))/messages",
                                     method: "POST", body: try encoder.encode(request))
        return try decoder.decode(CodexJob.self, from: data)
    }

    func cancelJob(id: String, expectedBaseURL: URL?) async throws -> CodexJob? {
        let data = try await perform(path: "/v1/codex/jobs/\(Self.pathComponent(id))/cancel", method: "POST", expectedBaseURL: expectedBaseURL)
        guard !data.isEmpty else {
            return nil
        }
        return try? decoder.decode(CodexJob.self, from: data)
    }

    // MARK: - Handoffs

    /// Sessions handed over from a Mac (`GET /v1/handoffs` → `{handoffs: [...]}`).
    /// The list projection carries no manifest and never the primed prompt.
    func fetchHandoffs() async throws -> [RelayHandoffCard] {
        let data = try await perform(path: "/v1/handoffs")
        return try decoder.decode(CodexListEnvelope<RelayHandoffCard>.self, from: data).values
    }

    /// One handoff with the manifest relayd decrypted on the node
    /// (`GET /v1/handoffs/:id` → `{handoff: {...}}`). An unknown or malformed id
    /// is a clean 404 from the node, surfaced here as `httpFailure(404, _)`.
    func fetchHandoff(id: String) async throws -> RelayHandoffDetail {
        let data = try await perform(path: "/v1/handoffs/\(Self.pathComponent(id))")
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayHandoffEnvelope.self, from: data).handoff
    }

    /// Resumes the handed-off session as an ordinary job in its worktree
    /// (`POST /v1/handoffs/:id/continue` → 202 `{job: {...}}`), so its output
    /// streams over the existing job SSE. 409 when the handoff is not ready or
    /// already has a job running.
    func continueHandoff(id: String, prompt: String? = nil) async throws -> CodexCreateJobResponse {
        var body: [String: String] = [:]
        if let prompt = prompt?.trimmedNonEmpty {
            body["prompt"] = prompt
        }
        let data = try await perform(
            path: "/v1/handoffs/\(Self.pathComponent(id))/continue",
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: body)
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexCreateJobResponse.self, from: data)
    }

    /// The "On your Mac" index (`GET /v1/mac-sessions` → `{index: ... | null}`).
    /// Metadata only; nil when no Mac has ever published one.
    func fetchMacSessions() async throws -> RelayMacSessionIndex? {
        let data = try await perform(path: "/v1/mac-sessions")
        guard !data.isEmpty else { return nil }
        return try decoder.decode(RelayMacSessionEnvelope.self, from: data).index
    }

    /// Host usage on the paired machine (`GET /v1/machine/stats`).
    /// An older relayd answers the route fallback with a generic 404.
    func fetchMachineStats() async throws -> RelayMachineStats? {
        do {
            // Usage reports on the machine and carries its own Power switch;
            // looking at a stopped machine must not start it.
            let data = try await perform(
                path: "/v1/machine/stats",
                cachePolicy: .reloadIgnoringLocalCacheData,
                allowWake: false
            )
            guard !data.isEmpty else { return nil }
            return try decoder.decode(RelayMachineStats.self, from: data)
        } catch let error as CodexClientError where error.isGenericRouteNotFound {
            return nil
        }
    }

    /// Live host usage while the Usage screen is visible. The server sends one
    /// bounded history snapshot, then incremental samples on the same mTLS
    /// connection. Cancelling the consumer closes the HTTP stream.
    func streamMachineStats() -> AsyncThrowingStream<RelayMachineStatsStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let path = "/v1/machine/stats/stream"
                    let url = endpoint(path: path, queryItems: [])
                    guard url.scheme != nil, url.host != nil else {
                        throw CodexClientError.invalidEndpoint(url)
                    }

                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    applyDeviceToken(to: &request, url: url)
                    request.httpMethod = "GET"
                    request.timeoutInterval = 30
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw CodexClientError.emptyResponse
                    }
                    guard (200...299).contains(http.statusCode) else {
                        let message = try await Self.errorMessage(from: bytes)
                        throw CodexClientError.httpFailure(http.statusCode, message)
                    }

                    var decoder = CodexSSEDecoder<RelayMachineStatsStreamEvent> {
                        Self.decodeMachineStatsEvent(event: $0, data: $1)
                    }
                    for try await byte in bytes {
                        guard !Task.isCancelled else { return }
                        for event in decoder.ingest(byte) {
                            continuation.yield(event)
                        }
                    }
                    for event in decoder.finish() {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func decodeMachineStatsEvent(event: String, data: String) -> RelayMachineStatsStreamEvent? {
        guard let stats = try? makeDecoder().decode(RelayMachineStats.self, from: Data(data.utf8)) else {
            return nil
        }
        switch event.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "snapshot": return .snapshot(stats)
        case "sample": return .sample(stats)
        default: return nil
        }
    }

    func transcribeAudio(fileURL: URL) async throws -> CodexTranscriptionResponse {
        let data = try Data(contentsOf: fileURL)
        return try await transcribeAudio(
            data: data,
            filename: fileURL.lastPathComponent.isEmpty ? "phone-prompt.wav" : fileURL.lastPathComponent,
            contentType: "audio/wav"
        )
    }

    func transcribeAudio(data: Data, filename: String, contentType: String) async throws -> CodexTranscriptionResponse {
        let responseData = try await perform(
            path: "/v1/codex/transcriptions",
            method: "POST",
            body: data,
            contentType: contentType,
            additionalHeaders: ["X-Audio-Filename": filename]
        )
        guard !responseData.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(CodexTranscriptionResponse.self, from: responseData)
    }

    func streamChat(_ body: CodexChatRequest) -> AsyncThrowingStream<CodexChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let url = endpoint(path: "/v1/codex/chat", queryItems: [])
                    guard url.scheme != nil, url.host != nil else {
                        throw CodexClientError.invalidEndpoint(url)
                    }

                    var request = URLRequest(url: url)
                    applyDeviceToken(to: &request, url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 300
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.httpBody = try encoder.encode(body)

                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw CodexClientError.emptyResponse
                    }
                    guard (200...299).contains(http.statusCode) else {
                        let message = try await Self.errorMessage(from: bytes)
                        throw CodexClientError.httpFailure(http.statusCode, message)
                    }

                    CodexDiagnostics.log("codex_stream_response_success", fields: [
                        "path": "/v1/codex/chat",
                        "url": url.absoluteString,
                        "status": String(http.statusCode)
                    ])

                    var parser = CodexSSEDecoder<CodexChatEvent> {
                        CodexClient.decodeSSE(event: $0, data: $1)
                    }
                    for try await byte in bytes {
                        for event in parser.ingest(byte) {
                            continuation.yield(event)
                            if event.isTerminalChatEvent {
                                continuation.finish()
                                return
                            }
                        }
                    }
                    for event in parser.finish() {
                        continuation.yield(event)
                        if event.isTerminalChatEvent {
                            continuation.finish()
                            return
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Live job SSE (`GET /v1/codex/jobs/<id>/stream`): status snapshots, stdout/stderr
    /// chunks from the requested offsets, then the terminal `done` job. The stream finishes
    /// after `done`; cancelling the consuming task aborts the request (mTLS handled by the
    /// shared session delegate).
    func streamJobEvents(
        id: String,
        stdoutOffset: Int64? = nil,
        stderrOffset: Int64? = nil,
        timeline: Int? = nil
    ) -> AsyncThrowingStream<CodexJobStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let openedAt = Date()
                // How each connection ended and how long it lived: the evidence
                // for whether streams are being cut, and by what.
                func logEnd(_ reason: String) {
                    CodexDiagnostics.log("codex_job_stream_ended", fields: [
                        "jobId": id,
                        "reason": reason,
                        "seconds": String(format: "%.1f", Date().timeIntervalSince(openedAt))
                    ])
                }
                do {
                    var queryItems: [URLQueryItem] = []
                    if let stdoutOffset {
                        queryItems.append(URLQueryItem(name: "stdoutOffset", value: String(stdoutOffset)))
                    }
                    if let stderrOffset {
                        queryItems.append(URLQueryItem(name: "stderrOffset", value: String(stderrOffset)))
                    }
                    // Opt in to timeline events, from the count already held. A machine
                    // that predates timelines ignores the parameter.
                    if let timeline {
                        queryItems.append(URLQueryItem(name: "timeline", value: String(max(0, timeline))))
                    }

                    let path = "/v1/codex/jobs/\(Self.pathComponent(id))/stream"
                    let url = endpoint(path: path, queryItems: queryItems)
                    guard url.scheme != nil, url.host != nil else {
                        throw CodexClientError.invalidEndpoint(url)
                    }

                    var request = URLRequest(url: url)
                    applyDeviceToken(to: &request, url: url)
                    request.httpMethod = "GET"
                    // Idle time, not total time. The machine heartbeats every
                    // 15 seconds, so a stream silent for this long is dead, and
                    // failing it is what lets the caller reconnect.
                    request.timeoutInterval = 90
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let lastEventID = Self.jobStreamLastEventID(
                        stdoutOffset: stdoutOffset,
                        stderrOffset: stderrOffset,
                        timeline: timeline
                    ) {
                        request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
                    }

                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw CodexClientError.emptyResponse
                    }
                    guard (200...299).contains(http.statusCode) else {
                        let message = try await Self.errorMessage(from: bytes)
                        throw CodexClientError.httpFailure(http.statusCode, message)
                    }

                    CodexDiagnostics.log("codex_stream_response_success", fields: [
                        "path": path,
                        "url": url.absoluteString,
                        "status": String(http.statusCode)
                    ])

                    var parser = CodexSSEDecoder<CodexJobStreamEvent> { event, data in
                        CodexJobStreamEvent.decode(event: event, data: data)
                    }
                    for try await byte in bytes {
                        for event in parser.ingest(byte) {
                            continuation.yield(event)
                            if case .done = event {
                                logEnd("done")
                                continuation.finish()
                                return
                            }
                        }
                    }
                    for event in parser.finish() {
                        continuation.yield(event)
                        if case .done = event {
                            logEnd("done")
                            continuation.finish()
                            return
                        }
                    }
                    logEnd("closed")
                    continuation.finish()
                } catch {
                    logEnd(Task.isCancelled ? "cancelled" : CodexDiagnostics.brief(error))
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The `Last-Event-ID` a resuming job stream sends: relayd's
    /// `<stdoutOffset>:<stderrOffset>:<seq>`, which it prefers to the query
    /// offsets. Nil on a first connection, which names no offsets at all. The
    /// query parameters are still sent, for a machine that only reads those.
    static func jobStreamLastEventID(stdoutOffset: Int64?, stderrOffset: Int64?, timeline: Int?) -> String? {
        guard stdoutOffset != nil || stderrOffset != nil else { return nil }
        return "\(max(0, stdoutOffset ?? 0)):\(max(0, stderrOffset ?? 0)):\(max(0, timeline ?? 0))"
    }

    private static func errorMessage(from bytes: URLSession.AsyncBytes) async throws -> String? {
        var body = ""
        for try await line in bytes.lines {
            body += line
            body += "\n"
            if body.count >= 2_048 {
                break
            }
        }
        return errorMessage(from: Data(body.utf8))
    }

    private func perform(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String = "application/json",
        additionalHeaders: [String: String] = [:],
        cachePolicy: URLRequest.CachePolicy? = nil,
        timeout: TimeInterval? = nil,
        allowWake: Bool = true,
        expectedBaseURL: URL? = nil
    ) async throws -> Data {
        try await performWithResponse(
            path: path,
            method: method,
            queryItems: queryItems,
            body: body,
            contentType: contentType,
            additionalHeaders: additionalHeaders,
            cachePolicy: cachePolicy,
            timeout: timeout,
            allowWake: allowWake,
            expectedBaseURL: expectedBaseURL
        ).data
    }

    /// Same as `perform`, but also surfaces the HTTPURLResponse so callers can read
    /// status/headers (e.g. 206 + Content-Range on `/v1/codex/fs/file`).
    private func performWithResponse(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String = "application/json",
        accept: String = "application/json",
        additionalHeaders: [String: String] = [:],
        cachePolicy: URLRequest.CachePolicy? = nil,
        timeout: TimeInterval? = nil,
        allowWake: Bool = true,
        expectedBaseURL: URL? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let requestBaseURL = baseURL
        guard expectedBaseURL == nil || expectedBaseURL == requestBaseURL else { throw URLError(.cancelled) }
        let url = endpoint(path: path, queryItems: queryItems, baseURL: requestBaseURL)
        guard url.scheme != nil, url.host != nil else {
            throw CodexClientError.invalidEndpoint(url)
        }

        CodexDiagnostics.log("codex_request_start", fields: [
            "method": method,
            "path": path,
            "url": url.absoluteString,
            "hasClientIdentity": String(identityStore.hasStoredIdentity)
        ])

        var request = URLRequest(url: url)
        applyDeviceToken(to: &request, url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout ?? 45
        if let cachePolicy {
            request.cachePolicy = cachePolicy
        }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        for (field, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }

        if allowWake, isMachineKnownDown {
            await wakeMachineIfNeeded()
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if allowWake, RelayPowerClient.isMachineUnreachable(error) {
                do {
                    try await wakeMachineIfNeeded()
                    (data, response) = try await session.data(for: request)
                } catch {
                    Self.logRequestError(error, method: method, path: path, url: url, identityStore: identityStore)
                    throw error
                }
            } else {
                Self.logRequestError(error, method: method, path: path, url: url, identityStore: identityStore)
                throw error
            }
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CodexClientError.emptyResponse
        }

        if !(200...299).contains(httpResponse.statusCode) {
            let message = Self.errorMessage(from: data)
            // Login and terminal errors can echo a pasted code or callback.
            // Keep the status in diagnostics and let the sign-in UI redact the reason.
            let sensitive = path.hasPrefix("/v1/harness/") || path == "/v1/exec"
            CodexDiagnostics.log("codex_response_http_failure", fields: [
                "method": method,
                "path": path,
                "url": url.absoluteString,
                "status": String(httpResponse.statusCode),
                "body": sensitive ? "[redacted]" : (message ?? "")
            ])
            throw CodexClientError.httpFailure(httpResponse.statusCode, message)
        }
        CodexDiagnostics.log("codex_response_success", fields: [
            "method": method,
            "path": path,
            "url": url.absoluteString,
            "status": String(httpResponse.statusCode),
            "bytes": String(data.count)
        ])
        // Any answer from the node will do, not only one that was allowed to
        // wake it: Settings and Usage read without waking, and they are the
        // screens that need the credential.
        if path != Self.powerCredentialPath {
            Task { await self.refreshPowerCredentialIfNeeded() }
        }
        return (data, httpResponse)
    }

    private static func logRequestError(
        _ error: Error,
        method: String,
        path: String,
        url: URL,
        identityStore: ClientIdentityStore
    ) {
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        CodexDiagnostics.log("codex_request_error", fields: [
            "method": method,
            "path": path,
            "url": url.absoluteString,
            "domain": nsError.domain,
            "code": String(nsError.code),
            "description": error.localizedDescription,
            "hasClientIdentity": String(identityStore.hasStoredIdentity),
            "underlyingDomain": underlying?.domain ?? "",
            "underlyingCode": underlying.map { String($0.code) } ?? "",
            "identity": identityStore.storedIdentityDescription
        ])
    }

    /// Starts the paired machine via the control plane, then waits until
    /// AWS says running and the node's health endpoint answers. Returns
    /// false when this phone has no wake token — the original connection
    /// error should stand.
    @discardableResult
    private func wakeMachineIfNeeded() async -> Bool {
        guard let credential = identityStore.wakeCredential() else { return false }

        wakeLock.lock()
        if let wakeTask {
            wakeLock.unlock()
            do {
                try await wakeTask.value
                return true
            } catch {
                return false
            }
        }
        let task = Task { [powerClient] in
            _ = try await powerClient.start(nodeID: credential.nodeID, wakeToken: credential.token)
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline {
                if let state = try? await powerClient.state(nodeID: credential.nodeID, wakeToken: credential.token),
                   state.isRunning {
                    break
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            let healthDeadline = Date().addingTimeInterval(60)
            while Date() < healthDeadline {
                if (try? await perform(path: "/healthz", allowWake: false)) != nil {
                    return
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            throw RelayMachinePowerError.timeout
        }
        wakeTask = task
        wakeLock.unlock()
        onMachineWake?(true)
        defer {
            wakeLock.lock()
            wakeTask = nil
            wakeLock.unlock()
            onMachineWake?(false)
        }
        do {
            try await task.value
            return true
        } catch {
            CodexDiagnostics.log("codex_machine_wake_failed", fields: [
                "error": error.localizedDescription
            ])
            return false
        }
    }

    private static let powerCredentialPath = "/v1/power/credential"

    private func refreshPowerCredentialIfNeeded() async {
        if identityStore.wakeCredential() != nil { return }
        var shouldFetch = false
        wakeLock.lock()
        if !didFetchPowerCredential {
            didFetchPowerCredential = true
            shouldFetch = true
        }
        wakeLock.unlock()
        guard shouldFetch else { return }
        struct Payload: Decodable {
            var nodeId: String?
            var wakeToken: String?
        }
        guard let data = try? await perform(path: Self.powerCredentialPath, allowWake: false),
              let payload = try? decoder.decode(Payload.self, from: data),
              let nodeID = payload.nodeId?.trimmedNonEmpty,
              let token = payload.wakeToken?.trimmedNonEmpty else {
            return
        }
        identityStore.storeWakeToken(token, nodeID: nodeID)
    }

    /// Downloads the node's whole workspace jail as a tar and returns a local
    /// file URL for sharing. Streamed to disk rather than held in memory: a
    /// trial machine's jail can be far larger than an iPhone will tolerate as
    /// a single `Data`. The caller owns the returned file.
    func downloadExport() async throws -> URL {
        let url = endpoint(path: "/v1/export.tar", queryItems: [])
        var request = URLRequest(url: url)
        applyDeviceToken(to: &request, url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 600
        request.setValue("application/x-tar", forHTTPHeaderField: "Accept")

        let (temporaryURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CodexClientError.emptyResponse
        }
        guard (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw CodexClientError.httpFailure(http.statusCode, nil)
        }
        // URLSession deletes its temp file as soon as this call returns, so the
        // payload has to be moved somewhere the share sheet can still read.
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-workspaces.tar")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return destination
    }

    private func endpoint(path: String, queryItems: [URLQueryItem], baseURL fixedBaseURL: URL? = nil) -> URL {
        let baseURL = fixedBaseURL ?? self.baseURL
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let rawURL = "\(base)/\(normalizedPath)"
        guard var components = URLComponents(string: rawURL) else {
            return URL(string: rawURL) ?? baseURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url ?? URL(string: rawURL) ?? baseURL
    }

    private func appendProvider(_ provider: CodexProvider?, to queryItems: inout [URLQueryItem]) {
        guard let provider else { return }
        queryItems.append(URLQueryItem(name: "provider", value: provider.rawValue))
    }

    private static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    private static func errorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return sanitizedErrorMessage((json["message"] as? String)
                ?? (json["error"] as? String)
                ?? (json["detail"] as? String))
        }
        return sanitizedErrorMessage(String(data: data, encoding: .utf8))
    }

    private static func sanitizedErrorMessage(_ message: String?) -> String? {
        guard var cleaned = message?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty else {
            return nil
        }

        if cleaned.localizedCaseInsensitiveContains("<html")
            || cleaned.localizedCaseInsensitiveContains("<body")
            || cleaned.localizedCaseInsensitiveContains("<title") {
            cleaned = firstHTMLText(in: cleaned, tag: "title")
                ?? firstHTMLText(in: cleaned, tag: "h1")
                ?? "Forbidden"
        }

        cleaned = stripHTMLTags(from: cleaned)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > 240 {
            return "\(cleaned.prefix(237))..."
        }
        return cleaned
    }

    private static func firstHTMLText(in html: String, tag: String) -> String? {
        let pattern = "(?is)<\(tag)[^>]*>(.*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return stripHTMLTags(from: String(html[range]))
    }

    private static func stripHTMLTags(from text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }

    static func decodeSSE(event: String, data: String) -> CodexChatEvent {
        let payloadData = Data(data.utf8)
        let payload = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] ?? [:]
        switch event {
        case "meta":
            return .meta(
                threadId: (payload["threadId"] as? String) ?? "",
                model: payload["model"] as? String,
                provider: payload["provider"] as? String
            )
        case "delta":
            return .delta((payload["text"] as? String) ?? "")
        case "usage":
            return .usage(input: payload["inputTokens"] as? Int, output: payload["outputTokens"] as? Int)
        case "done":
            return .done(payload["stopReason"] as? String)
        case "error":
            return .error((payload["message"] as? String) ?? "Chat failed.")
        default:
            return .error("Unknown chat event: \(event)")
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleAuthenticationChallenge(challenge, scope: "session", completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleAuthenticationChallenge(challenge, scope: "task", completionHandler: completionHandler)
    }


    /// Adds the machine's bearer token, when this device has one for that host.
    ///
    /// Trial machines authenticate the device with a token instead of a client
    /// certificate: iOS will not send a certificate to a server whose
    /// certificate it did not itself anchor, and declines silently, so mTLS to
    /// a trial machine cannot complete from the app. The token is scoped to one
    /// host, so no other server ever receives it, and a personal install
    /// continues to authenticate with its certificate untouched.
    private func applyDeviceToken(to request: inout URLRequest, url: URL) {
        guard let host = url.host, let token = identityStore.deviceToken(for: host) else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private func handleAuthenticationChallenge(
        _ challenge: URLAuthenticationChallenge,
        scope: String,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Logged for EVERY challenge, before the switch. A trial machine failed
        // with -1200 after the server-trust challenge succeeded, and the
        // question that could not be answered from the existing events was
        // whether iOS ever asked for a client certificate at all — the
        // per-branch logs below cannot distinguish "not asked" from "asked and
        // we declined". They are still emitted; this one establishes the set.
        CodexDiagnostics.log("codex_auth_challenge_received", fields: [
            "host": challenge.protectionSpace.host,
            "method": challenge.protectionSpace.authenticationMethod,
            "scope": scope,
            "previousFailureCount": String(challenge.previousFailureCount)
        ])

        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            if let credential = identityStore.credential() {
                CodexDiagnostics.log("codex_client_cert_challenge", fields: [
                    "host": challenge.protectionSpace.host,
                    "scope": scope,
                    "hasCredential": "true",
                    // What we are about to hand iOS, and how many CAs the
                    // machine said it would accept. iOS silently declines to
                    // send a certificate it cannot match to that list, and
                    // says nothing about why.
                    "identity": identityStore.storedIdentityDescription,
                    "acceptableCAs": String(challenge.protectionSpace.distinguishedNames?.count ?? -1)
                ])
                completionHandler(.useCredential, credential)
            } else {
                CodexDiagnostics.log("codex_client_cert_challenge", fields: [
                    "host": challenge.protectionSpace.host,
                    "scope": scope,
                    "hasCredential": "false"
                ])
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodServerTrust:
            // A trial machine's certificate is signed by that node's own CA (the
            // broker is TLS passthrough), so the system trust store can never
            // validate it. Pin the CA that shipped in the pairing PKCS#12 — for
            // that host only; every other host keeps default handling.
            RelayServerTrust.handleServerTrustChallenge(
                challenge,
                identityStore: identityStore,
                scope: scope,
                completionHandler: completionHandler
            )
        default:
            CodexDiagnostics.log("codex_auth_challenge", fields: [
                "host": challenge.protectionSpace.host,
                "method": challenge.protectionSpace.authenticationMethod,
                "scope": scope
            ])
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - Paseo Git, Worktree, Terminal Resize & File Autocomplete

extension CodexClient: RelayGitAPI {
    /// Full repository status for Paseo's Git sheet and workspace sidebar
    /// (`GET /v1/codex/git/status?path=...`).
    ///
    /// Marked `@_disfavoredOverload` so legacy callers of
    /// `fetchGitStatus(path: String?) -> RelayGitStatus` (`/v1/codex/fs/git`)
    /// continue compiling without ambiguity, while `RelayGitAPI` callers and
    /// explicit `RelayGitStatusResponse` call sites resolve directly here.
    @_disfavoredOverload
    func fetchGitStatus(path: String) async throws -> RelayGitStatusResponse {
        try await fetchRepoGitStatus(path: path, budget: nil)
    }

    func fetchGitDiff(
        path: String,
        mode: RelayGitDiffMode,
        file: String?
    ) async throws -> RelayGitDiffResponse {
        var queryItems = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "mode", value: mode.rawValue)
        ]
        if let file = file?.trimmedNonEmpty {
            queryItems.append(URLQueryItem(name: "file", value: file))
        }
        let data = try await perform(
            path: "/v1/codex/git/diff",
            queryItems: queryItems,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitDiffResponse.self, from: data)
    }

    func fetchGitCommits(path: String, limit: Int) async throws -> RelayGitCommitsResponse {
        let clampedLimit = max(1, min(200, limit))
        let data = try await perform(
            path: "/v1/codex/git/commits",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "limit", value: String(clampedLimit))
            ],
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitCommitsResponse.self, from: data)
    }

    func fetchGitCommitDiff(path: String, sha: String) async throws -> RelayGitDiffResponse {
        let data = try await perform(
            path: "/v1/codex/git/commit-diff",
            queryItems: [
                URLQueryItem(name: "path", value: path),
                URLQueryItem(name: "sha", value: sha)
            ],
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitDiffResponse.self, from: data)
    }

    func fetchGitBranches(path: String) async throws -> RelayGitBranchesResponse {
        let data = try await perform(
            path: "/v1/codex/git/branches",
            queryItems: [URLQueryItem(name: "path", value: path)],
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitBranchesResponse.self, from: data)
    }

    func checkoutGitBranch(path: String, branch: String, create: Bool) async throws {
        let payload = RelayGitCheckoutRequest(path: path, branch: branch, create: create)
        let body = try encoder.encode(payload)
        _ = try await perform(
            path: "/v1/codex/git/checkout",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
    }

    func discardGitFiles(path: String, files: [String]) async throws {
        let payload = RelayGitDiscardRequest(path: path, files: files)
        let body = try encoder.encode(payload)
        _ = try await perform(
            path: "/v1/codex/git/discard",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
    }

    func commitGitChanges(
        path: String,
        message: String,
        stageAll: Bool,
        push: Bool
    ) async throws -> RelayGitCommitResult {
        let payload = RelayGitCommitRequest(
            path: path,
            message: message,
            stageAll: stageAll,
            push: push
        )
        let body = try encoder.encode(payload)
        let data = try await perform(
            path: "/v1/codex/git/commit",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: push ? 65 : 45
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitCommitResult.self, from: data)
    }
}

extension CodexClient {
    /// Convenience forwarding to `fetchCodexWorkspaces(budget:)` for workspace-store callers.
    func fetchWorkspaces(budget: CodexRequestBudget? = nil) async throws -> [CodexWorkspace] {
        try await fetchCodexWorkspaces(budget: budget)
    }

    /// Budgeted variant of `fetchWorkspaceDirectories` so sidebar refreshes never wake
    /// a stopped machine or block on a 45-second default timeout.
    func fetchWorkspaceDirectories(
        path: String? = nil,
        query: String? = nil,
        budget: CodexRequestBudget
    ) async throws -> CodexWorkspaceDirectoryListing {
        var queryItems: [URLQueryItem] = []
        if let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            queryItems.append(URLQueryItem(name: "path", value: path))
        }
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            queryItems.append(URLQueryItem(name: "q", value: query))
        }

        let data = try await perform(
            path: "/v1/codex/workspace-dirs",
            queryItems: queryItems,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: budget.timeout,
            allowWake: budget.allowsMachineWake
        )
        return try decoder.decode(CodexWorkspaceDirectoryListing.self, from: data)
    }

    /// Unambiguous repository git status fetch (`GET /v1/codex/git/status?path=...`)
    /// with optional request budget for background workspace refreshes.
    func fetchRepoGitStatus(
        path: String,
        budget: CodexRequestBudget? = nil
    ) async throws -> RelayGitStatusResponse {
        let data = try await perform(
            path: "/v1/codex/git/status",
            queryItems: [URLQueryItem(name: "path", value: path)],
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        return try decoder.decode(RelayGitStatusResponse.self, from: data)
    }

    /// Lists persistent git worktrees for a repository (`GET /v1/codex/worktrees?path=...`).
    func fetchWorktrees(
        path: String,
        budget: CodexRequestBudget? = nil
    ) async throws -> [RelayWorktreeDescriptor] {
        let data = try await perform(
            path: "/v1/codex/worktrees",
            queryItems: [URLQueryItem(name: "path", value: path)],
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: budget?.timeout,
            allowWake: budget?.allowsMachineWake ?? true
        )
        guard !data.isEmpty else {
            return []
        }
        return try decoder.decode(RelayWorktreesResponse.self, from: data).worktrees
    }

    /// Creates a managed git worktree (`POST /v1/codex/worktrees`).
    func createWorktree(
        projectPath: String,
        name: String? = nil,
        branch: String? = nil,
        baseBranch: String? = nil,
        action: String = "branch-off"
    ) async throws -> RelayWorktreeDescriptor {
        let payload = RelayCreateWorktreeRequest(
            projectPath: projectPath,
            name: name?.trimmedNonEmpty,
            branch: branch?.trimmedNonEmpty,
            baseBranch: baseBranch?.trimmedNonEmpty,
            action: action.trimmedNonEmpty ?? "branch-off"
        )
        let body = try encoder.encode(payload)
        let data = try await perform(
            path: "/v1/codex/worktrees",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: 65
        )
        guard !data.isEmpty else {
            throw CodexClientError.emptyResponse
        }
        if let wrapped = try? decoder.decode(RelayWorktreeCreateResponse.self, from: data) {
            return wrapped.worktree
        }
        return try decoder.decode(RelayWorktreeDescriptor.self, from: data)
    }

    /// Removes a managed git worktree (`POST /v1/codex/worktrees/remove`).
    func removeWorktree(path: String, force: Bool = false) async throws {
        let payload = RelayRemoveWorktreeRequest(path: path, force: force)
        let body = try encoder.encode(payload)
        _ = try await perform(
            path: "/v1/codex/worktrees/remove",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeout: 65
        )
    }

    /// Resizes a live PTY terminal session (`POST /v1/codex/terminals/<id>/resize`).
    func resizeTerminal(id: String, cols: Int, rows: Int) async throws {
        let clampedCols = max(20, min(300, cols))
        let clampedRows = max(8, min(120, rows))
        let body = try JSONSerialization.data(withJSONObject: [
            "cols": clampedCols,
            "rows": clampedRows
        ])
        _ = try await perform(
            path: "/v1/codex/terminals/\(Self.pathComponent(id))/resize",
            method: "POST",
            body: body,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
    }

    /// Lightweight relative file list for `@files` composer autocomplete.
    /// Uses `/v1/codex/fs/list`, never throws, and returns bounded relative file paths
    /// (top-level files plus one level of visible subdirectories).
    func fetchWorkspaceFilesForAutocomplete(folderPath: String) async -> [String] {
        let trimmedFolder = folderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryPath = trimmedFolder.isEmpty ? nil : trimmedFolder

        guard let rootListing = try? await fetchDirectory(path: queryPath, offset: 0, limit: 200) else {
            return []
        }

        let basePath = Self.normalizedAutocompletePathPrefix(rootListing.currentPath.trimmedNonEmpty ?? trimmedFolder)
        var results: [String] = []
        var seen: Set<String> = []
        var candidateSubdirs: [CodexWorkspaceDirectoryEntry] = []

        func appendRelative(_ candidate: String) {
            let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { return }
            results.append(cleaned)
        }

        func relativePath(for entry: CodexWorkspaceDirectoryEntry, fallbackPrefix: String?) -> String {
            let entryPath = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
            if !basePath.isEmpty, entryPath.hasPrefix("\(basePath)/") {
                return String(entryPath.dropFirst(basePath.count + 1))
            }
            if let fallbackPrefix, !fallbackPrefix.isEmpty {
                return "\(fallbackPrefix)/\(entry.displayName)"
            }
            return entry.displayName
        }

        for entry in rootListing.entries {
            if entry.isDirectory {
                let name = entry.displayName
                guard !entry.isHiddenFolder, !Self.autocompleteIgnoredDirectories.contains(name) else {
                    continue
                }
                if candidateSubdirs.count < 8 {
                    candidateSubdirs.append(entry)
                }
            } else if !entry.readDenied {
                appendRelative(relativePath(for: entry, fallbackPrefix: nil))
            }
        }

        if !candidateSubdirs.isEmpty && results.count < 180 {
            let subListings = await withTaskGroup(of: (String, [CodexWorkspaceDirectoryEntry]).self) { group in
                for dir in candidateSubdirs {
                    let dirPath = dir.path
                    let dirName = dir.displayName
                    group.addTask {
                        guard let listing = try? await self.fetchDirectory(path: dirPath, offset: 0, limit: 60) else {
                            return (dirName, [])
                        }
                        return (dirName, listing.entries)
                    }
                }
                var collected: [(String, [CodexWorkspaceDirectoryEntry])] = []
                for await pair in group {
                    collected.append(pair)
                }
                return collected
            }

            for (dirName, entries) in subListings.sorted(by: { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }) {
                for entry in entries where !entry.isDirectory && !entry.readDenied {
                    appendRelative(relativePath(for: entry, fallbackPrefix: dirName))
                    if results.count >= 200 { break }
                }
                if results.count >= 200 { break }
            }
        }

        return results.sorted { lhs, rhs in
            let lhsDepth = lhs.filter { $0 == "/" }.count
            let rhsDepth = rhs.filter { $0 == "/" }.count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    private static let autocompleteIgnoredDirectories: Set<String> = [
        ".git", ".relay", "node_modules", ".build", "DerivedData",
        "build", "dist", ".next", "target", "__pycache__", ".venv", "Pods"
    ]

    private static func normalizedAutocompletePathPrefix(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

private struct RelayGitCheckoutRequest: Encodable {
    let path: String
    let branch: String
    let create: Bool
}

private struct RelayGitDiscardRequest: Encodable {
    let path: String
    let files: [String]
}

private struct RelayGitCommitRequest: Encodable {
    let path: String
    let message: String
    let stageAll: Bool
    let push: Bool
}

private struct RelayCreateWorktreeRequest: Encodable {
    let projectPath: String
    let name: String?
    let branch: String?
    let baseBranch: String?
    let action: String
}

private struct RelayRemoveWorktreeRequest: Encodable {
    let path: String
    let force: Bool
}

private extension CodexChatEvent {
    var isTerminalChatEvent: Bool {
        switch self {
        case .done, .error:
            return true
        case .meta, .delta, .usage:
            return false
        }
    }
}

private struct CodexSelectWorkspaceRequest: Encodable {
    let path: String
}

private struct CodexCreateWorkspaceRequest: Encodable {
    let parentPath: String
    let name: String
}

/// A list item that belongs to one agent harness. Items of a harness the app
/// no longer supports (`CodexProvider.unsupported`) are dropped as each list
/// is read, so no screen ever offers or shows them.
protocol RelayAgentScoped {
    var agentProvider: CodexProvider? { get }
}

extension CodexModelDescriptor: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension RelayHarnessStatus: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension CodexJob: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension CodexThread: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension CodexApproval: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension CodexSkillDescriptor: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }
extension RelayHandoffCard: RelayAgentScoped { var agentProvider: CodexProvider? { provider } }

private struct CodexListEnvelope<Element: Decodable>: Decodable {
    let values: [Element]

    init(from decoder: Decoder) throws {
        if let values = try? [Element](from: decoder) {
            self.values = Self.supported(values)
            return
        }

        let container = try decoder.container(keyedBy: CodexDynamicCodingKey.self)
        for key in ["items", "data", "results", "models", "workspaces", "jobs", "sessions", "threads", "handoffs", "skills", "approvals", "terminals", "harnesses"] {
            if let codingKey = CodexDynamicCodingKey(stringValue: key),
               let values = try? container.decode([Element].self, forKey: codingKey) {
                self.values = Self.supported(values)
                return
            }
        }

        self.values = []
    }

    private static func supported(_ values: [Element]) -> [Element] {
        values.filter { ($0 as? RelayAgentScoped)?.agentProvider != .unsupported }
    }
}

private struct CodexApprovalEnvelope: Decodable { let approval: CodexApproval }
/// Absent fields are left out rather than sent as null.
private struct CodexApprovalDecisionRequest: Encodable {
    let decision: String
    let message: String?
    let answers: [String: String]?
}
private struct CodexTerminalEnvelope: Decodable { let terminal: CodexTerminal }

private struct RelayHandoffEnvelope: Decodable {
    let handoff: RelayHandoffDetail
}

private struct RelayMacSessionEnvelope: Decodable {
    let index: RelayMacSessionIndex?
}

private struct CodexDynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private enum CodexClientDateParser {
    static func parse(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Double(trimmed) {
            return Date(timeIntervalSince1970: seconds)
        }
        if let date = fractional.date(from: trimmed) {
            return date
        }
        return standard.date(from: trimmed)
    }

    private static let standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
