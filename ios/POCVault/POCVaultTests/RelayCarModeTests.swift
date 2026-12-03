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
        // The live edit is not counted until it finishes.
        XCTAssertEqual(status.steps, 2)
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

    func testAnApprovalCarriesWhatTheAgentSaidBeforeAsking() throws {
        let approval = try decodeApproval(["id": "a1", "jobId": "j1", "provider": "codex", "kind": "command",
                                           "title": "Run a command", "command": "npm test -- pricing",
                                           "status": "pending", "availableDecisions": ["accept", "decline"]])
        let line = timeline([
            .text(id: "p1", delta: "I'll read the pricing module, then run its tests to see what fails."),
        ])
        let status = make([], timelines: ["j1": line], approvals: [approval])
        XCTAssertEqual(status.message, "I'll read the pricing module, then run its tests to see what fails.")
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

    func testAReplyStillArrivingShowsOnlyItsFinishedSentences() {
        let reply = RelayConversationItem(id: "a1", role: .assistant,
                                          text: "All 12 tests pass. The checklist still lists the fix as",
                                          provider: .bedrock, isStreaming: true)
        XCTAssertEqual(make([reply]).detail, "All 12 tests pass.")
        // Before a first sentence ends there is nothing else to show.
        XCTAssertEqual(RelayCarModeText.settled("The checklist still"), "The checklist still")
        XCTAssertEqual(RelayCarModeText.settled("Tests pass. Next, the callers:"), "Tests pass. Next, the callers:")
        XCTAssertEqual(RelayCarModeText.settled("Tests pass. It printed \"ok.\""), "Tests pass. It printed \"ok.\"")
    }

    // MARK: Narrator

    func testFinishingARunCarModeSawIsNews() {
        let working = RelayCarModeStatus(kind: .working, headline: "Working", detail: "Running: npm test")
        let done = RelayCarModeStatus(kind: .done, headline: "Done", detail: "Fixed the bug.")
        XCTAssertEqual(RelayCarNarration.moment(from: working, to: done), .done)
    }

    func testAnOldConversationOpeningIsNotNews() {
        let done = RelayCarModeStatus(kind: .done, headline: "Done", detail: "Fixed.")
        XCTAssertNil(RelayCarNarration.moment(from: .ready, to: done))
        XCTAssertNil(RelayCarNarration.moment(from: done, to: done))
    }

    func testAnApprovalIsNewsOnceItsRequestArrives() throws {
        let approval = try decodeApproval(["id": "a1", "jobId": "j1", "provider": "codex", "kind": "command",
                                           "title": "Delete the build folder", "status": "pending",
                                           "availableDecisions": ["accept", "decline"]])
        let parked = RelayCarModeStatus(kind: .needsApproval, headline: "Needs your OK", detail: "Loading what it wants to do…")
        let asked = RelayCarModeStatus(kind: .needsApproval, headline: "Needs your OK",
                                       detail: "Delete the build folder", approval: approval)
        let working = RelayCarModeStatus(kind: .working, headline: "Working", detail: nil)

        XCTAssertNil(RelayCarNarration.moment(from: working, to: parked))
        XCTAssertEqual(RelayCarNarration.moment(from: parked, to: asked), .needsApproval)
    }

    func testPlainUpdatesLeaveCommandsAndPathsOut() {
        var asking = RelayCarBrief(agent: "Codex", kind: .needsApproval)
        asking.request = "run npm test -- src/pricing.test.ts"
        XCTAssertEqual(
            RelayCarNarration.plainLine(for: .needsApproval, brief: asking),
            "Codex needs your OK to run a command. Approve or deny?"
        )

        var working = RelayCarBrief(agent: "Claude Code", kind: .working)
        working.now = "Editing src/pricing.ts"
        working.nowSpoken = "editing code"
        working.steps = 3
        XCTAssertEqual(
            RelayCarNarration.plainLine(for: .progress, brief: working),
            "Claude Code is editing code. 3 steps done so far."
        )
    }

    func testAFinishedRunIsToldInItsOpeningWords() {
        var brief = RelayCarBrief(agent: "Codex", kind: .done)
        brief.reply = "Fixed the rounding bug. All 12 tests pass. I also tidied the imports."
        XCTAssertEqual(RelayCarNarration.plainLine(for: .done, brief: brief), "Done. Fixed the rounding bug. All 12 tests pass.")

        brief.kind = .failed
        brief.reply = "The run hit its time limit."
        XCTAssertEqual(RelayCarNarration.plainLine(for: .failed, brief: brief), "That didn't work. The run hit its time limit.")
    }

    func testAShortYesOrNoAnswersAWaitingRequest() {
        var waiting = RelayCarBrief(agent: "Codex", kind: .needsApproval)
        waiting.request = "run npm test"
        XCTAssertEqual(RelayCarNarration.plainAction(for: "Yes, go ahead.", brief: waiting), .approve)
        XCTAssertEqual(RelayCarNarration.plainAction(for: "Nope", brief: waiting), .deny)
        // A longer no is an instruction to pass on, not a refusal.
        XCTAssertNil(RelayCarNarration.plainAction(for: "No, run the whole test suite instead", brief: waiting))
        // With nothing waiting, yes means nothing special.
        XCTAssertNil(RelayCarNarration.plainAction(for: "yes", brief: RelayCarBrief(agent: "Codex", kind: .working)))
    }

    func testCommandsThatNeedNoJudgement() {
        let working = RelayCarBrief(agent: "Codex", kind: .working)
        XCTAssertEqual(RelayCarNarration.plainAction(for: "Stop.", brief: working), .stop)
        XCTAssertEqual(RelayCarNarration.plainAction(for: "Say that again?", brief: working), .sayAgain)
        XCTAssertEqual(RelayCarNarration.plainAction(for: "Start over", brief: working), .newChat)
        XCTAssertEqual(RelayCarNarration.plainAction(for: "never mind", brief: working), .nevermind)
        XCTAssertNil(RelayCarNarration.plainAction(for: "Stop using the old API and update the docs", brief: working))
    }

    func testStatusQuestionsAreToldApartFromInstructions() {
        XCTAssertTrue(RelayCarNarration.isStatusQuestion("Hey, how's it going?"))
        XCTAssertTrue(RelayCarNarration.isStatusQuestion("What is it doing right now"))
        XCTAssertFalse(RelayCarNarration.isStatusQuestion("Update the docs too"))
        XCTAssertFalse(RelayCarNarration.isStatusQuestion("Also add a test for the status page"))
    }

    @MainActor
    func testWithNothingRunningWhateverIsSaidIsTheNextTask() async {
        let reply = await RelayCarNarrator().reply(to: "How's it going?", brief: RelayCarBrief(agent: "Codex", kind: .ready))
        XCTAssertEqual(reply.action, .forward)
    }

    // MARK: Narrator on the machine

    func testTheMachinesTwoLinesBecomeADecision() {
        let pass = RelayCarNarration.parseDecision("PASS\nGot it, Claude Code will update the readme next.")
        XCTAssertEqual(pass?.forward, true)
        XCTAssertEqual(pass?.reply, "Got it, Claude Code will update the readme next.")
        let answer = RelayCarNarration.parseDecision("Line 1: ANSWER\nLine 2: The rounding cut prices short.")
        XCTAssertEqual(answer?.forward, false)
        XCTAssertEqual(answer?.reply, "The rounding cut prices short.")
        // Words on the verdict's own line, and markup around it.
        XCTAssertEqual(RelayCarNarration.parseDecision("**PASS**: On it.")?.reply, "On it.")
        // An instruction can go on without words; a question cannot.
        let bare = RelayCarNarration.parseDecision("PASS")
        XCTAssertEqual(bare?.forward, true)
        XCTAssertNil(bare?.reply)
        XCTAssertNil(RelayCarNarration.parseDecision("ANSWER"))
        // Not the shape asked for: the next writer decides.
        XCTAssertNil(RelayCarNarration.parseDecision("Passing that on to Claude Code."))
        XCTAssertNil(RelayCarNarration.parseDecision(""))
    }

    func testASpokenLineNeverMentionsTheNotes() {
        XCTAssertEqual(RelayCarNarration.tidy("From the notes, the rounding cut prices short."), "The rounding cut prices short.")
        XCTAssertEqual(RelayCarNarration.tidy("According to the notes the tests failed."), "The tests failed.")
    }

    func testARequestForPermissionAlwaysEndsByAsking() {
        // Haiku sometimes asks in a third sentence, which tidying cuts.
        let cut = RelayCarNarration.tidy(
            "Claude Code wants to run the pricing tests. It has read the pricing code. Approve or deny?"
        ) ?? ""
        XCTAssertEqual(
            RelayCarNarration.completed(cut, for: .needsApproval),
            "Claude Code wants to run the pricing tests. It has read the pricing code. Approve or deny?"
        )
        let asked = "Claude Code wants to run the tests. Do you approve?"
        XCTAssertEqual(RelayCarNarration.completed(asked, for: .needsApproval), asked)
        XCTAssertEqual(RelayCarNarration.completed("All done.", for: .done), "All done.")
    }

    func testWhatIsSpokenNeverReadsCodeOut() {
        XCTAssertEqual(
            RelayCarModeText.speakable("Edited pricing.ts and the launch-checklist.html page."),
            "Edited the pricing file and the launch checklist file page."
        )
        XCTAssertEqual(
            RelayCarModeText.speakable("roundPrice truncates with Math.floor."),
            "round Price truncates with Math floor."
        )
        XCTAssertEqual(
            RelayCarModeText.speakable("It renamed fetch_user_data in /srv/app/src/api."),
            "It renamed fetch user data in a path."
        )
        // Plain sentences, versions and numbers are left alone.
        XCTAssertEqual(
            RelayCarModeText.speakable("Claude Code bumped it to v1.2 and all 12 tests pass."),
            "Claude Code bumped it to v1.2 and all 12 tests pass."
        )
    }

    func testOnlyAMachineThatCannotNarrateIsLeftAlone() {
        XCTAssertTrue(RelayCarNarration.machineCannotNarrate(CodexClientError.httpFailure(404, "not found")))
        XCTAssertTrue(RelayCarNarration.machineCannotNarrate(
            CodexClientError.httpFailure(503, "Claude Code is not signed in on this machine")
        ))
        XCTAssertFalse(RelayCarNarration.machineCannotNarrate(CodexClientError.httpFailure(503, "machine is waking")))
        XCTAssertFalse(RelayCarNarration.machineCannotNarrate(CodexClientError.httpFailure(502, "narration failed")))
        XCTAssertFalse(RelayCarNarration.machineCannotNarrate(URLError(.timedOut)))
    }

    @MainActor
    func testTheMachineWritesTheLineWhenItAnswers() async {
        let narrator = RelayCarNarrator(onDeviceModel: false)
        narrator.machine = { instructions, prompt in
            XCTAssertTrue(instructions.contains("third person"))
            XCTAssertTrue(prompt.contains("It has finished."))
            return "From the notes, Claude Code fixed the rounding. All twelve tests pass. Tick it off when you ship."
        }
        var brief = RelayCarBrief(agent: "Claude Code", kind: .done)
        brief.reply = "Fixed. roundPrice now rounds half up."
        let line = await narrator.line(for: .done, brief: brief)
        XCTAssertEqual(line, "Claude Code fixed the rounding. All twelve tests pass.")
        XCTAssertEqual(narrator.lastLine, line)
    }

    @MainActor
    func testAProgressLineBelongsToTheStepItDescribes() async {
        let narrator = RelayCarNarrator(onDeviceModel: false)
        narrator.machine = { _, prompt in
            XCTAssertTrue(prompt.contains("at most 12 words, starting with Claude Code"))
            return "Claude Code found the rounding bug and is checking the docs."
        }
        var brief = RelayCarBrief(agent: "Claude Code", kind: .working)
        brief.steps = 4
        _ = await narrator.line(for: .progress, brief: brief)
        XCTAssertEqual(narrator.progressLine, "Claude Code found the rounding bug and is checking the docs.")
        XCTAssertEqual(narrator.progressSteps, 4)
        narrator.startRun()
        XCTAssertNil(narrator.progressLine)
        XCTAssertEqual(narrator.progressSteps, 0)
    }

    @MainActor
    func testAMachineThatCannotNarrateIsNotAskedAgain() async {
        let narrator = RelayCarNarrator(onDeviceModel: false)
        let calls = CallCounter()
        narrator.machine = { _, _ in
            await calls.add()
            throw CodexClientError.httpFailure(404, "not found")
        }
        let brief = RelayCarBrief(agent: "Codex", kind: .working)
        let first = await narrator.line(for: .status, brief: brief)
        XCTAssertEqual(first, RelayCarNarration.plainStatus(brief))
        _ = await narrator.line(for: .status, brief: brief)
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testTheMachineTellsAQuestionFromAnInstruction() async {
        let narrator = RelayCarNarrator(onDeviceModel: false)
        narrator.machine = { _, prompt in
            prompt.contains("What was wrong") ? "ANSWER\nThe rounding cut prices short." : "PASS\nGot it."
        }
        let brief = RelayCarBrief(agent: "Claude Code", kind: .working)
        let question = await narrator.reply(to: "What was wrong with it?", brief: brief)
        XCTAssertEqual(question, RelayCarNarration.Reply(action: .answer, words: "The rounding cut prices short."))
        XCTAssertEqual(narrator.lastLine, "The rounding cut prices short.")
        let instruction = await narrator.reply(to: "Also update the readme", brief: brief)
        XCTAssertEqual(instruction, RelayCarNarration.Reply(action: .forward, words: "Got it."))
    }

    @MainActor
    func testWithoutAnAnswerFromTheMachineTheRulesDecide() async {
        let narrator = RelayCarNarrator(onDeviceModel: false)
        narrator.machine = { _, _ in throw URLError(.notConnectedToInternet) }
        let brief = RelayCarBrief(agent: "Codex", kind: .working)
        let status = await narrator.reply(to: "How's it going?", brief: brief)
        XCTAssertEqual(status.action, .answer)
        XCTAssertEqual(status.words, RelayCarNarration.plainStatus(brief))
        let other = await narrator.reply(to: "Use the staging database instead", brief: brief)
        XCTAssertEqual(other.action, .forward)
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

    func testAReplyLeadsWithItsFirstSentence() {
        let reply = "I updated the parser to handle empty input. Tests pass. Want me to push it?"
        let parts = RelayCarModeText.lead(reply)
        XCTAssertEqual(parts.lead, "I updated the parser to handle empty input.")
        XCTAssertEqual(parts.rest, "Tests pass. Want me to push it?")
    }

    func testAShortOpeningJoinsTheNextSentence() {
        let parts = RelayCarModeText.lead("Done. The failing test in Parser.swift passes now.")
        XCTAssertEqual(parts.lead, "Done. The failing test in Parser.swift passes now.")
        XCTAssertNil(parts.rest)
    }

    func testALongOpeningIsCutAndAnEmptyReplyHasNoLead() {
        let long = Array(repeating: "word", count: 40).joined(separator: " ") + ". Next."
        let parts = RelayCarModeText.lead(long)
        XCTAssertLessThanOrEqual(parts.lead?.count ?? 0, 111)
        XCTAssertEqual(parts.lead?.hasSuffix("…"), true)
        XCTAssertEqual(parts.rest, "Next.")
        XCTAssertNil(RelayCarModeText.lead("  ").lead)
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

    func testAStepAlreadyInWordsNeedsNoVerb() {
        XCTAssertTrue(RelayCarModeStatus.describes("Run the pricing tests", kind: .command))
        XCTAssertFalse(RelayCarModeStatus.describes("npm test -- pricing", kind: .command))
        XCTAssertTrue(RelayCarModeStatus.describes("Check the docs for rounding rules", kind: .agent))
        XCTAssertFalse(RelayCarModeStatus.describes("src/pricing.ts", kind: .read))
        XCTAssertFalse(RelayCarModeStatus.describes("Mark Chapter", kind: .tool))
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

/// How many times a fake machine was asked.
private actor CallCounter {
    private(set) var value = 0

    func add() {
        value += 1
    }
}
