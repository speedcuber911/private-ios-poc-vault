import Foundation

/// The node-side surface the direct-login flow needs. `CodexClient` conforms;
/// tests substitute a stub. The first block is the modern path (harness login
/// ops with input/callback/cancel). The second block is what the fallback
/// rides on any other machine: the harness status list and bounded exec —
/// deliberately nothing else, because everything richer (terminals, jobs)
/// runs through the Codex app-server, which itself needs an authenticated
/// codex — exactly what a fresh machine doesn't have yet.
protocol HarnessLoginClient: AnyObject {
    func startHarnessLogin(provider: CodexProvider) async throws -> RelayHarnessOp
    func fetchHarnessOp(id: String) async throws -> RelayHarnessOp
    func fetchHarnessOps(limit: Int) async throws -> [RelayHarnessOp]
    func sendHarnessLoginInput(id: String, text: String) async throws -> RelayHarnessOp
    func forwardHarnessLoginCallback(id: String, url: URL) async throws -> RelayHarnessOp
    func cancelHarnessOp(id: String) async throws -> RelayHarnessOp

    func fetchHarnesses() async throws -> [RelayHarnessStatus]
    func execCommand(_ command: String, timeoutMs: Int?) async throws -> CodexExecResult
}

extension CodexClient: HarnessLoginClient {}

/// Drives direct provider login on the machine from this iPhone, with no
/// laptop in the loop: start the provider CLI's own login on the node →
/// surface the sign-in URL (and user code, when the provider uses one) →
/// complete it either by relaying the localhost OAuth callback the in-app
/// browser captured (Codex) or by delivering the code the user pasted from
/// the provider's site (paste-back flows) → connected when the machine
/// confirms. Credentials land in the machine's runner home; nothing is
/// stored on the phone.
///
/// Two engines, chosen automatically:
/// - **Op mode** (modern relayd): `POST /v1/harness/:provider/login` plus the
///   op-scoped input/callback/cancel routes.
/// - **Exec fallback** (any machine): launch the CLI's login on the node via
///   `POST /v1/exec` under util-linux `script` — a real PTY, detached with
///   setsid, output flushed to a log file, stdin fed from a FIFO — then poll
///   that log through exec, scrape the URL/user code here, type the pasted
///   code into the FIFO, replay a captured localhost callback against the
///   node's loopback, and treat the harness list's `loggedIn: true` as the
///   machine's confirmation. Exec is the one primitive with no dependency on
///   an authenticated provider (Relay's terminals ride the Codex app-server,
///   which is the very thing a fresh machine can't run yet). The fallback
///   engages when the modern routes are missing (404), when the op dies
///   before producing a link, or when no link appears within
///   `opLinkPatience`.
///
/// Status is always explicit text (Editorial Ember) — never a colored dot.
@MainActor
final class ProviderLoginFlowModel: ObservableObject {
    enum Step: Equatable {
        case idle
        case starting
        /// The login is live on the machine. `verificationURL` may still be
        /// nil for the first moments while the CLI prints its output.
        case waitingForSignIn(RelayHarnessOp)
        case completing
        case succeeded
        case failed(String)
    }

    static let notReachableMessage =
        "Relay couldn't reach your machine. If it's turned off (idle machines stop on their own), start it, then try again."
    /// The machine stopped answering partway through. Usually idle auto-stop
    /// or a restart, not the phone's network, so say that.
    static let lostContactMessage =
        "Relay lost contact with your machine during sign-in. It may have stopped or restarted. Make sure it's on, then sign in again."
    /// relayd keeps login ops in memory, so a 404 for an op this flow already
    /// saw live means relayd restarted (or the machine rebooted) underneath it.
    static let machineRestartedMessage =
        "Your machine restarted during sign-in, so that sign-in was lost. Sign in again."
    static let reconnectingDetail =
        "Lost contact with your machine. Retrying…"
    static let expiredMessage =
        "The sign-in timed out on the machine. Start it again when you're ready."
    static let cancelledMessage =
        "The sign-in was cancelled."
    static let failedMessage =
        "The sign-in didn't complete. Try again."
    static let partialClaudeCodeMessage =
        "That is only part of the code. Copy the whole code from the page, then paste it again."

