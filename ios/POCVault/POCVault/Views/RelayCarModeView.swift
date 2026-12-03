import AVFoundation
import Combine
import SwiftUI
import UIKit

// Car mode: the open conversation, drawn for a phone on a dashboard mount.
//
// One big control (talk, then tap again to send), the agent's state in words
// you can read at a glance, and big Approve / Deny / Stop buttons when they
// apply. Updates are read aloud between turns, so the screen is something to
// glance at rather than to read. It drives the same chat the composer does:
// sending goes through the chat's own send path, so queueing, steering and
// interrupting follow the user's Send-while-running setting.

// MARK: - Status

/// What car mode shows and says about the conversation, derived from the
/// chat's own state. Pure, so it is tested without a view.
struct RelayCarModeStatus: Equatable {
    enum Kind: Equatable {
        case ready
        case sending
        case working
        case needsApproval
        /// The agent asked something only the chat screen can answer.
        case needsAnswer
        case done
        case failed
        case stopped
    }

    /// One step of a run as the card lists it: "Read" and "src/pricing.ts".
    struct Step: Equatable, Identifiable {
        let id: String
        let symbol: String
        let verb: String
        let detail: String?
        let failed: Bool

        /// "Read: src/pricing.ts", for speech and plain text.
        var sentence: String {
            guard let detail else { return verb }
            return "\(verb): \(detail)"
        }
    }

    /// The agent's own task list, when it keeps one.
    struct Tasks: Equatable {
        let done: Int
        let total: Int
        /// The task in progress, or the first one not started.
        let current: String?

        var fraction: Double { total == 0 ? 0 : Double(done) / Double(total) }
    }

    var kind: Kind
    /// One or two words: the largest thing on screen.
    var headline: String
    /// What the agent is doing, or what it said, short enough to read in a glance.
    var detail: String?
    /// The run so far, counted: "Ran 4 commands, edited 2 files".
    var progress: String?
    /// When the running turn started; drives the ticking clock.
    var startedAt: Date?
    /// The approval Approve and Deny answer.
    var approval: CodexApproval?
    /// Whose turn this is; nil before anything has run.
    var agent: CodexProvider? = nil
    /// The step in flight.
    var current: Step? = nil
    /// The last few finished steps, oldest first.
    var recent: [Step] = []
    var tasks: Tasks? = nil
    /// The agent's newest words, when a live step has the headline.
    var message: String? = nil
    /// How long the finished turn took.
    var duration: TimeInterval? = nil
    /// What was asked, while it is on its way.
    var prompt: String? = nil

    static let ready = RelayCarModeStatus(
        kind: .ready,
        headline: "Ready",
        detail: "Tap the mic and say what to do."
    )

    static func make(
        messages: [RelayConversationItem],
        timeline: (String) -> RelayTimeline?,
        pendingApprovals: [CodexApproval],
        isSending: Bool
    ) -> RelayCarModeStatus {
        if let approval = pendingApprovals.first(where: \.isPending) {
            if approval.isQuestion {
                let question = approval.questions?.first?.question ?? approval.title
                return RelayCarModeStatus(
                    kind: .needsAnswer,
                    headline: "Question for you",
                    detail: RelayCarModeText.excerpt(question, limit: 200),
                    progress: "Exit car mode to answer it.",
                    approval: approval,
                    agent: approval.provider
                )
            }
            let what = approval.command ?? approval.reason
            return RelayCarModeStatus(
                kind: .needsApproval,
                headline: "Needs your OK",
                detail: RelayCarModeText.excerpt(approval.title, limit: 140),
                progress: what.map { RelayCarModeText.excerpt($0, limit: 140) },
                approval: approval,
                agent: approval.provider
            )
        }

        if isSending {
            let asked = messages.last(where: { $0.role == .user })?.text
            return RelayCarModeStatus(
                kind: .sending,
                headline: "Sending…",
                detail: nil,
                prompt: asked.flatMap { RelayCarModeText.excerpt($0, limit: 160).trimmedNonEmpty }
            )
        }

        guard let index = messages.lastIndex(where: { $0.role == .job || $0.role == .assistant }) else {
            return .ready
        }
        let item = messages[index]

        guard let job = item.job else {
            // A chat model's reply, or an answer from the thread's history.
            let text = RelayCarModeText.excerpt(item.text, limit: 280)
            if item.isStreaming {
                return RelayCarModeStatus(
                    kind: .working,
                    headline: "Working",
                    detail: text.isEmpty ? "Thinking…" : RelayCarModeText.tail(item.text, limit: 200),
                    startedAt: item.timestamp,
                    agent: item.provider
                )
            }
            return RelayCarModeStatus(
                kind: .done,
                headline: "Done",
                detail: text.isEmpty ? nil : text,
                agent: item.provider,
                duration: item.elapsedSeconds
            )
        }

        let runTimeline = timeline(job.id) ?? item.historyTimeline
        // As the transcript counts them: a step still running is the live
        // line, not part of the sentence, until it finishes.
        // Thinking and plan updates are how it works, not what it did.
        let counted = (runTimeline.map { line in
            line.blocks.flatMap { line.countedSteps(in: $0, isActive: job.status.isActive) }
        } ?? []).filter { $0.kind != .reasoning && $0.kind != .todo }
        let summary = RelayTimeline.summary(of: counted)
        let progress = summary.isEmpty ? nil : summary
        let prose = runTimeline.flatMap(Self.latestProse)

        var status: RelayCarModeStatus
        switch job.status {
        case .queued:
            status = RelayCarModeStatus(
                kind: .working,
                headline: "Queued",
                detail: "Waiting for the computer to start it.",
                startedAt: job.createdAt
            )
        case .running:
            let live = runTimeline?.runningSteps.last
            status = RelayCarModeStatus(
                kind: .working,
                headline: "Working",
                detail: live.map(Self.describe)
                    ?? prose.flatMap { RelayCarModeText.tail($0, limit: 200).trimmedNonEmpty }
                    ?? "Thinking…",
                progress: progress,
                startedAt: job.startedAt ?? job.createdAt
            )
            status.current = live.map(Self.step)
            status.recent = runTimeline.map(Self.recentSteps) ?? []
            status.tasks = runTimeline.flatMap(Self.tasks)
            // Its words sit under the live step; with no step they are the headline.
            if live != nil {
                status.message = prose.flatMap { RelayCarModeText.lastSentences($0, limit: 140).trimmedNonEmpty }
            }
        case .waitingForApproval:
            // The machine has parked the run; its request has not loaded yet.
            status = RelayCarModeStatus(
                kind: .needsApproval,
                headline: "Needs your OK",
                detail: "Loading what it wants to do…",
                progress: progress
            )
        case .canceling:
            status = RelayCarModeStatus(kind: .working, headline: "Stopping…", detail: nil, progress: progress)
        case .succeeded:
            // The answer can live in the turn above the run's own row.
            let answer = prose ?? job.displayOutput ?? Self.latestAnswer(in: messages[..<index])
            status = RelayCarModeStatus(
                kind: .done,
                headline: "Done",
                detail: answer.flatMap { RelayCarModeText.excerpt($0, limit: 280).trimmedNonEmpty },
                progress: progress
            )
            status.duration = Self.duration(of: job)
        case .failed, .timeout:
            let reason = job.errorMessage?.trimmedNonEmpty ?? job.displayOutput
            status = RelayCarModeStatus(
                kind: .failed,
                headline: job.status == .timeout ? "Timed out" : "Failed",
                detail: reason.flatMap { RelayCarModeText.excerpt($0, limit: 200).trimmedNonEmpty },
                progress: progress
            )
            status.duration = Self.duration(of: job)
        case .canceled:
            status = RelayCarModeStatus(kind: .stopped, headline: "Stopped", detail: nil, progress: progress)
        case .unknown:
            status = RelayCarModeStatus(
                kind: .done,
                headline: job.status.label,
                detail: prose.flatMap { RelayCarModeText.excerpt($0, limit: 280).trimmedNonEmpty }
            )
        }
        status.agent = job.provider
        return status
    }

