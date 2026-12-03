import XCTest
@testable import POCVault

/// Car mode reads the chat's own state; these pin what it shows and says.
final class RelayCarModeTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Status

    func testAnEmptyChatIsReady() {
        let status = make([])
        XCTAssertEqual(status.kind, .ready)
        XCTAssertEqual(status.headline, "Ready")
    }

    func testARunningJobShowsTheLiveStepAndCountsOnlyFinishedOnes() throws {
        let job = try decodeJob(["id": "j1", "status": "running", "provider": "claude",
                                 "startedAt": "2027-01-15T08:00:00Z"])
        let line = timeline([
            .step(RelayStepPatch(id: "s1", kind: .read, title: "Read", summary: "pricing.ts", status: .done)),
            .step(RelayStepPatch(id: "s2", kind: .command, title: "Bash", summary: "Run the pricing tests",
                                 status: .running, startedAt: start)),
        ])
        let status = make([
            RelayConversationItem(id: "u1", role: .user, text: "Fix pricing", provider: .claude),
            RelayConversationItem(id: "j1", role: .job, text: "", provider: .claude, job: job),
        ], timelines: ["j1": line])

        XCTAssertEqual(status.kind, .working)
        XCTAssertEqual(status.headline, "Working")
        XCTAssertEqual(status.detail, "Running: Run the pricing tests")
        XCTAssertEqual(status.progress, "Read: pricing.ts")
        XCTAssertEqual(status.startedAt, job.startedAt)
    }

    func testAWorkingRunListsWhatItDidItsTasksAndItsLatestWords() throws {
        let job = try decodeJob(["id": "j1", "status": "running", "provider": "claude"])
        var plan = RelayStepInput()
        plan.items = [
            RelayTodoItem(text: "Read the pricing code", status: "completed"),
            RelayTodoItem(text: "Fix the rounding bug", status: "in_progress"),
            RelayTodoItem(text: "Run the tests", status: "pending"),
        ]
        let line = timeline([
            .step(RelayStepPatch(id: "r0", kind: .reasoning, title: "Thinking", status: .done)),
            .step(RelayStepPatch(id: "t0", kind: .todo, title: "Plan", status: .done, input: plan)),
            .step(RelayStepPatch(id: "s1", kind: .read, title: "Read", summary: "src/pricing.ts", status: .done)),
            .step(RelayStepPatch(id: "s2", kind: .search, title: "Search", summary: "roundPrice", status: .done)),
            .text(id: "p1", delta: "Found it: roundPrice floors instead of rounding."),
            .step(RelayStepPatch(id: "s3", kind: .edit, title: "Edit", summary: "src/pricing.ts", status: .running)),
        ])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)], timelines: ["j1": line])

        XCTAssertEqual(status.agent, .claude)
        XCTAssertEqual(status.current?.verb, "Editing")
        XCTAssertEqual(status.current?.detail, "src/pricing.ts")
        XCTAssertEqual(status.detail, "Editing: src/pricing.ts")
        // Thinking and plan updates are how it works, not what it did.
        XCTAssertEqual(status.recent.map(\.verb), ["Read", "Searched"])
        XCTAssertEqual(status.recent.last?.detail, "roundPrice")
        XCTAssertEqual(status.tasks, RelayCarModeStatus.Tasks(done: 1, total: 3, current: "Fix the rounding bug"))
        XCTAssertEqual(status.message, "Found it: roundPrice floors instead of rounding.")
    }

    func testASendShowsWhatWasAsked() {
        let status = make([RelayConversationItem(id: "u1", role: .user, text: "Deploy the **site**")], isSending: true)
        XCTAssertEqual(status.kind, .sending)
        XCTAssertEqual(status.prompt, "Deploy the site")
    }

    func testAFinishedRunKnowsWhoRanItAndHowLongItTook() throws {
        let job = try decodeJob(["id": "j1", "status": "succeeded", "provider": "codex",
                                 "durationMs": 42_000, "result": "Shipped."])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)])
        XCTAssertEqual(status.kind, .done)
        XCTAssertEqual(status.agent, .codex)
        XCTAssertEqual(status.duration, 42)
        XCTAssertEqual(status.detail, "Shipped.")
    }

    func testARunningJobWithNoStepYetSaysItIsThinking() throws {
        let job = try decodeJob(["id": "j1", "status": "running", "provider": "codex"])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)])
        XCTAssertEqual(status.kind, .working)
        XCTAssertEqual(status.detail, "Thinking…")
        XCTAssertNil(status.progress)
    }

    func testAPendingApprovalWinsAndCarriesWhatItWouldRun() throws {
        let job = try decodeJob(["id": "j1", "status": "waiting_for_approval", "provider": "codex"])
        let approval = try decodeApproval(["id": "a1", "jobId": "j1", "provider": "codex", "kind": "command",
                                           "title": "Run the migration", "command": "npm run migrate",
                                           "status": "pending", "availableDecisions": ["accept", "decline"]])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)], approvals: [approval])

        XCTAssertEqual(status.kind, .needsApproval)
        XCTAssertEqual(status.headline, "Needs your OK")
        XCTAssertEqual(status.detail, "Run the migration")
        XCTAssertEqual(status.progress, "npm run migrate")
        XCTAssertEqual(status.approval?.id, "a1")
    }

    func testAParkedRunWhoseRequestHasNotLoadedOffersNoButtons() throws {
        let job = try decodeJob(["id": "j1", "status": "waiting_for_approval", "provider": "codex"])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)])
        XCTAssertEqual(status.kind, .needsApproval)
        XCTAssertNil(status.approval)
    }

    func testAQuestionIsSentBackToTheChatScreen() throws {
        let approval = try decodeApproval(["id": "q1", "jobId": "j1", "provider": "claude", "kind": "question",
                                           "title": "Claude has a question", "status": "pending",
                                           "availableDecisions": ["accept", "decline"],
                                           "questions": [["question": "Which database should I use?",
                                                          "options": [["label": "Postgres"], ["label": "SQLite"]]]]])
        let status = make([], approvals: [approval])
        XCTAssertEqual(status.kind, .needsAnswer)
        XCTAssertEqual(status.detail, "Which database should I use?")
        XCTAssertEqual(status.progress, "Exit car mode to answer it.")
    }

    func testAFinishedRunShowsTheAgentsLastWordsAsPlainText() throws {
        let job = try decodeJob(["id": "j1", "status": "succeeded", "provider": "claude"])
        let line = timeline([
            .text(id: "t1", delta: "Looking at it."),
            .step(RelayStepPatch(id: "s1", kind: .command, title: "Bash", summary: "npm test", status: .done)),
            .text(id: "t2", delta: "**Fixed** the rounding bug in `pricing.ts`. All 42 tests pass."),
        ])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)], timelines: ["j1": line])

        XCTAssertEqual(status.kind, .done)
        XCTAssertEqual(status.headline, "Done")
        XCTAssertEqual(status.detail, "Fixed the rounding bug in pricing.ts. All 42 tests pass.")
    }

    func testAFinishedRunWithItsAnswerInTheTurnAboveStillHasWords() throws {
        let job = try decodeJob(["id": "j1", "status": "succeeded", "provider": "claude"])
        let status = make([
            RelayConversationItem(id: "u1", role: .user, text: "Summarize", provider: .claude),
            RelayConversationItem(id: "a1", role: .assistant, text: "Three files changed.", provider: .claude),
            RelayConversationItem(id: "j1", role: .job, text: "", job: job, hidesJobAnswer: true),
        ])
        XCTAssertEqual(status.detail, "Three files changed.")
    }

    func testAFailedRunSaysWhy() throws {
        let job = try decodeJob(["id": "j1", "status": "failed", "provider": "codex",
                                 "errorMessage": "Codex is signed out on this machine."])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)])
        XCTAssertEqual(status.kind, .failed)
        XCTAssertEqual(status.headline, "Failed")
        XCTAssertEqual(status.detail, "Codex is signed out on this machine.")
    }

    func testASendOnItsWayIsShownBeforeTheRun() {
        XCTAssertEqual(make([], isSending: true).kind, .sending)
    }

    func testAStreamingChatReplyShowsItsNewestWords() {
        let reply = RelayConversationItem(id: "a1", role: .assistant, text: "Connection pooling keeps sockets open.",
                                          provider: .bedrock, isStreaming: true)
        let status = make([reply])
        XCTAssertEqual(status.kind, .working)
        XCTAssertEqual(status.detail, "Connection pooling keeps sockets open.")
    }

    // MARK: Announcements

    func testFinishingARunCarModeSawIsAnnounced() {
        let working = RelayCarModeStatus(kind: .working, headline: "Working", detail: "Running: npm test")
        let done = RelayCarModeStatus(kind: .done, headline: "Done",
                                      detail: "Fixed the bug. All tests pass. Also tidied the imports.")
        XCTAssertEqual(
            RelayCarModeStatus.announcement(from: working, to: done, agent: "Claude Code"),
            "Claude Code is done. Fixed the bug. All tests pass."
        )
    }

    func testAnOldConversationOpeningIsNotNews() {
        let done = RelayCarModeStatus(kind: .done, headline: "Done", detail: "Fixed.")
        XCTAssertNil(RelayCarModeStatus.announcement(from: .ready, to: done, agent: "Codex"))
        XCTAssertNil(RelayCarModeStatus.announcement(from: done, to: done, agent: "Codex"))
    }

    func testAnApprovalIsAnnouncedOnceItsRequestArrives() throws {
        let approval = try decodeApproval(["id": "a1", "jobId": "j1", "provider": "codex", "kind": "command",
                                           "title": "Delete the build folder", "status": "pending",
                                           "availableDecisions": ["accept", "decline"]])
        let parked = RelayCarModeStatus(kind: .needsApproval, headline: "Needs your OK", detail: "Loading what it wants to do…")
        let asked = RelayCarModeStatus(kind: .needsApproval, headline: "Needs your OK",
                                       detail: "Delete the build folder", approval: approval)
        let working = RelayCarModeStatus(kind: .working, headline: "Working", detail: nil)

        XCTAssertNil(RelayCarModeStatus.announcement(from: working, to: parked, agent: "Codex"))
        XCTAssertEqual(
            RelayCarModeStatus.announcement(from: parked, to: asked, agent: "Codex"),
            "Codex needs your OK. Delete the build folder"
        )
    }

    func testAFailureIsAnnouncedWithItsReason() {
        let working = RelayCarModeStatus(kind: .working, headline: "Working", detail: nil)
        let failed = RelayCarModeStatus(kind: .failed, headline: "Timed out", detail: "The run hit its time limit.")
        XCTAssertEqual(
            RelayCarModeStatus.announcement(from: working, to: failed, agent: "Codex"),
            "Codex timed out. The run hit its time limit."
        )
    }

    // MARK: Text

    func testMarkdownBecomesSentences() {
        let markdown = """
        ## Summary
        - Fixed **the** bug in [pricing](https://example.com/p)
        - Kept `snake_case_names` intact
        ```swift
        let x = 1
        ```
        Done!
        """
        XCTAssertEqual(
            RelayCarModeText.plain(markdown),
            "Summary. Fixed the bug in pricing. Kept snake_case_names intact. Done!"
        )
    }

    func testExcerptsEndOnASentenceOrAWord() {
        let text = "The tests pass now. I also renamed the helper so it reads better in the call sites."
        XCTAssertEqual(RelayCarModeText.excerpt(text, limit: 30), "The tests pass now.")
        XCTAssertEqual(RelayCarModeText.excerpt("one two three four five", limit: 12), "one two…")
        XCTAssertEqual(RelayCarModeText.tail("one two three four five", limit: 10), "…four five")
    }

    func testLatestWordsEndOnWholeSentences() {
        let said = "I read the module. roundPrice truncates with Math.floor. I'll fix that next."
        XCTAssertEqual(
            RelayCarModeText.lastSentences(said, limit: 60),
            "roundPrice truncates with Math.floor. I'll fix that next."
        )
        XCTAssertEqual(RelayCarModeText.lastSentences("Short.", limit: 60), "Short.")
        XCTAssertEqual(
            RelayCarModeText.sentences("Bumped to v1.2 today. Done!"),
            ["Bumped to v1.2 today.", "Done!"]
        )
    }

    func testASubagentStepSaysSubagentNotAgent() throws {
        let job = try decodeJob(["id": "j1", "status": "running", "provider": "claude"])
        let line = timeline([
            .step(RelayStepPatch(id: "a1", kind: .agent, title: "Task", summary: "Check the docs", status: .running)),
        ])
        let status = make([RelayConversationItem(id: "j1", role: .job, text: "", job: job)], timelines: ["j1": line])
        XCTAssertEqual(status.current?.verb, "Subagent")
        XCTAssertEqual(status.detail, "Subagent: Check the docs")
    }

    func testDictationStretchesJoinWithOneSpace() {
        XCTAssertEqual(RelaySpeechTranscriber.joined("Run the tests", " and fix them "), "Run the tests and fix them")
        XCTAssertEqual(RelaySpeechTranscriber.joined("", "Hello"), "Hello")
        XCTAssertEqual(RelaySpeechTranscriber.joined("Hello", ""), "Hello")
    }

    // MARK: Helpers

    private func make(
        _ messages: [RelayConversationItem],
        timelines: [String: RelayTimeline] = [:],
        approvals: [CodexApproval] = [],
        isSending: Bool = false
    ) -> RelayCarModeStatus {
        RelayCarModeStatus.make(
            messages: messages,
            timeline: { timelines[$0] },
            pendingApprovals: approvals,
            isSending: isSending
        )
    }

    private func timeline(_ events: [RelayTimelineEvent]) -> RelayTimeline {
        var timeline = RelayTimeline()
        for event in events { timeline.apply(event) }
        return timeline
    }

    private func decodeJob(_ object: [String: Any]) throws -> CodexJob {
        try CodexClient.makeDecoder().decode(CodexJob.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func decodeApproval(_ object: [String: Any]) throws -> CodexApproval {
        try CodexClient.makeDecoder().decode(CodexApproval.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
