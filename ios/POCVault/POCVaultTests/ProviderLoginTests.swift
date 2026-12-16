import XCTest
@testable import POCVault

/// Direct provider login from the phone: op decoding, the pure scrapers and
/// command builders, and the `ProviderLoginFlowModel` state machine — both
/// the modern op engine and the legacy-machine exec fallback — against a
/// stubbed node client.
final class ProviderLoginTests: XCTestCase {
    // MARK: - RelayHarnessOp decoding

    func testHarnessOpDecodesWaitingForUserWithSignInArtifacts() throws {
        let op = try Self.decodeOp(
            """
            {"op": {
              "id": "0a0b0c0d-0000-4000-8000-000000000001",
              "provider": "codex",
              "action": "login",
              "status": "waiting_for_user",
              "verificationUrl": "https://auth.example/oauth/authorize?client=x",
              "userCode": "ABCD-EFGH",
              "expiresAt": "2026-08-29T00:10:00Z",
              "createdAt": "2026-08-29T00:00:00Z",
              "updatedAt": "2026-08-29T00:00:01Z",
              "finishedAt": null,
              "error": null,
              "logTail": "Open https://auth.example/... in your browser"
            }}
            """
        )
        XCTAssertEqual(op.provider, .codex)
        XCTAssertEqual(op.action, "login")
        XCTAssertEqual(op.status, .waitingForUser)
        XCTAssertTrue(op.isActive)
        XCTAssertEqual(op.verificationURL?.absoluteString, "https://auth.example/oauth/authorize?client=x")
        XCTAssertEqual(op.userCode, "ABCD-EFGH")
    }

    func testHarnessOpDecodingIsLenientAboutUnknownsAndExtras() throws {
        // The callback route answers {op, upstreamStatus}; extra keys must not break decoding,
        // and a status this app version doesn't know must land on .unknown, not throw.
        let op = try Self.decodeOp(
            """
            {"op": {
              "id": "0a0b0c0d-0000-4000-8000-000000000002",
              "provider": "claude",
              "status": "brand_new_status",
              "verificationUrl": "not a url at all ://",
              "userCode": "  "
            }, "upstreamStatus": 200}
            """
        )
        XCTAssertEqual(op.provider, .claude)
        XCTAssertEqual(op.status, .unknown)
        XCTAssertFalse(op.isActive)
        XCTAssertNil(op.userCode)
    }

    // MARK: - Pure helpers

    func testLocalLoginCallbackDetection() {
        XCTAssertTrue(ProviderLoginFlowModel.isLocalLoginCallback(URL(string: "http://localhost:1455/auth/callback?code=x")!))
        XCTAssertTrue(ProviderLoginFlowModel.isLocalLoginCallback(URL(string: "http://127.0.0.1:1455/auth/callback")!))
        XCTAssertFalse(ProviderLoginFlowModel.isLocalLoginCallback(URL(string: "https://auth.example/oauth/authorize")!))
        XCTAssertFalse(ProviderLoginFlowModel.isLocalLoginCallback(URL(string: "https://localhost/auth/callback")!),
                       "only plain-http localhost is the CLI's login server")
        XCTAssertFalse(ProviderLoginFlowModel.isLocalLoginCallback(URL(string: "relay://localhost/auth")!))
    }

    func testTerminalTextStrippingAndArtifactScan() {
        let raw = "\u{1B}[1;32mprompt$\u{1B}[0m codex login\r\n"
            + "\u{1B}]0;title\u{07}Open \u{1B}[4mhttps://auth.example/oauth/authorize?state=ABCD-1234&x=1\u{1B}[24m in your browser\r\n"
            + "then enter code WXYZ-2345 to continue\r\n"
        let stripped = ProviderLoginFlowModel.strippedTerminalText(raw)
        XCTAssertFalse(stripped.contains("\u{1B}"), "ANSI sequences must be gone")
        XCTAssertFalse(stripped.contains("\r"))

        let artifacts = ProviderLoginFlowModel.scanSignInArtifacts(in: stripped)
        XCTAssertEqual(artifacts.url?.absoluteString, "https://auth.example/oauth/authorize?state=ABCD-1234&x=1")
        XCTAssertEqual(artifacts.code, "WXYZ-2345", "the code inside the URL must not win over the real one")
    }

    func testExecReplayCommandBuildsLoopbackFetchAndRejectsBadInput() {
        let command = ProviderLoginFlowModel.execReplayCommand(
            for: URL(string: "http://localhost:1455/auth/callback?code=abc123&state=st")!
        )
        XCTAssertNotNil(command)
        XCTAssertTrue(command?.contains("'http://127.0.0.1:1455/auth/callback?code=abc123&state=st'") == true)
        XCTAssertTrue(command?.hasPrefix("node -e ") == true)

        XCTAssertNil(ProviderLoginFlowModel.execReplayCommand(for: URL(string: "https://evil.example/auth/callback")!))
        XCTAssertNil(ProviderLoginFlowModel.execReplayCommand(for: URL(string: "http://localhost:1455/auth/callback?code=a'b")!))
    }

    func testExecLaunchCommandShape() {
        let command = ProviderLoginFlowModel.execLaunchCommand(
            binary: "/opt/node/bin/codex",
            argument: "login",
            logPath: "/tmp/relay-phone-login-codex.log",
            inputPath: "/tmp/relay-phone-login-codex.in"
        )
        XCTAssertTrue(command.contains("mkfifo /tmp/relay-phone-login-codex.in"))
        XCTAssertTrue(command.contains("script -qefc \"/opt/node/bin/codex login\" /tmp/relay-phone-login-codex.log"),
                      "the PTY path must run through util-linux script")
        XCTAssertTrue(command.contains("setsid"), "the login must escape exec's process-group kill")
        XCTAssertTrue(command.contains("else"), "a machine without script still launches with plain redirection")
    }