    /// "Running: npm test", the live row's words, or just the verb.
    private static func describe(_ step: RelayStep) -> String {
        Self.step(step).sentence
    }

    private static func step(_ step: RelayStep) -> Step {
        Step(
            id: step.id,
            symbol: step.kind.symbol,
            // An agent step's own word is "Agent", which reads as a name.
            verb: step.kind == .agent && step.status != .failed ? "Subagent" : step.statusWord,
            detail: step.liveDetail?.trimmedNonEmpty.map { RelayCarModeText.excerpt($0, limit: 120) },
            failed: step.status == .failed
        )
    }

    /// The last three finished steps worth naming. Thinking and plan updates
    /// are how the agent works, not what it did.
    private static func recentSteps(in timeline: RelayTimeline) -> [Step] {
        let finished = timeline.blocks
            .flatMap { timeline.steps(in: $0) }
            .filter { !$0.status.isRunning && $0.kind != .reasoning && $0.kind != .todo }
        return finished.suffix(3).map(Self.step)
    }

    private static func tasks(in timeline: RelayTimeline) -> Tasks? {
        let items = timeline.latestTodoItems.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !items.isEmpty else { return nil }
        func state(_ item: RelayTodoItem) -> String { (item.status ?? "").lowercased() }
        let isDone: (RelayTodoItem) -> Bool = { ["completed", "done"].contains(state($0)) }
        let isActive: (RelayTodoItem) -> Bool = { ["in_progress", "doing", "running"].contains(state($0)) }
        let current = items.first(where: isActive) ?? items.first(where: { !isDone($0) })
        return Tasks(
            done: items.filter(isDone).count,
            total: items.count,
            current: current.map { RelayCarModeText.excerpt($0.text, limit: 100) }
        )
    }

    private static func duration(of job: CodexJob) -> TimeInterval? {
        if let milliseconds = job.durationMs, milliseconds > 0 { return Double(milliseconds) / 1000 }
        guard let startedAt = job.startedAt, let completedAt = job.completedAt else { return nil }
        return max(0, completedAt.timeIntervalSince(startedAt))
    }

    private static func latestProse(in timeline: RelayTimeline) -> String? {
        for block in timeline.blocks.reversed() {
            if case .prose(let raw) = block.content, let text = raw.trimmedNonEmpty {
                return text
            }
        }
        return nil
    }

    private static func latestAnswer(in earlier: ArraySlice<RelayConversationItem>) -> String? {
        for item in earlier.reversed() {
            if item.role == .user { return nil }
            if item.role == .assistant, let text = item.text.trimmedNonEmpty { return text }
        }
        return nil
    }

    // MARK: Speech

    /// The status as one or two spoken sentences, for Repeat.
    func spoken(agent: String) -> String {
        let said = detail.map { RelayCarModeText.firstSentences($0, limit: 200) }
        switch kind {
        case .ready:
            return "\(agent) is ready. Tap the mic and say what to do."
        case .sending:
            return "Sending your message."
        case .working:
            return Self.sentence("\(agent) is working", said)
        case .needsApproval:
            return Self.sentence("\(agent) needs your OK", approval == nil ? nil : said)
        case .needsAnswer:
            return "\(agent) has a question. Exit car mode to answer it."
        case .done:
            return Self.sentence("\(agent) is done", said)
        case .failed:
            return Self.sentence("\(agent) \(headline.lowercased())", said)
        case .stopped:
            return "\(agent) stopped."
        }
    }

    /// What to say when the status changes, or nil when the change is not
    /// news: it is still the same state, or it finished a run car mode never
    /// saw start (a history thread opening, say).
    static func announcement(
        from previous: RelayCarModeStatus,
        to current: RelayCarModeStatus,
        agent: String
    ) -> String? {
        guard previous.kind != current.kind || previous.approval?.id != current.approval?.id else {
            return nil
        }
        let wasUnderway: Bool
        switch previous.kind {
        case .sending, .working, .needsApproval, .needsAnswer: wasUnderway = true
        case .ready, .done, .failed, .stopped: wasUnderway = false
        }
        switch current.kind {
        case .done, .failed:
            return wasUnderway ? current.spoken(agent: agent) : nil
        case .needsApproval:
            return current.approval == nil ? nil : current.spoken(agent: agent)
        case .needsAnswer:
            return current.spoken(agent: agent)
        case .ready, .sending, .working, .stopped:
            return nil
        }
    }

    private static func sentence(_ lead: String, _ detail: String?) -> String {
        guard let detail = detail?.trimmedNonEmpty else { return lead + "." }
        return "\(lead). \(detail)"
    }
}

// MARK: - Text