    let provider: CodexProvider
    @Published private(set) var step: Step = .idle
    @Published var pastedCode: String = ""
    /// What the flow is doing while there is nothing to show yet — surfaced
    /// under the waiting spinner so a stall names its stage instead of
    /// looking like a generic hang.
    @Published private(set) var progressDetail: String?
    /// Tail of the machine login's (ANSI-stripped) output while the fallback
    /// runs. Shown on the sheet whenever there is no link yet, so a stalled
    /// sign-in displays exactly what the machine said instead of a spinner
    /// with a secret.
    @Published private(set) var terminalTail: String?
    /// Why the last pasted code was not sent, shown under the paste control.
    @Published private(set) var pasteError: String?
    /// True when the current `.failed` step is about reaching the machine
    /// rather than the provider refusing the sign-in. The sheet uses it to
    /// check machine power and offer Start instead of a bare Try again.
    @Published private(set) var failedForConnectivity = false

    /// True while the exec fallback engine is driving the login.
    var isUsingTerminalEngine: Bool {
        if case .exec = engine { return true }
        return false
    }

    /// Poll cadences and patience windows; tests shrink them.
    var pollInterval: Duration = .seconds(1)
    var connectedPollInterval: Duration = .seconds(3)
    var opLinkPatience: Duration = .seconds(8)
    var overallDeadline: Duration = .seconds(600)
    /// How long the op poll keeps retrying an unreachable machine before it
    /// calls the sign-in lost. Long enough to ride out a network blip, short
    /// enough that a stopped machine is not a spinner for minutes.
    var lostContactPatience: Duration = .seconds(20)

    private enum Engine: Equatable {
        case op(id: String)
        case exec(logPath: String, inputPath: String, launchCommand: String, binaryPath: String)
    }

    private let client: HarnessLoginClient
    private var engine: Engine?
    private var pollTask: Task<Void, Never>?
    private var connectedWatchTask: Task<Void, Never>?
    private var fallbackTimerTask: Task<Void, Never>?
    private var sawSignInArtifacts = false
    private var usedExecFallback = false
    /// The machine already reported this provider signed in when the flow
    /// began: signing in AGAIN, usually because the provider revoked the
    /// token while the CLI's own status still says signed in. Then
    /// `loggedIn: true` proves nothing, and only the login itself finishing
    /// (or the code having gone in) counts as success.
    private var startedSignedIn = false

    init(client: HarnessLoginClient, provider: CodexProvider) {
        self.client = client
        self.provider = provider
    }

    deinit {
        pollTask?.cancel()
        connectedWatchTask?.cancel()
        fallbackTimerTask?.cancel()
    }

    /// True when the flow should finish Codex-style: an in-app browser that
    /// captures the provider's redirect to its localhost login server. All
    /// other providers finish by pasting the code their sign-in page shows.
    var usesLocalCallback: Bool {
        provider == .codex
    }

    /// Each provider's CLI binary and login entry point. The command is the
    /// logical form ("codex login"); the fallback launches an absolute path
    /// when it can resolve one, because a headless machine's PATH often
    /// misses the npm-global bin dir (the exact incident STATUS.md records
    /// for /opt/node/bin).
    var loginBinaryName: String {
        switch provider {
        case .claude:
            return "claude"
        case .antigravity:
            return "agy"
        case .kimi:
            return "kimi"
        case .codex, .bedrock, .azure, .unsupported:
            return "codex"
        }
    }

    /// Claude Code's sign-in is `claude auth login`: it prints the URL and
    /// waits for the pasted code, then stores the session. (`setup-token`
    /// only prints a token for an env var and stores nothing; `claude login`
    /// is not a command at all and runs "login" as a prompt.)
    /// Antigravity (`agy`) has no `login` subcommand; launching bare `agy`
    /// over SSH triggers its remote Google OAuth paste-back flow.
    private var loginArgument: String {
        switch provider {
        case .claude:
            return "auth login"
        case .antigravity:
            return ""
        case .codex, .kimi, .bedrock, .azure, .unsupported:
            return "login"
        }
    }

    var terminalLoginCommand: String {
        loginArgument.isEmpty ? loginBinaryName : "\(loginBinaryName) \(loginArgument)"
    }

    func start() async {
        cancelBackgroundWork()
        engine = nil
        sawSignInArtifacts = false
        usedExecFallback = false
        progressDetail = nil
        terminalTail = nil
        pasteError = nil
        pastedCode = ""
        failedForConnectivity = false
        step = .starting
        startedSignedIn = (try? await client.fetchHarnesses())?
            .first(where: { $0.provider == provider })?.loggedIn == true
        do {
            adoptOp(try await client.startHarnessLogin(provider: provider))
        } catch let error as CodexClientError where error.statusCode == 409 {
            // A login for this provider is already running on the machine —
            // usually an earlier attempt from this phone. Adopt it instead of
            // failing so the user never has to wait out the old op.
            if let existing = try? await client.fetchHarnessOps(limit: 50)
                .first(where: { $0.provider == provider && $0.action == "login" && $0.isActive }) {
                adoptOp(existing)
            } else {
                await startExecFallback()
            }
        } catch let error as CodexClientError where error.statusCode == 404 || (provider == .antigravity && error.statusCode == 400) {
            // No harness login op route (or pre-Antigravity relayd rejecting
            // "antigravity" with 400) — drive it through exec.
            await startExecFallback()
        } catch {
            fail("Starting sign-in", error: error)
        }
    }

