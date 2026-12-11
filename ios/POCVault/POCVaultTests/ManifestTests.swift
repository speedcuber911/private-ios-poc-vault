import XCTest
import AVFoundation
import SwiftUI
@testable import POCVault

final class ManifestTests: XCTestCase {
    func testPreviewsAreFirstClassAndReuseAuthenticatedOutputViewers() throws {
        let root = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        let library = try AppSourceFixture.load("POCVault/Views/LibraryView.swift")
        XCTAssertTrue(root.contains("case previews"))
        XCTAssertTrue(root.contains("case .previews:"))
        XCTAssertTrue(root.contains("selectedRootTab = .previews"))
        XCTAssertTrue(root.contains("sidebarAction(\"Previews\""))
        XCTAssertFalse(root.contains("identityStore.$lastImportedCertificateName.dropFirst()"))
        XCTAssertFalse(root.contains(".id(previewIdentityRevision)"))
        XCTAssertFalse(root.contains("manifestClient"))
        XCTAssertFalse(library.contains("Published catalog"))
        XCTAssertTrue(library.contains("relay-workspace-previews-list"))
        XCTAssertTrue(library.contains("RelayArtifactViewer(artifact: artifact, client: client, identityStore: identityStore)"))
        XCTAssertTrue(library.contains("RelayRemotePreviewViewer(request: request, client: client, identityStore: identityStore)"))
        XCTAssertFalse(library.contains(".fullScreenCover(item: $openedPreview)"))
        XCTAssertFalse(library.contains("relay-preview-open"))
        XCTAssertTrue(library.contains("relay-workspace-preview-source-"))
        XCTAssertTrue(root.contains("onOpenJob: openPreviewSourceJob"))
        XCTAssertTrue(library.contains("latest 100 jobs"))
    }

    func testWorkspacePreviewResultsRequireRealOutputsOrLoopbackLinks() throws {
        let noOutput = try decodeCodexJob("""
        {"id":"empty","status":"succeeded","prompt":"Completed a task","result":"Done."}
        """)
        let externalOnly = try decodeCodexJob("""
        {"id":"external","status":"succeeded","result":"See https://example.com"}
        """)
        let live = try decodeCodexJob("""
        {"id":"live","status":"running","workspaceId":"scratch","workspaceName":"Scratch","prompt":"Build a page","result":"Server started","stdout":"Listening at http://localhost:3000"}
        """)
        let artifact = try decodeCodexJob("""
        {"id":"artifact","status":"succeeded","artifacts":[{"id":"html","filename":"index.html","kind":"html","rawURL":"/v1/codex/jobs/artifact/artifacts/html/raw"}]}
        """)
        let results = WorkspacePreviewResult.results(from: [noOutput, externalOnly, live, artifact])
        XCTAssertEqual(results.map(\.id), ["live", "artifact"])
        XCTAssertEqual(results.first?.workspaceLabel, "Scratch")
        XCTAssertEqual(results.first?.liveURLs.first?.host, "localhost")
        XCTAssertEqual(results.last?.job.artifacts.first?.filename, "index.html")
        XCTAssertEqual(results.last?.title, "Session output")
    }

    @MainActor
    func testPreviewSourceJobIsVisibleBeforeSlowDetailRefreshCompletes() async throws {
        let snapshot = try decodeCodexJob("""
        {"id":"source-job","provider":"codex","status":"succeeded","workspaceId":"hosted-project","prompt":"Inspect the project output","result":"Snapshot output"}
        """)
        let updated = try decodeCodexJob("""
        {"id":"source-job","provider":"codex","status":"succeeded","workspaceId":"hosted-project","prompt":"Inspect the project output","result":"Refreshed output"}
        """)
        let requested = expectation(description: "read-only job detail requested")
        var response: CheckedContinuation<CodexJob, Never>?
        var requestedIDs: [String] = []
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "hosted-project", workspacePath: nil,
            fetchJobDetail: { id in
                requestedIDs.append(id)
                return await withCheckedContinuation { continuation in
                    response = continuation
                    requested.fulfill()
                }
            }
        )
        let opening = Task { await model.openHistoryItem(CodexThreadFeedItem(source: .pendingJob(snapshot))) }
        await fulfillment(of: [requested], timeout: 2)

        XCTAssertEqual(model.messages.first?.text, "Inspect the project output")
        XCTAssertEqual(model.messages.last?.job?.id, "source-job")
        XCTAssertEqual(model.messages.last?.text, "Snapshot output")
        XCTAssertTrue(model.prompt.isEmpty, "Inspecting a source must not queue a prompt to send.")
        XCTAssertFalse(model.isSending)
        XCTAssertFalse(model.isStreaming)
        XCTAssertNil(model.selectedChoice, "Source inspection does not invent provider authorization or a model.")
        XCTAssertEqual(requestedIDs, ["source-job"])