/// Agent markdown made readable at a glance and speakable: code becomes a
/// word, markup goes, and each line ends as a sentence.
enum RelayCarModeText {
    static func plain(_ markdown: String) -> String {
        var text = markdown
        let rules: [(String, String)] = [
            // Code is for the chat screen; read aloud or at a glance it is noise.
            ("(?s)```.*?```", "\n"),
            ("`([^`\\n]*)`", "$1"),
            ("!\\[[^\\]]*\\]\\([^)]*\\)", ""),
            ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
            ("(?m)^\\s{0,3}#{1,6}\\s+", ""),
            ("(?m)^\\s*>\\s?", ""),
            ("(?m)^\\s*(?:[-*+]|\\d+[.)])\\s+", ""),
            ("(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1", "$2"),
            ("(?<![\\w*])\\*(?=\\S)([^*\\n]+?)(?<=\\S)\\*(?![\\w*])", "$1"),
        ]
        for (pattern, replacement) in rules {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // A heading or list item ends where its line does; joined into one
        // run, it needs the full stop the line break was standing in for.
        let sentences = lines.enumerated().map { index, line -> String in
            guard index < lines.count - 1, let last = line.last, !".!?:;,…".contains(last) else { return line }
            return line + "."
        }
        return sentences
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The opening of the text, cut at a sentence when one ends past halfway,
    /// otherwise at a word.
    static func excerpt(_ markdown: String, limit: Int) -> String {
        let characters = Array(plain(markdown))
        guard characters.count > limit, limit > 1 else { return String(characters) }
        var offset = limit - 1
        while offset >= limit / 2 {
            if ".!?".contains(characters[offset]), characters[offset + 1].isWhitespace {
                return String(characters[...offset])
            }
            offset -= 1
        }
        let head = characters[..<limit]
        if let space = head.lastIndex(where: \.isWhitespace) {
            return String(head[..<space]) + "…"
        }
        return String(head) + "…"
    }

    /// The end of a growing text: the newest words of a reply still arriving.
    static func tail(_ markdown: String, limit: Int) -> String {
        let characters = Array(plain(markdown))
        guard characters.count > limit, limit > 0 else { return String(characters) }
        var start = characters.count - limit
        // Begin on a whole word.
        if !characters[start - 1].isWhitespace {
            while start < characters.count, !characters[start].isWhitespace { start += 1 }
        }
        let rest = String(characters[start...]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? "…" + String(characters.suffix(limit)) : "…" + rest
    }

    /// The newest whole sentences that fit: how a reply still arriving ends,
    /// without cutting into its last words.
    static func lastSentences(_ markdown: String, limit: Int) -> String {
        let text = plain(markdown)
        guard text.count > limit else { return text }
        var picked: [String] = []
        var length = 0
        for sentence in sentences(text).reversed() {
            let added = sentence.count + (picked.isEmpty ? 0 : 1)
            guard length + added <= limit else { break }
            picked.insert(sentence, at: 0)
            length += added
        }
        return picked.isEmpty ? tail(text, limit: limit) : picked.joined(separator: " ")
    }

    /// At most two sentences, for speaking: enough to know what happened.
    static func firstSentences(_ text: String, limit: Int) -> String {
        let plain = plain(text)
        let spoken = sentences(plain).prefix(2).joined(separator: " ")
        let words = spoken.isEmpty ? plain : spoken
        return words.count > limit ? excerpt(words, limit: limit) : words
    }

    /// Sentences end at a full stop, question or exclamation mark followed by
    /// a space or the end, so "Math.floor" and "v1.2" stay whole.
    static func sentences(_ text: String) -> [String] {
        let characters = Array(text)
        var result: [String] = []
        var current = ""
        for (index, character) in characters.enumerated() {
            current.append(character)
            let ends = index == characters.count - 1 || characters[index + 1].isWhitespace
            if ".!?".contains(character), ends {
                let sentence = current.trimmingCharacters(in: .whitespaces)
                if !sentence.isEmpty { result.append(sentence) }
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { result.append(rest) }
        return result
    }
}

// MARK: - Voice

/// Car mode's spoken updates.
@MainActor
final class RelayCarVoice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    /// Asked before letting the audio session go, so a session the microphone
    /// has just taken is never released under it.
    var isMicrophoneLive: @MainActor () -> Bool = { false }

    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Queues behind anything already being said unless `interrupting`, so a
    /// "Sent." and the news after it are both heard.
    func speak(_ text: String, interrupting: Bool = false) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if interrupting, synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        try? RelaySpeechTranscriber.activateAudioSession(for: .handsFree)
        let utterance = AVSpeechUtterance(string: words)
        utterance.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        synthesizer.speak(utterance)
        isSpeaking = true
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        } else {
            isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    private func finished() {
        guard !synthesizer.isSpeaking else { return }
        isSpeaking = false
        // Ducked music and podcasts come back once Relay stops talking.
        guard !isMicrophoneLive() else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

// MARK: - Presentation

/// Presents car mode over the chat. One modifier rather than a cover and an
/// onChange in the chat's own body, which keeps that body's type shallow.
///
/// Item-driven, like the chat's other covers, and not `isPresented:`. The
/// composer's sheets sit in the chat's safe-area inset and share its
/// presentation host; an `isPresented:` cover there was shown in place of the
/// model sheet when the model chip was tapped. An item cover has no content
/// to show until there is an item.
struct RelayCarModeCoverModifier: ViewModifier {
    let isPresented: Binding<Bool>
    @ObservedObject var viewModel: RelayChatViewModel
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String
    let client: CodexClient
    let theme: RelayThemePalette
    let onSend: (String) -> String?
    let onStop: () -> Void
    let onStartChatInFolder: ((CodexWorkspace) -> Void)?
    let onNewChat: () -> Void
    /// Before the cover appears: car mode sends through the composer's field.
    let onPresent: () -> Void
    let onDismiss: () -> Void

    private struct Session: Identifiable {
        let id = "car-mode"
    }

    private var session: Binding<Session?> {
        Binding(
            get: { isPresented.wrappedValue ? Session() : nil },
            set: { if $0 == nil { isPresented.wrappedValue = false } }
        )
    }

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: session, onDismiss: onDismiss) { _ in
                RelayCarModeView(
                    viewModel: viewModel,
                    powerModel: powerModel,
                    machineName: machineName,
                    client: client,
                    onSend: onSend,
                    onStop: onStop,
                    onStartChatInFolder: onStartChatInFolder,
                    onNewChat: onNewChat,
                    onExit: { isPresented.wrappedValue = false }
                )
                .environment(\.relayTheme, theme)
            }
            .onChange(of: isPresented.wrappedValue) { _, presenting in
                if presenting { onPresent() }
            }
    }
}

// MARK: - Screen

struct RelayCarModeView: View {
    @ObservedObject var viewModel: RelayChatViewModel
    @ObservedObject var powerModel: RelayMachinePowerModel
    var machineName: String
    let client: CodexClient
    /// Sends what was said through the chat's own send path. Returns why it
    /// could not, in words, or nil once it is on its way.
    let onSend: (String) -> String?
    let onStop: () -> Void
    /// A new chat in another folder. Without it the folder tile only names
    /// where this chat runs.
    let onStartChatInFolder: ((CodexWorkspace) -> Void)?
    /// A fresh conversation in this folder with the same agent.
    let onNewChat: () -> Void
    let onExit: () -> Void

    @Environment(\.relayTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var listener = RelaySpeechTranscriber()
    @StateObject private var voice = RelayCarVoice()
    @AppStorage("relay.carMode.speaksUpdates") private var speaksUpdates = true
    @State private var notice: Notice?
    /// News that arrived while the user was talking; said once they finish.
    @State private var heldAnnouncement: String?
    @State private var idleTimerWasDisabled = false
    @State private var picker: Picker?
    /// Applied once the folder list has gone, so the chat underneath is not
    /// swapped while a sheet is still on its way down.
    @State private var pendingFolder: CodexWorkspace?

    private struct Notice: Equatable {
        let text: String
        let isProblem: Bool
    }

    private enum Picker: String, Identifiable {
        case agent
        case folder

        var id: String { rawValue }
    }

    private static let cardRadius: CGFloat = 30
    private static let tileRadius: CGFloat = 22
    private static let sideButtonSize: CGFloat = 60

    private var status: RelayCarModeStatus {
        RelayCarModeStatus.make(
            messages: viewModel.messages,
            timeline: { viewModel.timeline(forJobID: $0) },
            pendingApprovals: viewModel.pendingApprovals,
            isSending: viewModel.isDeliveringPrompt
        )
    }

    private var isRunning: Bool {
        viewModel.isStreaming || viewModel.hasActiveConversationJob
    }

    /// The harness by name, for sentences: "Claude Code is done."
    private var agentName: String {
        if let provider = viewModel.activeConversationJob?.provider {
            return RelayModelChoice.harnessTitle(for: provider)
        }
        return viewModel.selectedChoice?.harnessTitle ?? "The agent"
    }

    /// What the agent tile can offer: inside a conversation, its own
    /// harness's models only, as in the composer's model sheet.
    private var sections: RelayModelPickerSections {
        viewModel.pickerSections.restricted(to: viewModel.currentSessionProvider)
    }

    var body: some View {
        let current = status
        GeometryReader { geometry in
            let compact = geometry.size.height < 700
            VStack(spacing: compact ? 12 : 16) {
                header
                contextTiles(compact: compact)
                runCard(current, compact: compact)
                if powerModel.isDown, !listener.isActive {
                    machineRow
                }
                if let notice {
                    noticeLine(notice)
                }
                controls(current, compact: compact)
            }
            .padding(.horizontal, RelaySpace.lg)
            .padding(.top, RelaySpace.xs)
            .padding(.bottom, RelaySpace.xs)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(backdrop.ignoresSafeArea())
        .preferredColorScheme(theme.colorScheme)
        .sheet(item: $picker, onDismiss: applyPendingFolder) { picker in
            switch picker {
            case .agent:
                RelayCarAgentPicker(
                    sections: sections,
                    selected: viewModel.selectedChoice,
                    lockedTo: viewModel.currentSessionProvider,
                    onPick: { viewModel.selectChoice($0) }
                )
                .environment(\.relayTheme, theme)
            case .folder:
                RelayCarFolderPicker(
                    client: client,
                    currentPath: viewModel.workspacePath,
                    startsNewChat: !viewModel.messages.isEmpty,
                    onPick: { pendingFolder = $0 }
                )
                .environment(\.relayTheme, theme)
            }
        }
        .onAppear {
            idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            // A dashboard-mounted phone must not lock mid-drive.
            UIApplication.shared.isIdleTimerDisabled = true
            voice.isMicrophoneLive = { [weak listener] in listener?.isActive ?? false }
        }
        .onDisappear {
            listener.cancel()
            voice.stop()
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
        }
        .onChange(of: status) { previous, current in
            announce(from: previous, to: current)
        }
        .onChange(of: listener.phase) { _, phase in
            if case .failed(let message) = phase {
                show(message, isProblem: true)
            }
            if !listener.isActive, let held = heldAnnouncement {
                heldAnnouncement = nil
                if speaksUpdates { voice.speak(held) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS takes the microphone from an app that leaves the screen.
            if phase != .active {
                listener.cancel()
                voice.stop()
            }
        }
    }

    /// A faint glow under the talk button on dark themes, brighter while
    /// listening. Light themes stay flat.
    private var backdrop: some View {
        ZStack {
            theme.surface0
            if theme.isDark {
                RadialGradient(
                    colors: [theme.accent.opacity(listener.isActive ? 0.16 : 0.06), .clear],
                    center: .bottom,
                    startRadius: 10,
                    endRadius: 460
                )
                .animation(.easeOut(duration: 0.3), value: listener.isActive)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: RelaySpace.md) {
            roundButton(systemImage: "xmark", tint: theme.foreground, action: exit)
                .accessibilityLabel("Exit car mode")
                .accessibilityIdentifier("relay-car-exit")

            Spacer(minLength: 0)

            HStack(spacing: 7) {
                Image(systemName: "car.fill")
                    .font(.system(size: 14, weight: .semibold))
                Text("Car mode")
                    .font(RelayTheme.uiFont(16, weight: .semibold))
            }
            .foregroundStyle(theme.foreground)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            roundButton(
                systemImage: speaksUpdates ? "speaker.wave.2.fill" : "speaker.slash.fill",
                tint: speaksUpdates ? theme.foreground : theme.foregroundMuted
            ) {
                speaksUpdates.toggle()
                if !speaksUpdates { voice.stop() }
            }
            .accessibilityLabel("Read updates aloud")
            .accessibilityValue(speaksUpdates ? "On" : "Off")
            .accessibilityIdentifier("relay-car-voice")
        }
    }

    private func roundButton(systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 48, height: 48)
                .background(theme.surface1, in: Circle())
                .overlay { Circle().strokeBorder(theme.border.opacity(0.8), lineWidth: 1) }
                .contentShape(Circle())
        }
        .buttonStyle(RelayCarPressStyle())
    }

    // MARK: Agent and folder

    /// What runs the next prompt, and where. Each tile names its choice in
    /// two lines, so neither has to squeeze a long name onto one.
    private func contextTiles(compact: Bool) -> some View {
        HStack(spacing: RelaySpace.md) {
            contextTile(
                title: agentTitle,
                subtitle: agentSubtitle,
                compact: compact,
                isEnabled: !sections.isEmpty && !listener.isActive,
                action: { picker = .agent }
            ) {
                if let provider = viewModel.selectedChoice?.executionProvider {
                    RelayComposerProviderMark(provider: provider, size: 22, color: theme.foreground)
                } else {
                    Image(systemName: "circle.dashed")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.foregroundMuted)
                }
            }
            .accessibilityLabel("Agent: \(agentTitle), \(agentSubtitle). Change")
            .accessibilityIdentifier("relay-car-agent")

            contextTile(
                title: folderTitle,
                subtitle: folderSubtitle,
                compact: compact,
                isEnabled: onStartChatInFolder != nil && !listener.isActive,
                action: { picker = .folder }
            ) {
                if let project = viewModel.projectLabel?.trimmedNonEmpty {
                    RelayProjectIcon(name: project, seed: viewModel.workspacePath ?? project, size: 26)
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.foregroundMuted)
                }
            }
            .accessibilityLabel("Folder: \(folderTitle). Change folder")
            .accessibilityIdentifier("relay-car-folder")
        }
    }

    private var agentTitle: String {
        guard let choice = viewModel.selectedChoice else { return "Agent" }
        return choice.mode == .chat ? choice.model.provider.displayName : choice.harnessTitle
    }

    private var agentSubtitle: String {
        guard let choice = viewModel.selectedChoice else {
            return sections.isEmpty ? "Loading…" : "Choose one"
        }
        if choice.mode == .chat { return "Chat · \(choice.shortModelLabel)" }
        return choice.isProviderDefault ? "Default model" : choice.shortModelLabel
    }

    private var folderTitle: String {
        viewModel.projectLabel?.trimmedNonEmpty ?? "No folder"
    }

    /// The last two parts of the path: enough to tell two checkouts apart.
    private var folderSubtitle: String {
        guard let path = viewModel.workspacePath?.trimmedNonEmpty else { return "Choose one" }
        return path.split(separator: "/").suffix(2).joined(separator: "/")
    }

    private func contextTile<Icon: View>(
        title: String,
        subtitle: String,
        compact: Bool,
        isEnabled: Bool,
        action: @escaping () -> Void,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: compact ? 8 : 12) {
                HStack(alignment: .center) {
                    icon()
                        .frame(width: 28, height: 28)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.foregroundExtraMuted)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(RelayTheme.uiFont(17, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(subtitle)
                        .font(RelayTheme.uiFont(14))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(compact ? 12 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(RelayCarSurface(radius: Self.tileRadius))
            .contentShape(RoundedRectangle(cornerRadius: Self.tileRadius, style: .continuous))
        }
        .buttonStyle(RelayCarPressStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.5)
    }

    // MARK: Run card

    /// The run as one card: who and what state at the top, then what it is
    /// doing now, what it just did, and its latest words.
    private func runCard(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        let tint = listener.isActive ? theme.accent : tint(for: status.kind)
        let emphasized = !listener.isActive
            && (status.kind == .needsApproval || status.kind == .needsAnswer || status.kind == .failed)
        return VStack(alignment: .leading, spacing: compact ? 14 : 18) {
            cardHeader(status, tint: tint, compact: compact)
            if listener.isActive {
                listeningBody(compact: compact)
            } else {
                cardBody(status, compact: compact)
            }
        }
        .padding(compact ? 16 : 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(RelayCarSurface(
            radius: Self.cardRadius,
            tint: emphasized ? tint : (listener.isActive ? theme.accent : nil)
        ))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(listener.isActive ? "relay-car-transcript" : "relay-car-status")
    }

    private func cardHeader(_ status: RelayCarModeStatus, tint: Color, compact: Bool) -> some View {
        HStack(alignment: .center, spacing: 14) {
            RelayCarAgentAvatar(
                provider: listener.isActive ? nil : (status.agent ?? viewModel.selectedChoice?.executionProvider),
                symbol: listener.isActive ? "mic.fill" : nil,
                ring: ring(for: status),
                badge: listener.isActive ? nil : badge(for: status.kind),
                tint: tint,
                level: listener.level,
                size: compact ? 48 : 56
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(listener.isActive ? (listener.phase == .finalizing ? "Finishing…" : "Listening") : status.headline)
                    .font(RelayTheme.uiFont(compact ? 26 : 30, weight: .bold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(subtitle(for: status))
                    .font(RelayTheme.uiFont(15, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 0)
            clock(for: status, compact: compact)
        }
    }

    @ViewBuilder
    private func clock(for status: RelayCarModeStatus, compact: Bool) -> some View {
        let font = Font.system(size: compact ? 17 : 19, weight: .semibold, design: .monospaced)
        if listener.isActive {
            Text(RelayStreamingTranscriber.durationLabel(listener.elapsed))
                .font(font)
                .monospacedDigit()
                .foregroundStyle(theme.foregroundMuted)
        } else if status.kind == .working, let startedAt = status.startedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(RelayStepClock.clock(context.date.timeIntervalSince(startedAt)))
                    .font(font)
                    .monospacedDigit()
                    .foregroundStyle(theme.foregroundMuted)
            }
        }
    }

    @ViewBuilder
    private func cardBody(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        switch status.kind {
        case .ready:
            Text("Tap the mic and tell \(agentName(for: status)) what to do.")
                .font(primaryFont(compact))
                .foregroundStyle(theme.foreground)
                .lineLimit(4)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            if !compact {
                suggestions
            }
        case .sending:
            if let prompt = status.prompt {
                Text("“\(prompt)”")
                    .font(primaryFont(compact))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(5)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 0)
        case .working:
            workingBody(status, compact: compact)
        case .needsApproval:
            approvalBody(status, compact: compact)
        case .needsAnswer:
            if let detail = status.detail {
                Text(detail)
                    .font(primaryFont(compact))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(6)
                    .minimumScaleFactor(0.6)
            }
            Spacer(minLength: 0)
            footnote(status.progress, symbol: "iphone")
        case .done, .failed, .stopped:
            if let detail = status.detail {
                Text(detail)
                    .font(primaryFont(compact))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(compact ? 5 : 8)
                    .minimumScaleFactor(0.6)
            } else if status.kind == .stopped {
                Text("You stopped this run.")
                    .font(primaryFont(compact))
                    .foregroundStyle(theme.foregroundMuted)
            }
            Spacer(minLength: 0)
            footnote(status.progress, symbol: "checklist")
        }
    }

    /// What the agent is on now leads, in the largest type; under it the last
    /// few things it finished, newest first, then its latest words.
    @ViewBuilder
    private func workingBody(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        if let tasks = status.tasks {
            tasksBar(tasks, compact: compact)
        }
        if let step = status.current {
            stepRow(step, live: true, compact: compact)
        } else if let detail = status.detail {
            Text(detail)
                .font(primaryFont(compact))
                .foregroundStyle(theme.foreground)
                .lineLimit(compact ? 4 : 6)
                .minimumScaleFactor(0.6)
        }
        let recent = Array(status.recent.reversed().prefix(compact ? 2 : 3))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: compact ? 7 : 9) {
                ForEach(recent) { step in
                    stepRow(step, live: false, compact: compact)
                }
            }
        }
        Spacer(minLength: 0)
        if let message = status.message, !compact {
            quote(message)
        } else {
            footnote(status.progress, symbol: "checklist")
        }
    }

    private func tasksBar(_ tasks: RelayCarModeStatus.Tasks, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("TASKS")
                    .font(RelayTheme.uiFont(12, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(theme.foregroundMuted)
                Spacer(minLength: 0)
                Text("\(tasks.done) of \(tasks.total)")
                    .font(RelayTheme.uiFont(14, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.foregroundMuted)
            }
            Capsule(style: .continuous)
                .fill(theme.foreground.opacity(0.08))
                .frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule(style: .continuous)
                            .fill(theme.accent)
                            .frame(width: max(6, proxy.size.width * tasks.fraction))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: tasks.done)
            if let current = tasks.current {
                Text(current)
                    .font(RelayTheme.uiFont(compact ? 16 : 17, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Tasks, \(tasks.done) of \(tasks.total) done\(tasks.current.map { ". Now: \($0)" } ?? "")")
    }

    private func stepRow(_ step: RelayCarModeStatus.Step, live: Bool, compact: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: live ? 12 : 10) {
            Image(systemName: step.failed ? "xmark.circle" : step.symbol)
                .font(.system(size: live ? 18 : 13, weight: .semibold))
                .foregroundStyle(step.failed ? theme.statusDanger : (live ? theme.accent : theme.foregroundMuted))
                .frame(width: live ? 24 : 18)
            (Text(step.verb).fontWeight(.semibold) + Text(step.detail.map { " \($0)" } ?? ""))
                .font(live ? primaryFont(compact) : RelayTheme.uiFont(compact ? 15 : 16))
                .foregroundStyle(live ? theme.foreground : theme.foregroundMuted)
                .lineLimit(live ? 3 : 1)
                .minimumScaleFactor(live ? 0.7 : 0.9)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func approvalBody(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        if let detail = status.detail {
            Text(detail)
                .font(primaryFont(compact))
                .foregroundStyle(theme.foreground)
                .lineLimit(3)
                .minimumScaleFactor(0.7)
        }
        if status.approval != nil, let command = status.progress {
            Text(command)
                .font(.system(size: compact ? 15 : 17, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.foreground)
                .lineLimit(compact ? 2 : 4)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.surface0, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                }
        }
        Spacer(minLength: 0)
        if let approval = status.approval {
            approvalButtons(approval)
        }
    }

    @ViewBuilder
    private func listeningBody(compact: Bool) -> some View {
        Text(listener.transcript.isEmpty ? "Say what you want \(agentName) to do." : listener.transcript)
            .font(RelayTheme.uiFont(compact ? 24 : 28, weight: .medium))
            .foregroundStyle(listener.transcript.isEmpty ? theme.foregroundMuted : theme.foreground)
            .lineLimit(compact ? 5 : 7)
            .minimumScaleFactor(0.5)
        Spacer(minLength: 0)
        levelBars
    }

    /// The last few seconds of loudness, newest on the right: proof the
    /// microphone is hearing the driver.
    private var levelBars: some View {
        let samples = RelayComposerLogic.paddedLevels(listener.levels, count: 28)
        let newest = max(1, samples.count - 1)
        return HStack(alignment: .center, spacing: 4) {
            ForEach(samples.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(theme.accent.opacity(0.3 + 0.7 * Double(index) / Double(newest)))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, 40 * samples[index]))
            }
        }
        .frame(height: 40)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: samples)
        .accessibilityHidden(true)
    }

    private func quote(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Capsule(style: .continuous)
                .fill(theme.foreground.opacity(0.16))
                .frame(width: 3)
            Text(text)
                .font(RelayTheme.uiFont(16))
                .foregroundStyle(theme.foregroundMuted)
                .lineLimit(3)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func footnote(_ text: String?, symbol: String) -> some View {
        if let text {
            Label {
                Text(text)
            } icon: {
                Image(systemName: symbol)
            }
            .font(RelayTheme.uiFont(15, weight: .medium))
            .foregroundStyle(theme.foregroundMuted)
            .lineLimit(3)
        }
    }

    /// Examples of what to say, for a chat with nothing in it yet. Read, not
    /// tapped: a mis-tap must not send work to an agent.
    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("TRY SAYING")
                .font(RelayTheme.uiFont(12, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(theme.foregroundMuted)
            ForEach(Self.examples, id: \.self) { example in
                Text("“\(example)”")
                    .font(RelayTheme.uiFont(17, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static let examples = [
        "Run the tests and fix what fails",
        "What changed since yesterday?",
        "Open a pull request for this work",
    ]

    private func primaryFont(_ compact: Bool) -> Font {
        RelayTheme.uiFont(compact ? 21 : 24, weight: .medium)
    }

    private func agentName(for status: RelayCarModeStatus) -> String {
        status.agent.map { RelayModelChoice.harnessTitle(for: $0) } ?? agentName
    }

    private func subtitle(for status: RelayCarModeStatus) -> String {
        let agent = agentName(for: status)
        if listener.isActive { return "Speak to \(agent)" }
        switch status.kind {
        case .ready:
            return speaksUpdates ? "Updates are read aloud" : "Updates are muted"
        case .sending:
            return "To \(agent)"
        case .working:
            let busy = viewModel.subagents.filter(\.isWorking).count
            return busy > 0 ? "\(agent) · \(busy) subagent\(busy == 1 ? "" : "s")" : agent
        case .needsApproval:
            return "\(agent) is waiting on you"
        case .needsAnswer:
            return "\(agent) asked"
        case .done:
            return status.duration.map { "\(agent) · took \(RelayStepClock.short($0))" } ?? agent
        case .failed:
            return status.duration.map { "\(agent) · after \(RelayStepClock.short($0))" } ?? agent
        case .stopped:
            return agent
        }
    }

    private func ring(for status: RelayCarModeStatus) -> RelayCarAgentAvatar.Ring {
        if listener.isActive { return .listening }
        switch status.kind {
        case .sending, .working: return .spinning
        case .needsApproval, .needsAnswer, .done, .failed: return .solid
        case .ready, .stopped: return .none
        }
    }

    private func badge(for kind: RelayCarModeStatus.Kind) -> String? {
        switch kind {
        case .done: return "checkmark"
        case .failed: return "exclamationmark"
        case .needsApproval: return "hand.raised.fill"
        case .needsAnswer: return "questionmark"
        case .stopped: return "stop.fill"
        case .ready, .sending, .working: return nil
        }
    }

    /// Colour only where it means something: waiting on the driver, failed,
    /// finished. Everything else reads in the plain foreground.
    private func tint(for kind: RelayCarModeStatus.Kind) -> Color {
        switch kind {
        case .needsApproval, .needsAnswer: return theme.statusWarning
        case .failed: return theme.statusDanger
        case .done: return theme.statusSuccess
        case .stopped: return theme.foregroundMuted
        case .ready, .sending, .working: return theme.foreground
        }
    }

    // MARK: Controls

    private var machineRow: some View {
        HStack(spacing: RelaySpace.md) {
            Label {
                Text(RelayComposerMachineState(status: powerModel.status, machineName: machineName, onStart: {}).message)
            } icon: {
                Image(systemName: "power")
            }
            .font(RelayTheme.uiFont(16, weight: .medium))
            .foregroundStyle(theme.statusWarning)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            if powerModel.status == .off {
                pill("Start", systemImage: "power", foreground: theme.foreground, width: 116) {
                    Task { await powerModel.start() }
                }
                .accessibilityIdentifier("relay-car-start-machine")
            }
        }
        .padding(.horizontal, RelaySpace.xs)
    }

    private func noticeLine(_ notice: Notice) -> some View {
        Label {
            Text(notice.text)
        } icon: {
            Image(systemName: notice.isProblem ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
        }
        .font(RelayTheme.uiFont(16, weight: .medium))
        .foregroundStyle(notice.isProblem ? theme.statusWarning : theme.foregroundMuted)
        .lineLimit(2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, RelaySpace.xs)
        .accessibilityIdentifier("relay-car-notice")
    }

    private func approvalButtons(_ approval: CodexApproval) -> some View {
        HStack(spacing: RelaySpace.md) {
            if approval.availableDecisions.contains(CodexApprovalDecision.decline.rawValue) {
                pill("Deny", systemImage: "hand.raised.fill", foreground: theme.foreground, fill: theme.surface0, bordered: true) {
                    decide(approval, .decline)
                }
                .accessibilityIdentifier("relay-car-deny")
            }
            if approval.availableDecisions.contains(CodexApprovalDecision.accept.rawValue) {
                pill("Approve", systemImage: "checkmark", foreground: theme.accentForeground, fill: theme.accent) {
                    decide(approval, .accept)
                }
                .accessibilityIdentifier("relay-car-approve")
            }
        }
    }

    /// Talk in the middle, the one other thing that matters right now on
    /// either side, laid out like a player's controls.
    private func controls(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        HStack(alignment: .carControl, spacing: 0) {
            leftControl
                .frame(maxWidth: .infinity)
            talkButton(size: compact ? 96 : 116)
            rightControl(status)
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var leftControl: some View {
        if listener.isActive {
            sideButton("Cancel", systemImage: "xmark", tint: theme.foreground) {
                listener.cancel()
                show("Cancelled. Nothing was sent.", isProblem: false)
            }
            .accessibilityIdentifier("relay-car-cancel")
        } else if isRunning {
            sideButton("Stop", systemImage: "stop.fill", tint: theme.statusDanger) {
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                voice.stop()
                onStop()
                show("Stopping \(agentName).", isProblem: false)
            }
            .accessibilityIdentifier("relay-car-stop")
        } else if !viewModel.messages.isEmpty {
            sideButton("New chat", systemImage: "square.and.pencil", tint: theme.foreground) {
                voice.stop()
                onNewChat()
                show("New chat with \(agentName). Tap the mic to start.", isProblem: false)
            }
            .accessibilityIdentifier("relay-car-new-chat")
        } else {
            sidePlaceholder
        }
    }

    @ViewBuilder
    private func rightControl(_ status: RelayCarModeStatus) -> some View {
        if listener.isActive || status.kind == .ready {
            sidePlaceholder
        } else {
            sideButton("Repeat", systemImage: "speaker.wave.2.fill", tint: theme.foreground) {
                voice.speak(status.spoken(agent: agentName(for: status)), interrupting: true)
            }
            .accessibilityLabel("Read the latest update aloud")
            .accessibilityIdentifier("relay-car-repeat")
        }
    }

    private var sidePlaceholder: some View {
        Color.clear
            .frame(width: Self.sideButtonSize, height: Self.sideButtonSize)
            .alignmentGuide(.carControl) { $0[VerticalAlignment.center] }
            .accessibilityHidden(true)
    }

    private func sideButton(
        _ title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: Self.sideButtonSize, height: Self.sideButtonSize)
                    .modifier(RelayCarSurface(radius: Self.sideButtonSize / 2))
                    .alignmentGuide(.carControl) { $0[VerticalAlignment.center] }
                Text(title)
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RelayCarPressStyle())
        .accessibilityLabel(title)
    }

    private func talkButton(size: CGFloat) -> some View {
        let listening = listener.phase == .listening
        let finalizing = listener.phase == .finalizing
        let halo = size + 28
        return Button(action: talkTapped) {
            VStack(spacing: 8) {
                ZStack {
                    // The halo breathes with the voice while listening, so the
                    // driver can see they are heard without reading anything.
                    Circle()
                        .fill(theme.accent.opacity(listening ? 0.22 : 0.10))
                        .frame(width: halo, height: halo)
                        .scaleEffect(listening && !reduceMotion ? 1 + 0.14 * listener.level : 1)
                        .animation(.easeOut(duration: 0.12), value: listener.level)
                    Circle()
                        .fill(theme.accent)
                        .frame(width: size, height: size)
                        .shadow(color: Color.black.opacity(theme.isDark ? 0.4 : 0.16), radius: 16, y: 8)
                    if finalizing {
                        ProgressView()
                            .controlSize(.large)
                            .tint(theme.accentForeground)
                    } else {
                        Image(systemName: listening ? "arrow.up" : "mic.fill")
                            .font(.system(size: size * 0.34, weight: .semibold))
                            .foregroundStyle(theme.accentForeground)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: halo, height: halo)
                .alignmentGuide(.carControl) { $0[VerticalAlignment.center] }

                Text(listening ? "Tap to send" : finalizing ? "Finishing…" : "Tap to talk")
                    .font(RelayTheme.uiFont(14, weight: .semibold))
                    .foregroundStyle(theme.foregroundMuted)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RelayCarPressStyle())
        .disabled(finalizing)
        .accessibilityLabel(listening ? "Send what you said" : "Talk to \(agentName)")
        .accessibilityIdentifier("relay-car-talk")
    }

    private func pill(
        _ title: String,
        systemImage: String,
        foreground: Color,
        fill: Color? = nil,
        bordered: Bool = false,
        width: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: RelaySpace.sm) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .bold))
                Text(title)
                    .font(RelayTheme.uiFont(18, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: width ?? .infinity, minHeight: 56)
            .frame(width: width)
            .background(fill ?? theme.surface2, in: Capsule())
            .overlay { if bordered { Capsule().strokeBorder(theme.border, lineWidth: 1) } }
            .contentShape(Capsule())
        }
        .buttonStyle(RelayCarPressStyle())
    }

    // MARK: Actions

    private func talkTapped() {
        switch listener.phase {
        case .listening:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task {
                let said = await listener.stop()
                send(said)
            }
        case .finalizing:
            break
        case .idle, .failed:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            voice.stop()
            notice = nil
            Task {
                do {
                    try await listener.start(route: .handsFree)
                } catch {
                    show(
                        (error as? LocalizedError)?.errorDescription ?? "The microphone could not start.",
                        isProblem: true
                    )
                }
            }
        }
    }

    private func send(_ said: String) {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            show("I didn't catch that. Tap and try again.", isProblem: true, speak: true)
            return
        }
        if let problem = onSend(words) {
            show(problem, isProblem: true, speak: true)
            return
        }
        show("Sent: “\(RelayCarModeText.excerpt(words, limit: 90))”", isProblem: false)
        if speaksUpdates { voice.speak("Sent.") }
    }

    private func decide(_ approval: CodexApproval, _ decision: CodexApprovalDecision) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        voice.stop()
        show(decision == .accept ? "Approved." : "Denied.", isProblem: false)
        Task { await viewModel.decideApproval(approval, decision) }
    }

    private func applyPendingFolder() {
        guard let folder = pendingFolder else { return }
        pendingFolder = nil
        onStartChatInFolder?(folder)
    }

    private func announce(from previous: RelayCarModeStatus, to current: RelayCarModeStatus) {
        // A new state makes an old "Sent" or "Approved" stale; problems stay.
        if previous.kind != current.kind, notice?.isProblem == false {
            notice = nil
        }
        guard let line = RelayCarModeStatus.announcement(
            from: previous,
            to: current,
            agent: agentName(for: current)
        ), speaksUpdates else { return }
        if listener.isActive {
            heldAnnouncement = line
        } else {
            voice.speak(line)
        }
    }

    private func show(_ text: String, isProblem: Bool, speak: Bool = false) {
        notice = Notice(text: text, isProblem: isProblem)
        if speak, speaksUpdates, !listener.isActive { voice.speak(text) }
    }

    private func exit() {
        listener.cancel()
        voice.stop()
        onExit()
    }
}

// MARK: - Pieces

/// The agent's mark in a ring that says what it is doing: turning while it
/// works, closed in the state's colour when it stops, breathing with the
/// voice while the driver talks.
struct RelayCarAgentAvatar: View {
    enum Ring: Equatable {
        case none
        case spinning
        case solid
        case listening
    }

    let provider: CodexProvider?
    /// Drawn in place of the provider's mark.
    var symbol: String? = nil
    let ring: Ring
    /// A small mark on the ring for a finished state.
    var badge: String? = nil
    let tint: Color
    var level: Double = 0
    var size: CGFloat = 56

    @Environment(\.relayTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var lineWidth: CGFloat { max(2.5, size * 0.05) }

    var body: some View {
        ZStack {
            Circle()
                .fill(theme.surface2)
                .padding(lineWidth + 2)
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.34, weight: .semibold))
                    .foregroundStyle(tint)
            } else if let provider {
                RelayComposerProviderMark(provider: provider, size: size * 0.4, color: theme.foreground)
            } else {
                Image(systemName: "circle.dashed")
                    .font(.system(size: size * 0.32, weight: .semibold))
                    .foregroundStyle(theme.foregroundMuted)
            }
            ringView
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if let badge {
                Image(systemName: badge)
                    .font(.system(size: size * 0.2, weight: .heavy))
                    .foregroundStyle(theme.surface0)
                    .frame(width: size * 0.38, height: size * 0.38)
                    .background(tint, in: Circle())
                    .overlay { Circle().strokeBorder(theme.surface1, lineWidth: 2) }
                    .offset(x: size * 0.06, y: size * 0.06)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var ringView: some View {
        switch ring {
        case .none:
            Circle()
                .strokeBorder(theme.border, lineWidth: 1)
        case .solid:
            Circle()
                .strokeBorder(tint, lineWidth: lineWidth)
        case .spinning:
            ZStack {
                Circle()
                    .stroke(tint.opacity(0.14), lineWidth: lineWidth)
                if reduceMotion {
                    arc(rotation: .degrees(-90))
                } else {
                    TimelineView(.animation) { context in
                        let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        arc(rotation: .degrees(turn * 360))
                    }
                }
            }
            .padding(lineWidth / 2)
        case .listening:
            Circle()
                .stroke(tint, lineWidth: lineWidth)
                .padding(lineWidth / 2)
                .scaleEffect(reduceMotion ? 1 : 1 + 0.1 * level)
                .animation(.easeOut(duration: 0.12), value: level)
        }
    }

    private func arc(rotation: Angle) -> some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(rotation)
    }
}

/// Car mode's one surface: the raised card colour with a hairline edge, and
/// a soft shadow on light themes where the edge alone barely shows. A tint
/// washes it for a state that needs the driver.
private struct RelayCarSurface: ViewModifier {
    let radius: CGFloat
    var tint: Color? = nil

    @Environment(\.relayTheme) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape
                    .fill(theme.surface1)
                    .overlay { if let tint { shape.fill(tint.opacity(0.06)) } }
                    .shadow(color: Color.black.opacity(theme.isDark ? 0 : 0.06), radius: 14, y: 4)
            }
            .overlay {
                shape.strokeBorder(tint?.opacity(0.5) ?? theme.border.opacity(0.8), lineWidth: tint == nil ? 1 : 1.5)
            }
    }
}

/// Presses read as a slight sink, so a tap registers without looking.
private struct RelayCarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private extension VerticalAlignment {
    /// Lines up the centres of the control row's circles, whatever sits below them.
    struct CarControl: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }

    static let carControl = VerticalAlignment(CarControl.self)
}

// MARK: - Pickers

/// The agent tile's list: every harness the machine offers, each with its
/// models, in rows big enough to hit on a mounted phone.
struct RelayCarAgentPicker: View {
    let sections: RelayModelPickerSections
    let selected: RelayModelChoice?
    /// Set inside a conversation, which keeps its harness.
    let lockedTo: CodexProvider?
    let onPick: (RelayModelChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RelaySpace.xxl) {
                    ForEach(sections.agents) { group in
                        section(title: group.title, provider: group.provider, choices: group.choices) {
                            $0.shortModelLabel
                        }
                    }
                    if !sections.chatModels.isEmpty {
                        section(title: "Chat", provider: nil, choices: sections.chatModels) { $0.chipLabel }
                    }
                    if let lockedTo {
                        Text("This chat stays with \(RelayModelChoice.harnessTitle(for: lockedTo)). Start a new chat to use another agent.")
                            .font(RelayTheme.uiFont(15))
                            .foregroundStyle(theme.foregroundMuted)
                            .padding(.horizontal, RelaySpace.xs)
                    }
                }
                .padding(RelaySpace.lg)
            }
            .background(theme.surface0.ignoresSafeArea())
            .navigationTitle("Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(RelayTheme.uiFont(17, weight: .semibold))
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(theme.colorScheme)
    }

    private func section(
        title: String,
        provider: CodexProvider?,
        choices: [RelayModelChoice],
        rowTitle: @escaping (RelayModelChoice) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: RelaySpace.sm) {
            HStack(spacing: RelaySpace.sm) {
                if let provider {
                    RelayComposerProviderMark(provider: provider, size: 16, color: theme.foregroundMuted)
                }
                Text(title.uppercased())
                    .font(RelayTheme.uiFont(13, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(theme.foregroundMuted)
            }
            .padding(.horizontal, RelaySpace.xs)

            VStack(spacing: 0) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    Button {
                        onPick(choice)
                        dismiss()
                    } label: {
                        HStack(spacing: RelaySpace.md) {
                            Text(rowTitle(choice))
                                .font(RelayTheme.uiFont(20, weight: choice == selected ? .semibold : .regular))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                            if choice == selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(theme.accentBright)
                            }
                        }
                        .padding(.horizontal, RelaySpace.lg + 2)
                        .frame(maxWidth: .infinity, minHeight: 62)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(choice == selected ? .isSelected : [])
                    if index < choices.count - 1 {
                        Rectangle()
                            .fill(theme.border)
                            .frame(height: 1)
                            .padding(.leading, RelaySpace.lg + 2)
                    }
                }
            }
            .background(theme.surface1, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            }
        }
    }
}

/// The folder tile's list: the machine's folders, in rows big enough to hit
/// on a mounted phone. Picking one starts the next chat there.
struct RelayCarFolderPicker: View {
    let client: CodexClient
    let currentPath: String?
    /// The conversation on screen already has messages, so a pick opens a new one.
    let startsNewChat: Bool
    let onPick: (CodexWorkspace) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var folders: [CodexWorkspace] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RelaySpace.md) {
                    Text(startsNewChat
                         ? "Picking a folder starts a new chat there, with the same agent."
                         : "The agent works in the folder you pick.")
                        .font(RelayTheme.uiFont(15))
                        .foregroundStyle(theme.foregroundMuted)
                        .padding(.horizontal, RelaySpace.xs)

                    if loading {
                        ProgressView()
                            .controlSize(.large)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let error {
                        Text(error)
                            .font(RelayTheme.uiFont(17, weight: .medium))
                            .foregroundStyle(theme.statusDanger)
                            .padding(.horizontal, RelaySpace.xs)
                    } else if folders.isEmpty {
                        Text("No folders yet. Add one from Relay's folder list first.")
                            .font(RelayTheme.uiFont(17))
                            .foregroundStyle(theme.foregroundMuted)
                            .padding(.horizontal, RelaySpace.xs)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                                row(folder)
                                if index < folders.count - 1 {
                                    Rectangle()
                                        .fill(theme.border)
                                        .frame(height: 1)
                                        .padding(.leading, 70)
                                }
                            }
                        }
                        .background(theme.surface1, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(theme.border, lineWidth: 1)
                        }
                    }
                }
                .padding(RelaySpace.lg)
            }
            .background(theme.surface0.ignoresSafeArea())
            .navigationTitle("Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(RelayTheme.uiFont(17, weight: .semibold))
                }
            }
            .task {
                do {
                    folders = try await client.fetchCodexWorkspaces()
                } catch {
                    self.error = error.localizedDescription
                }
                loading = false
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(theme.colorScheme)
    }

    private func row(_ folder: CodexWorkspace) -> some View {
        let isCurrent = folder.path != nil && folder.path == currentPath
        return Button {
            onPick(folder)
            dismiss()
        } label: {
            HStack(spacing: RelaySpace.md + 2) {
                RelayProjectIcon(name: folder.name, seed: folder.path ?? folder.name, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(folder.name)
                        .font(RelayTheme.uiFont(20, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                    if let path = folder.path?.trimmedNonEmpty {
                        Text(path)
                            .font(RelayTheme.monoFont(12.5))
                            .foregroundStyle(theme.foregroundMuted)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(theme.accentBright)
                }
            }
            .padding(.horizontal, RelaySpace.lg)
            .frame(maxWidth: .infinity, minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