    func testShellSingleQuotedRejectsUnsafeText() {
        XCTAssertEqual(ProviderLoginFlowModel.shellSingleQuoted("abc-123#st"), "'abc-123#st'")
        XCTAssertNil(ProviderLoginFlowModel.shellSingleQuoted("a'b"))
        XCTAssertNil(ProviderLoginFlowModel.shellSingleQuoted("a\\b"))
        XCTAssertNil(ProviderLoginFlowModel.shellSingleQuoted("a\nb"))
    }

    // MARK: - Op engine

    @MainActor
    func testFlowReachesWaitingThenSucceedsFromPolling() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op-1", provider: "claude", status: "running")
        stub.currentOp = try Self.op(
            id: "op-1", provider: "claude", status: "waiting_for_user",
            url: "https://provider.example/authorize?flow=paste"
        )
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        try await Self.waitUntil { if case .waitingForSignIn = flow.step { return true }; return false }

        stub.currentOp = try Self.op(id: "op-1", provider: "claude", status: "succeeded")
        try await Self.waitUntil { flow.step == .succeeded }
    }

    @MainActor
    func testOpLostToAMachineRestartSaysSoInsteadOfSpinning() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op-1", provider: "codex", status: "running")
        stub.currentOp = try Self.op(
            id: "op-1", provider: "codex", status: "waiting_for_user",
            url: "https://auth.openai.com/oauth/authorize?x=1"
        )
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        // Wait for the polled op (it carries the link), so the machine has
        // shown this op at least once before it forgets it.
        try await Self.waitUntil {
            if case .waitingForSignIn(let op) = flow.step { return op.verificationURL != nil }
            return false
        }

        // relayd restarted: the route still answers, the in-memory op is gone.
        stub.currentOp = nil
        try await Self.waitUntil { if case .failed = flow.step { return true }; return false }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a connection error") }
        XCTAssertTrue(message.contains(ProviderLoginFlowModel.machineRestartedMessage))
        XCTAssertTrue(message.contains("HTTP 404"))
        XCTAssertTrue(flow.failedForConnectivity)
    }

    @MainActor
    func testMachineThatStopsAnsweringMidSignInIsCalledLostNotANetworkProblem() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op-1", provider: "codex", status: "running")
        stub.currentOp = try Self.op(
            id: "op-1", provider: "codex", status: "waiting_for_user",
            url: "https://auth.openai.com/oauth/authorize?x=1"
        )
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        flow.lostContactPatience = .milliseconds(150)

        await flow.start()
        try await Self.waitUntil { if case .waitingForSignIn = flow.step { return true }; return false }

        // Idle auto-stop: every request now fails below HTTP.
        stub.fetchOpError = URLError(.cannotConnectToHost)
        try await Self.waitUntil { flow.progressDetail == ProviderLoginFlowModel.reconnectingDetail }
        try await Self.waitUntil { if case .failed = flow.step { return true }; return false }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a connection error") }
        XCTAssertTrue(message.contains(ProviderLoginFlowModel.lostContactMessage))
        XCTAssertTrue(message.contains("-1004"))
        XCTAssertTrue(flow.failedForConnectivity)
    }

    @MainActor
    func testBriefUnreachabilityRecoversWithoutFailing() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op-1", provider: "claude", status: "running")
        stub.currentOp = try Self.op(
            id: "op-1", provider: "claude", status: "waiting_for_user",
            url: "https://provider.example/authorize?flow=paste"
        )
        let flow = Self.makeFastFlow(client: stub, provider: .claude)
        flow.lostContactPatience = .seconds(30)

        await flow.start()
        try await Self.waitUntil { if case .waitingForSignIn = flow.step { return true }; return false }
        stub.fetchOpError = URLError(.timedOut)
        try await Self.waitUntil { flow.progressDetail == ProviderLoginFlowModel.reconnectingDetail }
        stub.fetchOpError = nil
        try await Self.waitUntil { flow.progressDetail == nil }
        stub.currentOp = try Self.op(id: "op-1", provider: "claude", status: "succeeded")
        try await Self.waitUntil { flow.step == .succeeded }
        XCTAssertFalse(flow.failedForConnectivity)
    }

    @MainActor
    func testUnreachableMachineAtStartIsAConnectivityFailure() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = URLError(.cannotConnectToHost)
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()

        guard case .failed(let message) = flow.step else { return XCTFail("Expected a connection error") }
        XCTAssertTrue(message.contains(ProviderLoginFlowModel.notReachableMessage))
        XCTAssertTrue(message.contains("-1004"))
        XCTAssertTrue(flow.failedForConnectivity)

        // A retry that reaches the machine clears the flag.
        stub.startError = nil
        stub.startResult = try Self.op(id: "op-2", provider: "codex", status: "running")
        stub.currentOp = stub.startResult
        await flow.start()
        XCTAssertFalse(flow.failedForConnectivity)
    }

    @MainActor
    func testLoginRejectionShowsProviderStatusAndMachineReason() async {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(401, "device token is not valid")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a refusal") }
        XCTAssertTrue(message.contains("Codex"))
        XCTAssertTrue(message.contains("HTTP 401"))
        XCTAssertFalse(flow.failedForConnectivity)
        XCTAssertTrue(message.contains("device token is not valid"))
    }

    @MainActor
    func testNetworkFailureShowsTheReasonAndSystemCode() async {
        let stub = StubHarnessLoginClient()
        let flow = Self.makeFastFlow(client: stub, provider: .claude)
        for (error, detail) in [(URLError(.timedOut), "timed out"),
                                (URLError(.cannotFindHost), "address"),
                                (URLError(.secureConnectionFailed), "TLS"),
                                (URLError(.cancelled), "cancelled")] {
            stub.startError = error
            await flow.start()
            guard case .failed(let message) = flow.step else { return XCTFail("Expected a failure") }
            XCTAssertTrue(message.contains("Claude Code"))
            XCTAssertTrue(message.contains(detail), message)
            XCTAssertTrue(message.contains(String(error.errorCode)), message)
        }
    }

    @MainActor
    func testUnreadableLoginResponseIsDistinctFromAConnectionFailure() async {
        let stub = StubHarnessLoginClient()
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        stub.startError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "private response"))
        await flow.start()
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a failure") }
        XCTAssertTrue(message.contains("unexpected format"))
        XCTAssertFalse(message.contains("private response"))
    }

    @MainActor
    func testRepeatedStatusFailuresAfterALinkDoNotLeaveSignInSpinning() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op", provider: "codex", status: "waiting_for_user",
                                     url: "https://provider.example/authorize")
        stub.fetchOpError = CodexClientError.httpFailure(503, "machine is restarting")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        await flow.start()
        try await Self.waitUntil { if case .failed = flow.step { return true }; return false }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected polling to stop") }
        XCTAssertTrue(message.contains("Checking sign-in"))
        XCTAssertTrue(message.contains("HTTP 503"))
        XCTAssertTrue(message.contains("machine is restarting"))
    }

    @MainActor
    func testFlowAdoptsAlreadyRunningLoginOnConflict() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(409, "a login operation is already running for claude")
        let existing = try Self.op(
            id: "op-existing", provider: "claude", status: "waiting_for_user",
            url: "https://provider.example/authorize"
        )
        stub.listedOps = [
            try Self.op(id: "op-other", provider: "codex", status: "waiting_for_user"),
            try Self.op(id: "op-done", provider: "claude", status: "succeeded"),
            existing,
        ]
        stub.currentOp = existing
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        guard case .waitingForSignIn(let op) = flow.step else {
            return XCTFail("expected waitingForSignIn, got \(flow.step)")
        }
        XCTAssertEqual(op.id, "op-existing", "must adopt the live login for the same provider")
    }

    @MainActor
    func testSubmitPastedCodeSendsTrimmedTextAndHoldsCompleting() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(
            id: "op-1", provider: "claude", status: "waiting_for_user",
            url: "https://provider.example/authorize"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        flow.pastedCode = "  the-pasted-code#state \n"
        await flow.submitPastedCode()

        XCTAssertEqual(stub.sentInputs, [StubHarnessLoginClient.SentInput(opID: "op-1", text: "the-pasted-code#state")])
        XCTAssertEqual(flow.step, .completing, "the CLI needs a moment to confirm; don't bounce back to sign-in")

        stub.currentOp = try Self.op(id: "op-1", provider: "claude", status: "succeeded")
        try await Self.waitUntil { flow.step == .succeeded }
    }

    @MainActor
    func testBrowserCallbackIsForwardedAndTerminalFailureSurfaces() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(
            id: "op-9", provider: "codex", status: "waiting_for_user",
            url: "https://auth.example/oauth/authorize"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        XCTAssertTrue(flow.usesLocalCallback)

        await flow.start()
        let callback = URL(string: "http://localhost:1455/auth/callback?code=abc")!
        await flow.deliverBrowserCallback(callback)
        XCTAssertEqual(stub.forwardedCallbacks, [StubHarnessLoginClient.ForwardedCallback(opID: "op-9", url: callback)])
        XCTAssertEqual(flow.step, .completing)

        stub.currentOp = try Self.op(id: "op-9", provider: "codex", status: "failed", error: "login exited with code 1")
        try await Self.waitUntil { if case .failed = flow.step { return true }; return false }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a login error") }
        XCTAssertTrue(message.contains("login exited with code 1"))
    }

    @MainActor
    func testCodeSubmissionFailureDoesNotEchoThePastedCode() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op", provider: "claude", status: "waiting_for_user")
        stub.inputError = CodexClientError.httpFailure(409, "Login has already finished. Rejected abc#xyz")
        let flow = Self.makeFastFlow(client: stub, provider: .claude)
        await flow.start()
        await flow.submitPasted(["abc#xyz"])
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a submission failure") }
        XCTAssertTrue(message.contains("Sending the sign-in code"))
        XCTAssertTrue(message.contains("HTTP 409"))
        XCTAssertTrue(message.contains("Login has already finished"))
        XCTAssertFalse(message.contains("abc"))
        XCTAssertFalse(message.contains("xyz"))
    }

    @MainActor
    func testAnEchoedCodeIsHiddenEvenWithoutAnyTokenPrefix() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op", provider: "kimi", status: "waiting_for_user")
        stub.inputError = CodexClientError.httpFailure(400, "Invalid input 731892")
        let flow = Self.makeFastFlow(client: stub, provider: .kimi)
        await flow.start()
        await flow.submitPasted(["731892"])
        guard case .failed(let message) = flow.step else { return XCTFail("Expected an input failure") }
        XCTAssertTrue(message.contains("Invalid input"))
        XCTAssertFalse(message.contains("731892"))
    }

    @MainActor
    func testCallbackRefusalShowsTheReasonWithoutTheAuthorizationURL() async throws {
        let stub = StubHarnessLoginClient()
        stub.startResult = try Self.op(id: "op", provider: "codex", status: "waiting_for_user")
        let callback = try XCTUnwrap(URL(string: "http://localhost:1455/auth/callback?code=private&state=test"))
        stub.forwardError = CodexClientError.httpFailure(502, "Login server unreachable at \(callback.absoluteString)")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        await flow.start()
        await flow.deliverBrowserCallback(callback)
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a callback failure") }
        XCTAssertTrue(message.contains("browser"))
        XCTAssertTrue(message.contains("HTTP 502"))
        XCTAssertTrue(message.contains("Login server unreachable"))
        XCTAssertFalse(message.contains("localhost"))
        XCTAssertFalse(message.contains("private"))
    }

    @MainActor
    func testCancelTellsTheMachineAndResets() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(id: "op-1", provider: "claude", status: "waiting_for_user", url: "https://p.example/a")
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        await flow.cancel()
        XCTAssertEqual(stub.cancelledOpIDs, ["op-1"])
        XCTAssertEqual(flow.step, .idle)
    }

    @MainActor
    func testOpCallback404FallsBackToExecReplay() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(
            id: "op-9", provider: "codex", status: "waiting_for_user",
            url: "https://auth.example/oauth/authorize"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        stub.forwardError = CodexClientError.httpFailure(404, "not found")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        await flow.deliverBrowserCallback(URL(string: "http://localhost:1455/auth/callback?code=abc")!)

        let replay = stub.execCommands.last
        XCTAssertTrue(replay?.contains("http://127.0.0.1:1455/auth/callback?code=abc") == true,
                      "an old machine still gets the callback, via exec: \(replay ?? "<none>")")
        XCTAssertEqual(flow.step, .completing)

        stub.harnesses = [try Self.harness(provider: "codex", loggedIn: true)]
        try await Self.waitUntil { flow.step == .succeeded }
    }

    // MARK: - Exec fallback engine (any machine)

    @MainActor
    func testTerminalFallbackReportsTheFailedRequestAndCanRetry() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(404, "not found")
        stub.execError = CodexClientError.httpFailure(429, "too many concurrent commands")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)
        await flow.start()
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a terminal failure") }
        XCTAssertTrue(message.contains("Terminal"))
        XCTAssertTrue(message.contains("HTTP 429"))
        XCTAssertTrue(message.contains("too many concurrent commands"))
        stub.startError = nil
        stub.execError = nil
        stub.startResult = try Self.op(id: "new", provider: "codex", status: "waiting_for_user",
                                     url: "https://provider.example/authorize")
        await flow.start()
        guard case .waitingForSignIn = flow.step else { return XCTFail("Retry must clear the failure") }
        await flow.cancel()
    }

    @MainActor
    func testTerminalStatusDeadlineStillAppliesWhenTheLoginProcessStaysRunning() async throws {
        let stub = StubHarnessLoginClient()
        stub.harnesses = [try Self.harness(provider: "claude", loggedIn: true)]
        stub.startError = CodexClientError.httpFailure(404, "not found")
        stub.execResults = [(contains: "pgrep", result: CodexExecResult(exitCode: 0, stdout: "RELAY_LOGIN_RUNNING"))]
        let flow = Self.makeFastFlow(client: stub, provider: .claude)
        await flow.start()
        flow.overallDeadline = .zero
        await flow.submitPasted(["a-code#state"])
        try await Self.waitUntil { if case .failed = flow.step { return true }; return false }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a timeout") }
        XCTAssertTrue(message.contains("timed out"))
    }

    @MainActor
    func testTerminalLaunchFailureShowsExitAndRedactedStderr() async {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(404, "not found")
        stub.execResults = [(contains: "mkfifo", result: CodexExecResult(
            exitCode: 1, stderr: "\u{1B}[31mmkfifo: Permission denied\u{1B}[0m Authorization: Bearer private\nsecond line"
        ))]
        let flow = Self.makeFastFlow(client: stub, provider: .claude)
        await flow.start()
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a launch failure") }
        XCTAssertTrue(message.contains("Terminal"))
        XCTAssertTrue(message.contains("exit code 1"))
        XCTAssertTrue(message.contains("Permission denied"))
        XCTAssertFalse(message.contains("private"))
        XCTAssertFalse(message.contains("second line"))
        XCTAssertFalse(message.contains("\u{1B}"))
    }

    @MainActor
    func testSlowLoginCanStillLaunchTheTerminalFallback() async throws {
        let stub = StubHarnessLoginClient()
        let running = try Self.op(id: "op-slow", provider: "codex", status: "running")
        stub.startResult = running
        stub.currentOp = running
        stub.loginLog = "Visit https://provider.example/sign-in"
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        try await Self.waitUntil {
            if case .failed = flow.step { return true }
            if case .waitingForSignIn(let op) = flow.step { return op.verificationURL != nil }
            return false
        }
        guard case .waitingForSignIn(let op) = flow.step else {
            return XCTFail("Expected a sign-in link after the fallback, got \(flow.step)")
        }
        XCTAssertEqual(op.verificationURL?.host, "provider.example")
        await flow.cancel()
    }

    @MainActor
    func testMissingOpRoutesFallBackToExecLoginEndToEnd() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(404, "not found")
        stub.execResults = [(contains: "command -v claude", result: CodexExecResult(exitCode: 0, stdout: "/opt/node/bin/claude\n"))]
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        XCTAssertTrue(stub.execCommands.first?.contains("pkill") == true, "stray logins are cleared first")
        let launch = stub.execCommands.first(where: { $0.contains("mkfifo") })
        XCTAssertTrue(launch?.contains("/opt/node/bin/claude auth login") == true,
                      "the resolved absolute path must be launched: \(launch ?? "<none>")")

        // The CLI writes its link (with ANSI noise) into the polled log.
        stub.loginLog = "\u{1B}[1mVisit\u{1B}[0m https://provider.example/authorize?flow=paste and paste the code\r\n"
        try await Self.waitUntil {
            if case .waitingForSignIn(let op) = flow.step { return op.verificationURL != nil }
            return false
        }
        XCTAssertTrue(flow.terminalTail?.contains("Visit") == true,
                      "the sheet surfaces the machine's own output while a link is pending")

        // Pasting writes the code into the FIFO feeding the login's stdin.
        flow.pastedCode = " paste-code-123#state-9 "
        await flow.submitPastedCode()
        let paste = stub.execCommands.last
        XCTAssertTrue(paste?.contains("'paste-code-123#state-9'") == true && paste?.contains(".in") == true,
                      "expected a FIFO write, got: \(paste ?? "<none>")")
        XCTAssertEqual(flow.step, .completing)

        // The machine's own status is the confirmation.
        stub.harnesses = [try Self.harness(provider: "claude", loggedIn: true)]
        try await Self.waitUntil { flow.step == .succeeded }
        try await Self.waitUntil { stub.execCommands.last?.contains("rm -f") == true }
    }

    @MainActor
    func testExecLoginErrorLineFailsFastWithTheMachinesWords() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(404, "not found")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        stub.loginLog = "sh: 1: codex: command not found https://provider.example/?code=private\r\n"
        try await Self.waitUntil {
            if case .failed(let message) = flow.step { return message.contains("command not found") }
            return false
        }
        guard case .failed(let message) = flow.step else { return XCTFail("Expected a terminal failure") }
        XCTAssertFalse(message.contains("private"))
        XCTAssertFalse(flow.terminalTail?.contains("private") == true)
    }

    @MainActor
    func testOpThatDiesWithoutALinkRetriesThroughExec() async throws {
        let stub = StubHarnessLoginClient()
        // The op starts but the CLI dies instantly (the no-TTY shape).
        stub.startResult = try Self.op(id: "op-1", provider: "codex", status: "running")
        stub.currentOp = try Self.op(id: "op-1", provider: "codex", status: "failed", error: "login exited with code 1")
        let flow = Self.makeFastFlow(client: stub, provider: .codex)

        await flow.start()
        try await Self.waitUntil { stub.execCommands.contains(where: { $0.contains("mkfifo") }) }
        XCTAssertTrue(stub.execCommands.contains(where: { $0.contains("codex login") }))
    }

    // MARK: - Signing in again

    func testClaudeCodeMustCarryBothHalves() {
        XCTAssertTrue(ProviderLoginFlowModel.isCompleteClaudeCode("abc123#st_456"))
        XCTAssertFalse(ProviderLoginFlowModel.isCompleteClaudeCode("abc123"), "the state half is missing")
        XCTAssertFalse(ProviderLoginFlowModel.isCompleteClaudeCode("abc123#"))
        XCTAssertFalse(ProviderLoginFlowModel.isCompleteClaudeCode("#st"))
        XCTAssertFalse(ProviderLoginFlowModel.isCompleteClaudeCode("a#b#c"))
        XCTAssertFalse(ProviderLoginFlowModel.isCompleteClaudeCode("abc 123#st"))
    }

    @MainActor
    func testPartialClaudeCodeIsCaughtBeforeItReachesTheMachine() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(
            id: "op-1", provider: "claude", status: "waiting_for_user",
            url: "https://claude.com/cai/oauth/authorize?code=true"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        await flow.submitPasted(["only-the-code-half"])

        XCTAssertTrue(stub.sentInputs.isEmpty, "a half code would end the CLI's login for nothing")
        XCTAssertEqual(flow.pasteError, ProviderLoginFlowModel.partialClaudeCodeMessage)
        if case .waitingForSignIn = flow.step {} else { XCTFail("expected to stay on sign-in, got \(flow.step)") }

        await flow.submitPasted(["  code-half#state-half\n"])
        XCTAssertEqual(stub.sentInputs, [StubHarnessLoginClient.SentInput(opID: "op-1", text: "code-half#state-half")])
        XCTAssertNil(flow.pasteError)
    }

    /// The revoked-token case: the CLI's status still says signed in, so the
    /// flow must not call it done before the new sign-in has actually happened.
    @MainActor
    func testSigningInAgainIgnoresTheStaleSignedInStatus() async throws {
        let stub = StubHarnessLoginClient()
        stub.harnesses = [try Self.harness(provider: "claude", loggedIn: true)]
        let waiting = try Self.op(
            id: "op-1", provider: "claude", status: "waiting_for_user",
            url: "https://claude.com/cai/oauth/authorize?code=true"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        try await Task.sleep(for: .milliseconds(300))
        if case .waitingForSignIn = flow.step {} else { XCTFail("finished before any sign-in: \(flow.step)") }

        await flow.submitPasted(["new-code#state"])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(flow.step, .completing, "only the login op finishing may confirm a second sign-in")

        stub.currentOp = try Self.op(id: "op-1", provider: "claude", status: "succeeded")
        try await Self.waitUntil { flow.step == .succeeded }
    }

    /// An older relayd (no op routes) and a stale "signed in": after the code
    /// goes in, the flow must wait for the login CLI to exit before calling it
    /// done, or it would kill the login mid-exchange.
    @MainActor
    func testExecSignInAgainWaitsForTheLoginToEnd() async throws {
        let stub = StubHarnessLoginClient()
        stub.startError = CodexClientError.httpFailure(404, "not found")
        stub.harnesses = [try Self.harness(provider: "claude", loggedIn: true)]
        stub.execResults = [
            (contains: "pgrep", result: CodexExecResult(exitCode: 0, stdout: "RELAY_LOGIN_RUNNING\n")),
            (contains: "command -v claude", result: CodexExecResult(exitCode: 0, stdout: "/usr/bin/claude\n")),
        ]
        let flow = Self.makeFastFlow(client: stub, provider: .claude)

        await flow.start()
        stub.loginLog = "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true\nPaste code here if prompted > "
        try await Self.waitUntil {
            if case .waitingForSignIn(let op) = flow.step { return op.verificationURL != nil }
            return false
        }
        await flow.submitPasted(["new-code#state"])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(flow.step, .completing, "the login is still exchanging the code")
        XCTAssertFalse(stub.execCommands.contains(where: { $0.contains("pkill") && $0.contains("rm -f") }),
                       "the running login must not be killed and cleaned up")

        stub.execResults[0] = (contains: "pgrep", result: CodexExecResult(exitCode: 0, stdout: "Login successful.\n"))
        try await Self.waitUntil { flow.step == .succeeded }
    }

    func testHarnessWithARefusedSignInReadsAsExpired() throws {
        let harness = try CodexClient.makeDecoder().decode(
            RelayHarnessStatus.self,
            from: Data("""
            {"provider": "claude", "installed": true, "loggedIn": false, "authKind": "subscription",
             "authRejected": {"at": "2026-10-07T07:09:26Z",
                              "reason": "Failed to authenticate. API Error: 401 OAuth access token has been revoked."}}
            """.utf8)
        )
        XCTAssertEqual(harness.shortStatus, "Sign-in expired")
        XCTAssertTrue(harness.isConfirmedUnavailable)
        XCTAssertEqual(harness.authRejection?.displayReason, "OAuth access token has been revoked")
        XCTAssertEqual(
            RelayHarnessAuthRejection(at: nil, reason: "Failed to authenticate: OAuth session expired and could not be refreshed").displayReason,
            "OAuth session expired and could not be refreshed"
        )
        XCTAssertTrue(harness.actionMessage?.contains("stopped working (OAuth access token has been revoked)") == true,
                      harness.actionMessage ?? "<nil>")

        let plain = try Self.harness(provider: "claude", loggedIn: true)
        XCTAssertNil(plain.authRejection)
        XCTAssertEqual(plain.shortStatus, "Connected")
    }

    func testFailedRunAsksForSignInFromTheMachineOrTheErrorItself() throws {
        func job(_ fields: [String: Any]) throws -> CodexJob {
            var all: [String: Any] = ["id": "job-1", "provider": "claude", "status": "failed"]
            all.merge(fields) { _, new in new }
            return try CodexClient.makeDecoder().decode(CodexJob.self, from: JSONSerialization.data(withJSONObject: all))
        }
        // relayd says so.
        XCTAssertTrue(try job(["signInRequired": true, "error": "anything"]).needsProviderSignIn)
        // An older relayd: the CLI's own words are enough.
        XCTAssertTrue(try job(["error": "Failed to authenticate. API Error: 401 OAuth access token has been revoked."]).needsProviderSignIn)
        XCTAssertTrue(try job(["error": "Failed to authenticate: OAuth session expired and could not be refreshed"]).needsProviderSignIn)
        XCTAssertTrue(try job(["provider": "codex", "error": "stream error: refresh_token_reused"]).needsProviderSignIn)
        // Not a sign-in problem.
        XCTAssertFalse(try job(["error": "claude exited with code 1"]).needsProviderSignIn)
        XCTAssertFalse(try job(["status": "succeeded", "signInRequired": true]).needsProviderSignIn)
        XCTAssertFalse(try job([
            "error": String(repeating: "I checked the deploy and the logs. ", count: 30) + "API Error: 401 OAuth token has expired.",
        ]).needsProviderSignIn, "an agent quoting a 401 deep in its answer is not its own sign-in failing")
    }

    // MARK: - Antigravity (agy) direct sign-in

    func testHarnessOpDecodesAntigravityProvider() throws {
        let op = try Self.decodeOp(
            """
            {"op": {
              "id": "0a0b0c0d-0000-4000-8000-000000000003",
              "provider": "antigravity",
              "action": "login",
              "status": "waiting_for_user",
              "verificationUrl": "https://accounts.google.com/o/oauth2/v2/auth?client_id=agy"
            }}
            """
        )
        XCTAssertEqual(op.provider, .antigravity)
        XCTAssertEqual(op.action, "login")
        XCTAssertEqual(op.status, .waitingForUser)
        XCTAssertTrue(op.isActive)
        XCTAssertEqual(op.verificationURL?.absoluteString, "https://accounts.google.com/o/oauth2/v2/auth?client_id=agy")
        XCTAssertNil(op.userCode)
    }

    @MainActor
    func testAntigravityFlowUsesPasteBackAndBareAgyCommand() {
        let flow = ProviderLoginFlowModel(client: StubHarnessLoginClient(), provider: .antigravity)
        XCTAssertFalse(flow.usesLocalCallback, "Google OAuth blocks embedded WKWebView and must use Safari paste-back")
        XCTAssertEqual(flow.loginBinaryName, "agy")
        XCTAssertEqual(flow.terminalLoginCommand, "agy", "agy has no login subcommand and must have no trailing space")
    }

    func testExecLaunchCommandSupportsEmptyArgumentAndEnvPrefix() {
        let command = ProviderLoginFlowModel.execLaunchCommand(
            binary: "/home/user/.local/bin/agy",
            argument: "",
            logPath: "/tmp/relay-phone-login-antigravity.log",
            inputPath: "/tmp/relay-phone-login-antigravity.in",
            envPrefix: "env -u DISPLAY SSH_CONNECTION='127.0.0.1 12345 127.0.0.1 22' SSH_CLIENT='127.0.0.1 12345 22' BROWSER=false"
        )
        XCTAssertTrue(command.contains("SSH_CONNECTION"))
        XCTAssertTrue(command.contains("SSH_CLIENT"))
        XCTAssertTrue(command.contains("BROWSER=false"))
        XCTAssertTrue(command.contains("/home/user/.local/bin/agy\""))
        XCTAssertFalse(command.contains("agy login"), "agy must never be invoked with a login subcommand")
    }

    @MainActor
    func testAntigravityOpModePasteBackSucceeds() async throws {
        let stub = StubHarnessLoginClient()
        let waiting = try Self.op(
            id: "op-agy-1",
            provider: "antigravity",
            status: "waiting_for_user",
            url: "https://accounts.google.com/o/oauth2/v2/auth?client_id=agy"
        )
        stub.startResult = waiting
        stub.currentOp = waiting
        let flow = Self.makeFastFlow(client: stub, provider: .antigravity)

        await flow.start()
        guard case .waitingForSignIn(let op) = flow.step else {
            return XCTFail("expected waitingForSignIn, got \(flow.step)")
        }
        XCTAssertEqual(op.provider, .antigravity)
        XCTAssertEqual(op.verificationURL?.host, "accounts.google.com")

        await flow.submitPasted(["  4/0A-google-auth-code  \n"])
        XCTAssertEqual(stub.sentInputs, [StubHarnessLoginClient.SentInput(opID: "op-agy-1", text: "4/0A-google-auth-code")])
        XCTAssertNil(flow.pasteError, "Antigravity codes are not Claude code#state pairs")
        XCTAssertEqual(flow.step, .completing)

        stub.currentOp = try Self.op(id: "op-agy-1", provider: "antigravity", status: "succeeded")
        try await Self.waitUntil { flow.step == .succeeded }
    }

    @MainActor
    func testAntigravity400FallsBackToExecWithSSHEnvAndModelsProbe() async throws {
        let stub = StubHarnessLoginClient()
        // Pre-Antigravity relayd rejects POST /v1/harness/antigravity/login with HTTP 400
        // and omits antigravity from GET /v1/harnesses.
        stub.startError = CodexClientError.httpFailure(400, "provider must be codex, claude, or kimi")
        stub.harnesses = [
            try Self.harness(provider: "codex", loggedIn: true),
            try Self.harness(provider: "claude", loggedIn: true),
        ]
        stub.execResults = [
            (contains: "command -v agy", result: CodexExecResult(exitCode: 0, stdout: "/home/runner/.local/bin/agy\n")),
            (contains: "pgrep", result: CodexExecResult(exitCode: 0, stdout: "RELAY_LOGIN_RUNNING\n")),
            (contains: "/home/runner/.local/bin/agy models", result: CodexExecResult(exitCode: 0, stdout: "gemini-2.5-pro\n")),
        ]
        let flow = Self.makeFastFlow(client: stub, provider: .antigravity)

        await flow.start()

        let pkill = try XCTUnwrap(stub.execCommands.first(where: { $0.contains("pkill") }))
        XCTAssertTrue(pkill.contains("/tmp/relay-phone-login-antigravity.log"),
                      "pkill must scope to the login log path rather than bare agy: \(pkill)")
        XCTAssertFalse(pkill.contains("pkill -f 'agy'"), "must never kill unrelated agy jobs")

        let probe = try XCTUnwrap(stub.execCommands.first(where: { $0.contains("command -v agy") }))
        XCTAssertTrue(probe.contains("$HOME/.local/bin"), "binary resolution must search $HOME/.local/bin: \(probe)")

        let launch = try XCTUnwrap(stub.execCommands.first(where: { $0.contains("mkfifo") }))
        XCTAssertTrue(launch.contains("SSH_CONNECTION"), "must force remote SSH OAuth mode: \(launch)")
        XCTAssertTrue(launch.contains("BROWSER=false"), "must disable browser auto-open: \(launch)")
        XCTAssertTrue(launch.contains("/home/runner/.local/bin/agy"), "must launch resolved agy binary: \(launch)")
        XCTAssertFalse(launch.contains("agy login"), "must not pass login subcommand to agy: \(launch)")

        stub.loginLog = "Visit this URL to sign in:\r\nhttps://accounts.google.com/o/oauth2/v2/auth?response_type=code\r\nPaste authorization code: "
        try await Self.waitUntil {
            if case .waitingForSignIn(let op) = flow.step { return op.verificationURL != nil }
            return false
        }

        await flow.submitPasted(["4/0A-remote-oauth-code"])
        XCTAssertEqual(flow.step, .completing)
        let fifoWrite = try XCTUnwrap(stub.execCommands.last(where: { $0.contains(".in") && $0.contains("printf") }))
        XCTAssertTrue(fifoWrite.contains("'4/0A-remote-oauth-code'"))

        // While agy is still exchanging the code, stay completing.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(flow.step, .completing)

        // Once agy exits, the watcher probes `agy models` because older relayd omitted antigravity.
        stub.execResults[1] = (contains: "pgrep", result: CodexExecResult(exitCode: 0, stdout: "Signed in successfully.\n"))
        try await Self.waitUntil { flow.step == .succeeded }
        XCTAssertTrue(
            stub.execCommands.contains(where: { $0.contains("/home/runner/.local/bin/agy models") }),
            "older relayd fallback must verify sign-in with `agy models`"
        )
    }

    func testAntigravitySignInFailurePatternsMatchAuthErrors() throws {
        let matching = [
            "Error: authentication required to list models",
            "You are not signed in. Please run agy.",
            "Not logged in",
            "gRPC error: UNAUTHENTICATED",
            "Failed to authenticate: invalid credentials",
            "OAuth access token has expired",
            "Access token expired",
            "oauth2: invalid_grant",
            "GEMINI_API_KEY environment variable is not set",
            "Please sign in with your Google account",
        ]
        for error in matching {
            XCTAssertTrue(
                RelayProviderSignInFailure.matches(provider: .antigravity, error: error),
                "expected Antigravity sign-in failure match for: \(error)"
            )
        }
        XCTAssertFalse(RelayProviderSignInFailure.matches(provider: .antigravity, error: "agy exited with code 1"))
        XCTAssertFalse(RelayProviderSignInFailure.matches(provider: .antigravity, error: nil))

        let job = try CodexClient.makeDecoder().decode(
            CodexJob.self,
            from: JSONSerialization.data(withJSONObject: [
                "id": "job-agy-1",
                "provider": "antigravity",
                "status": "failed",
                "error": "Error: authentication required (invalid_grant)",
            ])
        )
        XCTAssertTrue(job.needsProviderSignIn)
    }

    // MARK: - Helpers

    @MainActor
    private static func makeFastFlow(client: StubHarnessLoginClient, provider: CodexProvider) -> ProviderLoginFlowModel {
        let flow = ProviderLoginFlowModel(client: client, provider: provider)
        flow.pollInterval = .milliseconds(10)
        flow.connectedPollInterval = .milliseconds(10)
        flow.opLinkPatience = .milliseconds(200)
        return flow
    }

    private static func decodeOp(_ json: String) throws -> RelayHarnessOp {
        try CodexClient.makeDecoder().decode(CodexHarnessOpEnvelope.self, from: Data(json.utf8)).op
    }

    private static func op(
        id: String,
        provider: String,
        status: String,
        url: String? = nil,
        code: String? = nil,
        error: String? = nil
    ) throws -> RelayHarnessOp {
        var fields: [String: Any] = ["id": id, "provider": provider, "action": "login", "status": status]
        if let url { fields["verificationUrl"] = url }
        if let code { fields["userCode"] = code }
        if let error { fields["error"] = error }
        let data = try JSONSerialization.data(withJSONObject: ["op": fields])
        return try CodexClient.makeDecoder().decode(CodexHarnessOpEnvelope.self, from: data).op
    }

    private static func harness(provider: String, loggedIn: Bool) throws -> RelayHarnessStatus {
        try CodexClient.makeDecoder().decode(
            RelayHarnessStatus.self,
            from: JSONSerialization.data(withJSONObject: [
                "provider": provider, "installed": true, "loggedIn": loggedIn, "authKind": "subscription",
            ])
        )
    }

    /// Wait for a condition the flow's poll loop will land; the deadline is a
    /// hang detector, not a synchronization primitive.
    @MainActor
    private static func waitUntil(
        deadline: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let start = Date()
        while !condition() {
            if Date().timeIntervalSince(start) > deadline {
                XCTFail("condition not reached within \(deadline)s")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

@MainActor
private final class StubHarnessLoginClient: HarnessLoginClient {
    struct SentInput: Equatable {
        let opID: String
        let text: String
    }

    struct ForwardedCallback: Equatable {
        let opID: String
        let url: URL
    }

    var startResult: RelayHarnessOp?
    var startError: Error?
    var inputError: Error?
    var execError: Error?
    var forwardError: Error?
    /// Thrown by every op poll while set: a machine that stopped answering.
    var fetchOpError: Error?
    var currentOp: RelayHarnessOp?
    var listedOps: [RelayHarnessOp] = []
    var harnesses: [RelayHarnessStatus] = []
    /// Content the fallback's `tail -c` polls read back.
    var loginLog = ""
    /// First entry whose key is contained in the exec command wins; other
    /// commands get an empty success (log polls serve `loginLog`).
    var execResults: [(contains: String, result: CodexExecResult)] = []
    private(set) var sentInputs: [SentInput] = []
    private(set) var forwardedCallbacks: [ForwardedCallback] = []
    private(set) var cancelledOpIDs: [String] = []
    private(set) var execCommands: [String] = []

    func startHarnessLogin(provider: CodexProvider) async throws -> RelayHarnessOp {
        if let startError { throw startError }
        guard let startResult else { throw CodexClientError.emptyResponse }
        return startResult
    }

    func fetchHarnessOp(id: String) async throws -> RelayHarnessOp {
        if let fetchOpError { throw fetchOpError }
        guard let currentOp, currentOp.id == id else { throw CodexClientError.httpFailure(404, "not found") }
        return currentOp
    }

    func fetchHarnessOps(limit: Int) async throws -> [RelayHarnessOp] {
        listedOps
    }

    func sendHarnessLoginInput(id: String, text: String) async throws -> RelayHarnessOp {
        if let inputError { throw inputError }
        sentInputs.append(SentInput(opID: id, text: text))
        guard let currentOp else { throw CodexClientError.emptyResponse }
        return currentOp
    }

    func forwardHarnessLoginCallback(id: String, url: URL) async throws -> RelayHarnessOp {
        if let forwardError { throw forwardError }
        forwardedCallbacks.append(ForwardedCallback(opID: id, url: url))
        guard let currentOp else { throw CodexClientError.emptyResponse }
        return currentOp
    }

    func cancelHarnessOp(id: String) async throws -> RelayHarnessOp {
        cancelledOpIDs.append(id)
        guard let currentOp else { throw CodexClientError.emptyResponse }
        return currentOp
    }

    func fetchHarnesses() async throws -> [RelayHarnessStatus] {
        harnesses
    }

    func execCommand(_ command: String, timeoutMs: Int?) async throws -> CodexExecResult {
        // URLSession refuses work submitted from a cancelled task.
        try Task.checkCancellation()
        if let execError { throw execError }
        execCommands.append(command)
        if let match = execResults.first(where: { command.contains($0.contains) }) {
            return match.result
        }
        if command.contains("tail -c") {
            return CodexExecResult(exitCode: 0, stdout: loginLog)
        }
        return CodexExecResult(exitCode: 0)
    }
}