        response?.resume(returning: updated)
        await opening.value
        XCTAssertEqual(model.messages.last?.text, "Refreshed output")
    }

    @MainActor
    func testPreviewSourceLateRefreshCannotReplaceNewConversation() async throws {
        let job = try decodeCodexJob("""
        {"id":"source-job","status":"succeeded","workspaceId":"hosted-project","prompt":"Old source","result":"Old output"}
        """)
        let requested = expectation(description: "detail refresh suspended")
        var response: CheckedContinuation<CodexJob, Never>?
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "hosted-project", workspacePath: nil,
            fetchJobDetail: { _ in
                await withCheckedContinuation { continuation in
                    response = continuation
                    requested.fulfill()
                }
            }
        )
        let opening = Task { await model.openHistoryItem(CodexThreadFeedItem(source: .pendingJob(job))) }
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertFalse(model.messages.isEmpty)
        model.startNewConversation()
        model.prompt = "Keep my new draft"
        response?.resume(returning: job)
        await opening.value
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.currentSessionProvider)
        XCTAssertEqual(model.prompt, "Keep my new draft")
    }

    @MainActor
    func testPreviewSourceReselectIgnoresEarlierRefreshForSameJob() async throws {
        let snapshot = try decodeCodexJob("""
        {"id":"same-source","status":"succeeded","workspaceId":"hosted-project","result":"Original snapshot"}
        """)
        let latest = try decodeCodexJob("""
        {"id":"same-source","status":"succeeded","workspaceId":"hosted-project","result":"Newest detail"}
        """)
        let firstRequested = expectation(description: "first detail suspended")
        let secondRequested = expectation(description: "second detail suspended")
        var responses: [CheckedContinuation<CodexJob, Never>] = []
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "hosted-project", workspacePath: nil,
            fetchJobDetail: { _ in
                await withCheckedContinuation { continuation in
                    responses.append(continuation)
                    (responses.count == 1 ? firstRequested : secondRequested).fulfill()
                }
            }
        )
        let first = Task { await model.openHistoryItem(CodexThreadFeedItem(source: .pendingJob(snapshot))) }
        await fulfillment(of: [firstRequested], timeout: 2)
        let second = Task { await model.openHistoryItem(CodexThreadFeedItem(source: .pendingJob(snapshot))) }
        await fulfillment(of: [secondRequested], timeout: 2)
        responses[1].resume(returning: latest)
        await second.value
        responses[0].resume(returning: snapshot)
        await first.value
        XCTAssertEqual(model.messages.last?.text, "Newest detail", "Job ID alone cannot identify the current selection.")
    }

    @MainActor
    func testPreviewSourceJobInspectionDoesNotReplayAutomaticPreview() throws {
        let store = RelayChatSessionStore(client: makeOfflineCodexClient())
        let source = store.launch(folderPath: nil, workspaceID: "scratch", automaticallyOpensPreviews: false)
        XCTAssertFalse(source.automaticallyOpensPreviews)

        let normalHistory = store.launch(folderPath: nil, workspaceID: "scratch")
        XCTAssertTrue(normalHistory.automaticallyOpensPreviews)
        XCTAssertTrue(source.viewModel === normalHistory.viewModel, "Presentation intent must not change the cached conversation")
        XCTAssertFalse(store.launchNewSession(folderPath: nil, workspaceID: "scratch").automaticallyOpensPreviews)

        let chat = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let candidate = try sourceSnippet(in: chat, from: "private var automaticPreviewCandidate", to: "private func openRequestedPreviewIfNeeded")
        XCTAssertTrue(candidate.contains("guard automaticallyOpensPreviews else { return nil }"))
        let root = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        let sourceRoute = try sourceSnippet(in: root, from: "private func openPreviewSourceJob", to: "private var shouldStartAgentMonitor")
        XCTAssertTrue(sourceRoute.contains("automaticallyOpensPreviews: false"))
        XCTAssertTrue(sourceRoute.contains("openHistoryItem(item)"))
        XCTAssertTrue(root.contains("automaticallyOpensPreviews: false"))
    }

    func testCodexJobDisplayOutputPrefersSingleResultWhenStreamsDuplicate() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-1",
              "status": "succeeded",
              "prompt": "Summarize the repo",
              "result": "The repo is healthy.",
              "stdout": "The repo is healthy.",
              "stderr": "The repo is healthy.",
              "model": "gpt-5.5",
              "reasoningEffort": "high"
            }
            """
        )

        XCTAssertEqual(job.displayOutput, "The repo is healthy.")
        XCTAssertEqual(job.model, "gpt-5.5")
        XCTAssertEqual(job.reasoningEffort, "high")
    }

    func testCodexProviderDefaultsAreProviderSpecific() throws {
        XCTAssertEqual(CodexProvider.defaultProvider, .codex)
        XCTAssertEqual(CodexProvider.codex.displayName, "Codex")
        XCTAssertEqual(CodexProvider.codex.defaultModel, "")
        XCTAssertEqual(CodexProvider.codex.modelOptions, [])
        XCTAssertEqual(CodexProvider.codex.defaultReasoningEffort, .xhigh)

        XCTAssertEqual(CodexProvider.claude.displayName, "Claude Code")
        XCTAssertEqual(CodexProvider.claude.defaultModel, "")
        XCTAssertEqual(CodexProvider.claude.modelOptions, [])
        XCTAssertEqual(CodexProvider.claude.defaultReasoningEffort, .high)
        XCTAssertEqual(CodexProvider.claude.reasoningEffortOptions, CodexReasoningEffort.allCases)
        // Cursor is retired: its wire names read as unsupported, never as Codex,
        // and the app never offers it.
        XCTAssertEqual(CodexProvider(rawProvider: "cursor"), .unsupported)
        XCTAssertEqual(CodexProvider(rawProvider: "cursor-agent"), .unsupported)
        XCTAssertFalse(CodexProvider.allCases.contains(.unsupported))
        XCTAssertEqual(CodexProvider.kimi.displayName, "Kimi K3")
        XCTAssertEqual(CodexProvider.kimi.defaultReasoningEffort, .high)

        XCTAssertEqual(CodexProvider(rawProvider: "antigravity"), .antigravity)
        XCTAssertEqual(CodexProvider(rawProvider: "agy"), .antigravity)
        XCTAssertEqual(CodexProvider(rawProvider: "google-antigravity"), .antigravity)
        XCTAssertEqual(CodexProvider.antigravity.displayName, "Antigravity")
        XCTAssertEqual(CodexProvider.antigravity.defaultReasoningEffort, .high)
        XCTAssertTrue(CodexProvider.allCases.contains(.antigravity))
        let antigravityEncoded = try JSONEncoder().encode(CodexProvider.antigravity)
        XCTAssertEqual(String(data: antigravityEncoded, encoding: .utf8), "\"antigravity\"")
    }

    func testAIDataSharingDisclosureAndConsentAreProviderSpecific() throws {
        XCTAssertEqual(CodexProvider.codex.aiDataRecipient, "OpenAI (Codex)")
        XCTAssertEqual(CodexProvider.claude.aiDataRecipient, "Anthropic (Claude)")
        XCTAssertEqual(CodexProvider.antigravity.aiDataRecipient, "Google (Antigravity)")
        XCTAssertTrue(CodexProvider.antigravity.aiDataDisclosure.contains("Google (Antigravity)"))
        XCTAssertTrue(CodexProvider.antigravity.aiDataDisclosure.contains("workspace files, attachments, and command output"))
        XCTAssertTrue(CodexProvider.antigravity.aiDataDisclosure.contains("can include personal data"))
        XCTAssertTrue(CodexProvider.kimi.aiDataDisclosure.contains("workspace files, attachments, and command output"))
        XCTAssertTrue(CodexProvider.kimi.aiDataDisclosure.contains("can include personal data"))

        let suiteName = "relay-ai-consent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(RelayAIDataConsentStore.hasConsent(for: .codex, defaults: defaults))
        RelayAIDataConsentStore.grantConsent(for: .codex, defaults: defaults)
        XCTAssertTrue(RelayAIDataConsentStore.hasConsent(for: .codex, defaults: defaults))
        XCTAssertFalse(RelayAIDataConsentStore.hasConsent(for: .claude, defaults: defaults))
        RelayAIDataConsentStore.reset(defaults: defaults)
        XCTAssertFalse(RelayAIDataConsentStore.hasConsent(for: .codex, defaults: defaults))
    }

    func testAIDataConsentIsReachableBeforeProviderConnectionOrSend() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")

        XCTAssertTrue(source.contains("RelayAIDataConsentStore.hasConsent(for: provider)"))
        XCTAssertTrue(source.contains("purpose: .sendPrompt"))
        XCTAssertTrue(source.contains("purpose: .review"))
        // Persistent composer row removed; disclosure stays reachable from the overflow menu.
        XCTAssertTrue(source.contains("relay-chat-overflow"))
        XCTAssertTrue(source.contains("Button(\"AI data sharing\")"))
        XCTAssertTrue(source.contains("RelayAIDataConsentSheet"))
        XCTAssertFalse(source.contains("relay-ai-data-sharing"))
        XCTAssertFalse(source.contains("Work content to"))
        XCTAssertTrue(source.contains("purpose == .sendPrompt"))
        XCTAssertTrue(source.contains("harnessStatus?.isConfirmedUnavailable != true"))
    }

    func testRelayHarnessStatusSeparatesProviderReadinessAndRecovery() throws {
        let signedOut = try JSONDecoder().decode(
            RelayHarnessStatus.self,
            from: Data("""
            {
              "provider": "codex",
              "installed": true,
              "version": "OpenAI Codex v0.147.0",
              "loggedIn": false,
              "authKind": "unknown",
              "taskControls": {
                "model": true,
                "reasoningEffort": true,
                "permissionModes": [],
                "approvalPolicies": ["untrusted", "on-request", "never"]
              }
            }
            """.utf8)
        )
        let connected = try JSONDecoder().decode(
            RelayHarnessStatus.self,
            from: Data("""
            {
              "provider": "claude",
              "installed": true,
              "loggedIn": true,
              "authKind": "subscription"
            }
            """.utf8)
        )
        let kimiSignedOut = try JSONDecoder().decode(
            RelayHarnessStatus.self,
            from: Data("""
            { "provider": "kimi", "installed": true, "loggedIn": false, "authKind": "unknown" }
            """.utf8)
        )

        XCTAssertEqual(signedOut.provider, .codex)
        XCTAssertTrue(signedOut.isConfirmedUnavailable)
        XCTAssertEqual(signedOut.shortStatus, "Needs connection")
        XCTAssertEqual(signedOut.actionMessage, "Codex is not connected. Sign in from this iPhone, or run relay sync-auth on your Mac.")
        XCTAssertTrue(signedOut.supportsDirectLogin)
        XCTAssertEqual(signedOut.taskControls?.model, true)
        XCTAssertEqual(signedOut.taskControls?.reasoningEffort, true)
        XCTAssertEqual(signedOut.taskControls?.approvalPolicies, ["untrusted", "on-request", "never"])

        XCTAssertEqual(connected.provider, .claude)
        XCTAssertFalse(connected.isConfirmedUnavailable)
        XCTAssertEqual(connected.shortStatus, "Connected")
        XCTAssertNil(connected.actionMessage)
        XCTAssertEqual(kimiSignedOut.provider, .kimi)
        XCTAssertEqual(kimiSignedOut.actionMessage, "Kimi K3 is not connected. Sign in from this iPhone, or run relay sync-auth on your Mac.")

        let notInstalled = try JSONDecoder().decode(
            RelayHarnessStatus.self,
            from: Data("""
            { "provider": "kimi", "installed": false, "authKind": "unknown" }
            """.utf8)
        )
        XCTAssertEqual(notInstalled.actionMessage, "Kimi K3 is not installed on this computer.")
        XCTAssertFalse(notInstalled.supportsDirectLogin, "an uninstalled CLI has nothing to sign in to")
    }

    func testCodexModelDescriptorAllowsOptionalEffortLevels() throws {
        let json = """
        {
          "id": "gpt-4o",
          "label": "GPT-4o (Azure)",
          "provider": "azure",
          "modes": ["chat"],
          "azureDeployment": "gpt-4o",
          "defaultOptions": { "temperature": 0.7, "maxTokens": 4096 }
        }
        """.data(using: .utf8)!

        let model = try JSONDecoder().decode(CodexModelDescriptor.self, from: json)

        XCTAssertEqual(model.id, "gpt-4o")
        XCTAssertEqual(model.provider, .azure)
        XCTAssertTrue(model.supports(.chat))
        XCTAssertEqual(model.effortLevels, [])
    }

    @MainActor
    func testRelayModelSelectionStaysEmptyWithEmptyCatalog() throws {
        let suiteName = "relay-empty-models-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = CodexClient(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8787")),
            identityStore: ClientIdentityStore(defaults: defaults)
        )
        let viewModel = RelayChatViewModel(client: client, workspaceID: nil, workspacePath: nil)

        XCTAssertNil(viewModel.selectedChoice)
        XCTAssertTrue(viewModel.pickerSections.isEmpty)
        XCTAssertNil(viewModel.pickerSections.defaultChoice)
        XCTAssertTrue(viewModel.availableEfforts.isEmpty)
        XCTAssertNil(viewModel.effectiveEffort)
    }

    func testCodexSSEParserDecodesEventsWithoutBlankSeparators() throws {
        var parser = CodexSSELineParser()
        var events: [CodexChatEvent] = []

        events.append(contentsOf: parser.ingest("event: meta"))
        events.append(contentsOf: parser.ingest("data: {\"threadId\":\"thread-1\",\"model\":\"gpt-4o\",\"provider\":\"azure\"}"))
        events.append(contentsOf: parser.ingest("event: delta"))
        events.append(contentsOf: parser.ingest("data: {\"text\":\"hello\"}"))
        events.append(contentsOf: parser.ingest("event: done"))
        events.append(contentsOf: parser.ingest("data: {\"stopReason\":\"stop\"}"))
        events.append(contentsOf: parser.finish())

        XCTAssertEqual(events, [
            .meta(threadId: "thread-1", model: "gpt-4o", provider: "azure"),
            .delta("hello"),
            .done("stop")
        ])
    }

    func testCodexSSEParserFlushesFinalEventAtEOF() throws {
        var parser = CodexSSELineParser()
        var events: [CodexChatEvent] = []

        events.append(contentsOf: parser.ingest("event: delta"))
        events.append(contentsOf: parser.ingest("data: {\"text\":\"last token\"}"))
        events.append(contentsOf: parser.finish())

        XCTAssertEqual(events, [.delta("last token")])
    }

    /// The live catalog shape: each provider has one Default entry plus its named models.
    /// Providers are groups; their model rows are not presented as peer agents.
    func testSidebarFolderHeaderLeadsWithTheFolderNotItsPath() {
        typealias Heading = RelaySidebarFolderHeading
        // relayd names a browsed folder by its whole path from the browse root.
        XCTAssertEqual(
            Heading.make(name: "home / ubuntu / Shiprocket / rocketizer-mono",
                         rootPath: "/home/ubuntu/Shiprocket/rocketizer-mono"),
            Heading(title: "rocketizer-mono", location: "~/Shiprocket")
        )
        XCTAssertEqual(
            Heading.make(name: "home / ubuntu / Shiprocket", rootPath: "/home/ubuntu/Shiprocket"),
            Heading(title: "Shiprocket", location: "~")
        )
        // A configured workspace keeps its own name; its home directory needs no caption.
        XCTAssertEqual(Heading.make(name: "Home", rootPath: "/home/ubuntu"), Heading(title: "Home", location: nil))
        XCTAssertEqual(Heading.make(name: "machine", rootPath: "/"), Heading(title: "machine", location: nil))
        XCTAssertEqual(Heading.make(name: "scratch", rootPath: "/srv/workspaces/scratch/"),
                       Heading(title: "scratch", location: "/srv/workspaces"))
        // With no path, the name's own segments say where it lives.
        XCTAssertEqual(Heading.make(name: "Users / pat / code / app", rootPath: nil),
                       Heading(title: "app", location: "~/code"))
        XCTAssertEqual(Heading.make(name: "Demo", rootPath: nil), Heading(title: "Demo", location: nil))
        XCTAssertEqual(Heading.abbreviated("/root/work"), "~/work")
        XCTAssertEqual(Heading.abbreviated("/homework/x"), "/homework/x")
    }

    func testRelayModelDiscoveryGroupsAgentsByHarness() throws {
        let models = try decodeCodexModels(liveShapeCatalogJSON)

        let sections = RelayModelDiscovery.sections(from: models)

        // The live catalog still carries a Cursor entry from older machines; it is
        // never offered.
        XCTAssertEqual(sections.agents.map(\.provider), [.codex, .claude, .kimi])
        XCTAssertEqual(sections.agents.map(\.title), ["Codex", "Claude Code", "Kimi K3"])
        XCTAssertEqual(
            sections.agents[0].choices.map(\.model.id),
            ["codex-cli", "codex-gpt-5.6-sol", "codex-gpt-5.6-terra", "codex-gpt-5.6-luna"]
        )
        XCTAssertEqual(
            sections.agents[0].choices.map(\.shortModelLabel),
            ["Default", "GPT-5.6 Sol", "GPT-5.6 Terra", "GPT-5.6 Luna"]
        )
        XCTAssertEqual(
            sections.agents[1].choices.map(\.shortModelLabel),
            ["Default", "Fable", "Sonnet", "Opus", "Haiku"]
        )
        // Fable is an ordinary catalog row: named by its label, sent as its taskModel.
        let fable = sections.agents[1].choices[1]
        XCTAssertEqual(fable.model.id, "claude-code-fable")
        XCTAssertEqual(fable.chipLabel, "Claude Code · Fable")
        XCTAssertFalse(fable.isProviderDefault)
        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: fable.model), "fable")
        XCTAssertTrue(sections.agents[0].choices[0].isProviderDefault)
        XCTAssertTrue(sections.agents[1].choices[0].isProviderDefault)
        XCTAssertTrue(sections.agents.flatMap(\.choices).allSatisfy { $0.mode == .task })

        // Chat models: only the chat-capable Codex trio (no Azure advertised here).
        XCTAssertEqual(
            sections.chatModels.map(\.model.id),
            ["codex-gpt-5.6-sol", "codex-gpt-5.6-terra", "codex-gpt-5.6-luna"]
        )
        XCTAssertTrue(sections.chatModels.allSatisfy { $0.mode == .chat })
    }

    func testRelayModelPickerLocksAnActiveThreadToItsProvider() throws {
        let sections = RelayModelDiscovery.sections(from: try decodeCodexModels(liveShapeCatalogJSON))

        let claudeThread = sections.restricted(to: .claude)
        XCTAssertFalse(claudeThread.isEmpty)
        XCTAssertTrue(claudeThread.allChoices.allSatisfy { $0.executionProvider == .claude })
        XCTAssertEqual(claudeThread.agents.map(\.provider), [.claude])
        XCTAssertTrue(claudeThread.chatModels.isEmpty)

        XCTAssertEqual(sections.restricted(to: nil), sections, "New Conversation restores the full provider catalog")
    }

    /// A harness missing from the catalog produces no group — the client never
    /// synthesizes providers. A single-entry harness (Kimi K3) shows exactly one row.
    func testRelayModelDiscoveryOmitsMissingHarnessesAndNeverSynthesizesRows() throws {
        let withoutKimi = try decodeCodexModels(
            """
            [
              { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol" },
              { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus" }
            ]
            """
        )
        let trimmed = RelayModelDiscovery.sections(from: withoutKimi)
        XCTAssertEqual(trimmed.agents.map(\.provider), [.codex, .claude])
        XCTAssertFalse(trimmed.agents.contains { $0.provider == .kimi })

        let full = RelayModelDiscovery.sections(from: try decodeCodexModels(liveShapeCatalogJSON))
        let kimiGroup = try XCTUnwrap(full.agents.first { $0.provider == .kimi })
        XCTAssertEqual(kimiGroup.choices.count, 1)
        XCTAssertEqual(kimiGroup.choices[0].shortModelLabel, "K3")
        XCTAssertEqual(kimiGroup.choices[0].chipLabel, "Kimi K3")

        XCTAssertTrue(RelayModelDiscovery.sections(from: []).isEmpty)
    }

    /// A machine that still has cursor-agent keeps listing its models. Cursor is
    /// retired, so they read as unsupported and never reach the picker.
    func testRetiredCursorModelsAreNeverOffered() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "cursor-agent-auto", "label": "Cursor Agent · Auto", "provider": "cursor", "modes": ["task"], "taskModel": "auto" },
              { "id": "cursor-composer-2.5-fast", "label": "Cursor Agent · Composer 2.5 Fast", "provider": "cursor-agent", "modes": ["task"], "taskModel": "composer-2.5-fast" },
              { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus" }
            ]
            """
        )
        XCTAssertEqual(models.map(\.provider), [.unsupported, .unsupported, .claude])
        let sections = RelayModelDiscovery.sections(from: models)
        XCTAssertEqual(sections.agents.map(\.provider), [.claude])
        XCTAssertFalse(sections.allChoices.contains { $0.model.provider == .unsupported })
    }

    /// An Azure catalog entry (fixture-style) is chat-only: it lands in Chat models,
    /// never under Agents, and its jobs would route through the Codex runner.
    func testRelayModelDiscoveryRoutesAzureEntriesToChatModels() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "gpt-4o", "label": "GPT-4o (Azure)", "provider": "azure", "modes": ["chat"], "azureDeployment": "gpt-4o" },
              { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol" }
            ]
            """
        )

        let sections = RelayModelDiscovery.sections(from: models)

        XCTAssertFalse(sections.agents.contains { $0.provider == .azure })
        let azureChoice = try XCTUnwrap(sections.chatModels.first { $0.model.provider == .azure })
        XCTAssertEqual(azureChoice.mode, .chat)
        XCTAssertEqual(azureChoice.shortModelLabel, "GPT-4o")
        XCTAssertEqual(azureChoice.chipLabel, "Azure · GPT-4o")
    }

    /// Task jobs are routed by harness: Kimi keeps its own runner, Azure/dual-mode
    /// Codex descriptors run on the Codex runner, Bedrock aliases run through Claude.
    func testRelayTaskProviderRoutingIsHarnessSpecific() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "kimi-k3-fast", "label": "Kimi K3 Fast", "provider": "kimi", "modes": ["task"], "taskModel": "auto" },
              { "id": "kimi-k3", "label": "Kimi K3", "provider": "kimi", "modes": ["task"], "taskModel": "kimi-code/k3" },
              { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol" },
              { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus" },
              { "id": "gpt-4o", "label": "GPT-4o (Azure)", "provider": "azure", "modes": ["chat"], "azureDeployment": "gpt-4o" },
              { "id": "bedrock-opus", "label": "Claude Opus (Bedrock)", "provider": "bedrock", "modes": ["task"] }
            ]
            """
        )

        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[0]), .kimi)
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[1]), .kimi)
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[2]), .codex)
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[3]), .claude)
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[4]), .codex)
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: models[5]), .claude)

        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: models[0]), "auto")
        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: models[1]), "kimi-code/k3")
        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: models[2]), "gpt-5.6-sol")
        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: models[3]), "opus")
        // Bedrock alias without a taskModel and without chat support: runner default.
        XCTAssertNil(RelayChatViewModel.taskModelParameter(for: models[5]))
    }

    func testRelayModelDiscoveryOrdersAntigravityAfterClaudeAndRoutesTaskProvider() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "kimi-k3", "label": "Kimi K3", "provider": "kimi", "modes": ["task"], "taskModel": "kimi-code/k3" },
              { "id": "agy-default", "label": "Google Antigravity", "provider": "antigravity", "modes": ["task"] },
              { "id": "agy-gemini-pro", "label": "Google Antigravity · Gemini 2.5 Pro", "provider": "antigravity", "modes": ["task"], "taskModel": "gemini-2.5-pro" },
              { "id": "agy-flash", "label": "agy · Gemini 2.5 Flash", "provider": "antigravity", "modes": ["task"], "taskModel": "gemini-2.5-flash" },
              { "id": "claude-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus" },
              { "id": "codex-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["task"], "taskModel": "gpt-5.6-sol" }
            ]
            """
        )

        let sections = RelayModelDiscovery.sections(from: models)
        XCTAssertEqual(sections.agents.map(\.provider), [.codex, .claude, .antigravity, .kimi])
        XCTAssertEqual(sections.agents.map(\.title), ["Codex", "Claude Code", "Antigravity", "Kimi K3"])

        let antigravityGroup = try XCTUnwrap(sections.agents.first { $0.provider == .antigravity })
        XCTAssertEqual(antigravityGroup.choices.map(\.model.id), ["agy-default", "agy-gemini-pro", "agy-flash"])
        XCTAssertEqual(antigravityGroup.choices.map(\.shortModelLabel), ["Default", "Gemini 2.5 Pro", "Gemini 2.5 Flash"])
        XCTAssertEqual(antigravityGroup.choices[1].chipLabel, "Antigravity · Gemini 2.5 Pro")

        let antigravityModel = try XCTUnwrap(models.first { $0.id == "agy-gemini-pro" })
        XCTAssertEqual(RelayChatViewModel.taskProvider(for: antigravityModel), .antigravity)
        XCTAssertEqual(RelayChatViewModel.taskModelParameter(for: antigravityModel), "gemini-2.5-pro")
        XCTAssertEqual(RelayModelChoice(model: antigravityModel, mode: .task).executionProvider, .antigravity)
    }

    @MainActor
    func testAntigravityShowsSubagentsTab() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "agy-default", "label": "Antigravity", "provider": "antigravity", "modes": ["task"] }
            ]
            """
        )
        let choice = RelayModelChoice(model: try XCTUnwrap(models.first), mode: .task)
        let viewModel = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "ws-alpha",
            workspacePath: "/srv/codex-workspaces/alpha"
        )
        viewModel.selectChoice(choice)
        XCTAssertTrue(viewModel.showsSubagentsTab)
    }

    /// A dual-mode Codex model is selectable as either an agent (task) or a chat model,
    /// with the explicit mode preserved on the selection and distinct identities.
    @MainActor
    func testRelayDualModeModelSelectsAsEitherChatOrTask() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol", "effortLevels": ["low", "medium", "high", "xhigh"] }
            ]
            """
        )
        let model = try XCTUnwrap(models.first)
        let viewModel = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "ws-alpha",
            workspacePath: "/srv/codex-workspaces/alpha"
        )

        viewModel.selectChoice(RelayModelChoice(model: model, mode: .chat))
        XCTAssertEqual(viewModel.selectedChoice?.mode, .chat)
        let chatID = try XCTUnwrap(viewModel.selectedChoice?.id)
        // Chat requests carry no reasoning effort, so chat selections expose none.
        XCTAssertTrue(viewModel.availableEfforts.isEmpty)

        viewModel.selectChoice(RelayModelChoice(model: model, mode: .task))
        XCTAssertEqual(viewModel.selectedChoice?.mode, .task)
        let taskID = try XCTUnwrap(viewModel.selectedChoice?.id)
        XCTAssertEqual(viewModel.availableEfforts, [.low, .medium, .high, .xhigh])

        XCTAssertNotEqual(chatID, taskID)
    }

    /// Claude Code rows carry whatever the node's CLI lists, xhigh and max included.
    /// Changing model keeps the picker honest: the new model's levels, its default
    /// effort, and none at all for a model that has none.
    @MainActor
    func testRelayEffortLevelsFollowTheSelectedModel() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus", "effortLevels": ["low", "medium", "high", "xhigh", "max"] },
              { "id": "claude-code-haiku", "label": "Claude Code · Haiku", "provider": "claude", "modes": ["task"], "taskModel": "haiku", "effortLevels": ["low", "medium", "high", "xhigh", "max"] },
              { "id": "kimi-k3", "label": "Kimi K3", "provider": "kimi", "modes": ["task"], "taskModel": "kimi-code/k3", "effortLevels": [] }
            ]
            """
        )
        let viewModel = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "ws-alpha",
            workspacePath: "/srv/codex-workspaces/alpha"
        )

        viewModel.selectChoice(RelayModelChoice(model: models[0], mode: .task))
        XCTAssertEqual(viewModel.availableEfforts, [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(viewModel.effectiveEffort, .high)
        viewModel.selectEffort(.max)
        XCTAssertEqual(viewModel.effectiveEffort, .max)

        // Another model: its own default until the user picks again.
        viewModel.selectChoice(RelayModelChoice(model: models[1], mode: .task))
        XCTAssertEqual(viewModel.availableEfforts, [.low, .medium, .high, .xhigh, .max])
        XCTAssertEqual(viewModel.effectiveEffort, .high)
        viewModel.selectEffort(.xhigh)
        XCTAssertEqual(viewModel.effectiveEffort, .xhigh)

        viewModel.selectChoice(RelayModelChoice(model: models[2], mode: .task))
        XCTAssertTrue(viewModel.availableEfforts.isEmpty)
        XCTAssertNil(viewModel.effectiveEffort)
    }

    @MainActor
    func testReasoningEffortSurvivesSelectingTheSameModel() throws {
        let descriptor = try reasoningModels()[0]
        let model = RelayChatViewModel(client: makeOfflineCodexClient(), workspaceID: nil, workspacePath: nil)
        let choice = RelayModelChoice(model: descriptor, mode: .task)
        model.selectChoice(choice)
        model.selectEffort(.xhigh)
        model.selectChoice(choice)
        XCTAssertEqual(model.effectiveEffort, .xhigh)
    }

    @MainActor
    func testReasoningEffortSurvivesReopeningAndRefreshingTheConversation() async throws {
        let descriptors = try reasoningModels()
        let detail = try reasoningDetail("thread-a")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors }, fetchThreadDetail: { _, _, _ in detail }, effortDefaults: defaults
        )
        await model.refreshModels()
        await model.openThread(detail.thread)
        model.selectEffort(.xhigh)
        await model.openThread(detail.thread)
        await model.refreshModels()
        XCTAssertEqual(model.effectiveEffort, .xhigh)
    }

    @MainActor
    func testReasoningEffortChosenWhileThreadDetailsLoadSurvivesTheirArrival() async throws {
        let descriptors = try reasoningModels()
        let detail = try reasoningDetail("thread-a")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let requested = expectation(description: "thread detail requested")
        var response: CheckedContinuation<CodexThreadDetail, Never>?
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors },
            fetchThreadDetail: { _, _, _ in
                await withCheckedContinuation { response = $0; requested.fulfill() }
            }, effortDefaults: defaults
        )
        await model.refreshModels()
        let opening = Task { await model.openThread(detail.thread) }
        await fulfillment(of: [requested], timeout: 2)
        model.selectEffort(.low)
        response?.resume(returning: detail)
        await opening.value
        XCTAssertEqual(model.effectiveEffort, .low)
    }

    @MainActor
    func testReasoningModelChosenWhileThreadDetailsLoadSurvivesTheirArrival() async throws {
        let descriptors = try reasoningModels()
        let detail = try reasoningDetail("thread-a")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let requested = expectation(description: "thread detail requested")
        var response: CheckedContinuation<CodexThreadDetail, Never>?
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors },
            fetchThreadDetail: { _, _, _ in
                await withCheckedContinuation { response = $0; requested.fulfill() }
            }, effortDefaults: defaults
        )
        await model.refreshModels()
        let opening = Task { await model.openThread(detail.thread) }
        await fulfillment(of: [requested], timeout: 2)
        model.selectChoice(RelayModelChoice(model: descriptors[1], mode: .task))
        model.selectEffort(.medium)
        response?.resume(returning: detail)
        await opening.value
        XCTAssertEqual(model.selectedChoice?.model.id, descriptors[1].id)
        XCTAssertEqual(model.effectiveEffort, .medium)
    }

    @MainActor
    func testReasoningEffortBelongsToEachThreadAndSurvivesRecreatingTheViewModel() async throws {
        let descriptors = try reasoningModels()
        let first = try reasoningDetail("thread-a")
        let second = try reasoningDetail("thread-b")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        func makeModel() -> RelayChatViewModel {
            RelayChatViewModel(
                client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
                fetchModels: { descriptors },
                fetchThreadDetail: { id, _, _ in id == first.thread.sessionId ? first : second },
                effortDefaults: defaults
            )
        }
        let model = makeModel()
        await model.refreshModels()
        await model.openThread(first.thread)
        model.selectEffort(.xhigh)
        await model.openThread(second.thread)
        XCTAssertEqual(model.effectiveEffort, .high, "a different conversation starts with its own default")
        model.selectEffort(.low)
        await model.openThread(first.thread)
        XCTAssertEqual(model.effectiveEffort, .xhigh)

        let restored = makeModel()
        await restored.refreshModels()
        await restored.openThread(second.thread)
        XCTAssertEqual(restored.effectiveEffort, .low)
        restored.startNewConversation()
        XCTAssertEqual(restored.effectiveEffort, .high)
    }

    @MainActor
    func testReasoningEffortRestoresTheLastJobUntilTheUserChoosesAnotherValue() async throws {
        let descriptors = try reasoningModels()
        let detail = try reasoningDetail("thread-a", jobEffort: "xhigh")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors }, fetchThreadDetail: { _, _, _ in detail }, effortDefaults: defaults
        )
        await model.refreshModels()
        await model.openThread(detail.thread)
        XCTAssertEqual(model.effectiveEffort, .xhigh)
        model.selectEffort(.low)
        await model.openThread(detail.thread)
        XCTAssertEqual(model.effectiveEffort, .low, "older job metadata cannot replace a user's next-turn choice")
        model.selectEffort(nil)
        await model.openThread(detail.thread)
        XCTAssertEqual(model.effectiveEffort, .high, "an explicit default also overrides older job metadata")
    }

    @MainActor
    func testReasoningEffortIsScopedToTheMachineForIdenticalSessionIDs() async throws {
        let descriptors = try reasoningModels()
        let detail = try reasoningDetail("thread-a")
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = RelayChatViewModel(
            client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors }, fetchThreadDetail: { _, _, _ in detail }, effortDefaults: defaults
        )
        await first.refreshModels()
        await first.openThread(detail.thread)
        first.selectEffort(.xhigh)
        let otherClient = CodexClient(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8788")),
            identityStore: ClientIdentityStore(defaults: defaults)
        )
        let other = RelayChatViewModel(
            client: otherClient, workspaceID: "ws-reasoning", workspacePath: nil,
            fetchModels: { descriptors }, fetchThreadDetail: { _, _, _ in detail }, effortDefaults: defaults
        )
        await other.refreshModels()
        await other.openThread(detail.thread)
        XCTAssertEqual(other.effectiveEffort, .high)
        XCTAssertEqual(first.effectiveEffort, .xhigh)
    }

    @MainActor
    func testReasoningEffortFollowsAStandaloneJobIntoItsThread() async throws {
        let descriptors = try reasoningModels()
        let snapshot = try decodeCodexJob("""
        {"id":"job-starting","status":"succeeded","workspaceId":"ws-reasoning","provider":"codex","model":"gpt-a","reasoningEffort":"high"}
        """)
        let attached = try decodeCodexJob("""
        {"id":"job-starting","status":"succeeded","workspaceId":"ws-reasoning","provider":"codex","model":"gpt-a","reasoningEffort":"high","sessionId":"thread-a"}
        """)
        let detail = try reasoningDetail("thread-a", jobEffort: "high")
        let item = CodexThreadFeedItem(source: .pendingJob(snapshot))

        for selectDuringLoad in [false, true] {
            let (suite, defaults) = try reasoningDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let requested = expectation(description: "job detail requested")
            var shouldWait = false
            var response: CheckedContinuation<CodexJob, Never>?
            let model = RelayChatViewModel(
                client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
                fetchModels: { descriptors },
                fetchJobDetail: { _ in
                    if !shouldWait { return snapshot }
                    return await withCheckedContinuation { response = $0; requested.fulfill() }
                }, effortDefaults: defaults
            )
            await model.refreshModels()
            await model.openHistoryItem(item)
            model.selectEffort(.low)
            shouldWait = true
            let opening = Task { await model.openHistoryItem(item) }
            await fulfillment(of: [requested], timeout: 2)
            if selectDuringLoad { model.selectEffort(.medium) }
            response?.resume(returning: attached)
            await opening.value
            let expected: CodexReasoningEffort = selectDuringLoad ? .medium : .low
            XCTAssertEqual(model.effectiveEffort, expected)

            let restored = RelayChatViewModel(
                client: makeOfflineCodexClient(), workspaceID: "ws-reasoning", workspacePath: nil,
                fetchModels: { descriptors }, fetchThreadDetail: { _, _, _ in detail }, effortDefaults: defaults
            )
            await restored.refreshModels()
            await restored.openThread(detail.thread)
            XCTAssertEqual(restored.effectiveEffort, expected, "the choice must follow the job's new session ID")
        }
    }

    private func reasoningModels() throws -> [CodexModelDescriptor] {
        try decodeCodexModels("""
        [
          { "id": "codex-a", "label": "Codex A", "provider": "codex", "modes": ["task"], "taskModel": "gpt-a", "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "codex-b", "label": "Codex B", "provider": "codex", "modes": ["task"], "taskModel": "gpt-b", "effortLevels": ["low", "medium", "high"] }
        ]
        """)
    }

    private func reasoningDefaults() throws -> (String, UserDefaults) {
        let suite = "relay-reasoning-\(UUID().uuidString)"
        return (suite, try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private func reasoningDetail(_ sessionID: String, jobEffort: String? = nil) throws -> CodexThreadDetail {
        let thread: [String: Any] = [
            "id": sessionID, "sessionId": sessionID, "workspaceId": "ws-reasoning",
            "provider": "codex", "model": "gpt-a"
        ]
        let jobs: [[String: Any]] = jobEffort.map { effort in [[
            "id": "job-\(sessionID)", "status": "succeeded", "provider": "codex",
            "workspaceId": "ws-reasoning", "threadSessionId": sessionID,
            "model": "gpt-a", "reasoningEffort": effort
        ]] } ?? []
        let data = try JSONSerialization.data(withJSONObject: ["thread": thread, "messages": [], "jobs": jobs])
        return try JSONDecoder().decode(CodexThreadDetail.self, from: data)
    }

    /// Picking a model must not close the Model sheet: the Effort row for that model
    /// has to be reachable on the same visit. The sheet closes by its close circle,
    /// a drag or a tap outside, and gains no Done button to make up for it.
    func testRelayModelSheetStaysOpenWhenAModelIsPicked() throws {
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        let modelSheet = try requiredSnippet(in: sheets, from: "struct RelayModelSheet: View", to: "// MARK: - Add sheet")
        let rows = try requiredSnippet(in: modelSheet, from: "private func choiceGroup(", to: "private var effortPage: some View")
        XCTAssertTrue(rows.contains("pick(choice)"))
        XCTAssertFalse(rows.contains("onClose"))
        let pick = try requiredSnippet(in: modelSheet, from: "func pick(_ choice: RelayModelChoice)", to: "private var showsEffort: Bool")
        XCTAssertTrue(pick.contains("onPickChoice(choice)"))
        XCTAssertFalse(pick.contains("onClose"))
        // Close is the header circle and nothing else.
        XCTAssertEqual(modelSheet.components(separatedBy: "onClose").count - 1, 2)
        XCTAssertTrue(modelSheet.contains("RelayComposerSheetHeader(title: \"Model\", leading: .close, action: onClose)"))
        XCTAssertFalse(modelSheet.contains("\"Done\""))
        // Effort sits directly under the list on the Model page, for the selection.
        let page = try requiredSnippet(in: modelSheet, from: "private var modelPage: some View", to: "func pick(_ choice: RelayModelChoice)")
        XCTAssertTrue(page.contains("if showsEffort,"))
        XCTAssertTrue(page.contains("relay-effort-chip"))
        // Picking an effort goes back to the Model page; it does not close either.
        let effortPage = try requiredSnippet(in: modelSheet + "\n// END", from: "private var effortPage: some View", to: "// END")
        XCTAssertTrue(effortPage.contains("onPickEffort(effort)"))
        XCTAssertTrue(effortPage.contains("shownPage = .model"))
        XCTAssertFalse(effortPage.contains("onClose"))

        // The composer's side: a pick goes through the thread guard and stops there.
        let chat = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let request = try requiredSnippet(in: chat, from: "private func requestChoice(_ choice: RelayModelChoice)", to: "private func startDictation()")
        XCTAssertTrue(request.contains("guard threadProvider == nil || choice.executionProvider == threadProvider else { return }"))
        XCTAssertTrue(request.contains("onPickChoice(choice)"))
        XCTAssertFalse(request.contains("showingModelPicker"))
        XCTAssertTrue(chat.contains("onClose: { showingModelPicker = false }"))
    }

    /// Like `sourceSnippet`, but a missing marker FAILS instead of skipping: a rule
    /// that silently stops running is worse than one that needs its marker updated.
    private func requiredSnippet(in source: String, from startMarker: String, to endMarker: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: startMarker), "Missing source marker: \(startMarker)")
        let end = try XCTUnwrap(
            source.range(of: endMarker, range: start.upperBound..<source.endIndex),
            "Missing source marker: \(endMarker)"
        )
        return String(source[start.lowerBound..<end.lowerBound])
    }

    /// First send in an unregistered folder registers lazily; when registration fails the
    /// composer shows an error banner and the typed prompt survives untouched.
    @MainActor
    func testRelayLazyWorkspaceRegistrationFailurePreservesPrompt() async throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol" }
            ]
            """
        )
        let model = try XCTUnwrap(models.first)
        let viewModel = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: nil,
            workspacePath: "/srv/codex-workspaces/unregistered"
        )

        viewModel.selectChoice(RelayModelChoice(model: model, mode: .task))
        viewModel.prompt = "Ship the fix"
        await viewModel.sendCurrentPrompt()

        XCTAssertEqual(viewModel.prompt, "Ship the fix", "Failed registration must not drop the draft")
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.workspaceID)
        XCTAssertFalse(viewModel.isSending)
        XCTAssertTrue(viewModel.messages.isEmpty, "No conversation items before the folder registers")

        // Chat mode in the same unregistered folder takes the same lazy path.
        viewModel.errorMessage = nil
        viewModel.selectChoice(RelayModelChoice(model: model, mode: .chat))
        await viewModel.sendCurrentPrompt()

        XCTAssertEqual(viewModel.prompt, "Ship the fix")
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.messages.isEmpty)
    }

    /// Live-catalog-shaped fixture used by the provider-first model grouping tests.
    private var liveShapeCatalogJSON: String {
        """
        [
          { "id": "codex-cli", "label": "Codex CLI", "provider": "codex", "modes": ["task"], "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "codex-gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-sol", "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "codex-gpt-5.6-terra", "label": "Codex · GPT-5.6 Terra", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-terra", "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "codex-gpt-5.6-luna", "label": "Codex · GPT-5.6 Luna", "provider": "codex", "modes": ["chat", "task"], "taskModel": "gpt-5.6-luna", "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "claude-code", "label": "Claude Code", "provider": "claude", "modes": ["task"], "effortLevels": ["low", "medium", "high"] },
          { "id": "claude-code-fable", "label": "Claude Code · Fable", "provider": "claude", "modes": ["task"], "taskModel": "fable", "effortLevels": ["low", "medium", "high"] },
          { "id": "claude-code-sonnet", "label": "Claude Code · Sonnet", "provider": "claude", "modes": ["task"], "taskModel": "sonnet", "effortLevels": ["low", "medium", "high"] },
          { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus", "effortLevels": ["low", "medium", "high"] },
          { "id": "claude-code-haiku", "label": "Claude Code · Haiku", "provider": "claude", "modes": ["task"], "taskModel": "haiku", "effortLevels": ["low", "medium", "high"] },
          { "id": "cursor-agent-auto", "label": "Cursor Agent · Auto", "provider": "cursor", "modes": ["task"], "taskModel": "auto", "effortLevels": [] },
          { "id": "kimi-k3", "label": "Kimi K3", "provider": "kimi", "modes": ["task"], "taskModel": "kimi-code/k3", "effortLevels": [] }
        ]
        """
    }

    func testCodexProviderTabIconsUseBrandAssets() throws {
        XCTAssertEqual(CodexProvider.codex.tabIconAssetName, "ChatGPTMark")
        XCTAssertEqual(CodexProvider.claude.tabIconAssetName, "ClaudeMark")
        XCTAssertEqual(CodexProvider.antigravity.tabIconAssetName, "atom")
        XCTAssertEqual(CodexProvider.kimi.tabIconAssetName, "moon.stars")
        XCTAssertEqual(CodexProvider.bedrock.tabIconAssetName, "cube.transparent")
        XCTAssertEqual(CodexProvider.azure.tabIconAssetName, "cloud")
        XCTAssertNotEqual(CodexProvider.kimi.tabIconAssetName, CodexProvider.codex.tabIconAssetName)
        XCTAssertNotEqual(CodexProvider.bedrock.tabIconAssetName, CodexProvider.claude.tabIconAssetName)
        XCTAssertTrue(CodexProvider.codex.hasTaskPermissionControls)
        XCTAssertTrue(CodexProvider.claude.hasTaskPermissionControls)
        XCTAssertFalse(CodexProvider.antigravity.hasTaskPermissionControls)
        XCTAssertFalse(CodexProvider.kimi.hasTaskPermissionControls)
    }

    /// The legacy `AppTheme` tokens resolve against the active palette, so the
    /// screens that still use them draw in the selected theme instead of a fixed
    /// warm palette of their own.
    func testRelayDesignTokensFollowTheActivePalette() throws {
        let previous = RelayThemeRuntime.palette
        defer { RelayThemeRuntime.setPalette(previous) }

        // Terracotta, the default: deep matte charcoal canvas, cream ink, terracotta ember accent.
        RelayThemeRuntime.setPalette(.claude)
        assertColor(AppTheme.canvasBottom, red: 0x1A, green: 0x19, blue: 0x17, alpha: 1)
        assertColor(AppTheme.bgCanvas, red: 0x22, green: 0x20, blue: 0x1D, alpha: 1)
        assertColor(AppTheme.textPrimary, red: 0xF3, green: 0xEF, blue: 0xE7, alpha: 1)
        assertColor(AppTheme.textSecondary, red: 0x9C, green: 0x96, blue: 0x8B, alpha: 1)
        assertColor(AppTheme.hairline, red: 0x29, green: 0x27, blue: 0x23, alpha: 1)
        assertColor(AppTheme.accent, red: 0xD9, green: 0x77, blue: 0x57, alpha: 1)
        assertColor(AppTheme.onEmber, red: 0xFF, green: 0xFD, blue: 0xF9, alpha: 1)

        // Graphite remains available with monochrome ink surfaces.
        RelayThemeRuntime.setPalette(.paseoDark)
        assertColor(AppTheme.canvasBottom, red: 0x13, green: 0x13, blue: 0x15, alpha: 1)
        assertColor(AppTheme.bgCanvas, red: 0x1A, green: 0x1A, blue: 0x1D, alpha: 1)
        assertColor(AppTheme.textPrimary, red: 0xF2, green: 0xF0, blue: 0xEA, alpha: 1)
        assertColor(AppTheme.textSecondary, red: 0xA0, green: 0x9F, blue: 0x9A, alpha: 1)
        assertColor(AppTheme.hairline, red: 0x24, green: 0x24, blue: 0x28, alpha: 1)
        assertColor(AppTheme.accent, red: 0xF2, green: 0xF0, blue: 0xEA, alpha: 1)
        assertColor(AppTheme.onEmber, red: 0x13, green: 0x13, blue: 0x15, alpha: 1)

        // Switching theme moves every legacy token with it (warm paper light mode).
        RelayThemeRuntime.setPalette(.light)
        assertColor(AppTheme.canvasBottom, red: 0xFA, green: 0xF9, blue: 0xF5, alpha: 1)
        assertColor(AppTheme.textPrimary, red: 0x1E, green: 0x1D, blue: 0x1B, alpha: 1)
        assertColor(AppTheme.accent, red: 0xC8, green: 0x64, blue: 0x43, alpha: 1)
        assertColor(AppTheme.onEmber, red: 0xFF, green: 0xFB, blue: 0xF7, alpha: 1)

        // Status words keep their semantic colours from the palette.
        RelayThemeRuntime.setPalette(.claude)
        XCTAssertEqual(AppTheme.statusWarn, RelayThemePalette.claude.statusWarning)
        XCTAssertEqual(AppTheme.statusError, RelayThemePalette.claude.statusDanger)

        // Terracotta is the default theme; Graphite keeps its display name.
        XCTAssertEqual(RelayThemeID.claude.displayName, "Terracotta")
        XCTAssertEqual(RelayThemeID.paseoDark.displayName, "Graphite")
        XCTAssertEqual(RelayThemeID.pickerOrder.first, .claude)
        XCTAssertEqual(Set(RelayThemeID.pickerOrder), Set(RelayThemeID.allCases))
    }

    /// Editorial Ember rule 5: status is a small-caps word, never a colored dot, and
    /// success renders in cream rather than green. Guards against reintroducing the
    /// blob-pill/indicator-dot pattern the redesign removed.
    func testCodexSandboxIsChosenIndependentlyOfWhetherCodexMayAsk() throws {
        // Three levels, and the wire values relayd validates against.
        XCTAssertEqual(
            RelayCodexSandbox.allCases.map(\.rawValue),
            ["read-only", "workspace-write", "danger-full-access"]
        )
        // Full access is the default, so git and network work from the phone;
        // the narrower levels are still there to pick.
        XCTAssertEqual(RelayCodexSandbox.default, .fullAccess)
        XCTAssertTrue(RelayCodexSandbox.fullAccess.isUnsandboxed)
        XCTAssertFalse(RelayCodexSandbox.workspace.isUnsandboxed)
        XCTAssertFalse(RelayCodexSandbox.readOnly.isUnsandboxed)

        // Sandbox and approval policy are orthogonal: "never ask" is not permission.
        let request = CodexCreateJobRequest(
            workspaceId: "ws",
            prompt: "p",
            timeoutMs: 1,
            provider: .codex,
            approvalPolicy: RelayCodexApprovalPolicy.never.rawValue,
            sandbox: RelayCodexSandbox.fullAccess.rawValue
        )
        XCTAssertEqual(request.approvalPolicy, "never")
        XCTAssertEqual(request.sandbox, "danger-full-access")
    }

    func testCodexSandboxIsPickableAndTravelsOnlyOnCodexJobs() throws {
        let view = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let model = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")

        // A page in the Add sheet, not an env file the phone cannot see.
        XCTAssertTrue(view.contains("onPickCodexSandbox: onPickCodexSandbox"))
        let fileAccess = try sourceSnippet(
            in: sheets,
            from: "private var fileAccessPage: some View",
            to: "private var approvalsPage: some View"
        )
        XCTAssertTrue(fileAccess.contains("subpage(\"File access\")"))
        XCTAssertTrue(fileAccess.contains("RelayCodexSandbox.allCases"))
        XCTAssertTrue(fileAccess.contains("onPickCodexSandbox(level)"))
        XCTAssertTrue(fileAccess.contains("detail: level.detail"))
        // Full access states its consequence where it is chosen, as a warning.
        XCTAssertTrue(fileAccess.contains("effectiveSandbox.isUnsandboxed"))
        XCTAssertTrue(fileAccess.contains("Codex will not be stopped from changing anything on this machine"))
        XCTAssertTrue(fileAccess.contains("consequence("))
        let consequence = try sourceSnippet(
            in: sheets,
            from: "private func consequence(",
            to: "// MARK: Skills"
        )
        XCTAssertTrue(consequence.contains(".foregroundStyle(AppTheme.statusWarn)"))

        XCTAssertTrue(model.contains("relay.codex.sandbox"))
        XCTAssertTrue(model.contains("sandbox: provider == .codex ? codexApprovalPolicy.effectiveSandbox(codexSandbox).rawValue : nil"))
    }

    func testCodexBypassTravelsAsNeverAskWithNoSandbox() throws {
        // Offered last, beside the policies it is made of.
        XCTAssertEqual(RelayCodexApprovalPolicy.allCases.last, .bypass)
        XCTAssertEqual(RelayCodexApprovalPolicy.bypass.label, "Bypass permissions")

        // Exactly what `--dangerously-bypass-approvals-and-sandbox` sets, so any
        // runner advertising `never` takes it.
        XCTAssertEqual(RelayCodexApprovalPolicy.bypass.apiValue, "never")
        for chosen in RelayCodexSandbox.allCases {
            XCTAssertEqual(RelayCodexApprovalPolicy.bypass.effectiveSandbox(chosen), .fullAccess)
        }
        // Every other policy sends itself and leaves File access alone.
        for policy in RelayCodexApprovalPolicy.allCases where policy != .bypass {
            XCTAssertEqual(policy.apiValue, policy.rawValue)
            for chosen in RelayCodexSandbox.allCases {
                XCTAssertEqual(policy.effectiveSandbox(chosen), chosen)
            }
        }

        let model = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        XCTAssertTrue(model.contains("approvalPolicy: provider == .codex ? codexApprovalPolicy.apiValue : nil"))
        XCTAssertTrue(model.contains("controls.approvalPolicies.contains(codexApprovalPolicy.apiValue)"))
        let approvals = try sourceSnippet(
            in: sheets,
            from: "private var approvalsPage: some View",
            to: "private func consequence("
        )
        XCTAssertTrue(approvals.contains("codexApprovalPolicy == .bypass"))
        XCTAssertTrue(approvals.contains("Codex will not stop to ask"))
    }

    @MainActor
    func testNarrowingFileAccessEndsCodexBypassButKeepsNeverAsk() throws {
        let keys = ["relay.codex.approvalPolicy.v2", "relay.codex.sandbox"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        let suiteName = "relay-codex-bypass-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let client = CodexClient(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8787")),
            identityStore: ClientIdentityStore(defaults: defaults)
        )
        let viewModel = RelayChatViewModel(client: client, workspaceID: nil, workspacePath: nil)

        viewModel.codexSandbox = .workspace
        viewModel.codexApprovalPolicy = .bypass
        // Choosing full access again changes nothing.
        viewModel.selectCodexSandbox(.fullAccess)
        XCTAssertEqual(viewModel.codexApprovalPolicy, .bypass)
        // A narrower level gives the sandbox back and keeps Never ask.
        viewModel.selectCodexSandbox(.workspace)
        XCTAssertEqual(viewModel.codexApprovalPolicy, .never)
        XCTAssertEqual(viewModel.codexSandbox, .workspace)
        // Outside bypass, File access never touches the approval policy.
        viewModel.codexApprovalPolicy = .onRequest
        viewModel.selectCodexSandbox(.readOnly)
        XCTAssertEqual(viewModel.codexApprovalPolicy, .onRequest)
    }

    func testChatAnswersApprovalsForItsOwnJobsAndRestoresOnFailure() throws {
        let model = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")
        let view = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")

        // Scoped by job id: this screen must not unblock work it cannot show.
        let refresh = try sourceSnippet(
            in: model,
            from: "private func refreshPendingApprovals",
            to: "func decideApproval"
        )
        XCTAssertTrue(refresh.contains("jobIDs.contains($0.jobId)"))
        XCTAssertTrue(refresh.contains("$0.isPending"))

        // A decision that fails must not leave the job looking answered.
        let decide = try sourceSnippet(in: model, from: "func decideApproval", to: "// MARK: - Sending")
        XCTAssertTrue(decide.contains("let previous = pendingApprovals"))
        XCTAssertTrue(decide.contains("pendingApprovals = previous"))
        XCTAssertTrue(decide.contains("client.decideApproval(id: approval.id"))

        // Rendered in the transcript, where the run actually stalled.
        XCTAssertTrue(view.contains("ForEach(viewModel.pendingApprovals)"))
        XCTAssertTrue(view.contains("relay-chat-approval"))

        // Polled on the cadence that already exists for active jobs.
        XCTAssertTrue(model.contains("await refreshPendingApprovals()"))
    }

    func testRelayApprovalCardHasASingleDefinitionSharedByBothSurfaces() throws {
        let shared = try AppSourceFixture.load("POCVault/Views/RelayApprovalCard.swift")
        let root = try AppSourceFixture.load("POCVault/POCVaultApp.swift")

        XCTAssertTrue(shared.contains("struct RelayApprovalCard: View"))
        // The Sessions tab keeps "Open"; the chat omits it, so it is optional.
        XCTAssertTrue(shared.contains("var onOpen: (() -> Void)? = nil"))
        // Exactly one declaration in the app.
        XCTAssertFalse(root.contains("struct RelayApprovalCard"))
        XCTAssertTrue(root.contains("RelayApprovalCard("))
    }

    func testStatusIndicatorsStayTypographic() throws {
        let files: [(name: String, relative: String)] = [
            ("POCVaultApp.swift", "POCVault/POCVaultApp.swift"),
            ("RelayChatView.swift", "POCVault/Views/RelayChatView.swift"),
            ("FileBrowserView.swift", "POCVault/Browser/FileBrowserView.swift"),
            ("DiagnosticsView.swift", "POCVault/Views/DiagnosticsView.swift"),
        ]
        for file in files {
            let source = try AppSourceFixture.load(file.relative)

            // The retired green/amber status tokens are gone from AppTheme entirely.
            XCTAssertFalse(source.contains("statusOK"), "\(file.name) still references statusOK")
            XCTAssertFalse(source.contains("statusNeutral"), "\(file.name) still references statusNeutral")
            XCTAssertFalse(source.contains("statusInfo"), "\(file.name) still references statusInfo")

            // No status shape: a filled circle tinted by a status color is the exact
            // pattern the redesign replaced with RelayCapsLabel.
            XCTAssertFalse(
                source.contains("Circle().fill(AppTheme.status"),
                "\(file.name) renders a colored status dot"
            )
            XCTAssertFalse(
                source.contains("checkmark.circle.fill"),
                "\(file.name) renders a status glyph instead of a status word"
            )
        }

        // Job status renders with ticking timelines in transcript views and
        // semantic theme tokens instead of hardcoded legacy status colors.
        let transcriptSource = try AppSourceFixture.load("POCVault/Views/RelayTranscriptViews.swift")
        let rootSource = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(rootSource.contains("RelayCapsLabel"))
        XCTAssertTrue(transcriptSource.contains("TimelineView"))
    }

    func testRootOpensChatWithSidebarAndKeepsToolsReachable() throws {
        let source = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        let browserSource = try AppSourceFixture.load("POCVault/Browser/FileBrowserView.swift")

        // Chat is home inside the 3-panel Paseo spatial shell:
        // Left Projects/Workspaces sidebar <-> Center Active Workspace <-> Right Explorer (Changes/Files/Previews).
        // Full folder navigation, previews, machine power/resize, and settings remain reachable.
        XCTAssertTrue(source.contains("NavigationStack(path: $browserPath)"))
        XCTAssertTrue(source.contains(".navigationDestination(for: BrowserRoute.self)"))
        XCTAssertTrue(source.contains("case folder(path: String)"))
        XCTAssertTrue(source.contains("case file(entry: CodexWorkspaceDirectoryEntry)"))
        XCTAssertTrue(source.contains("FileViewerView("))
        XCTAssertFalse(source.contains("FileViewerPlaceholderView"))
        XCTAssertFalse(source.contains("TabView(selection: $selectedRootTab)"))
        XCTAssertTrue(source.contains("private var chatShell: some View"))
        XCTAssertTrue(source.contains("RelayMobilePanelsContainer("))
        XCTAssertTrue(source.contains("RelayWorkspacesSidebar("))
        XCTAssertTrue(source.contains("RelayWorkspaceHeader("))
        XCTAssertTrue(source.contains("RelayExplorerDrawerView("))
        XCTAssertTrue(source.contains("sidebarAction(\"Files\""))
        XCTAssertTrue(source.contains("sidebarAction(\"Previews\""))
        XCTAssertTrue(source.contains("sidebarAction(\"Settings\""))
        XCTAssertTrue(source.contains("if chatLaunch == nil"))
        XCTAssertFalse(source.contains("RelayTabBar"))

        // Sessions must not keep the empty snapshot it may have loaded before the user
        // started work. Returning to the tab always reloads the app-wide thread feed.
        // The poll is keyed on the tab AND the scene phase and chat cover, so it also
        // stops while the app is backgrounded or a chat covers the list.
        XCTAssertTrue(source.contains(".task(id: RelayChatsPolling("))
        XCTAssertTrue(source.contains("tab: selectedRootTab,"))
        XCTAssertTrue(source.contains("guard selectedRootTab == .sessions, showingSidebar else { return }"))
        XCTAssertTrue(source.contains("await statusFeedViewModel.refresh()"))
        XCTAssertFalse(source.contains("bootstrapIfNeeded"))

        // Settings and profile are root tabs only; the workspace menu does not
        // duplicate them as separate destinations.
        XCTAssertFalse(browserSource.contains("Label(\"Account & Settings\""))
        XCTAssertFalse(browserSource.contains("Label(\"Status\""))

        // Previews is a first-class root tab; Diagnostics stays a sheet and chat
        // a cover. Published content is full-screen inside the preview feature.
        XCTAssertTrue(source.contains("RelayPreviewsView("))
        XCTAssertFalse(source.contains(".fullScreenCover(isPresented: $showingLibrary)"))
        XCTAssertFalse(source.contains(".fullScreenCover(item: $chatLaunch)"))
        XCTAssertFalse(source.contains(".sheet(isPresented: $showingStatus)"))
        XCTAssertTrue(source.contains(".sheet(isPresented: $showingDiagnostics)"))

        // Job monitoring runs app-wide through the session store, still policy-guarded.
        XCTAssertTrue(source.contains("chatSessionStore.monitorActiveWorkWhileAppIsOpen()"))
        XCTAssertTrue(source.contains("CodexAgentMonitorPolicy.shouldStartAppMonitor"))

        // Settings is a sheet with open sections. Explainer copy stays behind
        // the info control, and short pages do not bounce.
        let settings = try AppSourceFixture.load("POCVault/Views/AccountSettingsView.swift")
        XCTAssertTrue(settings.contains("scrollBounceBehavior(.basedOnSize)"))
        XCTAssertTrue(settings.contains("adoptPlaces(") || settings.contains("adoptPlaces ("))
        XCTAssertTrue(settings.contains("RelayFormHeader"))
        XCTAssertTrue(settings.contains("RelayMachinePowerSwitch"))
        XCTAssertTrue(settings.contains("relay-settings-power"))
        XCTAssertTrue(settings.contains("Stop machine"))
        XCTAssertFalse(settings.contains("footer:"))
        XCTAssertTrue(source.contains("struct RelayInfoButton"))
        XCTAssertTrue(source.contains("info.circle"))

        // Deep-link hooks still use semantic destinations rather than a numeric tab id.
        XCTAssertFalse(source.contains("RELAY_UITEST_TAB"))
        XCTAssertTrue(source.contains("RELAY_UITEST_PATH"))
        XCTAssertTrue(source.contains("RELAY_UITEST_FILE"))
        XCTAssertTrue(source.contains("RELAY_UITEST_CHAT"))
        XCTAssertTrue(source.contains("RELAY_UITEST_OPEN"))

        // The folder toolbar starts a new chat, so it must not use the ordinary
        // cached-chat launch path that can reopen the folder's current thread.
        XCTAssertTrue(source.contains("openNewSession(folderPath: path, workspaceID: workspaceID)"))
        XCTAssertTrue(source.contains("chatSessionStore.launchNewSession"))
        XCTAssertFalse(source.contains("manifestClient"))
    }

    func testBrowserRootHeaderNamesMachineWithoutPermanentConnectionStatus() throws {
        let browser = try AppSourceFixture.load("POCVault/Browser/FileBrowserView.swift")
        XCTAssertFalse(browser.contains("mTLS"))
        XCTAssertFalse(browser.contains("Connected ·"))
        XCTAssertTrue(browser.contains("machineLabel"))
        XCTAssertFalse(browser.contains("\"Offline\""))
        XCTAssertTrue(browser.contains("if let error = viewModel.errorMessage"))
        XCTAssertTrue(browser.contains("theme.statusDanger"))
    }

    func testDiagnosticsReportPairedMachineWithoutP12OrMTLS() throws {
        let diagnostics = try AppSourceFixture.load("POCVault/Views/DiagnosticsView.swift")
        XCTAssertFalse(diagnostics.contains(".p12"))
        XCTAssertFalse(diagnostics.contains("mTLS"))
        XCTAssertFalse(diagnostics.contains("manifestClient"))
        XCTAssertTrue(diagnostics.contains("nodeStore: RelayNodeStore"))
        XCTAssertTrue(diagnostics.contains("\"Machine\""))
        XCTAssertTrue(diagnostics.contains("\"No machine paired\""))
        XCTAssertTrue(diagnostics.contains("\"Pinned CA, device token\""))
        XCTAssertTrue(diagnostics.contains("\"Not connected — optional\""))
    }

    func testBrowserReopensLastFolderPerMachineWithoutRestoringFileViewers() throws {
        let source = try AppSourceFixture.load("POCVault/POCVaultApp.swift")

        // The stack is keyed by machine: a path from one node is meaningless on
        // another, so the key carries the node's base URL.
        XCTAssertTrue(source.contains("relay.browserPath.\\(nodeStore.effectiveBaseURL.absoluteString)"))
        XCTAssertTrue(source.contains("restoreBrowserPathIfNeeded"))
        XCTAssertTrue(source.contains("persistBrowserPath"))

        // Restoring is launch-time only. Wiring it to every onAppear would drag
        // the user back to a folder they had just navigated out of.
        XCTAssertTrue(source.contains("didRestoreBrowserPath"))
        XCTAssertTrue(source.contains("guard !didRestoreBrowserPath else { return }"))

        // A file route carries decoded entry metadata that goes stale between
        // launches, so only folders come back.
        let persist = try sourceSnippet(
            in: source,
            from: "private func persistBrowserPath",
            to: "private func restoreBrowserPathIfNeeded"
        )
        XCTAssertTrue(persist.contains("guard case .folder(let folderPath) = route else { return nil }"))
        XCTAssertFalse(persist.contains(".file("))

        // A machine whose folders are hidden after a disconnect must not be
        // reopened into.
        let restore = try sourceSnippet(
            in: source,
            from: "private func restoreBrowserPathIfNeeded",
            to: "private var disconnectedComputerScreen"
        )
        XCTAssertTrue(restore.contains("!foldersAreHiddenAfterComputerDisconnect"))
    }

    func testSessionsWorkspacePickerGroupsNestedFoldersWithoutPathRows() throws {
        let source = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(source.contains("RelayFolderPickerLayout"))
        XCTAssertTrue(source.contains("item.isNested"))
        XCTAssertFalse(source.contains(".listStyle(.plain)"))

        let groups = RelayFolderPickerLayout.groups(from: [
            CodexWorkspace(id: "komal", name: "Komal", path: "/home/komal/Komal"),
            CodexWorkspace(id: "agents", name: "Komal / cloud-agents", path: "/home/komal/Komal/cloud-agents"),
            CodexWorkspace(id: "rocket", name: "rocketizer", path: "/home/komal/rocketizer"),
            CodexWorkspace(id: "rocket-test", name: "rocketizer / this is a test", path: "/home/komal/rocketizer/this is a test"),
            CodexWorkspace(id: "stuff", name: "stuff", path: "/home/komal/stuff"),
        ])
        XCTAssertEqual(groups.map(\.title), ["Komal", "rocketizer", "stuff"])
        XCTAssertEqual(groups[0].folders.map(\.title), ["Komal", "cloud-agents"])
        XCTAssertEqual(groups[0].folders.map(\.isNested), [false, true])
        XCTAssertTrue(groups[0].showsHeading)
        XCTAssertEqual(groups[1].folders.map(\.title), ["rocketizer", "this is a test"])
        XCTAssertFalse(groups[2].showsHeading)
        XCTAssertEqual(groups[2].folders.map(\.title), ["stuff"])
        XCTAssertTrue(source.contains("groupedFolders"))
        XCTAssertTrue(source.contains("item.isNested ? 32 : 16"))
    }

    func testSessionsPlusOpensWorkspacePickerRatherThanSwitchingTabs() throws {
        let source = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(source.contains("showingWorkspacePicker"))
        XCTAssertTrue(source.contains("fetchCodexWorkspaces()"))
        XCTAssertTrue(source.contains("onOpenNewSession"))
        XCTAssertTrue(source.contains("Browse files instead"))
        XCTAssertTrue(source.contains("SessionsWorkspacePickerSheet"))
        XCTAssertFalse(source.contains("onNewSession: { selectedRootTab = .workspaces }"))
        let plusButton = try sourceSnippet(
            in: source,
            from: "Button {\n                        showingWorkspacePicker = true",
            to: "accessibilityLabel(\"New chat\")"
        )
        XCTAssertFalse(plusButton.contains("selectedRootTab"))
    }

    @MainActor
    func testRelayChatSessionStoreReusesAndEvictsLeastRecentlyUsedSessions() async throws {
        let store = RelayChatSessionStore(
            client: makeOfflineCodexClient(),
            capacity: 2,
            isPinned: { _ in false }
        )

        XCTAssertEqual(RelayChatSessionStore.canonicalKey(forFolderPath: nil), RelayChatSessionStore.rootKey)
        XCTAssertEqual(RelayChatSessionStore.canonicalKey(forFolderPath: "  "), RelayChatSessionStore.rootKey)
        XCTAssertEqual(
            RelayChatSessionStore.canonicalKey(forFolderPath: "/srv/codex-workspaces/alpha/"),
            RelayChatSessionStore.canonicalKey(forFolderPath: "/srv/codex-workspaces/alpha")
        )

        let alpha = store.session(forFolderPath: "/srv/codex-workspaces/alpha", workspaceID: "ws-alpha")
        let alphaAgain = store.session(forFolderPath: "/srv/codex-workspaces/alpha/", workspaceID: "ws-alpha")
        XCTAssertTrue(alpha === alphaAgain, "Same canonical folder must reuse the cached view model")
        XCTAssertEqual(store.cachedSessionCount, 1)
        XCTAssertEqual(alpha.workspaceID, "ws-alpha")
        XCTAssertEqual(alpha.workspacePath, "/srv/codex-workspaces/alpha")
        XCTAssertEqual(alpha.folderDisplayName, "alpha")

        store.session(forFolderPath: "/srv/codex-workspaces/beta", workspaceID: "ws-beta")
        XCTAssertEqual(store.cachedSessionCount, 2)

        // Touch alpha so beta becomes least recently used, then exceed the cap.
        store.session(forFolderPath: "/srv/codex-workspaces/alpha", workspaceID: "ws-alpha")
        store.session(forFolderPath: "/srv/codex-workspaces/gamma", workspaceID: "ws-gamma")

        XCTAssertEqual(store.cachedSessionCount, 2)
        XCTAssertNotNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/alpha"))
        XCTAssertNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/beta"))
        XCTAssertNotNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/gamma"))
    }

    @MainActor
    func testRelayChatSessionStorePinsActiveSessionsDuringEviction() async throws {
        var pinnedViewModels: Set<ObjectIdentifier> = []
        let store = RelayChatSessionStore(
            client: makeOfflineCodexClient(),
            capacity: 1,
            isPinned: { pinnedViewModels.contains(ObjectIdentifier($0)) }
        )

        let pinned = store.session(forFolderPath: "/srv/codex-workspaces/streaming", workspaceID: "ws-streaming")
        pinnedViewModels.insert(ObjectIdentifier(pinned))

        store.session(forFolderPath: "/srv/codex-workspaces/idle", workspaceID: "ws-idle")

        // Over capacity, but the pinned (streaming/active-job) session must survive.
        XCTAssertEqual(store.cachedSessionCount, 2)
        XCTAssertTrue(store.cachedSession(forFolderPath: "/srv/codex-workspaces/streaming") === pinned)

        // Unpin it; the next insertion evicts the now-unpinned LRU entries down to cap.
        pinnedViewModels.removeAll()
        store.session(forFolderPath: "/srv/codex-workspaces/next", workspaceID: "ws-next")

        XCTAssertEqual(store.cachedSessionCount, 1)
        XCTAssertNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/streaming"))
        XCTAssertNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/idle"))
        XCTAssertNotNil(store.cachedSession(forFolderPath: "/srv/codex-workspaces/next"))
    }

    @MainActor
    func testNewSessionLaunchResetsCachedDraftAndRequestsProviderPicker() async throws {
        let store = RelayChatSessionStore(
            client: makeOfflineCodexClient(),
            capacity: 2,
            isPinned: { _ in false }
        )
        let cached = store.session(forFolderPath: "/srv/codex-workspaces/alpha", workspaceID: "ws-alpha")
        cached.prompt = "continue the old conversation"
        cached.errorMessage = "old error"

        let launch = store.launchNewSession(
            folderPath: "/srv/codex-workspaces/alpha/",
            workspaceID: "ws-alpha"
        )

        XCTAssertTrue(launch.viewModel === cached, "The folder cache should be reused without reopening its old thread")
        XCTAssertFalse(launch.presentsProviderPicker, "A new chat opens directly; the model remains available in the composer")
        XCTAssertTrue(cached.prompt.isEmpty)
        XCTAssertNil(cached.errorMessage)
        XCTAssertTrue(cached.messages.isEmpty)
        XCTAssertNil(cached.currentSessionProvider)
    }

    @MainActor
    func testOpeningASessionBindsTheChatToTheThreadFolder() throws {
        let thread = try decodeCodexThread("""
        {
          "id": "019e46a3-aaaa-7000-8000-000000000001",
          "sessionId": "019e46a3-aaaa-7000-8000-000000000001",
          "workspaceId": "dir-komal-private-ios-poc-vault",
          "workspaceName": "Komal / private-ios-poc-vault",
          "cwd": "/home/komal/Komal/private-ios-poc-vault",
          "provider": "claude",
          "lastPrompt": "continue this thread"
        }
        """)
        let item = CodexThreadFeedItem(source: .thread(thread))
        XCTAssertEqual(item.folderPath, "/home/komal/Komal/private-ios-poc-vault")
        XCTAssertEqual(item.workspaceID, "dir-komal-private-ios-poc-vault")

        let store = RelayChatSessionStore(
            client: makeOfflineCodexClient(),
            capacity: 4,
            isPinned: { _ in false }
        )
        let launch = store.launch(folderPath: item.folderPath, workspaceID: item.workspaceID)
        XCTAssertEqual(launch.viewModel.workspacePath, "/home/komal/Komal/private-ios-poc-vault")
        XCTAssertEqual(launch.viewModel.workspaceID, "dir-komal-private-ios-poc-vault")
        XCTAssertNotEqual(launch.id, RelayChatSessionStore.rootKey)

        let other = store.launch(folderPath: nil, workspaceID: "scratch")
        XCTAssertEqual(other.id, "workspace:scratch")
        XCTAssertFalse(launch.viewModel === other.viewModel)
        XCTAssertTrue(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: item.workspaceID,
            folderWorkspaceID: launch.viewModel.workspaceID,
            isWorkspaceRoot: launch.viewModel.workspacePath == nil
        ))

        let root = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(root.contains("folderPath: item.folderPath"))
        XCTAssertFalse(root.contains("launch(folderPath: nil, workspaceID: item.workspaceID)"))
        let browser = try AppSourceFixture.load("POCVault/Browser/FileBrowserViewModel.swift")
        XCTAssertTrue(browser.contains("waitWhileListingLoads"))
    }

    func testChoiceMatchingThreadKeepsTheThreadHarness() throws {
        let models = try decodeCodexModels("""
        [
          {"id":"gpt-5.5","label":"GPT-5.5","provider":"codex","modes":["chat","task"]},
          {"id":"kimi-k3","label":"K3","provider":"kimi","modes":["task"]}
        ]
        """)
        let kimi = RelayChatViewModel.choiceMatchingThread(
            from: models,
            provider: .kimi,
            mode: .task,
            model: nil
        )
        XCTAssertEqual(kimi?.executionProvider, .kimi)
        XCTAssertEqual(kimi?.model.id, "kimi-k3")
        XCTAssertNil(
            RelayChatViewModel.choiceMatchingThread(
                from: [],
                provider: .kimi,
                mode: .task,
                model: nil
            ),
            "An empty catalog must not invent a different harness"
        )
    }

    func testCodexJobDecodesWorkspacePathForFolderBinding() throws {
        let job = try decodeCodexJob("""
        {
          "id": "job-path",
          "status": "succeeded",
          "workspaceId": "dir-komal-private-ios-poc-vault",
          "workspacePath": "/home/komal/Komal/private-ios-poc-vault",
          "provider": "claude"
        }
        """)
        XCTAssertEqual(job.workspacePath, "/home/komal/Komal/private-ios-poc-vault")
        XCTAssertEqual(
            CodexThreadFeedItem(source: .pendingJob(job)).folderPath,
            "/home/komal/Komal/private-ios-poc-vault"
        )
    }

    /// A client pointed at a closed local port: constructing view models never fires
    /// requests, and anything fired by mistake fails fast without leaving the machine.
    private func makeOfflineCodexClient() -> CodexClient {
        CodexClient(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            identityStore: ClientIdentityStore()
        )
    }

    func testCodexJobDefaultsMissingProviderToCodexAndDecodesClaude() throws {
        let legacyJob = try decodeCodexJob(
            """
            {
              "id": "job-legacy",
              "status": "succeeded"
            }
            """
        )
        let claudeJob = try decodeCodexJob(
            """
            {
              "id": "job-claude",
              "status": "running",
              "provider": "claude"
            }
            """
        )

        XCTAssertEqual(legacyJob.provider, .codex)
        XCTAssertEqual(claudeJob.provider, .claude)
    }

    func testCodexJobDecodesProviderSpecificControlsAndExecutionReceipt() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-claude-receipt",
              "status": "succeeded",
              "provider": "claude",
              "model": "sonnet",
              "reasoningEffort": "high",
              "permissionMode": "manual",
              "approvalPolicy": null,
              "skills": ["claude-debug"],
              "execution": {
                "provider": "claude",
                "transport": "cli",
                "binary": "claude",
                "binaryVersion": "2.1.232 (Claude Code)",
                "model": "sonnet",
                "reasoningEffort": "high",
                "permissionMode": "manual",
                "approvalPolicy": null,
                "sandbox": null,
                "skills": ["claude-debug"],
                "launchedAt": "2026-08-17T08:30:00.000Z"
              }
            }
            """
        )

        XCTAssertEqual(job.permissionMode, "manual")
        XCTAssertNil(job.approvalPolicy)
        XCTAssertEqual(job.skills, ["claude-debug"])
        XCTAssertEqual(job.execution?.provider, .claude)
        XCTAssertEqual(job.execution?.binaryVersion, "2.1.232 (Claude Code)")
        XCTAssertEqual(job.execution?.reasoningEffort, "high")
        XCTAssertEqual(job.execution?.summaryLines.last, "Skills: claude-debug")
        XCTAssertNotNil(job.execution?.launchedAt)
    }

    func testCodexJobDecodesWaitingForApprovalAsActiveAttention() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-waiting",
              "workspaceId": "scratch",
              "status": "waiting_for_approval",
              "provider": "codex"
            }
            """
        )

        XCTAssertEqual(job.status, .waitingForApproval)
        XCTAssertTrue(job.status.isActive)
        XCTAssertTrue(job.status.needsAttention)
    }

    func testCodexApprovalDecodesSanitizedRuntimePayload() throws {
        let data = Data(
            """
            {
              "id": "approval-1",
              "jobId": "job-waiting",
              "provider": "codex",
              "kind": "command",
              "title": "Run command",
              "reason": "Needs access outside the workspace",
              "command": "npm test",
              "cwd": "/srv/workspace",
              "toolName": null,
              "createdAt": "2026-08-14T10:50:36.581Z",
              "status": "pending",
              "availableDecisions": ["accept", "decline", "cancel"],
              "resolution": null
            }
            """.utf8
        )

        let approval = try CodexClient.makeDecoder().decode(CodexApproval.self, from: data)

        XCTAssertEqual(approval.id, "approval-1")
        XCTAssertEqual(approval.provider, .codex)
        XCTAssertEqual(approval.command, "npm test")
        XCTAssertTrue(approval.isPending)
        XCTAssertNotNil(approval.createdAt)
    }

    func testOnlyGeneric404IsTreatedAsAnUnsupportedRelayRoute() {
        XCTAssertTrue(CodexClientError.httpFailure(404, "not found").isGenericRouteNotFound)
        XCTAssertTrue(CodexClientError.httpFailure(404, "not_found").isGenericRouteNotFound)

        XCTAssertFalse(CodexClientError.httpFailure(404, "job not found").isGenericRouteNotFound)
        XCTAssertFalse(CodexClientError.httpFailure(404, "preview not found").isGenericRouteNotFound)
        XCTAssertFalse(CodexClientError.httpFailure(500, "not found").isGenericRouteNotFound)
    }

    func testCodexTerminalDecodesLiveRuntimePayload() throws {
        let data = Data(
            """
            {
              "id": "terminal-1",
              "workspaceId": "scratch",
              "workspaceName": "Scratch",
              "status": "running",
              "createdAt": "2026-08-14T10:50:36.581Z",
              "updatedAt": "2026-08-14T10:50:37.000Z",
              "finishedAt": null,
              "exitCode": null,
              "cols": 80,
              "rows": 24
            }
            """.utf8
        )

        let terminal = try CodexClient.makeDecoder().decode(CodexTerminal.self, from: data)

        XCTAssertEqual(terminal.workspaceId, "scratch")
        XCTAssertEqual(terminal.cols, 80)
        XCTAssertTrue(terminal.isRunning)
    }

    /// A terminal event whose `terminal` is not an object is dropped. It used
    /// to reach `JSONSerialization.data`, which aborts on a non-container.
    func testTerminalStreamEventWithoutATerminalObjectIsIgnored() {
        for terminal in ["null", #""terminal-1""#, "7", "true"] {
            XCTAssertNil(CodexClient.decodeTerminalEvent(event: "done", data: #"{"terminal":\#(terminal)}"#))
            XCTAssertNil(CodexClient.decodeTerminalEvent(
                event: "snapshot", data: #"{"output":"$ ","terminal":\#(terminal)}"#
            ))
        }
        let live = #"{"terminal":{"id":"terminal-1","workspaceId":"scratch","workspaceName":"Scratch","status":"running","createdAt":"2026-08-14T10:50:36.581Z","updatedAt":"2026-08-14T10:50:37.000Z","cols":80,"rows":24}}"#
        guard case .done(let terminal)? = CodexClient.decodeTerminalEvent(event: "done", data: live) else {
            return XCTFail("a well-formed done event still decodes")
        }
        XCTAssertEqual(terminal.id, "terminal-1")
    }

    func testCodexJobDisplayOutputUsesErrorForFailedJobs() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-2",
              "status": "failed",
              "prompt": "Run tests",
              "stderr": "xcodebuild exited 65",
              "error": "codex exited with code 1"
            }
            """
        )

        XCTAssertEqual(job.displayOutput, "codex exited with code 1")
        XCTAssertTrue(job.rawActivityOutput?.contains("xcodebuild exited 65") == true)
    }

    func testCodexJobDecodesArtifactsAndDefaultsMissingArtifactsToEmpty() throws {
        let legacyJob = try decodeCodexJob(
            """
            {
              "id": "job-no-artifacts",
              "status": "succeeded",
              "result": "Plain answer"
            }
            """
        )
        XCTAssertTrue(legacyJob.artifacts.isEmpty)

        let job = try decodeCodexJob(
            """
            {
              "id": "job-artifacts",
              "status": "succeeded",
              "result": "Here is the app",
              "artifacts": [
                {
                  "id": "artifact-001",
                  "kind": "staticPreview",
                  "filename": "index.html",
                  "title": "index html",
                  "language": "html",
                  "contentType": "text/html; charset=utf-8",
                  "bytes": 42,
                  "rawURL": "/v1/codex/jobs/job-artifacts/artifacts/artifact-001/raw",
                  "previewURL": "/v1/codex/jobs/job-artifacts/artifacts/artifact-001/preview"
                },
                {
                  "id": "artifact-002",
                  "kind": "image",
                  "filename": "browser-screenshot.png",
                  "contentType": "image/png",
                  "bytes": 128,
                  "rawURL": "/v1/codex/jobs/job-artifacts/artifacts/artifact-002/raw"
                }
              ]
            }
            """
        )

        XCTAssertEqual(job.artifacts.count, 2)
        XCTAssertEqual(job.artifacts[0].id, "artifact-001")
        XCTAssertEqual(job.artifacts[0].kind, .staticPreview)
        XCTAssertEqual(job.artifacts[0].filename, "index.html")
        XCTAssertEqual(job.artifacts[0].language, "html")
        XCTAssertEqual(job.artifacts[0].bytes, 42)
        XCTAssertEqual(job.artifacts[0].rawURL, "/v1/codex/jobs/job-artifacts/artifacts/artifact-001/raw")
        XCTAssertEqual(job.artifacts[0].previewURL, "/v1/codex/jobs/job-artifacts/artifacts/artifact-001/preview")
        XCTAssertEqual(job.artifacts[1].kind, .image)
        XCTAssertEqual(job.artifacts[1].contentType, "image/png")
    }

    func testCodexClientResolvesArtifactURLsAgainstBaseURL() throws {
        let baseURL = URL(string: "https://codex.pocs.conformal.live")!

        XCTAssertEqual(
            CodexClient.resolvedArtifactURL("/v1/codex/jobs/job/artifacts/artifact-001/raw", baseURL: baseURL),
            URL(string: "https://codex.pocs.conformal.live/v1/codex/jobs/job/artifacts/artifact-001/raw")
        )
        XCTAssertEqual(
            CodexClient.resolvedArtifactURL("https://codex.pocs.conformal.live/v1/codex/jobs/job/artifacts/artifact-001/raw", baseURL: baseURL),
            URL(string: "https://codex.pocs.conformal.live/v1/codex/jobs/job/artifacts/artifact-001/raw")
        )
        XCTAssertNil(CodexClient.resolvedArtifactURL(
            "https://evil.example/v1/codex/jobs/job/artifacts/artifact-001/raw",
            baseURL: baseURL
        ))
        XCTAssertNil(CodexClient.resolvedArtifactURL(
            "https://codex.pocs.conformal.live/v1/codex/jobs/job/artifacts/artifact-001/raw?redirect=https://evil.example",
            baseURL: baseURL
        ))
        XCTAssertNil(CodexClient.resolvedArtifactURL(
            "https://codex.pocs.conformal.live/v1/codex/fs/file",
            baseURL: baseURL
        ))
        XCTAssertEqual(
            CodexClient.resolvedArtifactURL("/v1/codex/jobs/job/attachments/0/raw", baseURL: baseURL),
            URL(string: "https://codex.pocs.conformal.live/v1/codex/jobs/job/attachments/0/raw")
        )
        XCTAssertEqual(
            CodexClient.resolvedArtifactURL("/v1/codex/threads/thread-id/attachments/abcdabcdabcdabcd/raw", baseURL: baseURL),
            URL(string: "https://codex.pocs.conformal.live/v1/codex/threads/thread-id/attachments/abcdabcdabcdabcd/raw")
        )
        XCTAssertNil(CodexClient.resolvedArtifactURL(nil, baseURL: baseURL))
        let childPath = "/v1/codex/threads/parent/subagents/claude/child/attachments/abcdabcdabcdabcd/raw"
        XCTAssertEqual(CodexClient.resolvedArtifactURL(childPath, baseURL: baseURL)?.path, childPath)
        XCTAssertNil(CodexClient.resolvedArtifactURL("https://untrusted.example" + childPath, baseURL: baseURL))
        XCTAssertNil(CodexClient.resolvedArtifactURL(childPath.replacingOccurrences(of: "/claude/", with: "/unknown/"), baseURL: baseURL))
    }

    func testRelayOutputURLPolicyBlocksOnlyPhoneLoopbackLinks() {
        XCTAssertTrue(RelayOutputURLPolicy.isLoopbackURL(URL(string: "http://localhost:3000/dashboard")!))
        XCTAssertTrue(RelayOutputURLPolicy.isLoopbackURL(URL(string: "https://127.0.0.1:8443")!))
        XCTAssertTrue(RelayOutputURLPolicy.isLoopbackURL(URL(string: "http://[::1]:5173")!))
        XCTAssertFalse(RelayOutputURLPolicy.isLoopbackURL(URL(string: "https://preview.example.com")!))
        XCTAssertFalse(RelayOutputURLPolicy.isLoopbackURL(URL(string: "file:///tmp/index.html")!))

        XCTAssertTrue(RelayOutputURLPolicy.containsLoopbackURL(in: "Open http://localhost:3000 to inspect it."))
        XCTAssertFalse(RelayOutputURLPolicy.containsLoopbackURL(in: "Open https://preview.example.com instead."))
        XCTAssertEqual(
            RelayOutputURLPolicy.loopbackURLs(
                in: "Open `http://localhost:3000/lab`, then reuse http://localhost:3000/lab."
            ),
            [URL(string: "http://localhost:3000/lab")!]
        )
    }

    func testConversationTitleRendersInlineCodeAndDropsCutBacktick() {
        let title = CodexInlineMarkdown.title("You are lane L3 `ts-workspace` of the\nteam build. Work only in `~/Shi…")
        XCTAssertEqual(String(title.characters), "You are lane L3 ts-workspace of the team build. Work only in ~/Shi…")
        let codeRuns = title.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        XCTAssertEqual(codeRuns.count, 1)
        XCTAssertEqual(String(title[codeRuns[0].range].characters), "ts-workspace")
        XCTAssertNotNil(codeRuns[0].font)

        let linked = CodexInlineMarkdown.title("See [the docs](https://example.com)")
        XCTAssertEqual(String(linked.characters), "See the docs")
        XCTAssertTrue(linked.runs.allSatisfy { $0.link == nil })
    }

    func testCodexInlineMarkdownMakesBareLocalhostURLTappable() {
        let bareURL = URL(string: "http://localhost:3000/lab")!
        let attributed = CodexInlineMarkdown.attributed(
            "Once dependencies are available, the interactive app is at `http://localhost:3000/lab`."
        )

        XCTAssertEqual(attributed.runs.compactMap(\.link), [bareURL])
        XCTAssertEqual(
            String(attributed.characters),
            "Once dependencies are available, the interactive app is at http://localhost:3000/lab."
        )
    }

    func testPreviewLeaseDecodingAndURLTrustStayOnTheRelayOrigin() throws {
        let token = String(repeating: "s", count: 43)
        let lease = try CodexClient.makeDecoder().decode(
            CodexPreviewLease.self,
            from: Data(
                """
                {
                  "id": "\(token)",
                  "url": "/v1/codex/previews/\(token)/",
                  "expiresAt": "2026-08-18T01:00:00Z"
                }
                """.utf8
            )
        )
        XCTAssertEqual(lease.id, token)
        XCTAssertNotNil(lease.expiresAt)

        let baseURL = URL(string: "https://node.example.test")!
        XCTAssertEqual(
            CodexClient.resolvedPreviewURL(lease.url, baseURL: baseURL),
            URL(string: "https://node.example.test/v1/codex/previews/\(token)/")
        )
        XCTAssertNil(CodexClient.resolvedPreviewURL(
            "https://evil.example/v1/codex/previews/\(token)/",
            baseURL: baseURL
        ))
        XCTAssertNil(CodexClient.resolvedPreviewURL(
            "/v1/codex/previews/\(token)/?next=https://evil.example",
            baseURL: baseURL
        ))
        XCTAssertNil(CodexClient.resolvedPreviewURL(
            "/v1/codex/previews/too-short/",
            baseURL: baseURL
        ))
    }

    func testCodexJobDisplayOutputHidesRawCodexTranscript() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-raw",
              "status": "succeeded",
              "prompt": "Check AWS",
              "result": "OpenAI Codex v0.132.0\\nworkdir: /srv/codex-workspaces/scratch\\nexec\\n/bin/bash -lc aws sts get-caller-identity"
            }
            """
        )

        XCTAssertNil(job.displayOutput)
        XCTAssertTrue(job.rawActivityOutput?.contains("OpenAI Codex") == true)
    }

    func testCodexJobDisplayOutputPreviewCapsLargeAnswers() throws {
        let longAnswer = String(repeating: "answer ", count: 10_000)
        let payload = [
            "id": "job-large-answer",
            "status": "succeeded",
            "prompt": "Explain everything",
            "result": longAnswer
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let job = try JSONDecoder().decode(CodexJob.self, from: data)
        let preview = job.displayOutputPreview

        XCTAssertTrue(preview.isTruncated)
        XCTAssertEqual(preview.originalCharacterCount, longAnswer.trimmingCharacters(in: .whitespacesAndNewlines).count)
        XCTAssertLessThan(preview.text.count, longAnswer.count)
        XCTAssertTrue(preview.text.contains("Preview truncated"))
    }

    func testCodexJobRawActivityPreviewDoesNotJoinUnlimitedStreams() throws {
        let hugeStdout = String(repeating: "stdout-line\n", count: 8_000)
        let hugeStderr = String(repeating: "stderr-line\n", count: 8_000)
        let payload = [
            "id": "job-large-activity",
            "status": "failed",
            "prompt": "Run noisy command",
            "stdout": hugeStdout,
            "stderr": hugeStderr,
            "error": "codex exited with code 1"
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let job = try JSONDecoder().decode(CodexJob.self, from: data)
        let preview = job.rawActivityPreview

        XCTAssertTrue(preview.isTruncated)
        XCTAssertGreaterThan(preview.originalCharacterCount, preview.text.count)
        XCTAssertLessThanOrEqual(preview.text.count, CodexDisplayLimits.rawActivityCharacters + 128)
        XCTAssertTrue(preview.text.contains("Showing latest activity"))
        XCTAssertTrue(preview.text.contains("stderr-line"))
        XCTAssertTrue(preview.text.contains("codex exited with code 1"))
    }

    func testCodexJobRawActivityPreviewKeepsLatestLogTail() throws {
        let payload = [
            "id": "job-latest-activity",
            "status": "running",
            "stdout": "old-start\n" + String(repeating: "middle-line\n", count: 900) + "latest-line\n",
            "stderr": "",
            "stdoutTruncated": true
        ] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let job = try JSONDecoder().decode(CodexJob.self, from: data)
        let preview = job.rawActivityPreview

        XCTAssertTrue(preview.isTruncated)
        XCTAssertFalse(preview.text.contains("old-start"))
        XCTAssertTrue(preview.text.contains("latest-line"))
        XCTAssertTrue(preview.text.contains("Showing latest activity"))
    }

    func testCodexJobDecodesServerOutputTruncationMetadata() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-output-metadata",
              "status": "succeeded",
              "stdout": "short stdout",
              "stderr": "",
              "result": "short answer",
              "stdoutBytes": 120000,
              "stderrBytes": 0,
              "resultBytes": 250000,
              "stdoutTruncated": true,
              "stderrTruncated": false,
              "resultTruncated": true
            }
            """
        )

        XCTAssertEqual(job.stdoutBytes, 120_000)
        XCTAssertEqual(job.resultBytes, 250_000)
        XCTAssertTrue(job.stdoutTruncated)
        XCTAssertTrue(job.resultTruncated)
        XCTAssertTrue(job.hasTruncatedServerOutput)
    }

    func testCodexThreadDecodesServerShapeAndBuildsPreviewText() throws {
        let thread = try JSONDecoder().decode(
            CodexThread.self,
            from: Data(
                """
                {
                  "id": "019e46a3-0000-7000-8000-000000000001",
                  "sessionId": "019e46a3-0000-7000-8000-000000000001",
                  "workspaceId": "scratch",
                  "workspaceName": "Scratch",
                  "cwd": "/srv/codex-workspaces/scratch",
                  "timestamp": "2026-05-20T12:00:00Z",
                  "updatedAt": "2026-05-20T12:05:10Z",
                  "model": "azure-o-series-prod/gpt-5.5",
                  "jobCount": 2,
                  "activeJobCount": 1,
                  "lastJobId": "019e46a3-0000-7000-8000-000000000003",
                  "lastJobStatus": "running",
                  "lastPrompt": "continue this thread",
                  "lastResult": "thread answer",
                  "lastError": null,
                  "hasSessionFile": true,
                  "isSmokeTest": true
                }
                """.utf8
            )
        )

        XCTAssertEqual(thread.id, "019e46a3-0000-7000-8000-000000000001")
        XCTAssertEqual(thread.workspaceId, "scratch")
        XCTAssertEqual(thread.workspaceName, "Scratch")
        XCTAssertEqual(thread.model, "azure-o-series-prod/gpt-5.5")
        XCTAssertEqual(thread.jobCount, 2)
        XCTAssertEqual(thread.activeJobCount, 1)
        XCTAssertEqual(thread.lastJobId, "019e46a3-0000-7000-8000-000000000003")
        XCTAssertEqual(thread.lastJobStatus, .running)
        XCTAssertEqual(thread.displayTitle, "continue this thread")
        XCTAssertEqual(thread.workspaceLabel, "Scratch")
        XCTAssertEqual(thread.previewText, "continue this thread")
        XCTAssertTrue(thread.hasActiveJobs)
        XCTAssertTrue(thread.hasSessionFile)
        XCTAssertTrue(thread.isSmokeTest)
    }

    func testCodexWorkspaceDirectoryListingDecodesServerShape() throws {
        let listing = try JSONDecoder().decode(
            CodexWorkspaceDirectoryListing.self,
            from: Data(
                """
                {
                  "rootPath": "/Users/parikshit/Desktop",
                  "currentPath": "/Users/parikshit/Desktop/SigiQ",
                  "relativePath": "SigiQ",
                  "parentPath": "/Users/parikshit/Desktop",
                  "selectedWorkspace": {
                    "id": "sigiq",
                    "name": "SigiQ",
                    "path": "/Users/parikshit/Desktop/SigiQ"
                  },
                  "entries": [
                    {
                      "name": "ai-tutor",
                      "path": "/Users/parikshit/Desktop/SigiQ/ai-tutor",
                      "relativePath": "SigiQ/ai-tutor",
                      "workspaceId": "sigiq-ai-tutor",
                      "workspaceName": "AI Tutor",
                      "hasGit": true,
                      "isRegistered": true
                    },
                    {
                      "name": "notes",
                      "path": "/Users/parikshit/Desktop/SigiQ/notes",
                      "relativePath": "SigiQ/notes",
                      "hasGit": false,
                      "isRegistered": false
                    }
                  ]
                }
                """.utf8
            )
        )

        XCTAssertEqual(listing.rootPath, "/Users/parikshit/Desktop")
        XCTAssertEqual(listing.currentPath, "/Users/parikshit/Desktop/SigiQ")
        XCTAssertEqual(listing.relativePath, "SigiQ")
        XCTAssertEqual(listing.parentPath, "/Users/parikshit/Desktop")
        XCTAssertEqual(listing.selectedWorkspace?.id, "sigiq")
        XCTAssertEqual(listing.entries.count, 2)
        XCTAssertEqual(listing.entries[0].id, "/Users/parikshit/Desktop/SigiQ/ai-tutor")
        XCTAssertEqual(listing.entries[0].displayName, "ai-tutor")
        XCTAssertEqual(listing.entries[0].detailText, "AI Tutor")
        XCTAssertTrue(listing.entries[0].hasGit)
        XCTAssertTrue(listing.entries[0].isRegistered)
        XCTAssertEqual(listing.entries[1].detailText, "SigiQ/notes")
        XCTAssertFalse(listing.entries[1].hasGit)
        XCTAssertFalse(listing.entries[1].isRegistered)
    }

    func testFileListingKeepsWorkspaceIdentityForFolderHistory() throws {
        let listing = try JSONDecoder().decode(CodexWorkspaceDirectoryListing.self, from: Data("""
        {"rootPath":"/work","absolutePath":"/work/relay","path":"relay",
         "workspace":{"id":"relay","name":"Relay","path":"/work/relay"},
         "entries":[{"name":"src","kind":"dir","absolutePath":"/work/relay/src","path":"relay/src",
                     "modifiedAt":"2026-09-17T10:00:00Z"}]}
        """.utf8))
        XCTAssertEqual(listing.selectedWorkspace?.id, "relay")
        XCTAssertEqual(listing.currentPath, "/work/relay")
        XCTAssertEqual(listing.relativePath, "relay")
        XCTAssertEqual(listing.upNavigationPath, "/work")
        XCTAssertEqual(listing.entries.first?.path, "/work/relay/src")
        XCTAssertNotNil(listing.entries.first?.mtime)
    }

    func testCodexWorkspaceDirectoryListingCanNavigateUpFromEmptyParentPath() throws {
        let listing = try JSONDecoder().decode(
            CodexWorkspaceDirectoryListing.self,
            from: Data(
                """
                {
                  "rootPath": "/srv/codex-workspaces",
                  "currentPath": "/srv/codex-workspaces/poc-vault",
                  "relativePath": "poc-vault",
                  "parentPath": "",
                  "entries": []
                }
                """.utf8
            )
        )

        XCTAssertNil(listing.parentPath)
        XCTAssertEqual(listing.upNavigationPath, "/srv/codex-workspaces")
    }

    func testCodexThreadDefaultsMissingProviderToCodexAndDecodesClaude() throws {
        let legacyThread = try decodeCodexThread(
            """
            {
              "id": "thread-legacy",
              "sessionId": "thread-legacy"
            }
            """
        )
        let claudeThread = try decodeCodexThread(
            """
            {
              "id": "thread-claude",
              "sessionId": "thread-claude",
              "provider": "claude"
            }
            """
        )

        XCTAssertEqual(legacyThread.provider, .codex)
        XCTAssertEqual(claudeThread.provider, .claude)
    }

    func testCodexThreadBuildsReadableTitleFromPullRequestURL() throws {
        let thread = try JSONDecoder().decode(
            CodexThread.self,
            from: Data(
                """
                {
                  "id": "019e46a5-0000-7000-8000-000000000001",
                  "sessionId": "019e46a5-0000-7000-8000-000000000001",
                  "workspaceId": "poc-vault",
                  "workspaceName": "POC Vault",
                  "updatedAt": "2026-05-20T12:05:10Z",
                  "jobCount": 0,
                  "activeJobCount": 0,
                  "lastPrompt": "Can you review this PR: https://github.com/example/private-app/pull/967 The idea is to reduce latency",
                  "hasSessionFile": true,
                  "isSmokeTest": false
                }
                """.utf8
            )
        )

        XCTAssertEqual(thread.displayTitle, "private-app PR #967")
        XCTAssertEqual(thread.workspaceLabel, "POC Vault")
        XCTAssertEqual(thread.previewText, "Can you review this PR: https://github.com/example/private-app/pull/967 The idea is to reduce latency")
    }

    func testCodexThreadDetailDecodesThreadMessagesAndJobs() throws {
        let detail = try JSONDecoder().decode(
            CodexThreadDetail.self,
            from: Data(
                """
                {
                  "thread": {
                    "id": "019e46a5-0000-7000-8000-000000000001",
                    "sessionId": "019e46a5-0000-7000-8000-000000000001",
                    "workspaceId": "poc-vault",
                    "workspaceName": "POC Vault",
                    "updatedAt": "2026-05-20T12:05:10Z",
                    "jobCount": 2,
                    "activeJobCount": 0,
                    "lastPrompt": "latest prompt",
                    "lastResult": "latest answer",
                    "hasSessionFile": true
                  },
                  "messages": [
                    {
                      "role": "user",
                      "timestamp": "2026-05-20T12:00:00Z",
                      "text": "First thing I asked",
                      "attachments": [
                        {
                          "id": "abcdabcdabcdabcd",
                          "filename": "capture.png",
                          "contentType": "image/png",
                          "bytes": 42,
                          "kind": "image",
                          "rawURL": "/v1/codex/threads/019e46a5-0000-7000-8000-000000000001/attachments/abcdabcdabcdabcd/raw"
                        }
                      ]
                    },
                    {
                      "role": "assistant",
                      "timestamp": "2026-05-20T12:01:00Z",
                      "text": "First Codex answer"
                    },
                    {
                      "role": "user",
                      "timestamp": "2026-05-20T12:04:00Z",
                      "text": "Second follow up"
                    }
                  ],
                  "jobs": []
                }
                """.utf8
            )
        )

        XCTAssertEqual(detail.thread.sessionId, "019e46a5-0000-7000-8000-000000000001")
        XCTAssertEqual(detail.thread.workspaceId, "poc-vault")
        XCTAssertEqual(detail.messages.map(\.role), [.user, .assistant, .user])
        XCTAssertEqual(detail.messages.map(\.text), ["First thing I asked", "First Codex answer", "Second follow up"])
        XCTAssertEqual(detail.messages[0].attachments.count, 1)
        XCTAssertEqual(detail.messages[0].attachments.first?.filename, "capture.png")
        XCTAssertEqual(detail.messages[0].attachments.first?.kind, .image)
        XCTAssertEqual(detail.messages[0].attachments.first?.rawURL, "/v1/codex/threads/019e46a5-0000-7000-8000-000000000001/attachments/abcdabcdabcdabcd/raw")
        XCTAssertTrue(detail.jobs.isEmpty)

        // Missing messages/jobs decode leniently to empty arrays.
        let sparse = try JSONDecoder().decode(
            CodexThreadDetail.self,
            from: Data(
                """
                {
                  "thread": {
                    "id": "019e46a5-0000-7000-8000-000000000002",
                    "sessionId": "019e46a5-0000-7000-8000-000000000002"
                  }
                }
                """.utf8
            )
        )
        XCTAssertTrue(sparse.messages.isEmpty)
        XCTAssertTrue(sparse.jobs.isEmpty)
    }

    func testCodexThreadFeedUsesThreadsInsteadOfDuplicateJobs() throws {
        let thread = try JSONDecoder().decode(
            CodexThread.self,
            from: Data(
                """
                {
                  "id": "019e4970-7d46-7513-bc45-5a2d4c672cca",
                  "sessionId": "019e4970-7d46-7513-bc45-5a2d4c672cca",
                  "workspaceId": "poc-vault",
                  "workspaceName": "POC Vault",
                  "updatedAt": "2026-05-21T07:35:00Z",
                  "lastJobId": "job-thread",
                  "lastJobStatus": "succeeded",
                  "lastPrompt": "Give him a strong feedback on slack too",
                  "lastResult": "Sent the Slack DM.",
                  "jobCount": 1,
                  "hasSessionFile": true
                }
                """.utf8
            )
        )
        let job = try decodeCodexJob(
            """
            {
              "id": "job-thread",
              "status": "succeeded",
              "workspaceId": "poc-vault",
              "workspaceName": "POC Vault",
              "prompt": "Give him a strong feedback on slack too",
              "result": "Sent the Slack DM.",
              "sessionId": "019e4970-7d46-7513-bc45-5a2d4c672cca",
              "updatedAt": "2026-05-21T07:35:00Z"
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(threads: [thread], jobs: [job])

        XCTAssertEqual(feed.count, 1)
        XCTAssertEqual(feed.first?.sessionID, thread.sessionId)
        XCTAssertEqual(feed.first?.jobID, "job-thread")
        XCTAssertFalse(feed.first?.isPendingSession ?? true)
        XCTAssertEqual(feed.first?.preview, "Sent the Slack DM.")
    }

    func testCodexThreadFeedKeepsEveryStandaloneInvocationInHistory() throws {
        let activeJob = try decodeCodexJob(
            """
            {
              "id": "job-starting",
              "status": "running",
              "workspaceId": "scratch",
              "workspaceName": "Scratch",
              "prompt": "Check deployment health",
              "updatedAt": "2026-05-21T07:40:00Z"
            }
            """
        )
        let oldOrphanJob = try decodeCodexJob(
            """
            {
              "id": "job-old-orphan",
              "status": "failed",
              "workspaceId": "scratch",
              "workspaceName": "Scratch",
              "prompt": "Bad request",
              "error": "No session",
              "updatedAt": "2026-05-21T07:30:00Z"
            }
            """
        )
        let succeededOrphanJob = try decodeCodexJob(
            """
            {
              "id": "job-finished-without-session",
              "status": "succeeded",
              "workspaceId": "scratch",
              "workspaceName": "Scratch",
              "prompt": "Summarize the repository",
              "result": "Summary complete.",
              "updatedAt": "2026-05-21T07:35:00Z"
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(
            threads: [],
            jobs: [oldOrphanJob, succeededOrphanJob, activeJob]
        )

        XCTAssertEqual(feed.count, 3)
        XCTAssertEqual(feed.first?.jobID, "job-starting")
        XCTAssertTrue(feed.first?.isPendingSession == true)
        XCTAssertEqual(feed.first?.title, "Check deployment health")
        XCTAssertTrue(feed.first?.preview.contains("Starting on EC2") == true)
        XCTAssertEqual(feed[1].jobID, "job-finished-without-session")
        XCTAssertEqual(feed[1].preview, "Summary complete.")
        XCTAssertEqual(feed.last?.jobID, "job-old-orphan")
        XCTAssertEqual(feed.last?.preview, "No session")
    }

    func testCodexThreadFeedPinsRunningWorkAboveNewerIdleThreads() throws {
        let running = try decodeCodexThread(
            """
            {
              "id": "thread-running",
              "sessionId": "thread-running",
              "workspaceId": "scratch",
              "updatedAt": "2026-05-21T07:00:00Z",
              "lastJobStatus": "running",
              "activeJobCount": 1,
              "lastPrompt": "Still going",
              "provider": "claude"
            }
            """
        )
        let liveNative = try decodeCodexThread(
            """
            {
              "id": "thread-live",
              "sessionId": "thread-live",
              "workspaceId": "scratch",
              "updatedAt": "2026-05-21T06:00:00Z",
              "live": true,
              "lastPrompt": "Native session",
              "provider": "codex"
            }
            """
        )
        let newerIdle = try decodeCodexThread(
            """
            {
              "id": "thread-idle",
              "sessionId": "thread-idle",
              "workspaceId": "scratch",
              "updatedAt": "2026-05-21T09:00:00Z",
              "lastJobStatus": "succeeded",
              "lastPrompt": "Already done",
              "provider": "claude"
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(threads: [newerIdle, liveNative, running], jobs: [])

        XCTAssertEqual(feed.map(\.sessionID), ["thread-running", "thread-live", "thread-idle"])
        XCTAssertTrue(feed[0].isActive)
        XCTAssertTrue(feed[1].isActive)
        XCTAssertFalse(feed[2].isActive)
        XCTAssertEqual(feed[0].activityLabel, "Running")
        XCTAssertEqual(feed[1].activityLabel, "Running")
        XCTAssertNil(feed[2].activityLabel)
    }

    func testNativeLiveThreadStaysLabeledRunningWhenItsLastRelayJobFinished() throws {
        let resumed = try decodeCodexThread(
            """
            {
              "id": "thread-resumed",
              "sessionId": "thread-resumed",
              "workspaceId": "scratch",
              "updatedAt": "2026-05-21T08:00:00Z",
              "live": true,
              "lastJobStatus": "succeeded",
              "lastPrompt": "Continued on the machine",
              "provider": "claude"
            }
            """
        )
        let failed = try decodeCodexThread(
            """
            {
              "id": "thread-failed",
              "sessionId": "thread-failed",
              "workspaceId": "scratch",
              "updatedAt": "2026-05-21T07:00:00Z",
              "lastJobStatus": "failed",
              "lastPrompt": "Broke",
              "provider": "codex"
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(threads: [failed, resumed], jobs: [])

        XCTAssertEqual(feed.map(\.sessionID), ["thread-resumed", "thread-failed"])
        XCTAssertEqual(feed[0].activityLabel, "Running")
        XCTAssertEqual(feed[1].activityLabel, "Failed")
    }

    func testCodexThreadFeedPreviewStripsMarkdownFormatting() throws {
        let thread = try decodeCodexThread(
            """
            {
              "id": "thread-markdown-preview",
              "sessionId": "thread-markdown-preview",
              "workspaceName": "POC Vault",
              "updatedAt": "2026-05-21T07:35:00Z",
              "lastJobId": "job-markdown-preview",
              "lastJobStatus": "succeeded",
              "lastPrompt": "Explain this project.",
              "lastResult": "## POC Vault\\n\\nThis is a **private iOS POC vault** for hosting AI-generated frontend prototypes.\\n\\n- **Backend:** EC2 VM running nginx\\n- POCs: Static files in `pocs/<slug>/public/`",
              "jobCount": 1,
              "hasSessionFile": true
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(threads: [thread], jobs: [])
        let preview = try XCTUnwrap(feed.first?.preview)

        XCTAssertEqual(
            preview,
            "POC Vault This is a private iOS POC vault for hosting AI-generated frontend prototypes. Backend: EC2 VM running nginx POCs: Static files in pocs/<slug>/public/"
        )
        XCTAssertFalse(preview.contains("##"))
        XCTAssertFalse(preview.contains("**"))
        XCTAssertFalse(preview.contains("`"))
    }

    func testCodexThreadFeedCanBeScopedToSelectedWorkspace() throws {
        let pocThread = try decodeCodexThread(
            """
            {
              "id": "thread-poc",
              "sessionId": "thread-poc",
              "workspaceId": "poc-vault",
              "workspaceName": "POC Vault",
              "updatedAt": "2026-05-21T07:35:00Z",
              "lastJobId": "job-poc",
              "lastJobStatus": "succeeded",
              "lastPrompt": "Work on Relay",
              "lastResult": "Relay is updated."
            }
            """
        )
        let sigiqThread = try decodeCodexThread(
            """
            {
              "id": "thread-sigiq",
              "sessionId": "thread-sigiq",
              "workspaceId": "sigiq",
              "workspaceName": "SigiQ",
              "updatedAt": "2026-05-21T07:40:00Z",
              "lastJobId": "job-sigiq",
              "lastJobStatus": "running",
              "lastPrompt": "Work on SigiQ",
              "activeJobCount": 1
            }
            """
        )
        let sigiqJob = try decodeCodexJob(
            """
            {
              "id": "job-sigiq-pending",
              "status": "running",
              "workspaceId": "sigiq",
              "workspaceName": "SigiQ",
              "prompt": "Still running in SigiQ",
              "updatedAt": "2026-05-21T07:42:00Z"
            }
            """
        )

        let feed = CodexThreadFeedItem.makeFeed(
            threads: [pocThread, sigiqThread],
            jobs: [sigiqJob],
            workspaceID: "poc-vault"
        )

        XCTAssertEqual(feed.compactMap(\.workspaceID), ["poc-vault"])
        XCTAssertEqual(feed.compactMap(\.sessionID), ["thread-poc"])
    }

    func testCodexComposeStatusUsesSelectedOrActiveThreadUpdate() throws {
        let selectedThread = try decodeCodexThread(
            """
            {
              "id": "thread-selected",
              "sessionId": "thread-selected",
              "workspaceName": "POC Vault",
              "updatedAt": "2026-05-21T07:30:00Z",
              "lastJobId": "job-selected",
              "lastJobStatus": "succeeded",
              "lastPrompt": "Review the latest patch",
              "lastResult": "The review is complete.",
              "activeJobCount": 0
            }
            """
        )
        let activeThread = try decodeCodexThread(
            """
            {
              "id": "thread-active",
              "sessionId": "thread-active",
              "workspaceName": "POC Vault",
              "updatedAt": "2026-05-21T07:40:00Z",
              "lastJobId": "job-active",
              "lastJobStatus": "running",
              "lastPrompt": "Deploy the Relay build",
              "lastResult": "The machine is building the app.",
              "activeJobCount": 1
            }
            """
        )

        let activeStatus = CodexThreadFeedItem.composeStatusItem(
            selectedSessionID: nil,
            threads: [selectedThread, activeThread],
            jobs: []
        )
        let selectedStatus = CodexThreadFeedItem.composeStatusItem(
            selectedSessionID: "thread-selected",
            threads: [selectedThread, activeThread],
            jobs: []
        )

        XCTAssertEqual(activeStatus?.sessionID, "thread-active")
        XCTAssertEqual(activeStatus?.preview, "The machine is building the app.")
        XCTAssertEqual(selectedStatus?.sessionID, "thread-selected")
        XCTAssertEqual(selectedStatus?.preview, "The review is complete.")
    }

    func testCodexJobDecodesResumeSessionID() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-3",
              "workspaceId": "scratch",
              "status": "succeeded",
              "resumeSessionId": "2026-05-20T12-00-00-abc123"
            }
            """
        )

        XCTAssertEqual(job.resumeSessionId, "2026-05-20T12-00-00-abc123")
        XCTAssertEqual(job.threadSessionId, "2026-05-20T12-00-00-abc123")
    }

    func testCodexJobDecodesFreshSessionIDForFollowUp() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-4",
              "workspaceId": "scratch",
              "status": "succeeded",
              "sessionId": "2026-05-21T12-00-00-thread123",
              "logsIncluded": "preview"
            }
            """
        )

        XCTAssertEqual(job.sessionId, "2026-05-21T12-00-00-thread123")
        XCTAssertEqual(job.threadSessionId, "2026-05-21T12-00-00-thread123")
        XCTAssertEqual(job.logsIncluded, "preview")
    }

    func testCodexCreateJobRequestEncodesResumeSessionID() throws {
        let request = CodexCreateJobRequest(
            workspaceId: "scratch",
            prompt: "continue carefully",
            timeoutMs: 120_000,
            model: "gpt-5.5",
            reasoningEffort: "xhigh",
            resumeSessionId: "2026-05-20T12-00-00-abc123"
        )

        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]

        XCTAssertEqual(payload?["workspaceId"] as? String, "scratch")
        XCTAssertEqual(payload?["prompt"] as? String, "continue carefully")
        XCTAssertEqual(payload?["timeoutMs"] as? Int, 120_000)
        XCTAssertEqual(payload?["model"] as? String, "gpt-5.5")
        XCTAssertEqual(payload?["reasoningEffort"] as? String, "xhigh")
        XCTAssertEqual(payload?["resumeSessionId"] as? String, "2026-05-20T12-00-00-abc123")
    }

    func testCodexCreateJobRequestEncodesProvider() throws {
        let request = CodexCreateJobRequest(
            workspaceId: "scratch",
            prompt: "continue carefully",
            timeoutMs: 120_000,
            model: "sonnet",
            reasoningEffort: "high",
            provider: .claude,
            resumeSessionId: "thread-123"
        )

        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]

        XCTAssertEqual(payload?["provider"] as? String, "claude")
    }

    func testCodexCreateJobRequestKeepsProviderPermissionsAndSkillsIndependent() throws {
        let request = CodexCreateJobRequest(
            workspaceId: "scratch",
            prompt: "use my configured workflow",
            timeoutMs: 120_000,
            model: "sonnet",
            provider: .claude,
            permissionMode: "acceptEdits",
            skills: ["claude-debug", "superpowers:tdd"]
        )

        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]

        XCTAssertEqual(payload?["provider"] as? String, "claude")
        XCTAssertEqual(payload?["permissionMode"] as? String, "acceptEdits")
        XCTAssertEqual(payload?["skills"] as? [String], ["claude-debug", "superpowers:tdd"])
    }

    func testClaudeManualPermissionUsesLegacyCompatibleWireValue() {
        XCTAssertEqual(RelayClaudePermissionMode.manual.apiValue, "default")
        XCTAssertEqual(RelayClaudePermissionMode.plan.apiValue, "plan")
        XCTAssertEqual(RelayClaudePermissionMode.acceptEdits.apiValue, "acceptEdits")
        XCTAssertEqual(RelayClaudePermissionMode.dontAsk.apiValue, "dontAsk")
        XCTAssertEqual(RelayClaudePermissionMode.auto.apiValue, "auto")
        XCTAssertEqual(RelayClaudePermissionMode.bypassPermissions.apiValue, "bypassPermissions")
    }

    @MainActor
    func testNewTasksDefaultToBypassPermissionsOnPhoneAndWatch() throws {
        XCTAssertEqual(RelayClaudePermissionMode.default, .bypassPermissions)
        XCTAssertEqual(RelayCodexApprovalPolicy.default, .bypass)

        // Nothing picked yet: bypass for both, and Codex runs unsandboxed.
        let suiteName = "relay-bypass-default-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(RelayChatViewModel.savedClaudePermissionMode(defaults), .bypassPermissions)
        XCTAssertEqual(RelayChatViewModel.savedCodexApprovalPolicy(defaults), .bypass)
        XCTAssertEqual(
            RelayChatViewModel.savedCodexApprovalPolicy(defaults)
                .effectiveSandbox(RelayChatViewModel.savedCodexSandbox(defaults)),
            .fullAccess
        )

        // A pick is still remembered, under keys new to this default so that
        // a choice saved before it does not hold a phone off bypass.
        defaults.set("plan", forKey: "relay.claude.permissionMode.v2")
        defaults.set("on-request", forKey: "relay.codex.approvalPolicy.v2")
        XCTAssertEqual(RelayChatViewModel.savedClaudePermissionMode(defaults), .plan)
        XCTAssertEqual(RelayChatViewModel.savedCodexApprovalPolicy(defaults), .onRequest)
        defaults.set("manual", forKey: "relay.claude.permissionMode")
        defaults.removeObject(forKey: "relay.claude.permissionMode.v2")
        XCTAssertEqual(RelayChatViewModel.savedClaudePermissionMode(defaults), .bypassPermissions)

        // The Watch sends the same choices instead of its own fixed ones.
        let bridge = try AppSourceFixture.load("POCVault/Watch/RelayWatchBridge.swift")
        XCTAssertTrue(bridge.contains("permissionMode: model.provider == .claude ? claudeMode.apiValue : nil"))
        XCTAssertTrue(bridge.contains("approvalPolicy: model.provider == .codex ? codexApproval.apiValue : nil"))
        XCTAssertFalse(bridge.contains("\"manual\""))
        XCTAssertFalse(bridge.contains("\"workspace-write\""))
    }

    func testClaudeBypassReachesRunnersThatTakeItBeforeListingIt() {
        let before = ["manual", "acceptEdits", "plan", "dontAsk", "auto"]
        XCTAssertTrue(RelayChatViewModel.runnerAccepts(.bypassPermissions, listed: before))
        XCTAssertTrue(RelayChatViewModel.runnerAccepts(.bypassPermissions, listed: before + ["bypassPermissions"]))
        XCTAssertTrue(RelayChatViewModel.runnerAccepts(.plan, listed: before))
        // A runner with no Claude modes at all is still refused.
        XCTAssertFalse(RelayChatViewModel.runnerAccepts(.bypassPermissions, listed: []))
        XCTAssertFalse(RelayChatViewModel.runnerAccepts(.plan, listed: ["manual"]))
    }

    func testClaudeBypassIsOfferedLastAndStatesItsConsequence() throws {
        XCTAssertEqual(RelayClaudePermissionMode.allCases.last, .bypassPermissions)
        XCTAssertEqual(RelayClaudePermissionMode.bypassPermissions.label, "Bypass permissions")
        XCTAssertTrue(RelayClaudePermissionMode.bypassPermissions.isBypass)
        XCTAssertEqual(RelayClaudePermissionMode.allCases.filter(\.isBypass), [.bypassPermissions])

        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        let permissions = try sourceSnippet(
            in: sheets,
            from: "private var permissionsPage: some View",
            to: "private var fileAccessPage: some View"
        )
        XCTAssertTrue(permissions.contains("claudePermissionMode.isBypass"))
        XCTAssertTrue(permissions.contains("Claude Code will not stop to ask"))
    }

    func testCodexCreateJobRequestEncodesProviderSpecificApprovalPolicy() throws {
        let request = CodexCreateJobRequest(
            workspaceId: "scratch",
            prompt: "run the checks",
            timeoutMs: 120_000,
            model: "gpt-5.5",
            provider: .codex,
            approvalPolicy: "on-request"
        )

        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]

        XCTAssertEqual(payload?["provider"] as? String, "codex")
        XCTAssertEqual(payload?["approvalPolicy"] as? String, "on-request")
        XCTAssertNil(payload?["permissionMode"])
    }

    func testRelaySlashContextWorksAfterWhitespaceAndUsesTheCurrentCaret() throws {
        let text = "Keep this paragraph.\nThen /review the current diff."
        let caret = try XCTUnwrap(text.range(of: "/rev")?.upperBound)
        let location = text.utf16.distance(from: text.utf16.startIndex, to: caret.samePosition(in: text.utf16)!)

        let context = try XCTUnwrap(RelaySlashContext.find(
            in: text,
            selection: NSRange(location: location, length: 0)
        ))

        XCTAssertEqual(context.query, "rev")
        XCTAssertEqual((text as NSString).substring(with: context.range), "/review")
    }

    func testRelaySlashContextDoesNotTreatURLOrPathSlashAsACommand() throws {
        let text = "Open https://example.com/docs"
        let location = (text as NSString).length

        XCTAssertNil(RelaySlashContext.find(
            in: text,
            selection: NSRange(location: location, length: 0)
        ))
    }

    func testCodexCreateJobRequestEncodesAttachments() throws {
        let attachment = CodexJobAttachment(
            filename: "capture.png",
            contentType: "image/png",
            data: Data("phone-image".utf8)
        )
        let request = CodexCreateJobRequest(
            workspaceId: "poc-vault",
            prompt: "Look at the screenshot",
            timeoutMs: 180_000,
            model: "gpt-5.5",
            reasoningEffort: "low",
            attachments: [attachment],
            resumeSessionId: "2026-05-20T12-00-00-abc123"
        )

        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
        let attachments = payload?["attachments"] as? [[String: Any]]

        XCTAssertEqual(attachments?.count, 1)
        XCTAssertEqual(attachments?.first?["filename"] as? String, "capture.png")
        XCTAssertEqual(attachments?.first?["contentType"] as? String, "image/png")
        XCTAssertEqual(attachments?.first?["dataBase64"] as? String, Data("phone-image".utf8).base64EncodedString())
    }

    func testIsCancellationTreatsSwiftCancellationAsNonError() throws {
        XCTAssertTrue(isCancellation(CancellationError()))
    }

    func testIsCancellationTreatsURLSessionCancellationAsNonError() throws {
        XCTAssertTrue(isCancellation(URLError(.cancelled)))
        XCTAssertFalse(isCancellation(URLError(.notConnectedToInternet)))
    }

    func testCodexCompletionSignalDetectsObservedJobCompletion() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-42",
              "workspaceName": "POC Vault",
              "status": "succeeded",
              "prompt": "Deploy the gallery POC",
              "result": "Done.",
              "sessionId": "thread-42"
            }
            """
        )

        let signals = CodexCompletionSignal.completedJobs(
            previouslyActiveJobIDs: ["job-42"],
            jobs: [job],
            notifiedKeys: []
        )

        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals.first?.key, "job:job-42")
        XCTAssertEqual(signals.first?.title, "Codex finished")
        XCTAssertEqual(signals.first?.body, "Your Codex thread is ready: Deploy the gallery POC")
        XCTAssertEqual(signals.first?.jobID, "job-42")
        XCTAssertEqual(signals.first?.sessionID, "thread-42")
    }

    func testCodexCompletionSignalWaitsForSucceededJobOutput() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-45",
              "workspaceName": "POC Vault",
              "status": "succeeded",
              "prompt": "Run a report",
              "sessionId": "thread-45"
            }
            """
        )

        let signals = CodexCompletionSignal.completedJobs(
            previouslyActiveJobIDs: ["job-45"],
            jobs: [job],
            notifiedKeys: []
        )

        XCTAssertTrue(signals.isEmpty)
    }

    func testCodexCompletionSignalIgnoresCompletedJobsThatWereNotObservedActive() throws {
        let job = try decodeCodexJob(
            """
            {
              "id": "job-43",
              "workspaceName": "POC Vault",
              "status": "succeeded",
              "prompt": "Old finished run"
            }
            """
        )

        let signals = CodexCompletionSignal.completedJobs(
            previouslyActiveJobIDs: [],
            jobs: [job],
            notifiedKeys: []
        )

        XCTAssertTrue(signals.isEmpty)
    }

    func testCodexCompletionSignalFallsBackToThreadCompletion() throws {
        let thread = try decodeCodexThread(
            """
            {
              "id": "thread-44",
              "sessionId": "thread-44",
              "workspaceName": "POC Vault",
              "activeJobCount": 0,
              "lastJobId": "job-44",
              "lastJobStatus": "failed",
              "lastPrompt": "Run the smoke check"
            }
            """
        )

        let signals = CodexCompletionSignal.completedThreads(
            previouslyActiveThreadIDs: ["thread-44"],
            threads: [thread],
            notifiedKeys: []
        )

        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals.first?.key, "job:job-44")
        XCTAssertEqual(signals.first?.title, "Codex needs attention")
        XCTAssertEqual(signals.first?.body, "Codex hit an error: Run the smoke check")
        XCTAssertEqual(signals.first?.jobID, "job-44")
        XCTAssertEqual(signals.first?.sessionID, "thread-44")
    }

    func testCodexAgentMonitorPolicyContinuesPollingObservedActiveWork() throws {
        XCTAssertTrue(CodexAgentMonitorPolicy.shouldRefresh(hasActiveJobs: true, observedActiveJobCount: 0, observedActiveThreadCount: 0))
        XCTAssertTrue(CodexAgentMonitorPolicy.shouldRefresh(hasActiveJobs: false, observedActiveJobCount: 1, observedActiveThreadCount: 0))
        XCTAssertTrue(CodexAgentMonitorPolicy.shouldRefresh(hasActiveJobs: false, observedActiveJobCount: 0, observedActiveThreadCount: 1))
        XCTAssertFalse(CodexAgentMonitorPolicy.shouldRefresh(hasActiveJobs: false, observedActiveJobCount: 0, observedActiveThreadCount: 0))
    }

    func testCodexAgentMonitorPolicySkipsAppMonitorDuringUnitTests() throws {
        XCTAssertFalse(CodexAgentMonitorPolicy.shouldStartAppMonitor(isRunningTests: true))
        XCTAssertTrue(CodexAgentMonitorPolicy.shouldStartAppMonitor(isRunningTests: false))
    }

    func testCodexPromptAudioRecordingConfigurationUsesPlainRecordSession() {
        let configuration = CodexPromptAudioRecordingConfiguration.devicePromptDefaults

        XCTAssertEqual(configuration.category, .record)
        XCTAssertEqual(configuration.mode, .default)
        XCTAssertTrue(configuration.options.isEmpty)
        XCTAssertEqual(configuration.settings[AVFormatIDKey] as? AudioFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(configuration.settings[AVSampleRateKey] as? Double, 16_000)
        XCTAssertEqual(configuration.settings[AVNumberOfChannelsKey] as? Int, 1)
        XCTAssertEqual(configuration.settings[AVLinearPCMBitDepthKey] as? Int, 16)
        XCTAssertEqual(configuration.settings[AVLinearPCMIsBigEndianKey] as? Bool, false)
        XCTAssertEqual(configuration.settings[AVLinearPCMIsFloatKey] as? Bool, false)
        XCTAssertEqual(configuration.settings[AVLinearPCMIsNonInterleaved] as? Bool, false)
    }

    func testClientIdentityStoreResolvesSetupLaunchPassphrase() throws {
        let passphrase = ClientIdentityStore.resolvedImportPassphrase(
            explicitPassphrase: "",
            environment: ["POC_VAULT_P12_PASSPHRASE": " device-secret \n"]
        )

        XCTAssertEqual(passphrase, "device-secret")
    }

    func testClientIdentityStoreRecognizesOnlyTheIPhoneClientCertificateName() throws {
        XCTAssertTrue(ClientIdentityStore.isPreferredClientCertificateName("iphone"))
        XCTAssertTrue(ClientIdentityStore.isPreferredClientCertificateName(" IPHONE "))
        XCTAssertFalse(ClientIdentityStore.isPreferredClientCertificateName("parikshit-mac"))
        XCTAssertFalse(ClientIdentityStore.isPreferredClientCertificateName("client"))
    }

    func testCodexMarkdownParserBuildsBlockProseForHeadingsAndLists() throws {
        let blocks = CodexMarkdownParser.proseBlocks(
            from: """
            ## POC Vault

            This is a **private iOS POC vault**.

            ### Architecture

            - **Backend:** EC2 VM running nginx
            - POCs: Static files in `pocs/<slug>/public/`
            1. Render manifest
            2. Sign manifest
            """
        )

        XCTAssertEqual(blocks.map(\.kind), [
            .heading(level: 2),
            .paragraph,
            .heading(level: 3),
            .bullet,
            .bullet,
            .numbered(index: 1),
            .numbered(index: 2)
        ])
        XCTAssertEqual(blocks.map(\.text), [
            "POC Vault",
            "This is a **private iOS POC vault**.",
            "Architecture",
            "**Backend:** EC2 VM running nginx",
            "POCs: Static files in `pocs/<slug>/public/`",
            "Render manifest",
            "Sign manifest"
        ])
    }

    func testCodexMarkdownParserBuildsTableBlocksForPhoneFriendlyRendering() throws {
        let blocks = CodexMarkdownParser.proseBlocks(
            from: """
            ## Folder Structure

            | Path | What it is |
            |------|------------|
            | `pocs/` | The actual prototypes (7 POCs currently) |
            | `ops/` | Deployment tooling — deploy script, manifest renderer/signer, server provisioning, cert management, nginx config |

            ## Current POCs
            """
        )

        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0].kind, .heading(level: 2))
        if case .table(let header, let rows) = blocks[1].kind {
            XCTAssertEqual(header, ["Path", "What it is"])
            XCTAssertEqual(rows, [
                ["`pocs/`", "The actual prototypes (7 POCs currently)"],
                ["`ops/`", "Deployment tooling — deploy script, manifest renderer/signer, server provisioning, cert management, nginx config"]
            ])
        } else {
            XCTFail("Expected markdown table to parse as a table block")
        }
        XCTAssertEqual(blocks[2].kind, .heading(level: 2))

        let preview = CodexMarkdownParser.plainText(
            from: """
            | Path | What it is |
            |------|------------|
            | `pocs/` | The actual prototypes |
            """
        )
        XCTAssertEqual(preview, "Path What it is pocs/ The actual prototypes")
        XCTAssertFalse(preview.contains("|------|"))
    }

    func testCodexMarkdownParserKeepsLiteralPipesInsideTableCells() throws {
        let blocks = CodexMarkdownParser.proseBlocks(
            from: """
            | Check | Command |
            | --- | --- |
            | Working tree | `git status --short | head` |
            | Escaped value | alpha \\| beta |
            """
        )

        XCTAssertEqual(blocks.count, 1)
        guard case .table(let header, let rows) = blocks[0].kind else {
            return XCTFail("Expected literal pipes to stay inside one table cell")
        }
        XCTAssertEqual(header, ["Check", "Command"])
        XCTAssertEqual(rows, [
            ["Working tree", "`git status --short | head`"],
            ["Escaped value", "alpha \\| beta"]
        ])
    }

    func testCodexMarkdownParserAcceptsCompactOneColumnTables() throws {
        let blocks = CodexMarkdownParser.proseBlocks(
            from: """
            | Status |
            | --- |
            | Clean and synchronized with remote |
            | Passes |
            """
        )

        XCTAssertEqual(blocks.count, 1)
        guard case .table(let header, let rows) = blocks[0].kind else {
            return XCTFail("Expected a one-column table block")
        }
        XCTAssertEqual(header, ["Status"])
        XCTAssertEqual(rows, [
            ["Clean and synchronized with remote"],
            ["Passes"]
        ])
    }

    func testRelayChatUsesStructuredMarkdownRendering() throws {
        // The markdown views were promoted out of RelayChatView (revamp I3) into
        // Rendering/RelayMarkdownViews.swift so chat and the file viewer share them.
        let markdownSource = try AppSourceFixture.load("POCVault/Rendering/RelayMarkdownViews.swift")
        XCTAssertTrue(markdownSource.contains("struct RelayMarkdownText"))
        XCTAssertTrue(markdownSource.contains("struct RelayMarkdownProse"))
        XCTAssertTrue(markdownSource.contains("struct RelayMarkdownTable"))
        XCTAssertTrue(markdownSource.contains("struct RelayCodeBlock"))
        XCTAssertTrue(markdownSource.contains("CodexMarkdownParser.segments"))
        XCTAssertTrue(markdownSource.contains("nonEmptyCells(in: row)"))
        XCTAssertTrue(markdownSource.contains("headerLabel(at:"))
        XCTAssertFalse(markdownSource.contains(".frame(maxWidth: 104"))
        XCTAssertFalse(markdownSource.contains("private struct RelayMarkdownText"))
        XCTAssertFalse(markdownSource.contains("RelayTextPart.parse(text)"))

        // Chat still renders through the shared entry point instead of a private copy.
        let chatSource = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        XCTAssertTrue(chatSource.contains("RelayMarkdownText(text:"))
        XCTAssertFalse(chatSource.contains("struct RelayMarkdownText"))

        // The file viewer's rendered-markdown mode consumes the same shared views.
        let viewerSource = try AppSourceFixture.load("POCVault/Browser/FileViewerView.swift")
        XCTAssertTrue(viewerSource.contains("RelayMarkdownText(text:"))
    }

    func testRelayJobResultsUseTypedAuthenticatedArtifactRendering() throws {
        let chatSource = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let clientSource = try AppSourceFixture.load("POCVault/Networking/CodexClient.swift")
        let rootSource = try AppSourceFixture.load("POCVault/POCVaultApp.swift")

        XCTAssertTrue(chatSource.contains("private struct RelayJobArtifacts"))
        XCTAssertTrue(chatSource.contains("struct RelayArtifactViewer"))
        XCTAssertTrue(chatSource.contains("artifact.relayViewerKind == .image"))
        XCTAssertTrue(chatSource.contains("AuthenticatedWebView("))
        XCTAssertTrue(chatSource.contains("RelayAppPreviewNotice"))
        XCTAssertTrue(chatSource.contains("relay-show-app"))
        XCTAssertTrue(chatSource.contains("struct RelayRemotePreviewViewer"))
        XCTAssertTrue(chatSource.contains("requestsAutomaticPreview"))
        XCTAssertTrue(chatSource.contains("openRequestedPreviewIfNeeded"))
        XCTAssertTrue(chatSource.contains("title: \"Open running app\""))
        XCTAssertTrue(chatSource.contains("RelayQuickLookPreview"))
        XCTAssertTrue(chatSource.contains("artifactPresentationKind"))
        XCTAssertTrue(chatSource.contains(".fullScreenCover(item: $artifactRequest)"))
        XCTAssertTrue(chatSource.contains(".fullScreenCover(item: $remotePreviewRequest)"))
        // Outputs that arrive when a job finishes add height to a turn already on
        // screen. The transcript follows height from the scroll view itself, so a
        // reader at the end stays above the composer and nobody else is moved.
        XCTAssertTrue(chatSource.contains("RelayScrollViewFinder(scroller: scroller)"))
        XCTAssertFalse(chatSource.contains("completedResultContentVersion"))
        XCTAssertTrue(chatSource.contains(".frame(height: 140)"))
        XCTAssertTrue(clientSource.contains("func fetchArtifact("))
        XCTAssertTrue(clientSource.contains("func createPreview("))
        XCTAssertTrue(clientSource.contains("isTrustedArtifactURL"))
        XCTAssertTrue(rootSource.contains("client: codexClient"))
        XCTAssertTrue(rootSource.contains("identityStore: identityStore"))

        let webViewSource = try AppSourceFixture.load("POCVault/Web/AuthenticatedWebView.swift")
        XCTAssertTrue(webViewSource.contains("authenticatedRequest(for: url)"))
        XCTAssertTrue(webViewSource.contains("deviceToken(for: host)"))
        XCTAssertTrue(webViewSource.contains("forHTTPHeaderField: \"Authorization\""))
    }

    func testRelayComposerDoesNotReserveExtraKeyboardGap() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let composerSource = try sourceSnippet(
            in: source,
            from: "private struct RelayComposer",
            to: "struct RelayChatBubble"
        )

        XCTAssertFalse(composerSource.contains("ToolbarItemGroup(placement: .keyboard)"))
        XCTAssertFalse(composerSource.contains("keyboard.chevron.compact.down"))
        XCTAssertTrue(composerSource.contains("isFocused = false"))
        XCTAssertFalse(composerSource.contains("keyboardAccessoryClearance"))
        XCTAssertFalse(composerSource.contains(".padding(.bottom, isFocused ?"))

        // Reaching for the mic leaves keyboard focus alone; sending still drops it.
        let startDictation = try sourceSnippet(
            in: composerSource,
            from: "private func startDictation()",
            to: "private func stopDictation()"
        )
        XCTAssertFalse(startDictation.contains("isFocused"))
        let sendDictated = try sourceSnippet(
            in: composerSource,
            from: "private func sendDictated()",
            to: "private func applyDictation"
        )
        XCTAssertTrue(sendDictated.contains("isFocused = false\n            onSend()"))
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        XCTAssertFalse(sheets.contains("ToolbarItemGroup(placement: .keyboard)"))

        XCTAssertTrue(source.contains("TapGesture().onEnded"))
        XCTAssertTrue(source.contains("dismissKeyboard()"))
        XCTAssertTrue(source.contains("#selector(UIResponder.resignFirstResponder)"))
    }

    func testRelayComposerKeepsPrimaryControlsVisibleWithoutScrolling() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let controlBarSource = try sourceSnippet(
            in: source,
            from: "private var controlBar: some View",
            to: "var body: some View"
        )

        // Row 2 is one fixed-height HStack: "+", model pill, mic, trailing action disc.
        // It never scrolls and never wraps, idle or dictating.
        XCTAssertFalse(controlBarSource.contains("ScrollView"))
        XCTAssertFalse(controlBarSource.contains("VStack"))
        XCTAssertFalse(controlBarSource.contains(".refreshable"))
        XCTAssertTrue(controlBarSource.contains(".frame(height: Layout.controlHeight)"))
        XCTAssertTrue(controlBarSource.contains("addButton"))
        XCTAssertTrue(controlBarSource.contains("modelPill"))
        XCTAssertTrue(controlBarSource.contains("micButton"))
        XCTAssertTrue(controlBarSource.contains("trailingActionDisc"))
        XCTAssertTrue(controlBarSource.contains("addSheetStart = .skills"))
        XCTAssertTrue(controlBarSource.contains("showingModelPicker = true"))
        // One voice control: the mic, shown wherever on-device speech is. The
        // empty-draft waveform disc that also started dictation is gone.
        XCTAssertTrue(controlBarSource.contains("RelaySpeechTranscriber.isAvailable"))
        XCTAssertFalse(controlBarSource.contains("AppConfiguration.supportsDictation"))
        XCTAssertFalse(controlBarSource.contains("showsWaveform"))
        XCTAssertFalse(controlBarSource.contains("\"Voice prompt\""))
        XCTAssertTrue(controlBarSource.contains("Dictate prompt"))
        XCTAssertTrue(controlBarSource.contains("relay-add"))
        XCTAssertTrue(controlBarSource.contains("relay-model-chip"))
        XCTAssertTrue(controlBarSource.contains("relay-dictate"))
        XCTAssertTrue(controlBarSource.contains("relay-send"))
        XCTAssertTrue(controlBarSource.contains("relay-stop"))
        // Disabled send uses surface3, active send uses theme.accent.
        XCTAssertTrue(controlBarSource.contains("sendLive ? theme.accent : theme.surface3"))
        // One "+" replaced the run-settings and attach buttons.
        XCTAssertFalse(source.contains("relay-run-settings"))
        XCTAssertFalse(source.contains("relay-attach\""))
        XCTAssertFalse(source.contains("confirmationDialog(\"Attach\""))

        // Dictation swaps what is in the row, not the row.
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        let dictationRow = try sourceSnippet(
            in: sheets + "\n// END",
            from: "struct RelayDictationControls: View",
            to: "// END"
        )
        XCTAssertFalse(dictationRow.contains("ScrollView"))
        XCTAssertFalse(dictationRow.contains("VStack"))
        XCTAssertTrue(dictationRow.contains(".frame(height: 44)"))
        XCTAssertTrue(dictationRow.contains("relay-dictate"))
        XCTAssertTrue(dictationRow.contains("Cancel dictation"))
        XCTAssertTrue(dictationRow.contains("RelayCapsLabel(text: \"Transcribing\", color: AppTheme.accent)"))
        XCTAssertTrue(source.contains("relay-dictation-error"))

        // Nothing the composer or its sheets own scrolls sideways: agent pills fall
        // back to a grid, attachment and skill chips wrap.
        let composerSource = try sourceSnippet(
            in: source,
            from: "private struct RelayComposer: View",
            to: "struct RelayChatBubble"
        )
        XCTAssertFalse(composerSource.contains("ScrollView(.horizontal"))
        XCTAssertFalse(sheets.contains("ScrollView(.horizontal"))
        XCTAssertFalse(sheets.contains("ScrollViewReader"))
        XCTAssertTrue(sheets.contains("ViewThatFits(in: .horizontal) {\n            agentPillRow\n            agentGrid"))
        let draftStrip = try sourceSnippet(
            in: source,
            from: "private struct RelayDraftAttachmentStrip",
            to: "private struct RelayDraftAttachmentChip"
        )
        XCTAssertFalse(draftStrip.contains("ScrollView"))
        XCTAssertTrue(draftStrip.contains("RelayFlowLayout"))
        XCTAssertTrue(composerSource.contains("RelayFlowLayout(spacing: 6, lineSpacing: 0)"))
        XCTAssertFalse(source.contains("usesAccessibilityLayout"))
    }

    func testRelayComposerUsesSharedDockGeometry() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let composerSource = try sourceSnippet(
            in: source,
            from: "private struct RelayComposer",
            to: "struct RelayChatBubble"
        )

        XCTAssertTrue(composerSource.contains("static let horizontalInset: CGFloat = 14"))
        // Every rail control has a full-height target; bare glyphs sit directly on
        // the card with only the 36pt send disc carrying a circular fill.
        XCTAssertTrue(composerSource.contains("static let controlHeight: CGFloat = 44"))
        XCTAssertTrue(composerSource.contains("static let actionSize: CGFloat = 44"))
        XCTAssertTrue(composerSource.contains("static let chipHeight: CGFloat = 36"))
        XCTAssertTrue(composerSource.contains("static let discSize: CGFloat = 36"))
        XCTAssertTrue(composerSource.contains("VStack(spacing: Layout.rowSpacing)"))
        // One floating raised card; the conversation fades out above it instead of
        // meeting a hairline, and the ground beside and below it stays solid.
        XCTAssertTrue(composerSource.contains("static let cardRadius: CGFloat = 24"))
        XCTAssertTrue(composerSource.contains("RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous)"))
        XCTAssertTrue(composerSource.contains(".background(theme.surface1)"))
        XCTAssertTrue(composerSource.contains(".strokeBorder(isFocused ? theme.borderAccent : theme.border, lineWidth: 1)"))
        XCTAssertTrue(composerSource.contains(".background(theme.surface0)"))
        XCTAssertTrue(composerSource.contains("colors: [theme.surface0.opacity(0), theme.surface0]"))
        XCTAssertFalse(composerSource.contains("Rectangle().fill(AppTheme.hairline).frame(height: 1)"))
        XCTAssertFalse(composerSource.contains(".frame(height: 2)"))
        XCTAssertTrue(composerSource.contains("Message, @files, /commands"))
    }

    func testRelayComposerIsPinnedOutsideTheConversationScrollView() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let chatSource = try sourceSnippet(
            in: source,
            from: "struct RelayChatView: View",
            to: "private struct RelayComposerCommand"
        )

        XCTAssertTrue(chatSource.contains(".safeAreaInset(edge: .bottom, spacing: 0)"))
        XCTAssertTrue(chatSource.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertTrue(chatSource.contains(".layoutPriority(1)"))
    }

    func testRelayComposerDoesNotOfferCrossProviderSwitchingInsideAThread() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")

        XCTAssertTrue(source.contains("sections.restricted(to: threadProvider)"))
        XCTAssertTrue(source.contains("threadProvider == nil || choice.executionProvider == threadProvider"))
        XCTAssertFalse(source.contains("pendingProviderChoice"))
        XCTAssertFalse(source.contains("providerSwitchTitle"))

        // The Model sheet gets the restricted catalog and picks through the guard.
        let sheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        XCTAssertTrue(source.contains("visibleSections: visibleSections"))
        XCTAssertTrue(source.contains("onPickChoice: requestChoice"))
        // Inside a thread there are no agent pills, only the harness named above its models.
        XCTAssertTrue(sheets.contains("if threadProvider == nil {\n                agentPills"))
        XCTAssertTrue(sheets.contains("groupLabel(harness.title)"))
        XCTAssertFalse(sheets.contains("stays with its original provider"))
        XCTAssertFalse(source.contains("stays with its original provider"))
    }

    /// Revamp I4: the composer is harness-first. The mode toggle, workspace chip, and
    /// the in-chat workspace browser are gone (the file browser owns folder navigation);
    /// the picker groups Agents per harness with a flat Chat models section; the send
    /// icon is always `arrow.up`; the keyboard-dismissal invariants survive.
    func testRelayChatComposerIsHarnessFirstWithoutModeToggle() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let viewModelSource = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")

        // Dead controls from the mode-toggle era.
        XCTAssertFalse(source.contains("RelayWorkspaceSheet"))
        XCTAssertFalse(source.contains("RelayFolderRow"))
        XCTAssertFalse(source.contains("showingOptions"))
        XCTAssertFalse(source.contains("relay-workspace-chip"))
        XCTAssertFalse(source.contains("Picker(\"Mode\""))
        XCTAssertFalse(source.contains("showsModeToggle"))
        XCTAssertFalse(source.contains("RELAY_UITEST_WS_PATH"))
        XCTAssertFalse(source.contains("play.fill"))
        XCTAssertFalse(source.contains("threadsByWorkspace"))

        // The composer chip opens the same Model sheet used on new-session appear,
        // grouped by harness. Nested Menus hid sibling providers after the first pick.
        XCTAssertFalse(source.contains("Menu(harness.title)"))
        XCTAssertFalse(source.contains("Section(\"Agents\")"))
        XCTAssertTrue(source.contains("showingModelPicker = true"))
        let composerSheets = try AppSourceFixture.load("POCVault/Views/RelayComposerSheets.swift")
        XCTAssertTrue(source.contains("RelayPaseoModelOptionsSheet("))
        XCTAssertTrue(composerSheets.contains("ForEach(visibleSections.agents)"))
        XCTAssertTrue(composerSheets.contains("RelayModelSheetTab.tabs(for: visibleSections)"))
        XCTAssertTrue(composerSheets.contains("case .agent: return choice.shortModelLabel"))
        XCTAssertTrue(composerSheets.contains("case .chat: return choice.chipLabel"))
        // A fitted sheet with its own header: no large navigation title, no Done.
        XCTAssertFalse(composerSheets.contains("NavigationStack"))
        XCTAssertFalse(composerSheets.contains("Button(\"Done\")"))
        XCTAssertTrue(composerSheets.contains(".preferredColorScheme(theme.colorScheme)"))
        XCTAssertFalse(composerSheets.contains("Changes apply to your next message"))
        XCTAssertTrue(viewModelSource.contains("isProviderDefault"))
        XCTAssertFalse(source.contains("Runs this \\(harness.title) session"))
        XCTAssertFalse(source.contains("title: \"\\(harness.title) · \\(choice.shortModelLabel)\""))

        let threads = try sourceSnippet(
            in: source,
            from: "private struct RelayThreadDrawer",
            to: "private struct RelayStatusBanner"
        )
        XCTAssertFalse(threads.contains("List {"))
        XCTAssertFalse(threads.contains(".listStyle(.plain)"))
        XCTAssertTrue(threads.contains("No chats in this folder yet."))
        XCTAssertTrue(threads.contains("contextMenu"))
        XCTAssertTrue(composerSheets.contains("choiceGroup(visibleSections.chatModels, tab: .chat)"))
        XCTAssertTrue(source.contains("relay-model-chip"))
        XCTAssertTrue(composerSheets.contains("relay-effort-chip"))
        XCTAssertTrue(composerSheets.contains("relay-permission-chip"))
        XCTAssertTrue(composerSheets.contains("relay-skill-chip"))
        XCTAssertTrue(source.contains("Image(systemName: \"arrow.up\")"))
        XCTAssertTrue(source.contains(".onChange(of: modelPickerRequest)"))

        // Provider readiness remains provider-scoped, visible, and blocks send before
        // the draft is cleared. Authentication itself stays on the linked computer.
        XCTAssertTrue(source.contains("relay-provider-readiness"))
        XCTAssertTrue(source.contains("harnessStatus?.isConfirmedUnavailable != true"))
        XCTAssertTrue(viewModelSource.contains("await refreshHarnesses()"))
        XCTAssertTrue(viewModelSource.contains("status.isConfirmedUnavailable"))
        XCTAssertTrue(viewModelSource.contains("let text = prompt.trimmingCharacters"))

        // Live SSE-fed job tail with the poll-driven fallback text.
        XCTAssertTrue(source.contains("liveTail"))
        XCTAssertTrue(source.contains("viewModel.liveJobTails[job.id]"))

        // Keyboard invariants (AGENTS.md hard requirement).
        XCTAssertTrue(source.contains(".scrollDismissesKeyboard(.interactively)"))
        XCTAssertTrue(source.contains("TapGesture().onEnded"))
        XCTAssertTrue(source.contains("dismissKeyboard()"))
        XCTAssertFalse(source.contains("ToolbarItemGroup(placement: .keyboard)"))
    }

    func testRelayFolderHistoryIncludesStandaloneInvocationsAndFullLogSheetHasStableIdentity() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let viewModelSource = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")

        XCTAssertTrue(source.contains("ForEach(Array(viewModel.historyItems.enumerated()), id: \\.element.id)"))
        // The sheet moved off `List`/`Section`, so the folder grouping now uses
        // `RelaySettingsSection`. What the contract is about is that the grouping
        // exists, is labeled, and reads as a heading — not which container draws it.
        XCTAssertTrue(source.contains("RelaySettingsSection(\"This folder\", flush: true)"))
        XCTAssertTrue(source.contains(".accessibilityAddTraits(.isHeader)"))
        XCTAssertFalse(source.contains("All conversations & invocations"))
        XCTAssertTrue(source.contains("RelayConversationRow(item: item)"))
        let rowSource = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(rowSource.contains("item.workspaceLabel"))
        XCTAssertTrue(rowSource.contains("RelayProviderMark(provider: item.provider"))
        XCTAssertTrue(rowSource.contains("activityStamp"))
        XCTAssertTrue(source.contains("try? await Task.sleep(for: .seconds(4))"))
        XCTAssertTrue(source.contains("await viewModel.openHistoryItem(item)"))
        XCTAssertTrue(source.contains("Image(systemName: \"line.3.horizontal\")"))
        // The explanatory subtitle was dropped by the Editorial Ember copy rule; the
        // row is still reachable and labeled for VoiceOver.
        XCTAssertFalse(source.contains("Past conversations & invocations"))
        XCTAssertTrue(source.contains(".accessibilityIdentifier(\"relay-threads\")"))
        XCTAssertTrue(source.contains("Open threads sidebar"))
        XCTAssertTrue(source.contains("RelaySheetHeader(\n                \"Threads\","))
        XCTAssertFalse(source.contains("clock.arrow.circlepath"))
        XCTAssertTrue(source.contains("@State private var fullLogRequest: RelayFullLogRequest?"))
        XCTAssertTrue(source.contains(".sheet(item: $fullLogRequest)"))
        XCTAssertTrue(source.contains("var id: String { jobID }"))
        XCTAssertTrue(source.contains("RelayFullLogSheet(jobID: request.jobID, viewModel: viewModel)"))
        XCTAssertFalse(source.contains("fullLogText.map(RelayFullLogText.init"))
        XCTAssertFalse(source.contains("let job: CodexJob\n    let load: () async -> String"))

        XCTAssertTrue(viewModelSource.contains("workspaceID: workspaceID, limit: 200"))
        XCTAssertTrue(viewModelSource.contains("belongsToHistoryScope($0.workspaceId)"))
        XCTAssertTrue(viewModelSource.contains("workspaceID: workspaceID,"))
        XCTAssertFalse(viewModelSource.contains("client.fetchThreads(provider: nil, workspaceID: nil, limit: 200)"))
    }

    func testTaskJobsRequestAFourHourTimeout() {
        XCTAssertEqual(RelayChatViewModel.taskTimeoutMs, 4 * 60 * 60 * 1000)
    }

    func testTaskFollowUpResumesTheOnScreenSessionAfterCancel() throws {
        let cancelled = try decodeCodexJob(
            """
            {
              "id": "job-cancelled",
              "workspaceId": "scratch",
              "provider": "codex",
              "status": "cancelled",
              "prompt": "finish the booking and send the QR screenshot",
              "sessionId": "019e46a5-0000-7000-8000-000000000001"
            }
            """
        )
        let resumeID = RelayChatViewModel.resumeSessionID(
            currentThreadID: nil,
            currentThreadProvider: .codex,
            currentThreadWorkspaceID: "scratch",
            provider: .codex,
            workspaceID: "scratch",
            conversationJobs: [cancelled]
        )
        XCTAssertEqual(resumeID, "019e46a5-0000-7000-8000-000000000001")
        XCTAssertEqual(
            RelayChatViewModel.resumeSessionID(
                currentThreadID: "019e46a5-0000-7000-8000-000000000099",
                currentThreadProvider: .codex,
                currentThreadWorkspaceID: "scratch",
                provider: .codex,
                workspaceID: "scratch",
                conversationJobs: [cancelled]
            ),
            "019e46a5-0000-7000-8000-000000000099"
        )
        XCTAssertEqual(
            RelayChatViewModel.adoptedThreadID(currentThreadID: "keep-this", job: cancelled),
            "keep-this"
        )
        XCTAssertEqual(
            RelayChatViewModel.adoptedThreadID(currentThreadID: nil, job: cancelled),
            "019e46a5-0000-7000-8000-000000000001"
        )

        let fresh = try decodeCodexJob(
            """
            { "id": "job-fresh", "workspaceId": "scratch", "provider": "codex", "status": "running" }
            """
        )
        XCTAssertNil(fresh.threadSessionId)
        XCTAssertEqual(
            RelayChatViewModel.adoptedThreadID(currentThreadID: "open-thread", job: fresh),
            "open-thread"
        )
        XCTAssertNil(RelayChatViewModel.adoptedThreadID(currentThreadID: nil, job: fresh))
    }

    func testTaskFollowUpCarriesUnfinishedInstructionWhenThereIsNoSession() throws {
        let cancelled = try decodeCodexJob(
            """
            {
              "id": "job-cancelled",
              "workspaceId": "scratch",
              "provider": "codex",
              "status": "cancelled",
              "prompt": "finish the booking and send the QR screenshot"
            }
            """
        )
        let prompt = RelayChatViewModel.followUpTaskPrompt(
            userText: "Go on",
            conversationJobs: [cancelled]
        )
        XCTAssertTrue(prompt.contains("finish the booking and send the QR screenshot"))
        XCTAssertTrue(prompt.contains("Go on"))
        XCTAssertEqual(
            RelayChatViewModel.followUpTaskPrompt(
                userText: "keep going on the review",
                conversationJobs: []
            ),
            "keep going on the review"
        )

        let succeeded = try decodeCodexJob(
            """
            {
              "id": "job-ok",
              "workspaceId": "scratch",
              "provider": "codex",
              "status": "succeeded",
              "prompt": "review the diff"
            }
            """
        )
        XCTAssertEqual(
            RelayChatViewModel.followUpTaskPrompt(
                userText: "Go on",
                conversationJobs: [succeeded]
            ),
            "Go on"
        )
    }

    func testRelayHistoryContinuationStaysInFolderWorkspace() {
        XCTAssertEqual(
            RelayChatViewModel.conversationWorkspaceID(
                currentThreadID: "thread-scratch",
                currentThreadWorkspaceID: "scratch",
                defaultWorkspaceID: "scratch"
            ),
            "scratch"
        )
        XCTAssertEqual(
            RelayChatViewModel.conversationWorkspaceID(
                currentThreadID: nil,
                currentThreadWorkspaceID: "scratch",
                defaultWorkspaceID: "scratch"
            ),
            "scratch",
            "A standalone invocation without a session must retain its folder workspace"
        )
        XCTAssertNil(
            RelayChatViewModel.conversationWorkspaceID(
                currentThreadID: "global-chat",
                currentThreadWorkspaceID: nil,
                defaultWorkspaceID: "poc-vault"
            )
        )
        XCTAssertEqual(
            RelayChatViewModel.conversationWorkspaceID(
                currentThreadID: nil,
                currentThreadWorkspaceID: nil,
                defaultWorkspaceID: "poc-vault"
            ),
            "poc-vault"
        )
    }

    func testRelayHistoryScopeMatchesOnlyTheOriginatingFolder() {
        XCTAssertTrue(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: "dir-poc-vault-docs",
            folderWorkspaceID: "dir-poc-vault-docs",
            isWorkspaceRoot: false
        ))
        XCTAssertFalse(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: "poc-vault",
            folderWorkspaceID: "dir-poc-vault-docs",
            isWorkspaceRoot: false
        ))
        XCTAssertFalse(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: nil,
            folderWorkspaceID: nil,
            isWorkspaceRoot: false
        ))
        XCTAssertTrue(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: nil,
            folderWorkspaceID: nil,
            isWorkspaceRoot: true
        ))
        XCTAssertFalse(RelayChatViewModel.isInHistoryScope(
            itemWorkspaceID: "poc-vault",
            folderWorkspaceID: nil,
            isWorkspaceRoot: true
        ))
    }

    // MARK: - Files API models + client contract (revamp I1)

    func testCodexDirectoryEntryDecodesFileMetadata() throws {
        let entry = try decodeDirectoryEntry(
            """
            {
              "name": "README.md",
              "kind": "file",
              "path": "/srv/codex-workspaces/poc-vault/README.md",
              "relativePath": "poc-vault/README.md",
              "size": 2048,
              "mtime": "2026-08-01T10:15:00Z",
              "mime": "text/markdown",
              "isText": true,
              "readDenied": false
            }
            """
        )

        XCTAssertEqual(entry.kind, .file)
        XCTAssertFalse(entry.isDirectory)
        XCTAssertEqual(entry.size, 2_048)
        XCTAssertNotNil(entry.mtime)
        XCTAssertNotNil(entry.mtimeLabel)
        XCTAssertEqual(entry.mime, "text/markdown")
        XCTAssertEqual(entry.isText, true)
        XCTAssertFalse(entry.readDenied)
        XCTAssertEqual(entry.fileCategory, .markdown)
        let sizeLabel = try XCTUnwrap(entry.sizeLabel)
        XCTAssertFalse(sizeLabel.isEmpty)
    }

    func testCodexDirectoryEntryDefaultsLegacyEntriesToDirectories() throws {
        let entry = try decodeDirectoryEntry(
            """
            {
              "name": "notes",
              "path": "/srv/codex-workspaces/notes",
              "hasGit": false,
              "isRegistered": false
            }
            """
        )

        XCTAssertEqual(entry.kind, .dir)
        XCTAssertTrue(entry.isDirectory)
        XCTAssertNil(entry.size)
        XCTAssertNil(entry.sizeLabel)
        XCTAssertNil(entry.mtime)
        XCTAssertNil(entry.mtimeLabel)
        XCTAssertNil(entry.mime)
        XCTAssertNil(entry.isText)
        XCTAssertFalse(entry.readDenied)
    }

    func testCodexDirectoryEntryDecodesReadDeniedSecretFiles() throws {
        let entry = try decodeDirectoryEntry(
            """
            {
              "name": ".env",
              "kind": "file",
              "path": "/srv/codex-workspaces/poc-vault/.env",
              "readDenied": true
            }
            """
        )

        XCTAssertEqual(entry.kind, .file)
        XCTAssertTrue(entry.readDenied)
        XCTAssertFalse(entry.isHiddenFolder)
    }

    func testFileBrowserHidesDotFoldersUntilToggled() throws {
        let aws = try decodeDirectoryEntry(
            """
            {"name":".aws","kind":"dir","path":"/home/komal/.aws"}
            """
        )
        let cache = try decodeDirectoryEntry(
            """
            {"name":".cache","kind":"dir","path":"/home/komal/.cache"}
            """
        )
        let env = try decodeDirectoryEntry(
            """
            {"name":".env","kind":"file","path":"/home/komal/poc-vault/.env"}
            """
        )
        let desktop = try decodeDirectoryEntry(
            """
            {"name":"Desktop","kind":"dir","path":"/home/komal/Desktop"}
            """
        )
        let readme = try decodeDirectoryEntry(
            """
            {"name":"readme.md","kind":"file","path":"/home/komal/readme.md"}
            """
        )

        XCTAssertTrue(aws.isHiddenFolder)
        XCTAssertTrue(cache.isHiddenFolder)
        XCTAssertFalse(env.isHiddenFolder)
        XCTAssertFalse(desktop.isHiddenFolder)
        XCTAssertFalse(readme.isHiddenFolder)

        let entries = [aws, cache, env, desktop, readme]
        let hidden = FileBrowserViewModel.displayedEntries(
            from: entries,
            searchText: "",
            showingHiddenFolders: false
        )
        XCTAssertEqual(hidden.map(\.displayName), [".env", "Desktop", "readme.md"])

        let shown = FileBrowserViewModel.displayedEntries(
            from: entries,
            searchText: "",
            showingHiddenFolders: true
        )
        XCTAssertEqual(shown.map(\.displayName), [".aws", ".cache", ".env", "Desktop", "readme.md"])

        let filtered = FileBrowserViewModel.displayedEntries(
            from: entries,
            searchText: "desk",
            showingHiddenFolders: false
        )
        XCTAssertEqual(filtered.map(\.displayName), ["Desktop"])

        let hiddenSearch = FileBrowserViewModel.displayedEntries(
            from: entries,
            searchText: ".aws",
            showingHiddenFolders: false
        )
        XCTAssertTrue(hiddenSearch.isEmpty)
    }

    /// Hidden folders are one switch in the folder menu plus a row at the end of
    /// the list when some are hidden; the extra "Hidden" chip beside the filter
    /// field repeated both.
    func testFileBrowserShowsHiddenFolderToggleInExplorerChrome() throws {
        let browser = try AppSourceFixture.load("POCVault/Browser/FileBrowserView.swift")
        XCTAssertTrue(browser.contains("@AppStorage(\"relay.fileBrowser.showsHiddenFolders\")"))
        XCTAssertTrue(browser.contains("showsHiddenFolders"))
        XCTAssertFalse(browser.contains("hiddenFoldersToggle"))
        XCTAssertTrue(browser.contains("relay-folder-show-hidden"))
        XCTAssertTrue(browser.contains("Show hidden folders"))
        XCTAssertTrue(browser.contains("hiddenFoldersRow"))
        XCTAssertTrue(browser.contains("Toggle(\"Show hidden folders\""))
        XCTAssertFalse(browser.contains("visibleEntries"))

        let model = try AppSourceFixture.load("POCVault/Browser/FileBrowserViewModel.swift")
        XCTAssertTrue(model.contains("showingHiddenFolders"))
        XCTAssertTrue(model.contains("isHiddenFolder"))
        XCTAssertTrue(model.contains("hiddenFolderCount"))
    }

    func testCodexDirectoryListingDecodesPaginationAndTruncation() throws {
        let listing = try JSONDecoder().decode(
            CodexWorkspaceDirectoryListing.self,
            from: Data(
                """
                {
                  "rootPath": "/srv/codex-workspaces",
                  "currentPath": "/srv/codex-workspaces/poc-vault",
                  "relativePath": "poc-vault",
                  "parentPath": "/srv/codex-workspaces",
                  "offset": 0,
                  "limit": 2,
                  "total": 5,
                  "truncated": true,
                  "entries": [
                    { "name": "src", "kind": "dir", "path": "/srv/codex-workspaces/poc-vault/src" },
                    { "name": "app.js", "kind": "file", "path": "/srv/codex-workspaces/poc-vault/app.js", "size": 640 }
                  ]
                }
                """.utf8
            )
        )

        XCTAssertTrue(listing.truncated)
        XCTAssertEqual(listing.total, 5)
        XCTAssertEqual(listing.offset, 0)
        XCTAssertEqual(listing.limit, 2)
        XCTAssertEqual(listing.entries.count, 2)
        XCTAssertTrue(listing.entries[0].isDirectory)
        XCTAssertFalse(listing.entries[1].isDirectory)

        let legacyListing = try JSONDecoder().decode(
            CodexWorkspaceDirectoryListing.self,
            from: Data(
                """
                {
                  "rootPath": "/srv/codex-workspaces",
                  "currentPath": "/srv/codex-workspaces",
                  "entries": []
                }
                """.utf8
            )
        )

        XCTAssertFalse(legacyListing.truncated)
        XCTAssertNil(legacyListing.total)
        XCTAssertNil(legacyListing.offset)
        XCTAssertNil(legacyListing.limit)
    }

    func testCodexFileCategoryInfersViewerTypesFromMimeAndExtension() throws {
        func category(name: String, mime: String? = nil, isText: Bool? = nil) throws -> CodexFileCategory {
            var fields = [
                "\"name\": \"\(name)\"",
                "\"kind\": \"file\"",
                "\"path\": \"/srv/codex-workspaces/poc-vault/\(name)\""
            ]
            if let mime {
                fields.append("\"mime\": \"\(mime)\"")
            }
            if let isText {
                fields.append("\"isText\": \(isText)")
            }
            return try decodeDirectoryEntry("{\(fields.joined(separator: ", "))}").fileCategory
        }

        XCTAssertEqual(try category(name: "main.swift"), .code)
        XCTAssertEqual(try category(name: "server.mjs", mime: "text/javascript"), .code)
        XCTAssertEqual(try category(name: "photo.PNG"), .image)
        XCTAssertEqual(try category(name: "scan", mime: "image/jpeg"), .image)
        XCTAssertEqual(try category(name: "report.pdf"), .pdf)
        XCTAssertEqual(try category(name: "paper", mime: "application/pdf"), .pdf)
        XCTAssertEqual(try category(name: "README.md"), .markdown)
        XCTAssertEqual(try category(name: "readme", mime: "text/markdown"), .markdown)
        XCTAssertEqual(try category(name: "readme", mime: "text/markdown; charset=utf-8"), .markdown)
        XCTAssertEqual(try category(name: "notes.txt"), .text)
        XCTAssertEqual(try category(name: "LICENSE", isText: true), .text)
        XCTAssertEqual(try category(name: "blob.dat", mime: "application/octet-stream"), .binary)
        XCTAssertEqual(try category(name: "mystery"), .binary)
    }

    // MARK: - File viewer routing + paging (revamp I3)

    func testRelayFileViewerRoutesCategoriesToPresentationKinds() throws {
        func kind(name: String, mime: String? = nil, isText: Bool? = nil, readDenied: Bool = false) throws -> RelayFileViewerKind {
            var fields = [
                "\"name\": \"\(name)\"",
                "\"kind\": \"file\"",
                "\"path\": \"/srv/codex-workspaces/poc-vault/\(name)\""
            ]
            if let mime {
                fields.append("\"mime\": \"\(mime)\"")
            }
            if let isText {
                fields.append("\"isText\": \(isText)")
            }
            if readDenied {
                fields.append("\"readDenied\": true")
            }
            return try decodeDirectoryEntry("{\(fields.joined(separator: ", "))}").viewerKind
        }

        // Code and plain text share the monospaced text surface.
        XCTAssertEqual(try kind(name: "main.swift"), .text)
        XCTAssertEqual(try kind(name: "server.mjs", mime: "text/javascript"), .text)
        XCTAssertEqual(try kind(name: "notes.txt"), .text)
        XCTAssertEqual(try kind(name: "LICENSE", isText: true), .text)
        XCTAssertEqual(try kind(name: "orders.csv", mime: "text/csv; charset=utf-8"), .table)
        XCTAssertEqual(try kind(name: "events.tsv"), .table)

        // Markdown renders through the shared Relay markdown views.
        XCTAssertEqual(try kind(name: "README.md"), .markdown)
        XCTAssertEqual(try kind(name: "readme", mime: "text/markdown; charset=utf-8"), .markdown)

        // Bitmaps get the fit-width image surface.
        XCTAssertEqual(try kind(name: "photo.PNG"), .image)
        XCTAssertEqual(try kind(name: "scan", mime: "image/jpeg"), .image)

        // PDF and HTML render through the authenticated web view — HTML is `.code` by
        // file category but must not fall into the mono text surface.
        XCTAssertEqual(try kind(name: "report.pdf"), .web)
        XCTAssertEqual(try kind(name: "paper", mime: "application/pdf"), .web)
        XCTAssertEqual(try kind(name: "index.html"), .web)
        XCTAssertEqual(try kind(name: "widget.htm"), .web)
        XCTAssertEqual(try kind(name: "page", mime: "text/html; charset=utf-8"), .web)

        // Unknown bytes and read-denied entries fall back to the share placeholder.
        XCTAssertEqual(try kind(name: "blob.dat", mime: "application/octet-stream"), .binary)
        XCTAssertEqual(try kind(name: "mystery"), .binary)
        XCTAssertEqual(try kind(name: ".env", isText: true, readDenied: true), .binary)
    }

    func testDelimitedViewerParsesQuotedCellsAndCapsLargeTables() {
        let table = RelayDelimitedTable.parse(
            "order,total,note\nA-1,\"1,200\",\"first\nline\"\n",
            delimiter: ","
        )

        XCTAssertEqual(table.rows, [
            ["order", "total", "note"],
            ["A-1", "1,200", "first\nline"]
        ])
        XCTAssertFalse(table.isTruncated)

        let capped = RelayDelimitedTable.parse("a,b,c\n1,2,3\n4,5,6", delimiter: ",", maximumRows: 2, maximumColumns: 2)
        XCTAssertEqual(capped.rows, [["a", "b"], ["1", "2"]])
        XCTAssertTrue(capped.isTruncated)
    }

    func testRelayCodeSyntaxSeparatesTypeScriptStructureFromLiteralsAndComments() throws {
        let source = """
        export const endpoint: URL = "https://relay.dev/v1";
        // Retry 42 times only during local development.
        """
        let tokens = RelayCodeSyntax.tokens(in: source, fileName: "settings.ts")

        func kinds(at needle: String) throws -> Set<RelaySyntaxTokenKind> {
            let range = try XCTUnwrap(source.range(of: needle))
            let location = NSRange(range, in: source).location
            return Set(tokens.compactMap { token in
                (location >= token.location && location < token.location + token.length) ? token.kind : nil
            })
        }

        XCTAssertTrue(try kinds(at: "export").contains(.keyword))
        XCTAssertTrue(try kinds(at: "endpoint").contains(.property))
        XCTAssertTrue(try kinds(at: "URL").contains(.type))
        XCTAssertEqual(try kinds(at: "https://relay.dev/v1"), [.string])
        XCTAssertEqual(try kinds(at: "42"), [.comment], "tokens inside comments must keep comment color")
        XCTAssertEqual(String(RelayCodeSyntax.highlighted(source, fileName: "settings.ts").characters), source)
    }

    @MainActor
    func testRelayFileViewerLoadMoreRangesContinueFromLoadedBytes() throws {
        let firstRange = FileViewerViewModel.nextRange(afterLoadedByteCount: 0)
        XCTAssertEqual(firstRange.lowerBound, 0)
        XCTAssertEqual(
            firstRange.upperBound,
            FileViewerViewModel.loadMoreChunkByteCount - 1
        )

        let continuation = FileViewerViewModel.nextRange(afterLoadedByteCount: 1_048_576)
        XCTAssertEqual(continuation.lowerBound, 1_048_576)
        XCTAssertEqual(
            continuation.upperBound,
            1_048_576 + FileViewerViewModel.loadMoreChunkByteCount - 1
        )

        let smallChunk = FileViewerViewModel.nextRange(afterLoadedByteCount: 10, chunkByteCount: 4)
        XCTAssertEqual(smallChunk, 10...13)
    }

    @MainActor
    func testRelayFileViewerTruncationTracksKnownSizeAndRangeResponses() throws {
        // A known listing size is authoritative: more remains until it is reached, even
        // though every Range response reports 206.
        XCTAssertTrue(FileViewerViewModel.remainingBytesExist(
            responseTruncated: true,
            receivedByteCount: 1_048_576,
            loadedByteCount: 1_048_576,
            knownFileSize: 1_572_864
        ))
        XCTAssertFalse(FileViewerViewModel.remainingBytesExist(
            responseTruncated: true,
            requestedByteCount: 524_288,
            receivedByteCount: 524_288,
            loadedByteCount: 1_572_864,
            knownFileSize: 1_572_864
        ))

        // Without a known size, the initial fetch trusts the 206/Content-Range signal.
        XCTAssertTrue(FileViewerViewModel.remainingBytesExist(
            responseTruncated: true,
            receivedByteCount: 1_048_576,
            loadedByteCount: 1_048_576,
            knownFileSize: nil
        ))
        XCTAssertFalse(FileViewerViewModel.remainingBytesExist(
            responseTruncated: false,
            receivedByteCount: 2_048,
            loadedByteCount: 2_048,
            knownFileSize: nil
        ))

        // A short or empty Range response means EOF was reached.
        XCTAssertFalse(FileViewerViewModel.remainingBytesExist(
            responseTruncated: true,
            requestedByteCount: 524_288,
            receivedByteCount: 100,
            loadedByteCount: 1_048_676,
            knownFileSize: nil
        ))
        XCTAssertFalse(FileViewerViewModel.remainingBytesExist(
            responseTruncated: true,
            requestedByteCount: 524_288,
            receivedByteCount: 0,
            loadedByteCount: 1_048_576,
            knownFileSize: nil
        ))
    }

    @MainActor
    func testRelayFileViewerChunksMonoTextWithoutAlteringContent() throws {
        XCTAssertEqual(FileViewerViewModel.chunkedLines(""), [])
        XCTAssertEqual(FileViewerViewModel.chunkedLines("short file\n"), ["short file\n"])

        let lines = (0..<1_000).map { "line \($0)" }
        let text = lines.joined(separator: "\n")
        let chunks = FileViewerViewModel.chunkedLines(text, linesPerChunk: 400)

        // Bounded chunks so a megabyte-scale file never lands in a single SwiftUI Text,
        // and rejoining reproduces the exact loaded content.
        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.split(separator: "\n", omittingEmptySubsequences: false).count <= 400 })
        XCTAssertEqual(chunks.joined(separator: "\n"), text)
    }

    func testRelaySourceLineNumbersMatchEditorLines() {
        XCTAssertEqual(RelaySourceLineIndex.starts(in: ""), [])
        XCTAssertEqual(RelaySourceLineIndex.starts(in: "one"), [0])
        XCTAssertEqual(RelaySourceLineIndex.starts(in: "one\n").count, 1)
        XCTAssertEqual(RelaySourceLineIndex.starts(in: "one\ntwo\n").count, 2)
        XCTAssertEqual(RelaySourceLineIndex.starts(in: "one\n\ntwo").count, 3)
        XCTAssertEqual(RelaySourceLineIndex.starts(in: "\n").count, 1)

        let starts = RelaySourceLineIndex.starts(in: "alpha\nbeta\n")
        XCTAssertEqual(RelaySourceLineIndex.lineNumber(containing: 0, starts: starts), 0)
        XCTAssertEqual(RelaySourceLineIndex.lineNumber(containing: starts[1], starts: starts), 1)
        XCTAssertGreaterThan(RelaySourceLineIndex.gutterWidth(lineCount: 1000), RelaySourceLineIndex.gutterWidth(lineCount: 9))
    }

    func testRelayGitStatusDecodesBranchAndLiveCounts() throws {
        let dirty = try JSONDecoder().decode(
            RelayGitStatus.self,
            from: Data(
                """
                {"git":true,"branch":"feature/status","detached":false,"added":12,"deleted":3,"binary":false,"size":40,"modifiedAt":"2026-09-22T12:00:00.000Z","addedLines":[[4,6]],"removedAt":[9]}
                """.utf8
            )
        )
        XCTAssertTrue(dirty.showsBar)
        XCTAssertEqual(dirty.branchLabel, "feature/status")
        XCTAssertEqual(dirty.added, 12)
        XCTAssertEqual(dirty.deleted, 3)
        XCTAssertEqual(dirty.contentStamp, "2026-09-22T12:00:00.000Z#40")
        XCTAssertTrue(dirty.marksAddedLine(4))
        XCTAssertTrue(dirty.marksAddedLine(6))
        XCTAssertFalse(dirty.marksAddedLine(3))
        XCTAssertEqual(dirty.removedAt, [9])

        let quiet = try JSONDecoder().decode(RelayGitStatus.self, from: Data(#"{"git":false}"#.utf8))
        XCTAssertFalse(quiet.showsBar)
        XCTAssertNil(quiet.contentStamp)
        XCTAssertEqual(quiet.added, 0)

        let viewer = try AppSourceFixture.load("POCVault/Browser/FileViewerView.swift")
        let browser = try AppSourceFixture.load("POCVault/Browser/FileBrowserView.swift")
        XCTAssertTrue(viewer.contains("RelayNumberedCodeView("))
        XCTAssertTrue(viewer.contains("watchGitStatus()"))
        XCTAssertTrue(viewer.contains("struct RelayGitStatusBar"))
        XCTAssertTrue(browser.contains("RelayDiffStatView("))
        XCTAssertTrue(browser.contains(".accessibilityIdentifier(\"relay-git-status\")"))
        XCTAssertTrue(browser.contains("watchGitStatus()"))
    }

    @MainActor
    func testRelayFileViewerOnlyWebKindSkipsByteFetch() throws {
        func makeViewModel(_ json: String) throws -> FileViewerViewModel {
            FileViewerViewModel(
                client: makeOfflineCodexClient(),
                entry: try decodeDirectoryEntry(json)
            )
        }

        let pdf = try makeViewModel(
            """
            { "name": "report.pdf", "kind": "file", "path": "/srv/codex-workspaces/poc-vault/report.pdf" }
            """
        )
        XCTAssertEqual(pdf.kind, .web)
        XCTAssertFalse(pdf.needsByteFetch)

        let markdown = try makeViewModel(
            """
            { "name": "readme.md", "kind": "file", "path": "/srv/codex-workspaces/poc-vault/readme.md", "size": 4096 }
            """
        )
        XCTAssertEqual(markdown.kind, .markdown)
        XCTAssertTrue(markdown.needsByteFetch)
        XCTAssertEqual(markdown.truncationLabel.contains("of"), true)

        let unsizedLog = try makeViewModel(
            """
            { "name": "build.log", "kind": "file", "path": "/srv/codex-workspaces/poc-vault/build.log" }
            """
        )
        XCTAssertEqual(unsizedLog.kind, .text)
        XCTAssertTrue(unsizedLog.truncationLabel.contains("first"))
    }

    func testCodexClientBuildsWebViewURLForJailFiles() throws {
        let client = CodexClient(
            baseURL: URL(string: "http://127.0.0.1:8787")!,
            identityStore: ClientIdentityStore()
        )
        let url = try XCTUnwrap(client.fileWebViewURL(path: "poc-vault/docs/report.pdf"))
        XCTAssertEqual(url.scheme, "http")
        XCTAssertEqual(url.path, "/v1/codex/fs/file")
        XCTAssertEqual(
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "path" })?.value,
            "poc-vault/docs/report.pdf"
        )
    }

    func testRetiredCursorProviderDecodesAsUnsupported() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "cursor-auto", "label": "Cursor Agent · Auto", "provider": "cursor", "modes": ["task"] },
              { "id": "cursor-agent-auto", "label": "Cursor Agent", "provider": "cursor-agent", "modes": ["task"] }
            ]
            """
        )

        XCTAssertEqual(models.count, 2)
        XCTAssertEqual(models[0].provider, .unsupported)
        XCTAssertEqual(models[1].provider, .unsupported, "never mistaken for Codex")
        XCTAssertEqual(CodexProvider(rawProvider: "future-provider"), .codex)

        XCTAssertEqual(CodexProvider(rawProvider: "kimi-code"), .kimi)
        let kimiEncoded = try JSONEncoder().encode(CodexProvider.kimi)
        XCTAssertEqual(String(data: kimiEncoded, encoding: .utf8), "\"kimi\"")
    }

    func testRelayModelChoiceKeepsDualModeIdentitiesDistinct() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "gpt-5.6-sol", "label": "Codex · GPT-5.6 Sol", "provider": "codex", "modes": ["chat", "task"] }
            ]
            """
        )
        let model = try XCTUnwrap(models.first)

        let chatChoice = RelayModelChoice(model: model, mode: .chat)
        let taskChoice = RelayModelChoice(model: model, mode: .task)

        XCTAssertNotEqual(chatChoice.id, taskChoice.id)
        XCTAssertNotEqual(chatChoice, taskChoice)
        XCTAssertTrue(chatChoice.id.contains("gpt-5.6-sol"))
        XCTAssertTrue(taskChoice.id.contains("gpt-5.6-sol"))
        XCTAssertEqual(chatChoice, RelayModelChoice(model: model, mode: .chat))
        XCTAssertEqual(Set([chatChoice, taskChoice]).count, 2)
    }

    func testRelayModelChoiceExposesTheActualExecutionProvider() throws {
        let models = try decodeCodexModels(
            """
            [
              { "id": "claude-code-sonnet", "label": "Claude Code · Sonnet", "provider": "claude", "modes": ["task"] },
              { "id": "bedrock-sonnet", "label": "Bedrock · Sonnet", "provider": "bedrock", "modes": ["task"] },
              { "id": "azure-gpt-4o", "label": "Azure · GPT-4o", "provider": "azure", "modes": ["chat", "task"] }
            ]
            """
        )

        XCTAssertEqual(RelayModelChoice(model: models[0], mode: .task).executionProvider, .claude)
        XCTAssertEqual(RelayModelChoice(model: models[1], mode: .task).executionProvider, .claude)
        XCTAssertEqual(RelayModelChoice(model: models[2], mode: .chat).executionProvider, .azure)
        XCTAssertEqual(RelayModelChoice(model: models[2], mode: .task).executionProvider, .codex)
    }

    func testCodexJobStreamEventDecodesRawSSEDataLines() throws {
        var parser = CodexSSELineParser<CodexJobStreamEvent> { event, data in
            CodexJobStreamEvent.decode(event: event, data: data)
        }
        var events: [CodexJobStreamEvent] = []

        events.append(contentsOf: parser.ingest("event: status"))
        events.append(contentsOf: parser.ingest("data: {\"id\":\"job-9\",\"status\":\"running\"}"))
        events.append(contentsOf: parser.ingest(""))
        events.append(contentsOf: parser.ingest("event: stdout"))
        events.append(contentsOf: parser.ingest("data: {\"offset\":0,\"text\":\"building\\n\"}"))
        events.append(contentsOf: parser.ingest(""))
        events.append(contentsOf: parser.ingest("event: heartbeat"))
        events.append(contentsOf: parser.ingest("data: {}"))
        events.append(contentsOf: parser.ingest(""))
        events.append(contentsOf: parser.ingest("event: stderr"))
        events.append(contentsOf: parser.ingest("data: {\"offset\":12,\"text\":\"warning\"}"))
        events.append(contentsOf: parser.ingest(""))
        events.append(contentsOf: parser.ingest("event: done"))
        events.append(contentsOf: parser.ingest("data: {\"id\":\"job-9\",\"status\":\"succeeded\",\"result\":\"All done.\"}"))
        events.append(contentsOf: parser.finish())

        XCTAssertEqual(events.count, 4)

        guard case .status(let statusJob) = events[0] else {
            return XCTFail("Expected a status event, got \(events[0])")
        }
        XCTAssertEqual(statusJob.id, "job-9")
        XCTAssertEqual(statusJob.status, .running)

        XCTAssertEqual(events[1], .stdout(offset: 0, text: "building\n"))
        XCTAssertEqual(events[2], .stderr(offset: 12, text: "warning"))

        guard case .done(let doneJob) = events[3] else {
            return XCTFail("Expected a done event, got \(events[3])")
        }
        XCTAssertEqual(doneJob.id, "job-9")
        XCTAssertEqual(doneJob.status, .succeeded)
        XCTAssertEqual(doneJob.result, "All done.")
    }

    func testModelCatalogDecodingNeverSurfacesProviderCredentials() throws {
        let models = try decodeCodexModels(
            """
            [
              {
                "id": "azure-prod/gpt-5.5",
                "label": "gpt-5.5 (Azure Prod)",
                "provider": "azure",
                "modes": ["chat"],
                "azureDeployment": "gpt-5.5",
                "azureBaseURL": "https://example.openai.azure.com/openai/v1",
                "azureApiKeyFile": "/etc/codex-api/azure/prod.key",
                "apiKey": "sk-should-never-surface",
                "authToken": "should-never-surface"
              }
            ]
            """
        )
        let model = try XCTUnwrap(models.first)

        XCTAssertEqual(model.provider, .azure)
        XCTAssertEqual(model.azureDeployment, "gpt-5.5")

        // No credential-shaped stored property may exist on the client model...
        let credentialMarkers = ["key", "secret", "token", "credential", "password"]
        for label in Mirror(reflecting: model).children.compactMap(\.label) {
            let lowered = label.lowercased()
            for marker in credentialMarkers {
                XCTAssertFalse(lowered.contains(marker), "Credential-shaped field decoded from /models: \(label)")
            }
        }

        // ...and none of the injected credential material may be retained anywhere.
        let dump = String(describing: model)
        XCTAssertFalse(dump.contains("sk-should-never-surface"))
        XCTAssertFalse(dump.contains("should-never-surface"))
        XCTAssertFalse(dump.contains("prod.key"))
        XCTAssertFalse(dump.contains("azureBaseURL"))
    }

    func testConfiguredURLTreatsPlaceholdersAsUnset() throws {
        // The checked-in *.example.com build-setting defaults and un-expanded $(VAR)
        // tokens must both lose to the in-code fallback — otherwise a default
        // xcodebuild simulator install points at a dead host instead of the fixture.
        XCTAssertEqual(
            AppConfiguration.resolveConfiguredURL(
                candidates: [nil, "https://codex.pocs.example.com"],
                fallback: "http://127.0.0.1:8787"
            ),
            URL(string: "http://127.0.0.1:8787")
        )
        XCTAssertEqual(
            AppConfiguration.resolveConfiguredURL(
                candidates: ["$(POC_VAULT_CODEX_BASE_URL)", ""],
                fallback: "http://127.0.0.1:8787"
            ),
            URL(string: "http://127.0.0.1:8787")
        )
        XCTAssertFalse(AppConfiguration.isConfiguredURLValue("https://vault.pocs.example.com/manifest.json"))
        XCTAssertFalse(AppConfiguration.isConfiguredURLValue("https://example.com"))
        XCTAssertFalse(AppConfiguration.isConfiguredURLValue(""))
        XCTAssertFalse(AppConfiguration.isConfiguredURLValue("$(POC_VAULT_MANIFEST_URL)"))
    }

    func testConfiguredURLKeepsInjectionSeamForRealBuilds() throws {
        // An owner-injected live URL still beats the fallback (device-build seam) …
        XCTAssertEqual(
            AppConfiguration.resolveConfiguredURL(
                candidates: [nil, "http://127.0.0.1:8899"],
                fallback: "http://127.0.0.1:8787"
            ),
            URL(string: "http://127.0.0.1:8899")
        )
        // … and the support-config value outranks the Info.plist value.
        XCTAssertEqual(
            AppConfiguration.resolveConfiguredURL(
                candidates: ["https://relay.internal.test", "https://codex.pocs.example.com"],
                fallback: "http://127.0.0.1:8787"
            ),
            URL(string: "https://relay.internal.test")
        )
        XCTAssertTrue(AppConfiguration.isConfiguredURLValue("https://relay.internal.test"))
    }

    func testRelayRunLogParserShapesProseStepsAndWarnings() {
        let raw = """
        ## Saved answer

        I'll check the repository guidance.

        ---

        ## Stderr

        [relay-step] Running /bin/bash -lc "git status --short --branch"
        ## main...origin/main
        ?? artifacts/
        WARNING: Codex sandbox could not access the workspace
        [relay-step] Running git fetch origin main --prune
        """
        let blocks = RelayRunLogParser.parse(raw)
        XCTAssertEqual(blocks.count, 4)
        guard case .prose(let prose) = blocks[0].kind else {
            return XCTFail("expected leading prose")
        }
        XCTAssertTrue(prose.contains("repository guidance"))
        guard case .step(let command, let output, _) = blocks[1].kind else {
            return XCTFail("expected shell step")
        }
        XCTAssertEqual(command, "git status --short --branch")
        XCTAssertTrue(output.contains("## main...origin/main"))
        guard case .warning(let warning) = blocks[2].kind else {
            return XCTFail("expected warning")
        }
        XCTAssertTrue(warning.contains("sandbox could not access"))
        guard case .step(let fetch, _, _) = blocks[3].kind else {
            return XCTFail("expected fetch step")
        }
        XCTAssertEqual(fetch, "git fetch origin main --prune")
    }

    func testRelayRunLogParserDropsCodexArg0JanitorNoise() {
        let raw = """
        WARNING: failed to clean up stale arg0 temp dirs: Permission denied (os error 13)
        WARNING: proceeding, even though we could not create PATH aliases: Permission denied (os error 13)
        [relay-step] Running git status --short --branch
        ## main...origin/main
        WARNING: failed to clean up stale temp dirs · os error 13
        ?? artifacts/
        [relay-step] Running git fetch origin main --prune
        WARNING: Codex sandbox could not access the workspace
        """
        let blocks = RelayRunLogParser.parse(raw)
        XCTAssertEqual(blocks.count, 3)
        guard case .step(let status, let output, _) = blocks[0].kind else {
            return XCTFail("expected git status step")
        }
        XCTAssertEqual(status, "git status --short --branch")
        XCTAssertTrue(output.contains("## main...origin/main"))
        XCTAssertTrue(output.contains("?? artifacts/"))
        XCTAssertFalse(output.lowercased().contains("temp dirs"))
        guard case .step(let fetch, _, _) = blocks[1].kind else {
            return XCTFail("expected fetch step")
        }
        XCTAssertEqual(fetch, "git fetch origin main --prune")
        guard case .warning(let warning) = blocks[2].kind else {
            return XCTFail("expected real sandbox warning")
        }
        XCTAssertTrue(warning.contains("sandbox could not access"))
    }

    func testRelayFullLogSheetFollowsViewModelAndStopsAtTerminalStatus() throws {
        let activitySheets = try AppSourceFixture.load("POCVault/Views/RelayActivitySheets.swift")
        let viewModelSource = try AppSourceFixture.load("POCVault/Views/RelayChatViewModel.swift")
        let sheet = try sourceSnippet(
            in: activitySheets,
            from: "struct RelayFullLogSheet: View",
            to: "// MARK: - Presentation helpers"
        )

        XCTAssertTrue(sheet.contains("@ObservedObject var viewModel: RelayChatViewModel"))
        XCTAssertTrue(sheet.contains("viewModel.liveJob(id: jobID)"))
        XCTAssertTrue(sheet.contains("pollFullLogWhileActive"))
        XCTAssertTrue(sheet.contains("latest?.status.isActive != true"))
        XCTAssertTrue(sheet.contains("RelayPaseoMarkdownView(text:"))
        XCTAssertTrue(sheet.contains("RelayRunLogParser.parse"))
        XCTAssertTrue(sheet.contains("Execution receipt"))
        XCTAssertTrue(sheet.contains("relay-run-log-raw"))
        XCTAssertFalse(sheet.contains("guard text == nil else { return }"))
        XCTAssertFalse(sheet.contains("let job: CodexJob"))
        XCTAssertTrue(viewModelSource.contains("func liveJob(id: String)"))
        XCTAssertTrue(viewModelSource.contains("func loadFullLog(jobID: String)"))
    }

    func testRelayChatScopesRefreshToConversationNotControlRail() throws {
        let source = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let chatSource = try sourceSnippet(
            in: source,
            from: "struct RelayChatView: View",
            to: "private struct RelayComposerCommand"
        )
        XCTAssertFalse(chatSource.contains(".refreshable {\n                await viewModel.refreshThreads()\n            }\n            .sheet(item: $providerLoginRequest"))
        XCTAssertTrue(source.contains("private var messageList: some View"))
        let messageList = try sourceSnippet(
            in: source,
            from: "private var messageList: some View",
            to: "private func transcriptRow"
        )
        XCTAssertTrue(messageList.contains(".refreshable"))
        XCTAssertTrue(messageList.contains("await viewModel.refreshThreads()"))
    }

    func testJobPushRouteOpensThreadBackedFeedItems() throws {
        let source = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertTrue(source.contains("case .thread(let thread):"))
        XCTAssertTrue(source.contains("return thread.lastJobId == jobID"))
        XCTAssertTrue(source.contains("reportRoutingMiss("))
        XCTAssertTrue(source.contains("That run is not in Sessions yet."))
        XCTAssertFalse(source.contains("if case .pendingJob(let job) = item.source { return job.id == jobID }\n                        return false\n                    }) else { return }"))
    }

    @MainActor
    func testOpenThreadSeedsIdentityBeforeDetailArrives() async throws {
        let thread = try decodeCodexThread("""
        {
          "id": "thread-seed",
          "sessionId": "thread-seed",
          "workspaceId": "hosted-project",
          "workspaceName": "Hosted",
          "provider": "codex",
          "lastPrompt": "Check the branch",
          "lastResult": "Branch is clean"
        }
        """)
        let detail = try JSONDecoder().decode(CodexThreadDetail.self, from: Data("""
        {
          "thread": {
            "id": "thread-seed",
            "sessionId": "thread-seed",
            "workspaceId": "hosted-project",
            "workspaceName": "Hosted",
            "provider": "codex",
            "lastPrompt": "Check the branch",
            "lastResult": "Fresh detail result"
          },
          "messages": [
            { "role": "user", "text": "Check the branch" },
            { "role": "assistant", "text": "Fresh detail result" }
          ],
          "jobs": []
        }
        """.utf8))
        let requested = expectation(description: "thread detail requested")
        var response: CheckedContinuation<CodexThreadDetail, Never>?
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "hosted-project",
            workspacePath: nil,
            fetchThreadDetail: { _, _, _ in
                await withCheckedContinuation { continuation in
                    response = continuation
                    requested.fulfill()
                }
            }
        )
        let opening = Task { await model.openThread(thread) }
        await fulfillment(of: [requested], timeout: 2)

        XCTAssertEqual(model.currentSessionProvider, .codex)
        XCTAssertTrue(model.isLoadingThreadDetail)
        XCTAssertEqual(model.messages.first?.text, "Check the branch")
        XCTAssertEqual(model.messages.last?.text, "Branch is clean")

        response?.resume(returning: detail)
        await opening.value
        XCTAssertFalse(model.isLoadingThreadDetail)
        XCTAssertEqual(model.messages.last?.text, "Fresh detail result")
    }

    @MainActor
    func testOpenThreadShowsPreviousPromptAttachmentsBesideTheBubble() async throws {
        let thread = try decodeCodexThread("""
        {
          "id": "thread-photo",
          "sessionId": "thread-photo",
          "workspaceId": "hosted-project",
          "provider": "claude"
        }
        """)
        let detail = try JSONDecoder().decode(CodexThreadDetail.self, from: Data("""
        {
          "thread": {
            "id": "thread-photo",
            "sessionId": "thread-photo",
            "workspaceId": "hosted-project",
            "provider": "claude"
          },
          "messages": [
            {
              "role": "user",
              "text": "what is in this screenshot",
              "attachments": [
                {
                  "id": "facefacefaceface",
                  "filename": "screenshot.png",
                  "contentType": "image/png",
                  "kind": "image",
                  "rawURL": "/v1/codex/threads/thread-photo/attachments/facefacefaceface/raw"
                }
              ]
            },
            { "role": "assistant", "text": "A chat bubble." }
          ],
          "jobs": []
        }
        """.utf8))
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "hosted-project",
            workspacePath: nil,
            fetchThreadDetail: { _, _, _ in detail }
        )
        await model.openThread(thread)

        XCTAssertEqual(model.messages.first?.text, "what is in this screenshot")
        XCTAssertEqual(model.messages.first?.attachments.count, 1)
        XCTAssertEqual(model.messages.first?.attachments.first?.filename, "screenshot.png")
        XCTAssertEqual(model.messages.first?.attachments.first?.kind, .image)
        XCTAssertEqual(
            model.messages.first?.attachments.first?.remoteURL,
            "/v1/codex/threads/thread-photo/attachments/facefacefaceface/raw"
        )
    }

    func testCodexReasoningEffortIncludesMaxAndUltra() {
        XCTAssertEqual(CodexReasoningEffort(rawValue: "max"), .max)
        XCTAssertEqual(CodexReasoningEffort(rawValue: "ultra"), .ultra)
        XCTAssertNil(CodexReasoningEffort(rawValue: "ludicrous"))
        XCTAssertTrue(CodexReasoningEffort.allCases.map(\.rawValue).contains("max"))
        XCTAssertTrue(CodexReasoningEffort.allCases.map(\.rawValue).contains("ultra"))
    }

    private func decodeDirectoryEntry(_ json: String) throws -> CodexWorkspaceDirectoryEntry {
        try JSONDecoder().decode(CodexWorkspaceDirectoryEntry.self, from: Data(json.utf8))
    }

    private func decodeCodexJob(_ json: String) throws -> CodexJob {
        try JSONDecoder().decode(CodexJob.self, from: Data(json.utf8))
    }

    private func decodeCodexThread(_ json: String) throws -> CodexThread {
        try JSONDecoder().decode(CodexThread.self, from: Data(json.utf8))
    }

    private func sourceSnippet(in source: String, from startMarker: String, to endMarker: String) throws -> String {
        guard
            let start = source.range(of: startMarker),
            let end = source.range(of: endMarker, range: start.upperBound..<source.endIndex)
        else {
            throw XCTSkip("Missing source markers: \(startMarker) -> \(endMarker)")
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    private func decodeCodexModels(_ json: String) throws -> [CodexModelDescriptor] {
        try JSONDecoder().decode([CodexModelDescriptor].self, from: Data(json.utf8))
    }

    private func assertColor(
        _ color: Color,
        red: Int,
        green: Int,
        blue: Int,
        alpha: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let uiColor = UIColor(color)
        var actualRed: CGFloat = 0
        var actualGreen: CGFloat = 0
        var actualBlue: CGFloat = 0
        var actualAlpha: CGFloat = 0

        XCTAssertTrue(
            uiColor.getRed(&actualRed, green: &actualGreen, blue: &actualBlue, alpha: &actualAlpha),
            "Could not resolve color components",
            file: file,
            line: line
        )
        XCTAssertEqual(actualRed, CGFloat(red) / 255.0, accuracy: 0.003, file: file, line: line)
        XCTAssertEqual(actualGreen, CGFloat(green) / 255.0, accuracy: 0.003, file: file, line: line)
        XCTAssertEqual(actualBlue, CGFloat(blue) / 255.0, accuracy: 0.003, file: file, line: line)
        XCTAssertEqual(actualAlpha, alpha, accuracy: 0.003, file: file, line: line)
    }

    func testRootDoesNotFabricateHardcodedPocVaultWorkspaceFallback() throws {
        let root = try AppSourceFixture.load("POCVault/POCVaultApp.swift")
        XCTAssertFalse(root.contains("/srv/codex-workspaces/poc-vault"))
        XCTAssertFalse(root.contains("return \"poc-vault\""))
        XCTAssertTrue(root.contains("chatSessionStore.reset()"))
        XCTAssertTrue(root.contains("workspaceStore.path(forWorkspaceID:"))
    }

    @MainActor
    func testRelayChatSessionStoreResetClearsCachedMachineSessions() {
        let store = RelayChatSessionStore(
            client: makeOfflineCodexClient(),
            capacity: 4,
            isPinned: { _ in false }
        )
        let first = store.session(forFolderPath: "/home/komal/app", workspaceID: "dir-app")
        XCTAssertEqual(store.cachedSessionCount, 1)

        store.reset()
        XCTAssertEqual(store.cachedSessionCount, 0)
        let second = store.session(forFolderPath: "/home/komal/app", workspaceID: "dir-app")
        XCTAssertFalse(first === second, "Reset must drop previous machine view models so stale thread IDs cannot leak")
    }

    @MainActor
    func testRelayWorkspaceStoreResolvesFolderPathByWorkspaceID() {
        let store = RelayWorkspaceStore()
        store.adoptWorkspaceID("dir-komal-app", forPath: "/home/komal/app/")
        XCTAssertEqual(store.path(forWorkspaceID: "dir-komal-app"), "/home/komal/app")
        XCTAssertNil(store.path(forWorkspaceID: "dir-unknown"))
    }

    func testSidebarSessionSelectionMatchesRawSessionAndJobIDs() throws {
        let thread = try decodeCodexThread("""
        {
          "id": "019e46a3-aaaa-7000-8000-000000000099",
          "sessionId": "019e46a3-aaaa-7000-8000-000000000099",
          "workspaceId": "dir-app",
          "provider": "claude",
          "lastJobId": "job-99",
          "lastPrompt": "Check sidebar highlight"
        }
        """)
        let item = CodexThreadFeedItem(source: .thread(thread))
        XCTAssertTrue(RelayWorkspacesSidebar.matchesSessionSelection(item, selectedID: "019e46a3-aaaa-7000-8000-000000000099"))
        XCTAssertTrue(RelayWorkspacesSidebar.matchesSessionSelection(item, selectedID: "job-99"))
        XCTAssertTrue(RelayWorkspacesSidebar.matchesSessionSelection(item, selectedID: item.id))
        XCTAssertFalse(RelayWorkspacesSidebar.matchesSessionSelection(item, selectedID: "other-session"))
        XCTAssertFalse(RelayWorkspacesSidebar.matchesSessionSelection(item, selectedID: nil))
    }

    @MainActor
    func testOpenThread404ClearsStaleSessionIDWhilePreservingFolderScope() async throws {
        let thread = try decodeCodexThread("""
        {
          "id": "019e46a3-bbbb-7000-8000-000000000001",
          "sessionId": "019e46a3-bbbb-7000-8000-000000000001",
          "workspaceId": "dir-app",
          "workspaceName": "App",
          "provider": "claude",
          "lastPrompt": "Old sidebar chat",
          "lastResult": "Cached preview"
        }
        """)
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "dir-app",
            workspacePath: "/home/komal/app",
            fetchThreadDetail: { _, _, _ in
                throw CodexClientError.httpFailure(404, "thread not found")
            }
        )

        await model.openThread(thread)

        XCTAssertNil(model.nativeSessionID, "A 404 thread must clear its dead session ID so follow-ups start fresh")
        XCTAssertNil(model.watchedSessionID, "A 404 thread must not keep polling every 2 seconds")
        XCTAssertEqual(model.workspaceID, "dir-app")
        XCTAssertEqual(model.messages.first?.text, "Old sidebar chat")
        XCTAssertEqual(
            model.errorMessage,
            "This conversation is no longer on this machine. Send a message to start a fresh chat in this folder."
        )
    }

    @MainActor
    func testOpenThreadBeforeBootstrapRestoresExactThreadModelWhenModelsArrive() async throws {
        let descriptors = try decodeCodexModels("""
        [
          { "id": "claude-code-default", "label": "Claude Code", "provider": "claude", "modes": ["task"], "effortLevels": ["low", "medium", "high", "xhigh"] },
          { "id": "claude-code-opus", "label": "Claude Code · Opus", "provider": "claude", "modes": ["task"], "taskModel": "opus", "effortLevels": ["low", "medium", "high", "xhigh"] }
        ]
        """)
        let detail = try CodexClient.makeDecoder().decode(CodexThreadDetail.self, from: Data("""
        {
          "thread": {
            "id": "019e46a3-cccc-7000-8000-000000000001",
            "sessionId": "019e46a3-cccc-7000-8000-000000000001",
            "workspaceId": "dir-app",
            "provider": "claude",
            "model": "opus",
            "lastPrompt": "Refactor parser"
          },
          "messages": [
            { "role": "user", "text": "Refactor parser" }
          ],
          "jobs": [
            { "id": "job-opus", "status": "succeeded", "provider": "claude", "model": "opus", "reasoningEffort": "xhigh" }
          ]
        }
        """.utf8))
        let (suite, defaults) = try reasoningDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "dir-app",
            workspacePath: "/home/komal/app",
            fetchModels: { descriptors },
            fetchThreadDetail: { _, _, _ in detail },
            effortDefaults: defaults
        )

        // Sidebar opens the thread before bootstrap() has populated models.
        await model.openThread(detail.thread)
        XCTAssertNil(model.selectedChoice)

        // When bootstrap's model list lands, the thread's exact model & effort restore.
        await model.refreshModels()
        XCTAssertEqual(model.selectedChoice?.model.id, "claude-code-opus")
        XCTAssertEqual(model.effectiveEffort, .xhigh)
    }

    @MainActor
    func testSendCurrentPromptRefreshesModelsWhenEmptyBeforeSending() async throws {
        let descriptors = try decodeCodexModels("""
        [
          { "id": "codex-cli", "label": "Codex", "provider": "codex", "modes": ["task"] }
        ]
        """)
        let createdResponse = try CodexClient.makeDecoder().decode(CodexCreateJobResponse.self, from: Data("""
        {
          "id": "job-sent-1",
          "status": "queued",
          "job": {
            "id": "job-sent-1",
            "status": "queued",
            "workspaceId": "dir-app",
            "provider": "codex",
            "prompt": "Run tests"
          }
        }
        """.utf8))
        var submittedRequests: [CodexCreateJobRequest] = []
        let emptyPage = try CodexClient.makeDecoder().decode(
            RelayTimelinePage.self,
            from: Data(#"{"events":[],"next":0,"complete":true}"#.utf8)
        )
        let offlineLive = RelayChatLiveSource(
            jobEvents: { _, _, _, _ in AsyncThrowingStream { $0.finish() } },
            timelinePage: { _, _ in emptyPage },
            chatEvents: { _ in AsyncThrowingStream { $0.finish() } },
            history: { _ in ([], []) },
            pendingApprovals: { [] },
            pause: { _ in }
        )
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: "dir-app",
            workspacePath: "/home/komal/app",
            fetchModels: { descriptors },
            submitJob: { request in
                submittedRequests.append(request)
                return createdResponse
            },
            live: offlineLive
        )
        model.prompt = "Run tests"
        await model.sendCurrentPrompt()

        XCTAssertEqual(submittedRequests.count, 1)
        XCTAssertEqual(submittedRequests.first?.workspaceId, "dir-app")
        XCTAssertEqual(model.selectedChoice?.model.id, "codex-cli")
        XCTAssertTrue(model.prompt.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testEnsureWorkspaceRegistered404FlagsMissingFolderWithCleanMessage() async throws {
        let descriptors = try decodeCodexModels("""
        [
          { "id": "codex-cli", "label": "Codex", "provider": "codex", "modes": ["task"] }
        ]
        """)
        let model = RelayChatViewModel(
            client: makeOfflineCodexClient(),
            workspaceID: nil,
            workspacePath: "/home/komal/deleted-worktree",
            fetchModels: { descriptors },
            selectWorkspace: { _ in
                throw CodexClientError.httpFailure(404, "workspace directory was not found")
            }
        )
        await model.refreshModels()
        model.prompt = "Check status"
        await model.sendCurrentPrompt()

        XCTAssertTrue(model.workspaceFolderMissing)
        XCTAssertEqual(
            model.errorMessage,
            "That folder no longer exists on this machine. Choose another folder to run this."
        )
        XCTAssertEqual(model.prompt, "Check status", "A missing-folder failure must keep the user's draft intact")
    }
}

/// Loads app sources for design-rule tests that grep Swift files on disk.
///
/// Locally, `#filePath` next to `POCVaultTests/` resolves into the project tree.
/// On Xcode Cloud the clone path is often unavailable to the test runner even when
/// `#filePath` points at `/Volumes/workspace/repository/...`, which is why TestFlight
/// was failing with NSCocoaErrorDomain 260 — not because those files were deleted.
/// Try the usual relatives, then CI env roots; skip instead of failing the ship build.
enum AppSourceFixture {
    static func load(
        _ relativeUnderProject: String,
        probeFile: String = #filePath
    ) throws -> String {
        var candidates: [String] = [
            URL(fileURLWithPath: probeFile)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(relativeUnderProject)
                .path
        ]

        if let repo = ProcessInfo.processInfo.environment["CI_PRIMARY_REPOSITORY_PATH"], !repo.isEmpty {
            candidates.append(
                URL(fileURLWithPath: repo)
                    .appendingPathComponent("ios/POCVault")
                    .appendingPathComponent(relativeUnderProject)
                    .path
            )
        }
        if let srcRoot = ProcessInfo.processInfo.environment["SRCROOT"], !srcRoot.isEmpty {
            candidates.append(
                URL(fileURLWithPath: srcRoot)
                    .appendingPathComponent(relativeUnderProject)
                    .path
            )
        }

        for path in candidates where FileManager.default.isReadableFile(atPath: path) {
            return try String(contentsOfFile: path, encoding: .utf8)
        }

        throw XCTSkip(
            "App source unavailable (\(relativeUnderProject)); skipped when the checkout is not readable at test runtime"
        )
    }
}

/// The transcript lane: how a turn is drawn from its timeline and how the list
/// follows new content.
final class RelayTranscriptViewTests: XCTestCase {
    private func geometry(content: CGFloat, offset: CGFloat, viewport: CGFloat = 700, insetBottom: CGFloat = 100) -> RelayScrollFollow.Geometry {
        RelayScrollFollow.Geometry(
            contentHeight: content,
            viewportHeight: viewport,
            offsetY: offset,
            insetTop: 0,
            insetBottom: insetBottom
        )
    }

    func testFollowKeepsAReaderAtTheBottomPinnedAsContentGrows() {
        let follow = RelayScrollFollow()
        XCTAssertTrue(follow.isFollowing)
        // 2000 of content, 100 of composer inset, 700 of viewport: the end is 1400.
        XCTAssertEqual(geometry(content: 2000, offset: 1400).bottomOffsetY, 1400)
        XCTAssertNil(follow.correction(for: geometry(content: 2000, offset: 1400), readerIsTouching: false))
        // A streamed line adds 40pt: follow it.
        XCTAssertEqual(follow.correction(for: geometry(content: 2040, offset: 1400), readerIsTouching: false), 1440)
        // The keyboard takes 300pt of the viewport: stay on the last line.
        XCTAssertEqual(
            follow.correction(for: geometry(content: 2000, offset: 1400, insetBottom: 400), readerIsTouching: false),
            1700
        )
    }

    func testScrollingUpStopsTheFollowAndNothingPullsTheReaderBack() {
        var follow = RelayScrollFollow()
        follow.readerScrolled(to: geometry(content: 2000, offset: 900))
        XCTAssertFalse(follow.isFollowing)
        // Tokens, a finishing job, the keyboard: none of them move the list now.
        XCTAssertNil(follow.correction(for: geometry(content: 2400, offset: 900), readerIsTouching: false))
        XCTAssertNil(follow.correction(for: geometry(content: 2400, offset: 900, insetBottom: 400), readerIsTouching: false))

        // Scrolling back to within reach of the end resumes it.
        follow.readerScrolled(to: geometry(content: 2400, offset: 1800 - RelayScrollFollow.threshold))
        XCTAssertTrue(follow.isFollowing)

        // So does the jump button, from anywhere.
        follow.readerScrolled(to: geometry(content: 2400, offset: 0))
        XCTAssertFalse(follow.isFollowing)
        follow.resume()
        XCTAssertEqual(follow.correction(for: geometry(content: 2400, offset: 0), readerIsTouching: false), 1800)
    }

    func testFollowNeverMovesTheListUnderAFingerAndRestsShortContentAtTheTop() {
        let follow = RelayScrollFollow()
        XCTAssertNil(follow.correction(for: geometry(content: 2040, offset: 1400), readerIsTouching: true))

        // Content shorter than the viewport has no bottom to scroll to.
        let short = geometry(content: 300, offset: 0)
        XCTAssertEqual(short.bottomOffsetY, 0)
        XCTAssertEqual(short.distanceFromBottom, 0)
        XCTAssertNil(follow.correction(for: short, readerIsTouching: false))

        // Pulling short content down to refresh is not leaving the end.
        var pulled = RelayScrollFollow()
        pulled.readerScrolled(to: geometry(content: 300, offset: -120))
        XCTAssertTrue(pulled.isFollowing)

        // Overscroll past the end still counts as being at the bottom.
        var bounced = RelayScrollFollow()
        bounced.readerScrolled(to: geometry(content: 2000, offset: 1460))
        XCTAssertTrue(bounced.isFollowing)
    }

    private func timeline(_ events: [RelayTimelineEvent]) -> RelayTimeline {
        var timeline = RelayTimeline()
        for event in events { timeline.apply(event) }
        return timeline
    }

    func testARunningStepIsALiveRowNotPartOfTheSentenceUntilItFinishes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var timeline = timeline([
            .step(RelayStepPatch(id: "s1", kind: .read, title: "Read", summary: "pricing.ts", status: .done)),
            .step(RelayStepPatch(id: "s2", kind: .command, title: "Bash", summary: "Run the pricing tests", status: .running, startedAt: start)),
        ])
        let block = try XCTUnwrap(timeline.blocks.first)

        let live = timeline.countedSteps(in: block, isActive: true)
        XCTAssertEqual(RelayTimeline.summary(of: live), "Read: pricing.ts")
        XCTAssertEqual(timeline.runningSteps.map(\.id), ["s2"])
        XCTAssertEqual(timeline.runningSteps.first?.statusWord, "Running")
        XCTAssertEqual(timeline.runningSteps.first?.liveDetail, "Run the pricing tests")

        timeline.apply(.step(RelayStepPatch(id: "s2", status: .failed, endedAt: start.addingTimeInterval(6), exitCode: 1)))
        let finished = timeline.countedSteps(in: block, isActive: true)
        XCTAssertEqual(RelayTimeline.summary(of: finished), "Read a file, ran a command")
        XCTAssertEqual(finished.filter { $0.status == .failed }.count, 1)
        XCTAssertEqual(finished.last?.finishedDurationLabel, "6s")

        // A finished job counts every step, even one its machine never closed.
        var unsettled = self.timeline([
            .step(RelayStepPatch(id: "s1", kind: .command, title: "Bash", status: .running)),
        ])
        let only = try XCTUnwrap(unsettled.blocks.first)
        XCTAssertTrue(unsettled.countedSteps(in: only, isActive: true).isEmpty)
        XCTAssertEqual(unsettled.countedSteps(in: only, isActive: false).count, 1)
        unsettled.settle(as: .cancelled)
        XCTAssertEqual(unsettled.countedSteps(in: only, isActive: true).count, 1)
    }

    func testThinkingRowsShowTheThoughtNotTheirTitleAndTrailingProseIsTracked() {
        var timeline = timeline([
            .step(RelayStepPatch(id: "r1", kind: .reasoning, title: "Thinking", status: .running)),
            .stepDelta(id: "r1", output: "The bug is in the tax line.\nChecking the rounding helper."),
        ])
        let thinking = timeline.step("r1")
        XCTAssertEqual(thinking?.liveDetail, "Checking the rounding helper.")
        XCTAssertEqual(thinking?.rowSummary.text, "The bug is in the tax line.")
        XCTAssertNil(timeline.trailingProseLength)

        timeline.apply(.text(id: "t1", delta: "Looking."))
        XCTAssertEqual(timeline.trailingProseLength, 8)

        // A step whose only description is its own status word says nothing twice.
        let bare = RelayStep(
            id: "x", kind: .tool, title: "Working", summary: nil, status: .running, parentID: nil,
            startedAt: nil, endedAt: nil, input: RelayStepInput(), output: "", outputTruncated: false,
            exitCode: nil, error: nil
        )
        XCTAssertNil(bare.liveDetail)
        XCTAssertNil(bare.finishedDurationLabel)
    }

    func testConsecutiveAgentItemsFormOneTurnWithOneByline() {
        let items = [
            RelayConversationItem(id: "u1", role: .user, text: "Fix it", provider: .claude),
            RelayConversationItem(id: "a1", role: .assistant, text: "Looking.", provider: .claude),
            RelayConversationItem(id: "a2", role: .assistant, text: "Fixed.", provider: .claude),
            RelayConversationItem(id: "u2", role: .user, text: "Thanks", provider: .claude),
            RelayConversationItem(id: "a3", role: .assistant, text: "Welcome.", provider: .claude),
            RelayConversationItem(id: "a4", role: .assistant, text: "Second opinion.", provider: .codex),
            RelayConversationItem(id: "s1", role: .status, text: "Failed", provider: .codex),
        ]
        XCTAssertEqual(RelayTranscriptLayout.continuationIDs(in: items), ["a2"])
    }

    func testStepSheetGrowsWithItsContentThenScrolls() {
        let small = RelayActivitySheetStyle.detentHeight(content: 200, screen: 874)
        XCTAssertEqual(small, RelayActivitySheetStyle.headerHeight + 200)
        XCTAssertEqual(RelayActivitySheetStyle.detentHeight(content: 4000, screen: 874), (874 * 0.7).rounded())
    }

    func testMarkdownParseIsReusedAcrossBodyPasses() {
        let memo = RelayMarkdownMemo<[CodexMarkdownSegment]>()
        var parses = 0
        let parse: (String) -> [CodexMarkdownSegment] = { text in
            parses += 1
            return CodexMarkdownParser.segments(from: text)
        }
        _ = memo.value(for: "One paragraph.", parse)
        _ = memo.value(for: "One paragraph.", parse)
        XCTAssertEqual(parses, 1)
        _ = memo.value(for: "One paragraph. More.", parse)
        XCTAssertEqual(parses, 2)

        // The inline pass is cached by paragraph: same text, same result.
        XCTAssertEqual(
            CodexInlineMarkdown.attributed("Open `pricing.ts` at http://localhost:3000/lab"),
            CodexInlineMarkdown.attributed("Open `pricing.ts` at http://localhost:3000/lab")
        )
    }

    func testTranscriptFollowsScrollGeometryNotModelChanges() throws {
        let chat = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let list = try snippet(in: chat, from: "private var messageList: some View", to: "private func transcriptRow")

        // Nothing in the list scrolls because the model changed: no onChange
        // of the messages scrolls it. The one scrollTo is the fallback's, used
        // only while the backing scroll view has not been found.
        XCTAssertFalse(chat.contains("streamingTextLength"))
        XCTAssertEqual(list.components(separatedBy: "proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)").count - 1, 2)
        XCTAssertTrue(list.contains("scroller.fallbackScroll = { animated in"))
        XCTAssertTrue(list.contains(".onChange(of: frame) { _, frame in scroller.measured(content: frame) }"))
        XCTAssertTrue(list.contains("Color.clear.frame(height: 1).id(Self.bottomAnchor)"))
        XCTAssertTrue(list.contains("RelayScrollViewFinder(scroller: scroller)"))
        XCTAssertTrue(list.contains("scroller.viewportChanged()"))
        XCTAssertTrue(list.contains(".onChange(of: viewModel.messages.first?.id) { _, _ in scroller.land() }"))

        // The jump button exists exactly while the reader is away from the end,
        // for jobs as much as for chat streams.
        XCTAssertTrue(list.contains("if !scroller.isAtBottom {"))
        XCTAssertTrue(list.contains("RelayJumpToLatestButton { scroller.jumpToLatest() }"))
        XCTAssertTrue(list.contains(".overlay(alignment: .bottom)"))
        XCTAssertFalse(list.contains("viewModel.isStreaming"))

        // Sending returns to the end; the keyboard and refresh contracts survive.
        let send = try snippet(in: chat, from: "private func sendPrompt()", to: "private func presentAIDataConsent(")
        XCTAssertTrue(send.contains("scroller.jumpToLatest()"))
        XCTAssertTrue(list.contains(".scrollDismissesKeyboard(.interactively)"))
        XCTAssertTrue(list.contains(".refreshable"))

        // The header is opaque with a fade, so text never shows through the title.
        XCTAssertTrue(chat.contains(".background(theme.surface0.ignoresSafeArea(edges: .top))"))
        XCTAssertTrue(chat.contains(".frame(height: Self.headerFade)"))

        let scroller = try AppSourceFixture.load("POCVault/Views/RelayTranscriptViews.swift")
        XCTAssertTrue(scroller.contains("scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating"))
        XCTAssertTrue(scroller.contains("guard !isAttached, viewportHeight > 0 else { return }"))
        XCTAssertFalse(scroller.contains("onScrollGeometryChange"), "iOS 17 is the deployment target")
    }

    func testATurnWithATimelineIsDrawnFromItsBlocksAndTheCardIsTheFallback() throws {
        let chat = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        let row = try snippet(in: chat, from: "private func transcriptRow", to: "private static let turnSpacing")
        XCTAssertTrue(row.contains("if let timeline = viewModel.timeline(forJobID: job.id) {"))
        XCTAssertTrue(row.contains("RelayJobTurn("))
        XCTAssertTrue(row.contains("hidesAnswer: item.hidesJobAnswer"))
        XCTAssertTrue(row.contains("RelayJobCard("))
        XCTAssertTrue(row.contains("liveTail: viewModel.liveJobTails[job.id]"))
        XCTAssertTrue(row.contains(".equatable()"))

        let turn = try snippet(in: chat, from: "private struct RelayJobTurn", to: "private struct RelayJobCard")
        XCTAssertTrue(turn.contains("RelayTimelineBlocks("))
        XCTAssertTrue(turn.contains("RelayJobArtifacts("))
        XCTAssertTrue(turn.contains("RelayAppPreviewNotice"))
        XCTAssertTrue(turn.contains("RelayTurnFooter("))
        XCTAssertTrue(turn.contains("case .waitingForApproval: return \"Waiting\""))

        // History: the steps before a message sit above its prose.
        let bubble = try snippet(in: chat, from: "struct RelayChatBubble", to: "private struct RelayDraftAttachmentStrip")
        XCTAssertTrue(bubble.contains("if let timeline = item.historyTimeline {"))
        XCTAssertTrue(bubble.contains("RelayTimelineBlocks("))

        let rows = try AppSourceFixture.load("POCVault/Views/RelayTranscriptViews.swift")
        XCTAssertTrue(rows.contains("static let maxLiveRows = 3"))
        XCTAssertTrue(rows.contains("idleWord = \"Working\""))
        XCTAssertTrue(rows.contains("static let activityRowHeight: CGFloat = 44"))
        XCTAssertTrue(rows.contains("static let liveRowHeight: CGFloat = 60"))
        // An approval parked on the job sits inside its turn, under "Waiting".
        XCTAssertTrue(turn.contains("ForEach(approvals) { approval in"))
        XCTAssertTrue(row.contains("approvals: approvals"))
        XCTAssertTrue(rows.contains("Button(action: onFullLog)"))
        XCTAssertTrue(rows.contains("Text(\"Activity\")"))
        XCTAssertTrue(rows.contains("Button(isCancelling ? \"Stopping…\" : \"Stop\", action: onCancel)"))
    }

    func testTranscriptStatusIsTypographicAndSheetsShareTheComposerChrome() throws {
        let files = [
            "POCVault/Views/RelayTranscriptViews.swift",
            "POCVault/Views/RelayActivitySheets.swift",
            "POCVault/Views/RelayApprovalCard.swift",
        ]
        for file in files {
            let source = try AppSourceFixture.load(file)
            XCTAssertFalse(source.contains("Circle().fill(AppTheme.status"), file)
            XCTAssertFalse(source.contains("checkmark.circle.fill"), file)
            XCTAssertFalse(source.contains("play.fill"), file)
            if !file.contains("RelayActivitySheets") {
                XCTAssertFalse(source.contains("ProgressView"), file)
            }
            XCTAssertFalse(source.contains("Color.green"), file)
            XCTAssertFalse(source.contains("Color.red"), file)
        }
        // The chat's three-dot typing indicator is gone with them.
        XCTAssertFalse(try AppSourceFixture.load("POCVault/Views/RelayChatView.swift").contains("RelayTypingDots"))

        let sheets = try AppSourceFixture.load("POCVault/Views/RelayActivitySheets.swift")
        // Read at use, so a theme change reaches the sheet; a `static let` froze
        // whichever theme was active the first time a sheet opened.
        XCTAssertTrue(sheets.contains("static var ground: Color { AppTheme.bgCanvas }"))
        XCTAssertTrue(sheets.contains("static let cornerRadius: CGFloat = 28"))
        XCTAssertTrue(sheets.contains(".presentationDragIndicator(.visible)"))
        XCTAssertTrue(sheets.contains(".presentationDetents([.fraction(0.6), .large])"))
        XCTAssertTrue(sheets.contains("RelayToolbarIconButton("))
        XCTAssertTrue(sheets.contains(".preferredColorScheme(theme.colorScheme)"))
        XCTAssertFalse(sheets.contains("NavigationStack"))
        XCTAssertFalse(sheets.contains("Button(\"Done\")"))
        // The sheet reads the live timeline, so an open step keeps updating.
        XCTAssertTrue(sheets.contains("viewModel.timeline(forJobID: id)"))

        let approval = try AppSourceFixture.load("POCVault/Views/RelayApprovalCard.swift")
        XCTAssertTrue(approval.contains(".buttonStyle(RelayApprovalButtonStyle(isPrimary: false))"))
        XCTAssertTrue(approval.contains(".buttonStyle(RelayApprovalButtonStyle(isPrimary: true))"))
        XCTAssertTrue(approval.contains(".background(isPrimary ? theme.accent : theme.surface3, in: Capsule())"))
        // The one thing in the transcript waiting on you is raised as a card,
        // its label and edge in the attention colour.
        XCTAssertTrue(approval.contains(".strokeBorder(theme.statusWarning.opacity(0.35), lineWidth: 1)"))
        XCTAssertTrue(approval.contains("Text(approval.isQuestion ? \"Needs your answer\" : \"Needs approval\")"))
        XCTAssertTrue(approval.contains(".foregroundStyle(theme.statusWarning)"))
        XCTAssertFalse(approval.contains(".borderedProminent"))
        XCTAssertFalse(approval.contains(".frame(width: 3)"))
    }

    func testFallbackFollowsOnSwiftUIMeasurementsAlone() {
        var follow = RelayScrollFollow()
        func measure(_ content: CGFloat, _ offset: CGFloat, viewport: CGFloat = 700) -> RelayScrollFollow.Geometry {
            RelayScrollFollow.Geometry(contentHeight: content, viewportHeight: viewport, offsetY: offset)
        }
        // First measurement of a tall conversation: land at its end.
        XCTAssertTrue(follow.observe(measure(2000, 0), after: nil))
        // The pin moved the offset; that is not the reader leaving.
        XCTAssertFalse(follow.observe(measure(2000, 1300), after: measure(2000, 0)))
        XCTAssertTrue(follow.isFollowing)
        // Content grows under a reader at the end: pin again.
        XCTAssertTrue(follow.observe(measure(2040, 1300), after: measure(2000, 1300)))
        // The keyboard shrinks the viewport: pin again.
        XCTAssertTrue(follow.observe(measure(2040, 1340, viewport: 400), after: measure(2040, 1340)))
        // The reader scrolls up: stop, and stay stopped while content grows.
        XCTAssertFalse(follow.observe(measure(2040, 900), after: measure(2040, 1340)))
        XCTAssertFalse(follow.isFollowing)
        XCTAssertFalse(follow.observe(measure(2400, 900), after: measure(2040, 900)))
        // Lazy rows being measured while they scroll (offset and height both
        // move) is still the reader, never a reason to pull them back.
        XCTAssertFalse(follow.observe(measure(2500, 700), after: measure(2400, 900)))
        // Back at the end: following again.
        XCTAssertFalse(follow.observe(measure(2500, 1800), after: measure(2500, 700)))
        XCTAssertTrue(follow.isFollowing)
        // Nothing to pin when already there.
        XCTAssertFalse(follow.observe(measure(300, 0), after: measure(280, 0)))
    }

    func testStepDetailFollowsWhatTheStepCarriesNotItsKind() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // Codex runs a read through a shell: it has a command, output and an exit code.
        let shellRead = RelayStep(
            id: "s1", kind: .read, title: "Read", summary: "pricing.ts", status: .failed, parentID: nil,
            startedAt: start, endedAt: start.addingTimeInterval(3.1),
            input: {
                var input = RelayStepInput()
                input.path = "/work/src/pricing.ts"
                input.command = "sed -n 1,40p src/pricing.ts"
                return input
            }(),
            output: "\n  export function roundPrice\n", outputTruncated: true, exitCode: 2, error: nil
        )
        let sections = shellRead.detailSections
        XCTAssertEqual(sections.map(\.title), ["Path", "Command", "Output"])
        XCTAssertEqual(sections[1].trailing, .duration)
        XCTAssertEqual(sections[2].trailing, .exit(2))
        XCTAssertEqual(sections[2].content, .output("  export function roundPrice"))
        XCTAssertEqual(shellRead.finishedDurationLabel, "3.1s")
        XCTAssertEqual(shellRead.rowSummary.text, "pricing.ts")
        XCTAssertTrue(shellRead.rowSummary.isCode)
        XCTAssertTrue(shellRead.hasDetail)

        // A step's first event often carries only its title.
        let bare = RelayStep(
            id: "s2", kind: .command, title: "Bash", summary: nil, status: .running, parentID: nil,
            startedAt: start, endedAt: nil, input: RelayStepInput(), output: "", outputTruncated: false,
            exitCode: nil, error: nil
        )
        XCTAssertEqual(bare.liveDetail, "Bash")
        XCTAssertTrue(bare.detailSections.isEmpty)
        XCTAssertFalse(bare.hasDetail)

        // An edit's diff, in one ink with its counts on the label.
        var edit = bare
        edit.kind = .edit
        edit.status = .done
        edit.input.path = "/work/src/pricing.ts"
        edit.input.diff = "--- a/pricing.ts\n+++ b/pricing.ts\n fn() {\n-  floor\n+  round\n }"
        let diff = try XCTUnwrap(edit.detailSections.last)
        XCTAssertEqual(diff.title, "Diff")
        XCTAssertEqual(diff.trailing, .text("+1 −1"))
        XCTAssertEqual(diff.content, .diff([
            RelayDiffLine(kind: .context, text: "fn() {"),
            RelayDiffLine(kind: .removed, text: "  floor"),
            RelayDiffLine(kind: .added, text: "  round"),
            RelayDiffLine(kind: .context, text: "}"),
        ]))
    }

    func testThinkingWithNoTextOpensNothing() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var timeline = timeline([
            .step(RelayStepPatch(id: "r1", kind: .reasoning, title: "Thinking", status: .done, startedAt: start, endedAt: start.addingTimeInterval(4))),
            .text(id: "t1", delta: "Looking."),
            .step(RelayStepPatch(id: "r2", kind: .reasoning, title: "Thinking", status: .done)),
            .step(RelayStepPatch(id: "s1", kind: .read, title: "Read", status: .done, input: {
                var input = RelayStepInput()
                input.path = "/work/a.ts"
                return input
            }())),
        ])
        XCTAssertEqual(timeline.step("r1")?.hasDetail, false)
        let rows = timeline.transcriptRows(isActive: false)
        XCTAssertEqual(rows.map(\.id), ["activity-r1", "prose-t1", "activity-r2"])
        // A sentence with nothing behind it is a plain line; one with a real step opens.
        XCTAssertEqual(rows[0].content, .activity(summary: "Thought for 4s", failedCount: 0, opens: false))
        XCTAssertEqual(rows[2].content, .activity(summary: "Thought, read a file", failedCount: 0, opens: true))
        XCTAssertFalse(rows[2].followsActivity)

        timeline.apply(.stepDelta(id: "r1", output: "The tax line."))
        XCTAssertEqual(timeline.step("r1")?.hasDetail, true)
        XCTAssertEqual(timeline.transcriptRows(isActive: false)[0].content, .activity(summary: "Thought for 4s", failedCount: 0, opens: true))

        XCTAssertEqual(CodexJobStatus.succeeded.outcomeWord, "Done")
        XCTAssertEqual(CodexJobStatus.canceled.outcomeWord, "Stopped")
        XCTAssertNil(CodexJobStatus.running.outcomeWord)
        XCTAssertTrue(CodexJobStatus.failed.didFail)
    }

    func testAnEmptyConversationOffersASimpleWelcomeAboveTheComposer() throws {
        let chat = try AppSourceFixture.load("POCVault/Views/RelayChatView.swift")
        // A new chat has a simple welcome and composer, without a dashboard.
        XCTAssertFalse(chat.contains("RelayEmptyConversation"))
        XCTAssertTrue(chat.contains("Start a conversation"))
        XCTAssertFalse(chat.contains("Run a task"))
        XCTAssertFalse(chat.contains("Stream a reply scoped to this folder."))
        XCTAssertFalse(chat.contains("Queue an agent job in this folder."))

        // The empty list still loads, refreshes and dismisses the keyboard.
        let list = try snippet(in: chat, from: "private var messageList: some View", to: "private func transcriptRow")
        XCTAssertTrue(list.contains("ProgressView(\"Loading conversation…\")"))
        XCTAssertTrue(list.contains(".refreshable"))
        XCTAssertNotNil(chat.range(of: #"if isEmptyConversation \{\s+welcomeCanvas"#, options: .regularExpression))
        XCTAssertTrue(chat.contains(".contentShape(Rectangle())\n                    .simultaneousGesture(keyboardDismissTap)"))
    }

    func testNothingInTheTranscriptScrollsSideways() throws {
        // The conversation transcript itself wraps cleanly without sideways scroll;
        // modal tool-detail inspection sheets (RelayActivitySheets) may horizontally
        // scroll wide syntax-highlighted diffs and shell commands inside their sheet.
        let files = [
            "POCVault/Rendering/RelayMarkdownViews.swift",
            "POCVault/Views/RelayTranscriptViews.swift",
            "POCVault/Views/RelayApprovalCard.swift",
        ]
        for file in files {
            let source = try AppSourceFixture.load(file)
            // Code, commands, paths, diffs and output wrap inside their block;
            // one-line rows truncate.
            XCTAssertFalse(source.contains("ScrollView(.horizontal"), file)
            XCTAssertFalse(source.contains(".fixedSize(horizontal: true"), file)
        }
        let rows = try AppSourceFixture.load("POCVault/Views/RelayTranscriptViews.swift")
        XCTAssertTrue(rows.contains(".truncationMode(.tail)"))
    }

    /// Fails rather than skips: a renamed marker must not silently drop a contract.
    private func snippet(in source: String, from startMarker: String, to endMarker: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: startMarker), "Missing marker: \(startMarker)")
        let end = try XCTUnwrap(
            source.range(of: endMarker, range: start.upperBound..<source.endIndex),
            "Missing marker: \(endMarker)"
        )
        return String(source[start.lowerBound..<end.lowerBound])
    }
}