    private func fail(_ stage: String, error: Error) {
        failedForConnectivity = RelayPowerClient.isMachineUnreachable(error)
        fail(stage, reason: Self.failureReason(error))
    }

    private func fail(_ stage: String, reason: String) {
        progressDetail = nil
        stopEverythingKeepingStep()
        terminalTail = nil
        // A server can echo a short pasted code with no recognizable prefix.
        let detail = pastedCode.trimmedNonEmpty.map {
            reason.replacingOccurrences(of: $0, with: "[redacted]")
        } ?? reason
        pastedCode = ""
        step = .failed("\(provider.displayName) · \(stage)\n\(detail)")
    }

    private static func terminalFailure(_ result: CodexExecResult) -> String? {
        if result.timedOut { return "The command timed out on the machine." }
        guard result.exitCode != 0 else { return nil }
        let reason = result.exitCode.map { "Command failed with exit code \($0)." }
            ?? "The command ended without an exit code."
        if let detail = safeDetail(result.stderr) { return "\(reason) \(detail)" }
        return reason
    }

    private static func failureReason(_ error: Error) -> String {
        if let clientError = error as? CodexClientError {
            switch clientError {
            case .httpFailure(let status, let message):
                let detail = safeDetail(message) ?? HTTPURLResponse.localizedString(forStatusCode: status)
                return "HTTP \(status) · \(detail)"
            case .emptyResponse:
                return "The machine returned an empty response."
            case .invalidEndpoint:
                return "The saved machine address is invalid. Check the address in Diagnostics."
            }
        }
        if error is DecodingError { return "The machine replied in an unexpected format. Check the relayd version." }
        if error is CancellationError { return "The request was cancelled." }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let detail: String
            switch nsError.code {
            case NSURLErrorCancelled: detail = "The request was cancelled."
            case NSURLErrorTimedOut: detail = "The request timed out. Check that the machine is awake."
            case NSURLErrorNotConnectedToInternet: detail = "This iPhone is offline."
            case NSURLErrorNetworkConnectionLost: detail = "The connection dropped during sign-in."
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                detail = "DNS couldn’t resolve the machine’s address."
            case NSURLErrorCannotConnectToHost:
                detail = Self.notReachableMessage
            case NSURLErrorSecureConnectionFailed:
                detail = "The TLS connection to the machine failed."
            case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
                detail = "iOS couldn’t verify the machine’s TLS certificate."
            case NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
                detail = "The machine requires a valid client certificate."
            default: detail = "The network request failed."
            }
            return "\(detail) (NSURLError \(nsError.code))"
        }
        let detail = safeDetail(nsError.localizedDescription) ?? "The sign-in request failed."
        return "\(detail) (Error \(nsError.code))"
    }

    /// Error responses may echo an authorization URL or CLI input. Keep the
    /// first line of the reason and omit anything from a credential onward.
    private static func safeDetail(_ message: String?) -> String? {
        guard let message else { return nil }
        let plain = strippedTerminalText(message)
        guard let first = plain.split(whereSeparator: \.isNewline).first else { return nil }
        var line = String(first.prefix(512))
        let patterns = [
            #"(?i)https?://|\b(?:bearer|basic)\s+|-----BEGIN "#,
            #"(?i)(?:token|key|code|state|password|secret|authorization|cookie)["']?\s*[:=]"#,
            #"\S+#\S+|\b[A-Z0-9]{4,8}-[A-Z0-9]{4,8}\b"#,
            #"(?i)\b(?:sk-|ghp_|github_pat_|xox[baprs]-)|[A-Z0-9_.+-]{32,}"#,
        ]
        for pattern in patterns {
            if let sensitive = line.range(of: pattern, options: .regularExpression) {
                line.removeSubrange(sensitive.lowerBound...)
            }
        }
        return String(line.prefix(200)).trimmedNonEmpty
    }

    /// Send the code the user pasted from the provider's sign-in page. Op
    /// mode types it into the login CLI's stdin via the machine API; the
    /// fallback writes it into the FIFO feeding the login's PTY.
    func submitPastedCode() async {
        let text = pastedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Claude's page shows `code#state`, and the CLI rejects either half
        // alone. Catch a short copy here instead of losing the whole login.
        if provider == .claude, !Self.isCompleteClaudeCode(text) {
            pasteError = Self.partialClaudeCodeMessage
            return
        }
        pasteError = nil
        switch engine {
        case .op(let id):
            step = .completing
            do {
                let op = try await client.sendHarnessLoginInput(id: id, text: text)
                applyOp(op, keepCompleting: true)
                // The op finishing is the authority; the status list is only a
                // shortcut, and a stale one when this is a second sign-in.
                if !startedSignedIn, step == .completing { startConnectedWatcher() }
            } catch let error as CodexClientError where error.statusCode == 404 {
                // This machine can't reach that stdin (route predates the
                // feature). Rerun the login through exec, where typing works.
                await startExecFallback()
            } catch {
                fail("Sending the sign-in code", error: error)
            }
        case .exec(_, let inputPath, _, _):
            guard let quoted = Self.shellSingleQuoted(text) else {
                fail("Sending the sign-in code", reason: "The code contains unsupported characters. Copy it again.")
                return
            }
            step = .completing
            await completeViaTerminal("printf '%s\\n' \(quoted) > \(inputPath)", timeoutMs: 8000,
                                      stage: "Sending the sign-in code in Terminal")
        case nil:
            break
        }
    }

    /// The system Paste control hands over whatever was copied; take it and
    /// finish in one tap.
    func submitPasted(_ strings: [String]) async {
        guard let text = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        pastedCode = text
        await submitPastedCode()
    }

    nonisolated static func isCompleteClaudeCode(_ text: String) -> Bool {
        let parts = text.split(separator: "#", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
            && !text.contains(where: \.isWhitespace)
    }

    /// Relay a captured localhost redirect (the provider's OAuth callback) to
    /// the CLI's login server on the machine.
    func deliverBrowserCallback(_ url: URL) async {
        switch engine {
        case .op(let id):
            step = .completing
            do {
                let op = try await client.forwardHarnessLoginCallback(id: id, url: url)
                applyOp(op, keepCompleting: true)
            } catch let error as CodexClientError where error.statusCode == 404 {
                // Route predates the feature — the login server still runs on
                // the machine's loopback, so replay the callback through exec.
                await replayCallbackViaExec(url)
            } catch {
                fail("Returning from the browser", error: error)
            }
        case .exec:
            step = .completing
            await replayCallbackViaExec(url)
        case nil:
            break
        }
    }

    /// The in-app browser asks this for every navigation: a redirect to the
    /// provider's localhost login server must never load on the phone —
    /// nothing listens there — and is handed to the machine instead.
    nonisolated static func isLocalLoginCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1"
    }

    func cancel() async {
        let current = engine
        cancelBackgroundWork()
        engine = nil
        switch current {
        case .op(let id):
            _ = try? await client.cancelHarnessOp(id: id)
        case .exec:
            await cleanUpExecLogin()
        case nil:
            break
        }
        step = .idle
    }

    // MARK: - Op engine

    private func adoptOp(_ op: RelayHarnessOp) {
        engine = .op(id: op.id)
        applyOp(op, keepCompleting: false)
        guard op.isActive else { return }
        startOpPolling(opID: op.id)
        armOpLinkPatience()
    }

    private func applyOp(_ op: RelayHarnessOp, keepCompleting: Bool) {
        guard case .op(id: op.id) = engine else { return }
        if op.verificationURL != nil || op.userCode != nil { sawSignInArtifacts = true }
        switch op.status {
        case .queued, .running, .waitingForUser:
            // After the code/callback went in, the CLI needs a moment to
            // finish; don't bounce the UI back to the sign-in screen.
            if keepCompleting || step == .completing { return }
            step = .waitingForSignIn(op)
        case .succeeded:
            finishConnected()
        case .expired, .failed, .cancelled, .unknown:
            // A login that died before it ever produced a link is the shape of
            // a CLI that won't talk without a TTY — the exec fallback gives it
            // one, so try that once before reporting failure.
            if !sawSignInArtifacts && !usedExecFallback && step != .completing {
                Task {
                    guard case .op(id: op.id) = engine else { return }
                    await startExecFallback()
                }
                return
            }
            switch op.status {
            case .expired:
                fail("Sign-in expired", reason: Self.expiredMessage)
            case .cancelled:
                fail("Sign-in cancelled", reason: Self.cancelledMessage)
            default:
                fail("Sign-in on the machine", reason: Self.safeDetail(op.error) ?? Self.failedMessage)
            }
        }
    }

    private func startOpPolling(opID: String) {
        startPolling("Checking sign-in") { flow in
            let current = try await flow.client.fetchHarnessOp(id: opID)
            guard !Task.isCancelled else { return }
            flow.applyOp(current, keepCompleting: false)
        }
    }

    /// A transient failure should not dismiss the browser. Persistent failures
    /// must not leave the sheet waiting forever for a result it cannot read.
    private func startPolling(_ stage: String, poll: @escaping @MainActor (ProviderLoginFlowModel) async throws -> Void) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var hasReadOp = false
            var unreachableSince: ContinuousClock.Instant?
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: self.pollInterval)
                guard !Task.isCancelled else { return }
                do {
                    try await poll(self)
                    guard !Task.isCancelled else { return }
                    if case .op = self.engine { hasReadOp = true }
                    if self.progressDetail == Self.reconnectingDetail { self.progressDetail = nil }
                    unreachableSince = nil
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    if RelayPowerClient.isMachineUnreachable(error) {
                        failures = 0
                        let now = ContinuousClock.now
                        let since = unreachableSince ?? now
                        unreachableSince = since
                        if self.step != .completing { self.progressDetail = Self.reconnectingDetail }
                        guard now - since >= self.lostContactPatience else { continue }
                        self.failedForConnectivity = true
                        self.fail(stage, reason: Self.lostContactMessage + " " + Self.failureReason(error))
                        return
                    }
                    unreachableSince = nil
                    if self.progressDetail == Self.reconnectingDetail { self.progressDetail = nil }
                    // Only a previously successful read distinguishes a lost
                    // in-memory login from a machine without the polling route.
                    if hasReadOp, (error as? CodexClientError)?.statusCode == 404 {
                        self.failedForConnectivity = true
                        self.fail(stage, reason: Self.machineRestartedMessage + " (HTTP 404)")
                        return
                    }
                    failures += 1
                    guard failures >= 3, self.sawSignInArtifacts || self.usedExecFallback else { continue }
                    self.fail(stage, error: error)
                    return
                }
            }
        }
    }

    /// A live op that produces no link within the patience window is the
    /// stalled shape (old machine build, or a login variant that needs a
    /// TTY): switch to the exec fallback instead of waiting forever.
    private func armOpLinkPatience() {
        fallbackTimerTask?.cancel()
        fallbackTimerTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.opLinkPatience)
            if Task.isCancelled { return }
            guard case .op = self.engine, !self.sawSignInArtifacts, !self.usedExecFallback else { return }
            guard self.isWaiting || self.step == .starting else { return }
            // Let the connectivity retry finish before trying another login route.
            if self.progressDetail == Self.reconnectingDetail {
                self.armOpLinkPatience()
                return
            }
            // The timer has fired. Leaving it registered would make the
            // fallback cancel its own URLSession requests during cleanup.
            self.fallbackTimerTask = nil
            await self.startExecFallback()
        }
    }

    // MARK: - Exec fallback engine

    private var execLogPath: String { "/tmp/relay-phone-login-\(provider.rawValue).log" }
    private var execInputPath: String { "/tmp/relay-phone-login-\(provider.rawValue).in" }

    /// Process pattern for `pkill -f` / `pgrep -f`. Providers with no login
    /// subcommand (Antigravity runs bare `agy`) match the login log path so we
    /// never kill an active agent job or unrelated CLI session.
    private var execProcessMatchPattern: String {
        loginArgument.isEmpty ? execLogPath : "\(loginBinaryName) \(loginArgument)"
    }

    /// Environment prefix for exec-mode launches. Antigravity's `agy` inspects
    /// SSH environment variables to enter its remote OAuth paste-back flow
    /// instead of trying to open a local desktop browser.
    private var execEnvPrefix: String {
        switch provider {
        case .antigravity:
            return "env -u DISPLAY SSH_CONNECTION='127.0.0.1 12345 127.0.0.1 22' SSH_CLIENT='127.0.0.1 12345 22' BROWSER=false"
        case .codex, .claude, .kimi, .bedrock, .azure, .unsupported:
            return ""
        }
    }

    private func startExecFallback() async {
        guard !usedExecFallback else { return }
        usedExecFallback = true
        cancelBackgroundWork()
        engine = nil
        step = .starting
        progressDetail = "Preparing the sign-in on your machine…"

        // Clear any stray login from earlier attempts — a silent
        // `codex login` still holds its localhost port. Best effort.
        _ = try? await client.execCommand(
            "pkill -f '\(execProcessMatchPattern)' >/dev/null 2>&1; true",
            timeoutMs: 8000
        )

        // A headless machine's PATH often misses the npm-global bin dir;
        // resolve an absolute path so the launch can't die as "command not
        // found".
        var binary = loginBinaryName
        if let resolved = await resolveLoginBinaryPath() {
            binary = resolved
        }
        guard step == .starting, !Task.isCancelled else { return }

        let launch = Self.execLaunchCommand(
            binary: binary,
            argument: loginArgument,
            logPath: execLogPath,
            inputPath: execInputPath,
            envPrefix: execEnvPrefix
        )
        do {
            let result = try await client.execCommand(launch, timeoutMs: 15000)
            guard step == .starting, !Task.isCancelled else { return }
            if let reason = Self.terminalFailure(result) {
                fail("Starting sign-in in Terminal", reason: reason)
                return
            }
        } catch {
            guard step == .starting, !Task.isCancelled else { return }
            fail("Starting sign-in in Terminal", error: error)
            return
        }

        engine = .exec(logPath: execLogPath, inputPath: execInputPath, launchCommand: launch, binaryPath: binary)
        step = .waitingForSignIn(RelayHarnessOp(id: "exec:\(provider.rawValue)", provider: provider))
        progressDetail = "Running `\(terminalLoginCommand)` on your machine…"
        startLogPolling(logPath: execLogPath)
        startConnectedWatcher()
    }

    private func startLogPolling(logPath: String) {
        startPolling("Checking sign-in in Terminal") { flow in
            let result = try await flow.client.execCommand(
                "tail -c 4000 \(logPath) 2>/dev/null; true",
                timeoutMs: 8000
            )
            guard !Task.isCancelled else { return }
            flow.ingestLoginOutput(result.stdout)
        }
    }

    private func ingestLoginOutput(_ text: String) {
        let stripped = Self.strippedTerminalText(text)
        terminalTail = stripped.split(whereSeparator: \.isNewline).last.flatMap { Self.safeDetail(String($0)) }

        // A login that errored will never produce a link — surface the
        // machine's own words now instead of spinning until the deadline.
        if !sawSignInArtifacts, step != .completing, step != .succeeded,
           let errorLine = Self.firstMachineError(in: stripped) {
            fail("Starting sign-in in Terminal", reason: Self.safeDetail(errorLine) ?? Self.failedMessage)
            return
        }

        // The code went in and the CLI turned it down: say so now rather than
        // waiting out the deadline (or, signing in again, calling it done).
        if step == .completing, let refusal = Self.loginRefusal(in: stripped) {
            fail("Completing sign-in in Terminal", reason: Self.safeDetail(refusal) ?? Self.failedMessage)
            return
        }

        let artifacts = Self.scanSignInArtifacts(in: stripped)
        guard artifacts.url != nil || artifacts.code != nil else { return }
        sawSignInArtifacts = true
        progressDetail = nil
        guard step != .completing, step != .succeeded else { return }
        let synthesized = RelayHarnessOp(
            id: "exec:\(provider.rawValue)",
            provider: provider,
            verificationURL: artifacts.url,
            userCode: artifacts.code
        )
        if case .waitingForSignIn(let current) = step,
           current.verificationURL == synthesized.verificationURL,
           current.userCode == synthesized.userCode {
            return
        }
        step = .waitingForSignIn(synthesized)
    }

    /// Resolve the provider CLI's absolute path on the machine, via one
    /// bounded exec: PATH lookup first, then the conventional headless
    /// locations (node's own bin dir is where npm-global CLIs live, and
    /// `~/.local/bin` is where `agy` and `kimi` install).
    private func resolveLoginBinaryPath() async -> String? {
        let name = loginBinaryName
        let probe = "command -v \(name) 2>/dev/null || "
            + "for d in \"$(dirname \"$(command -v node 2>/dev/null || echo /nonexistent)\")\" "
            + "\"$HOME/.local/bin\" /opt/node/bin /opt/node22/bin /usr/local/bin /usr/bin; do "
            + "[ -x \"$d/\(name)\" ] && { echo \"$d/\(name)\"; break; }; done"
        guard let result = try? await client.execCommand(probe, timeoutMs: 8000) else { return nil }
        let line = result.stdout
            .split(whereSeparator: \.isNewline)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let line, line.hasPrefix("/"), !line.contains(" "), !line.contains("'") else { return nil }
        return line
    }

    private func cleanUpExecLogin() async {
        _ = try? await client.execCommand(
            "pkill -f '\(execProcessMatchPattern)' >/dev/null 2>&1; rm -f \(execLogPath) \(execInputPath); true",
            timeoutMs: 8000
        )
    }

    // MARK: - Shared completion

    private func replayCallbackViaExec(_ url: URL) async {
        guard let command = Self.execReplayCommand(for: url) else {
            fail("Returning from the browser", reason: "The sign-in redirect wasn’t a valid local callback.")
            return
        }
        await completeViaTerminal(command, timeoutMs: 15000, stage: "Returning from the browser in Terminal")
    }

    private func completeViaTerminal(_ command: String, timeoutMs: Int, stage: String) async {
        do {
            let result = try await client.execCommand(command, timeoutMs: timeoutMs)
            if let reason = Self.terminalFailure(result) {
                fail(stage, reason: reason)
            } else {
                startConnectedWatcher()
            }
        } catch {
            fail(stage, error: error)
        }
    }

    /// The machine's own answer is the source of truth for both engines: the
    /// harness list flips `loggedIn` the moment the CLI stores its session.
    private func startConnectedWatcher() {
        connectedWatchTask?.cancel()
        connectedWatchTask = Task { [weak self] in
            guard let self else { return }
            let started = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: self.connectedPollInterval)
                if Task.isCancelled { return }
                if ContinuousClock.now - started > self.overallDeadline {
                    if self.step == .completing || self.isWaiting {
                        self.fail("Confirming sign-in", reason: Self.expiredMessage)
                    }
                    return
                }
                // Signing in again: the machine said signed in before anything
                // happened, so only a status read after the code went in counts.
                let mayTrustStatus = !self.startedSignedIn || self.step == .completing
                // And on the exec engine, only once the login itself has ended:
                // the old session still reads as signed in while the CLI is
                // exchanging the code, and calling it done there would kill it.
                var execEnded = false
                if mayTrustStatus,
                   case .exec(let logPath, _, _, _) = self.engine,
                   self.startedSignedIn || (self.provider == .antigravity && self.step == .completing) {
                    let outcome = await self.execLoginOutcome(logPath: logPath)
                    guard !Task.isCancelled else { return }
                    switch outcome {
                    case .running:
                        continue
                    case .refused(let line):
                        self.fail("Completing sign-in in Terminal", reason: Self.safeDetail(line) ?? Self.failedMessage)
                        return
                    case .ended:
                        execEnded = true
                    }
                }
                if mayTrustStatus,
                   let statuses = try? await self.client.fetchHarnesses() {
                    guard !Task.isCancelled else { return }
                    if let status = statuses.first(where: { $0.provider == self.provider }) {
                        if status.loggedIn == true {
                            self.finishConnected()
                            return
                        }
                    } else if self.provider == .antigravity,
                              self.step == .completing,
                              execEnded,
                              case .exec(_, _, _, let binaryPath) = self.engine,
                              await self.probeAntigravitySignedIn(binaryPath: binaryPath) {
                        self.finishConnected()
                        return
                    }
                }
            }
        }
    }

    private func probeAntigravitySignedIn(binaryPath: String) async -> Bool {
        guard let result = try? await client.execCommand("\(binaryPath) models", timeoutMs: 12000) else {
            return false
        }
        return result.exitCode == 0
    }

    private var isWaiting: Bool {
        if case .waitingForSignIn = step { return true }
        return false
    }

    private enum ExecLoginOutcome {
        case running
        case refused(String)
        case ended
    }

    /// One exec: is the login CLI still running, and if not, did it refuse
    /// the code? An unreadable answer counts as still running.
    private func execLoginOutcome(logPath: String) async -> ExecLoginOutcome {
        let command = "pgrep -f '\(execProcessMatchPattern)' >/dev/null 2>&1 && echo RELAY_LOGIN_RUNNING; "
            + "tail -c 2000 \(logPath) 2>/dev/null; true"
        guard let result = try? await client.execCommand(command, timeoutMs: 8000) else { return .running }
        if result.stdout.contains("RELAY_LOGIN_RUNNING") { return .running }
        if let refusal = Self.loginRefusal(in: Self.strippedTerminalText(result.stdout)) {
            return .refused(refusal)
        }
        return .ended
    }

    private func finishConnected() {
        let current = engine
        cancelBackgroundWork()
        engine = nil
        if case .exec = current {
            Task { await self.cleanUpExecLogin() }
        }
        progressDetail = nil
        step = .succeeded
    }

    private func stopEverythingKeepingStep() {
        let current = engine
        cancelBackgroundWork()
        engine = nil
        if case .exec = current {
            Task { await self.cleanUpExecLogin() }
        }
    }

    private func cancelBackgroundWork() {
        pollTask?.cancel()
        pollTask = nil
        connectedWatchTask?.cancel()
        connectedWatchTask = nil
        fallbackTimerTask?.cancel()
        fallbackTimerTask = nil
    }

    // MARK: - Pure helpers (testable)

    /// The one-shot launcher the fallback runs through `POST /v1/exec`:
    /// - a FIFO feeds the login's stdin so paste-back codes can be typed later
    ///   (a persistent writer fd keeps it open so the CLI never sees EOF);
    /// - util-linux `script` gives the CLI a real PTY and flushes every write
    ///   to the log (`-f`), which is what the phone polls; a machine without
    ///   `script` falls back to plain redirection;
    /// - `setsid` detaches the whole thing from exec's process group so the
    ///   endpoint's timeout kill can't take the login with it.
    nonisolated static func execLaunchCommand(
        binary: String,
        argument: String,
        logPath: String,
        inputPath: String,
        envPrefix: String = ""
    ) -> String {
        let invocation = argument.isEmpty ? binary : "\(binary) \(argument)"
        let command = envPrefix.isEmpty ? invocation : "\(envPrefix) \(invocation)"
        let scriptBody = "exec 3>\(inputPath); exec script -qefc \"\(command)\" \(logPath) < \(inputPath)"
            .replacingOccurrences(of: "'", with: "'\\''")
        let fallbackBody = "exec 3>\(inputPath); exec \(command) < \(inputPath) >> \(logPath) 2>&1"
            .replacingOccurrences(of: "'", with: "'\\''")
        return "rm -f \(logPath) \(inputPath) && mkfifo \(inputPath) && "
            + "if command -v script >/dev/null 2>&1; then "
            + "setsid bash -c '\(scriptBody)' >/dev/null 2>&1 & "
            + "else "
            + "setsid bash -c '\(fallbackBody)' >/dev/null 2>&1 & "
            + "fi; echo launched"
    }

    /// Remove ANSI control sequences (CSI, OSC, and lone escapes) plus
    /// carriage returns, so URL/code scanning sees plain text.
    nonisolated static func strippedTerminalText(_ text: String) -> String {
        var output = text
        for pattern in [
            "\u{1B}\\[[0-9;:?]*[ -/]*[@-~]", // CSI … final byte
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", // OSC … BEL / ST
            "\u{1B}[@-Z\\\\^_\\-]", // two-byte escapes
            "\r",
        ] {
            output = output.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return output
    }

    /// The failure shapes a login command prints instead of a link. Bounded
    /// to one trimmed line so the sheet can quote the machine verbatim.
    nonisolated static func firstMachineError(in text: String) -> String? {
        let markers = [
            "command not found",
            "No such file or directory",
            "Permission denied",
            "address already in use",
            "EADDRINUSE",
        ]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if markers.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                return String(line.prefix(160))
            }
        }
        return nil
    }

    /// What a login CLI prints when the pasted code is refused.
    nonisolated static func loginRefusal(in text: String) -> String? {
        let markers = ["Invalid code", "OAuth error", "Login failed", "invalid_grant"]
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if markers.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                return String(line.prefix(160))
            }
        }
        return nil
    }

    /// Mirror of relayd's login-output scrape: first https URL, first
    /// XXXX-YYYY user code — with URLs removed before the code scan so a
    /// code-shaped fragment inside a long OAuth URL is never shown as one.
    nonisolated static func scanSignInArtifacts(in text: String) -> (url: URL?, code: String?) {
        let urlPattern = "https?://[^ \t\n\"'<>]+"
        var url: URL?
        if let range = text.range(of: urlPattern, options: .regularExpression) {
            url = URL(string: String(text[range]))
        }
        let withoutURLs = text.replacingOccurrences(of: urlPattern, with: " ", options: .regularExpression)
        var code: String?
        if let range = withoutURLs.range(of: "\\b[A-Z0-9]{4,8}-[A-Z0-9]{4,8}\\b", options: .regularExpression) {
            code = String(withoutURLs[range])
        }
        return (url, code)
    }

    /// A captured localhost callback, rebuilt as one bounded command the
    /// machine runs against its own loopback. Returns nil for anything that
    /// is not a plain-http localhost URL or that can't be quoted safely.
    nonisolated static func execReplayCommand(for url: URL) -> String? {
        guard isLocalLoginCallback(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let port = components.port ?? 80
        var pathAndQuery = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { pathAndQuery += "?\(query)" }
        let replay = "http://127.0.0.1:\(port)\(pathAndQuery)"
        guard !replay.contains("'"), !replay.contains("\\"), !replay.contains("\u{0}") else { return nil }
        let script = "fetch(process.argv[1],{signal:AbortSignal.timeout(8000)})"
            + ".then(r=>process.exit(r.status<500?0:1)).catch(()=>process.exit(1))"
        return "node -e '\(script)' '\(replay)'"
    }

    /// Single-quote text for a bash command line; nil when it cannot be
    /// quoted safely (the pasted code is user input).
    nonisolated static func shellSingleQuoted(_ text: String) -> String? {
        guard !text.contains("'"), !text.contains("\\"), !text.contains("\u{0}"),
              text.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return "'\(text)'"
    }
}
