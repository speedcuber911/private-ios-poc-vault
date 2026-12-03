import AVFoundation
import Combine
import OSLog
import SwiftUI
import UIKit
#if canImport(FoundationModels)
import FoundationModels
#endif

// Car mode: the open conversation, drawn for a phone on a dashboard mount.
//
// The screen is an instrument read at a glance: a tile for the state, a line
// for what is happening, and big round controls. A narrator does the talking:
// it gives the news in a sentence of its own rather than reading the agent's
// output, answers questions about the run, and passes everything else to the
// agent through the chat's own send path, so queueing, steering and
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
        /// The detail is the step put in words ("Run the pricing tests")
        /// rather than what it acted on ("src/pricing.ts"), so a verb in
        /// front of it would only say the same thing twice.
        var describes = false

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
    /// Steps the run has finished, as the transcript counts them.
    var steps = 0
    /// The whole finished reply or failure, plain, for the narrator to
    /// summarise; the screen shows only its opening.
    var reply: String? = nil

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
            var status = RelayCarModeStatus(
                kind: .needsApproval,
                headline: "Needs your OK",
                detail: RelayCarModeText.excerpt(approval.title, limit: 140),
                progress: what.map { RelayCarModeText.excerpt($0, limit: 140) },
                approval: approval,
                agent: approval.provider
            )
            // What it said before asking is the reason to say yes or no.
            status.message = timeline(approval.jobId)
                .flatMap(Self.latestProse)
                .flatMap { RelayCarModeText.lastSentences($0, limit: 140).trimmedNonEmpty }
            return status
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
                    detail: text.isEmpty
                        ? "Thinking…"
                        : RelayCarModeText.lastSentences(RelayCarModeText.settled(item.text), limit: 120),
                    startedAt: item.timestamp,
                    agent: item.provider
                )
            }
            var status = RelayCarModeStatus(
                kind: .done,
                headline: "Done",
                detail: text.isEmpty ? nil : text,
                agent: item.provider,
                duration: item.elapsedSeconds
            )
            status.reply = RelayCarModeText.excerpt(item.text, limit: 1_200).trimmedNonEmpty
            return status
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
                // With no step running, its words may still be arriving.
                detail: live.map(Self.describe)
                    ?? prose.flatMap {
                        RelayCarModeText.lastSentences(RelayCarModeText.settled($0), limit: 120).trimmedNonEmpty
                    }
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
            status.reply = answer.flatMap { RelayCarModeText.excerpt($0, limit: 1_200).trimmedNonEmpty }
            status.duration = Self.duration(of: job)
        case .failed, .timeout:
            let reason = job.errorMessage?.trimmedNonEmpty ?? job.displayOutput
            status = RelayCarModeStatus(
                kind: .failed,
                headline: job.status == .timeout ? "Timed out" : "Failed",
                detail: reason.flatMap { RelayCarModeText.excerpt($0, limit: 200).trimmedNonEmpty },
                progress: progress
            )
            status.reply = reason.flatMap { RelayCarModeText.excerpt($0, limit: 600).trimmedNonEmpty }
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
        status.steps = counted.count
        return status
    }

    /// "Running: npm test", the live row's words, or just the verb.
    private static func describe(_ step: RelayStep) -> String {
        Self.step(step).sentence
    }

    private static func step(_ step: RelayStep) -> Step {
        let detail = step.liveDetail?.trimmedNonEmpty.map { RelayCarModeText.excerpt($0, limit: 120) }
        return Step(
            id: step.id,
            symbol: step.kind.symbol,
            // An agent step's own word is "Agent", which reads as a name.
            verb: step.kind == .agent && step.status != .failed ? "Subagent" : step.statusWord,
            detail: detail,
            failed: step.status == .failed,
            describes: detail.map { describes($0, kind: step.kind) } ?? false
        )
    }

    /// A subagent's task and a thought are always words; a command is words
    /// when the agent gave it a description ("Run the pricing tests") rather
    /// than the command line itself.
    static func describes(_ detail: String, kind: RelayStepKind) -> Bool {
        switch kind {
        case .agent, .reasoning:
            return true
        case .command:
            return detail.first?.isUppercase == true && detail.contains(" ")
        default:
            return false
        }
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

    /// A reply still arriving, up to its last finished sentence, so the screen
    /// changes a sentence at a time rather than a word at a time. Until its
    /// first sentence ends, the words so far.
    static func settled(_ markdown: String) -> String {
        let text = plain(markdown)
        let all = sentences(text)
        guard all.count > 1, let last = all.last, !isFinished(last) else { return text }
        return all.dropLast().joined(separator: " ")
    }

    /// A stop ends a sentence, also inside a closing quote or bracket, and a
    /// colon ends one that leads into the next step.
    private static func isFinished(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: CharacterSet(charactersIn: "\"')]\u{201D}\u{2019}"))
        return trimmed.last.map { ".!?:…".contains($0) } ?? false
    }

    /// At most two sentences, for speaking: enough to know what happened.
    static func firstSentences(_ text: String, limit: Int) -> String {
        let plain = plain(text)
        let spoken = sentences(plain).prefix(2).joined(separator: " ")
        let words = spoken.isEmpty ? plain : spoken
        return words.count > limit ? excerpt(words, limit: limit) : words
    }

    /// A reply split for the screen: a lead to read at a glance (its first
    /// sentence, joined to the next while it is as short as "Done."), and
    /// the rest beneath it.
    static func lead(_ markdown: String, minimum: Int = 24, limit: Int = 110) -> (lead: String?, rest: String?) {
        let all = sentences(plain(markdown))
        guard let first = all.first else { return (nil, nil) }
        var lead = first
        var used = 1
        while lead.count < minimum, used < all.count, lead.count + 1 + all[used].count <= limit {
            lead += " " + all[used]
            used += 1
        }
        if lead.count > limit {
            lead = excerpt(lead, limit: limit)
        }
        let rest = all.dropFirst(used).joined(separator: " ")
        return (lead, rest.isEmpty ? nil : rest)
    }

    /// Words safe to read aloud, whoever wrote them: a model that broke its
    /// rules, or the agent's own reply in a fixed sentence. A path is "a
    /// path", a file is "the pricing file", and an identifier is its words
    /// ("roundPrice" is "round Price", "Math.floor" is "Math floor").
    static func speakable(_ text: String) -> String {
        let extensions = "tsx?|jsx?|mjs|cjs|swift|py|rb|go|rs|java|kt|cs|cpp|cc|c|h|m|php|html|css|scss|json|ya?ml"
            + "|toml|md|sh|sql|xml|txt|plist"
        // A path's parts may hold dots ("v1.2", "api.ts") but never end on one:
        // that is the sentence's full stop.
        var words = replacing(#"(?:~|\.{1,2})?(?:/[\w-]+(?:\.[\w-]+)*){2,}/?"#, in: text) { _ in "a path" }
        // A file name starts clean, never partway through "launch-checklist".
        words = replacing(#"(?<![\w-])(?<![Tt]he )([A-Za-z0-9_-]+)\.(?:\#(extensions))\b"#, in: words) {
            "the \(spokenWords($0[1])) file"
        }
        words = replacing(#"(?<![\w-])([A-Za-z0-9_-]+)\.(?:\#(extensions))\b"#, in: words) { "\(spokenWords($0[1])) file" }
        words = replacing(#"\b([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\b"#, in: words) {
            "\(spokenWords($0[1])) \(spokenWords($0[2]))"
        }
        return replacing(#"\b[A-Za-z]*[a-z][A-Z][A-Za-z0-9]*\b|\b[A-Za-z0-9]+(?:_[A-Za-z0-9]+)+\b"#, in: words) {
            spokenWords($0[0])
        }
    }

    /// An identifier's words: "roundPrice" and "round_price" both read "round Price" / "round price".
    static func spokenWords(_ identifier: String) -> String {
        identifier
            .replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: #"[_-]+"#, with: " ", options: .regularExpression)
    }

    /// Every match of `pattern` replaced by what `transform` makes of its
    /// groups (the whole match first).
    private static func replacing(_ pattern: String, in text: String, with transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
            result += transform(groups)
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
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

    /// The best voice installed for the phone's language: a premium or
    /// enhanced one when the user has downloaded it, never a novelty voice.
    private static let voice: AVSpeechSynthesisVoice? = {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let exact = voices.filter { $0.language == language }
        let pool = exact.isEmpty ? voices.filter { $0.language.hasPrefix(String(language.prefix(2))) } : exact
        return pool.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
    }()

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
        let utterance = AVSpeechUtterance(string: RelayCarModeText.speakable(words))
        utterance.voice = Self.voice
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

// MARK: - Narrator

/// What the narrator knows about the run when it speaks: the facts the
/// screen has, with the agent's own words kept apart from its steps so a line
/// meant for the ear can leave file names and commands out.
struct RelayCarBrief: Equatable {
    var agent: String
    var kind: RelayCarModeStatus.Kind
    /// What the driver last asked for.
    var asked: String?
    /// The live step as the transcript writes it: "Editing pricing.ts".
    var now: String?
    /// The live step in a few plain words: "editing code".
    var nowSpoken: String?
    /// The last few finished steps, oldest first.
    var finished: [String] = []
    /// The agent's newest words.
    var said: String?
    /// The agent's plan, counted.
    var plan: String?
    /// What it asks permission for, and why.
    var request: String?
    var reason: String?
    /// What it asked the driver.
    var question: String?
    /// The finished reply, or the error.
    var reply: String?
    var elapsed: TimeInterval?
    var steps = 0
}

/// The short spoken layer between the driver and the agent. It gives news in
/// a sentence of its own instead of reading the agent's output, and works out
/// what the driver's words are for: a question it can answer, something to
/// pass to the agent, or a yes, a no or a stop.
///
/// These rules work on every phone. A model writes the sentences and makes
/// the judgement calls where one answers in time (Claude Haiku on the
/// driver's machine, else Apple's on-device model), and these rules are what
/// both fall back on.
enum RelayCarNarration {
    enum Moment: Equatable {
        case needsApproval, needsAnswer, done, failed
        /// A run that has gone on a while and has news.
        case progress
        /// Asked for: where things stand.
        case status
    }

    enum Action: Equatable {
        /// Pass the driver's words to the agent, as typing them would.
        case forward
        /// A question about the work, answered without bothering the agent.
        case answer
        case approve, deny, stop, newChat, sayAgain, nevermind
    }

    struct Reply: Equatable {
        var action: Action
        /// What to say back, when there is something to say.
        var words: String?
    }

    // MARK: When to speak

    /// The changes worth saying out loud, or nil. A finished run car mode
    /// never saw start (a history thread opening) is not news.
    static func moment(from previous: RelayCarModeStatus, to current: RelayCarModeStatus) -> Moment? {
        guard previous.kind != current.kind || previous.approval?.id != current.approval?.id else {
            return nil
        }
        let wasUnderway: Bool
        switch previous.kind {
        case .sending, .working, .needsApproval, .needsAnswer: wasUnderway = true
        case .ready, .done, .failed, .stopped: wasUnderway = false
        }
        switch current.kind {
        case .done: return wasUnderway ? .done : nil
        case .failed: return wasUnderway ? .failed : nil
        case .needsApproval: return current.approval == nil ? nil : .needsApproval
        case .needsAnswer: return .needsAnswer
        case .ready, .sending, .working, .stopped: return nil
        }
    }

    // MARK: Plain words

    static func plainLine(for moment: Moment, brief: RelayCarBrief) -> String {
        switch moment {
        case .needsApproval:
            return "\(brief.agent) needs your OK to \(plainRequest(brief)). Approve or deny?"
        case .needsAnswer:
            return "\(brief.agent) has a question for you. You can answer it on the chat screen."
        case .done:
            return lead(of: brief.reply).map { "Done. \($0)" } ?? "\(brief.agent) is done."
        case .failed:
            return lead(of: brief.reply).map { "That didn't work. \($0)" } ?? "\(brief.agent) ran into a problem."
        case .progress, .status:
            return plainStatus(brief)
        }
    }

    static func plainStatus(_ brief: RelayCarBrief) -> String {
        switch brief.kind {
        case .working:
            let doing = brief.nowSpoken ?? "working"
            guard brief.steps > 0 else { return "\(brief.agent) is \(doing)." }
            return "\(brief.agent) is \(doing). \(brief.steps) step\(brief.steps == 1 ? "" : "s") done so far."
        case .needsApproval: return "\(brief.agent) is waiting for your OK."
        case .needsAnswer: return "\(brief.agent) is waiting for an answer from you."
        case .sending: return "Sending that to \(brief.agent)."
        case .done: return plainLine(for: .done, brief: brief)
        case .failed: return plainLine(for: .failed, brief: brief)
        case .stopped: return "\(brief.agent) is stopped. What next?"
        case .ready: return "\(brief.agent) is ready. What should it do?"
        }
    }

    /// Commands and paths are noise read aloud; a few plain words name the
    /// request, and the screen shows the rest.
    static func plainRequest(_ brief: RelayCarBrief) -> String {
        guard let request = brief.request?.trimmedNonEmpty else { return "go ahead" }
        if request.hasPrefix("run ") { return "run a command" }
        let plainWords = request.allSatisfy { $0.isLetter || $0 == " " }
        guard plainWords, request.count <= 40 else { return "go ahead" }
        return request.prefix(1).lowercased() + request.dropFirst()
    }

    /// A step in the few words a passenger would use.
    static func spokenActivity(_ step: RelayCarModeStatus.Step) -> String {
        switch step.symbol {
        case "terminal": return "running a command"
        case "doc.text": return "reading code"
        case "pencil.line": return "editing code"
        case "magnifyingglass": return "searching the code"
        case "globe": return "looking something up"
        case "person.2": return "working with helpers"
        case "ellipsis": return "thinking"
        case "list.bullet": return "planning"
        case "wrench": return "using a tool"
        default: return "working"
        }
    }

    private static func lead(of text: String?) -> String? {
        text.flatMap { RelayCarModeText.lead($0, minimum: 24, limit: 160).lead }
    }

    // MARK: What the driver means

    /// Yes, no, stop and the like: the words that need no judgement. A yes
    /// or no only counts while a request waits, and only when it is short;
    /// "no, run the whole suite" is an instruction, not a refusal.
    static func plainAction(for said: String, brief: RelayCarBrief) -> Action? {
        let words = normalized(said)
        let count = words.split(separator: " ").count
        func opens(_ phrases: [String]) -> Bool {
            phrases.contains { words == $0 || words.hasPrefix($0 + " ") }
        }
        if brief.kind == .needsApproval, brief.request != nil, count <= 4 {
            if opens(["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "approve", "approved", "go ahead",
                      "do it", "allow it", "run it", "sounds good", "fine"]) {
                return .approve
            }
            if opens(["no", "nope", "nah", "deny", "denied", "don't", "do not", "reject", "decline", "skip it"]) {
                return .deny
            }
        }
        if ["stop", "stop it", "stop that", "stop the run", "stop running", "cancel the run", "abort", "halt",
            "kill it"].contains(words) {
            return .stop
        }
        if ["repeat", "repeat that", "say that again", "say again", "come again", "what did you say", "pardon",
            "sorry what"].contains(words) {
            return .sayAgain
        }
        if ["new chat", "start a new chat", "start over", "new conversation", "start fresh", "fresh start"]
            .contains(words) {
            return .newChat
        }
        if ["never mind", "nevermind", "forget it", "cancel", "cancel that", "nothing"].contains(words) {
            return .nevermind
        }
        return nil
    }

    /// "How's it going?" and its cousins, which the run itself can answer.
    static func isStatusQuestion(_ said: String) -> Bool {
        let words = normalized(said)
        let cues = [
            "how's it going", "how is it going", "how's it doing", "what's it doing", "what is it doing",
            "what are you doing", "what's happening", "what is happening", "where are we", "what's the status",
            "status update", "give me an update", "any update", "is it done", "is it finished", "are you done",
            "how far along", "how much longer",
        ]
        return cues.contains { words.contains($0) }
    }

    /// Lower case, letters and digits only, single spaces: what the rules
    /// compare, whatever punctuation dictation added.
    static func normalized(_ said: String) -> String {
        let lowered = said.lowercased().replacingOccurrences(of: "’", with: "'")
        let kept = lowered.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    // MARK: Words for the model

    /// Tried on Claude Haiku against real notes: without the third person it
    /// spoke as the agent ("I'd like to run…"), without the last rule it said
    /// tests passed that had failed, and without "function or variable names"
    /// it read out an identifier.
    static func instructions(agent: String) -> String {
        """
        You are the voice of \(agent), a coding agent, talking to the person who asked for the work \
        while they drive. Speak about \(agent) in the third person, like a calm, friendly co-pilot.
        Rules:
        - At most two short sentences, under 30 words in all.
        - Never say file names, paths, function or variable names, code, commands, flags or symbols. \
        Say what they are for instead, like "the pricing code" or "the tests".
        - Plain spoken English: no lists, no markdown, no quotation marks, no emoji.
        - Say only what the notes say, and never mention the notes. Never claim that tests pass, that a \
        fix works or that anything is finished unless the notes say so; if you don't know, say you're \
        not sure yet.
        """
    }

    static func prompt(for moment: Moment, brief: RelayCarBrief) -> String {
        let ask: String
        switch moment {
        case .needsApproval:
            ask = "It has paused for the driver's permission. Say in plain words what it wants to do and why, "
                + "then ask whether to approve or deny."
        case .needsAnswer:
            ask = "It has asked the driver a question. Say in plain words what it is asking, and that they can "
                + "answer on the chat screen."
        case .done:
            ask = "It has finished. Tell the driver what came of it."
        case .failed:
            ask = "It stopped because something went wrong. Tell the driver what happened."
        case .progress:
            // Shown under the headline as well as said, so two lines' worth.
            // Starting with the name keeps Haiku from speaking as the agent.
            ask = "It is still working. In one short sentence of at most 12 words, starting with \(brief.agent), "
                + "say what it has found or done and what it is doing now."
        case .status:
            ask = "The driver asked where things stand. Tell them."
        }
        return notes(brief) + "\n\n" + ask
    }

    static func decisionPrompt(said: String, brief: RelayCarBrief) -> String {
        notes(brief) + "\n\nThe driver just said: \(said)\n\n"
            + "If they are telling the agent to do something, change course, or take on new work, set "
            + "forwardToAgent to true and reply with a few words saying what you'll pass on. If they are "
            + "asking about the work so far, set forwardToAgent to false and answer from the notes."
    }

    /// The same call for the machine, answered in two plain lines. One quick
    /// call can do that; a schema costs Claude Code a second round trip.
    static func decisionLinesPrompt(said: String, brief: RelayCarBrief) -> String {
        notes(brief) + "\n\nThe driver just said: \"\(said)\"\n\n"
            + "Decide which it is:\n"
            + "- An instruction for the agent: to do something, change course or take on more work. Pass it on.\n"
            + "- A question about the work so far. Answer it from the notes alone.\n\n"
            + "Reply in exactly two lines. Line 1: PASS or ANSWER. Line 2: what to say to the driver."
    }

    /// The machine's two lines as a decision: PASS or ANSWER, then the words.
    /// Nil when the answer is not in that shape, and the next writer decides.
    static func parseDecision(_ text: String) -> (forward: Bool, reply: String?)? {
        func unlabelled(_ line: String) -> String {
            line.replacingOccurrences(of: #"^\s*line\s*\d\s*[:.)-]\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        }
        var lines = text.split(whereSeparator: \.isNewline)
            .map { unlabelled(String($0)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst()
        guard let verdict = first.range(of: #"^\W*(PASS|ANSWER)\b"#, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let forward = first[verdict].uppercased().contains("PASS")
        // The words may follow on the same line: "PASS: Got it."
        let sameLine = String(first[verdict.upperBound...])
            .replacingOccurrences(of: #"^[\s*:.\-–—]+"#, with: "", options: .regularExpression)
        let reply = tidy(([sameLine] + lines).filter { !$0.isEmpty }.joined(separator: " "))
        // A question needs its answer; an instruction can go on with a "Got it".
        if !forward, reply == nil { return nil }
        return (forward, reply)
    }

    /// The machine answered that it cannot narrate at all (an older relayd
    /// without the route, or Claude Code missing or signed out), as opposed to
    /// missing one line.
    static func machineCannotNarrate(_ error: Error) -> Bool {
        guard case .httpFailure(let status, let message)? = error as? CodexClientError else { return false }
        switch status {
        case 404, 405, 501: return true
        case 503: return message?.localizedCaseInsensitiveContains("Claude Code") == true
        default: return false
        }
    }

    static func notes(_ brief: RelayCarBrief) -> String {
        var lines = ["Notes on the work:"]
        if let asked = brief.asked { lines.append("The driver asked for: \(asked)") }
        lines.append("Right now: \(stateWords(brief.kind)).")
        if let elapsed = brief.elapsed, elapsed >= 1 { lines.append("Time so far: \(RelayStepClock.short(elapsed)).") }
        if !brief.finished.isEmpty { lines.append("Recent steps, oldest first: \(brief.finished.joined(separator: "; ")).") }
        if let now = brief.now { lines.append("Doing now: \(now).") }
        if let plan = brief.plan { lines.append("Plan: \(plan).") }
        if let request = brief.request { lines.append("It wants permission to: \(request)") }
        if let reason = brief.reason { lines.append("Its reason: \(reason)") }
        if let question = brief.question { lines.append("It asked the driver: \(question)") }
        if let said = brief.said { lines.append("Its latest words: \(said)") }
        if let reply = brief.reply { lines.append("Its final message: \(reply)") }
        return lines.joined(separator: "\n")
    }

    private static func stateWords(_ kind: RelayCarModeStatus.Kind) -> String {
        switch kind {
        case .ready: return "nothing is running"
        case .sending: return "the request is on its way"
        case .working: return "it is working"
        case .needsApproval: return "it is paused, waiting for permission"
        case .needsAnswer: return "it is paused, waiting for an answer"
        case .done: return "it has finished"
        case .failed: return "it failed"
        case .stopped: return "it was stopped"
        }
    }

    /// A model's line made sure to do its job: a request for permission ends
    /// by asking for the answer, even when the model asked in a third
    /// sentence that tidying cut.
    static func completed(_ line: String, for moment: Moment) -> String {
        guard moment == .needsApproval, !line.localizedCaseInsensitiveContains("approve") else { return line }
        return line + " Approve or deny?"
    }

    /// A model's line made fit to say: no markup, no "From the notes," (the
    /// driver never saw any), two sentences at most.
    static func tidy(_ text: String) -> String? {
        var words = text.replacingOccurrences(of: "\"", with: "")
        words = words.replacingOccurrences(
            of: #"^\s*(from|according to|based on) the notes\s*,?\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        if let first = words.first, first.isLowercase {
            words = first.uppercased() + words.dropFirst()
        }
        return RelayCarModeText.firstSentences(words, limit: 240).trimmedNonEmpty
    }

    /// The result of `work`, or nil if it fails or `seconds` pass first: a
    /// slow model must never hold up the car.
    static func race<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}

#if canImport(FoundationModels)
/// The model's call on what the driver said.
@available(iOS 26.0, *)
@Generable
struct RelayCarDecision {
    @Guide(description: "True when the driver is telling the agent to do something, change course or take on new work. False when they are asking a question about the work so far.")
    var forwardToAgent: Bool
    @Guide(description: "What to say back to the driver: one or two short spoken sentences.")
    var reply: String
}

/// Apple's on-device model, used for the narrator's sentences and calls.
/// Nothing leaves the phone, and it costs nothing per update.
@available(iOS 26.0, *)
enum RelayCarOnDeviceVoice {
    static var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    static func say(_ prompt: String, agent: String) async throws -> String {
        let session = LanguageModelSession(instructions: RelayCarNarration.instructions(agent: agent))
        let options = GenerationOptions(temperature: 0.3, maximumResponseTokens: 90)
        return try await session.respond(to: prompt, options: options).content
    }

    static func decide(_ prompt: String, agent: String) async throws -> (forward: Bool, reply: String) {
        let session = LanguageModelSession(instructions: RelayCarNarration.instructions(agent: agent))
        let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 120)
        let decision = try await session.respond(to: prompt, generating: RelayCarDecision.self, options: options).content
        return (decision.forwardToAgent, decision.reply)
    }
}
#endif

/// Speaks for the run and listens for the driver: the narrator's memory (what
/// it last said) and its choice of writer.
///
/// Three writers, best first: Claude Haiku on the driver's own machine (any
/// iPhone, the driver's own subscription), Apple's on-device model, then the
/// fixed sentences. A writer that is slow or failing is passed over, so the
/// car never waits on one.
@MainActor
final class RelayCarNarrator: ObservableObject {
    /// The newest progress update, shown under the headline while it works.
    @Published private(set) var progressLine: String?
    /// How many steps the run had when that update was written. One more
    /// and the update is history: on a live run, the screen saying "now
    /// running the tests" under a headline that has moved on is worse than
    /// saying nothing.
    private(set) var progressSteps = 0
    /// The last thing it said, so "say that again" works.
    private(set) var lastLine: String?
    /// Whether Apple's on-device model writes the words.
    let usesModel: Bool

    /// Asks the machine for words: the instructions and the notes in, the
    /// text out (`CodexClient.narrate`).
    typealias MachineWriter = @Sendable (_ instructions: String, _ prompt: String) async throws -> String
    /// Set by car mode once it knows its machine.
    var machine: MachineWriter?
    /// The machine has said it cannot narrate (no route, no Claude Code, not
    /// signed in): no point asking again this drive.
    private var machineCannot = false
    /// Failed or late calls in a row. Three, and the machine rests for two
    /// minutes: a tunnel or a patch of no signal passes.
    private var machineMisses = 0
    private var machineRestsUntil = Date.distantPast
    private var machineUsable: Bool { machine != nil && !machineCannot && Date() >= machineRestsUntil }

    /// `onDeviceModel` decides for a test whether Apple's model is there,
    /// whatever the phone running it has.
    init(onDeviceModel: Bool? = nil) {
        usesModel = onDeviceModel ?? Self.onDeviceModelIsAvailable
        Logger(subsystem: "com.parikshit.pocvault", category: "car-mode")
            .info("Car mode narrator uses the on-device model: \(self.usesModel, privacy: .public)")
    }

    private static var onDeviceModelIsAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return RelayCarOnDeviceVoice.isAvailable
        }
        #endif
        return false
    }

    /// A new run starts with nothing said about it.
    func startRun() {
        progressLine = nil
        progressSteps = 0
    }

    func line(for moment: RelayCarNarration.Moment, brief: RelayCarBrief) async -> String {
        let prompt = RelayCarNarration.prompt(for: moment, brief: brief)
        var written = await machineText(prompt, agent: brief.agent).flatMap(RelayCarNarration.tidy)
        if written == nil {
            written = await modelLine(prompt, agent: brief.agent)
        }
        written = written.map { RelayCarNarration.completed($0, for: moment) }
        let line = written ?? RelayCarNarration.plainLine(for: moment, brief: brief)
        lastLine = line
        // Only a model's own sentence takes the agent's place on screen; a
        // rule's "is editing code" says less than the agent's words do.
        if moment == .progress, let written {
            progressSteps = brief.steps
            progressLine = written
        }
        return line
    }

    /// What the driver's words are for, and what to say back.
    func reply(to said: String, brief: RelayCarBrief) async -> RelayCarNarration.Reply {
        if let action = RelayCarNarration.plainAction(for: said, brief: brief) {
            return RelayCarNarration.Reply(action: action)
        }
        // Before anything has happened, whatever is said is the next task.
        if brief.kind == .ready || brief.kind == .sending {
            return RelayCarNarration.Reply(action: .forward)
        }
        var decision = await machineText(RelayCarNarration.decisionLinesPrompt(said: said, brief: brief), agent: brief.agent)
            .flatMap(RelayCarNarration.parseDecision)
        if decision == nil,
           let onDevice = await modelDecision(RelayCarNarration.decisionPrompt(said: said, brief: brief), agent: brief.agent) {
            decision = (onDevice.forward, onDevice.reply)
        }
        if let decision {
            if !decision.forward, let words = decision.reply { lastLine = words }
            return RelayCarNarration.Reply(action: decision.forward ? .forward : .answer, words: decision.reply)
        }
        if RelayCarNarration.isStatusQuestion(said) {
            let words = RelayCarNarration.plainStatus(brief)
            lastLine = words
            return RelayCarNarration.Reply(action: .answer, words: words)
        }
        return RelayCarNarration.Reply(action: .forward)
    }

    /// The machine's words, or nil when it has none to give in time. Eight
    /// seconds: a line any later is no longer news.
    private func machineText(_ prompt: String, agent: String) async -> String? {
        guard machineUsable, let machine else { return nil }
        let instructions = RelayCarNarration.instructions(agent: agent)
        let outcome = await RelayCarNarration.race(seconds: 8) { () async -> Result<String, Error> in
            do {
                return .success(try await machine(instructions, prompt))
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case .success(let text)?:
            machineMisses = 0
            return text
        case .failure(let error)?:
            if RelayCarNarration.machineCannotNarrate(error) {
                machineCannot = true
                Logger(subsystem: "com.parikshit.pocvault", category: "car-mode")
                    .info("The machine cannot narrate: \(error.localizedDescription, privacy: .public)")
            } else {
                machineMissed()
            }
            return nil
        case nil:
            machineMissed()
            return nil
        }
    }

    private func machineMissed() {
        machineMisses += 1
        guard machineMisses >= 3 else { return }
        machineMisses = 0
        machineRestsUntil = Date().addingTimeInterval(120)
    }

    /// Model calls that came back empty in a row. A model that keeps failing
    /// (switched off, or its assets missing) is left alone for the drive.
    private var misses = 0

    private var modelUsable: Bool { usesModel && misses < 3 }

    private func modelLine(_ prompt: String, agent: String) async -> String? {
        guard modelUsable else { return nil }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let written = await RelayCarNarration.race(seconds: 6) {
                try await RelayCarOnDeviceVoice.say(prompt, agent: agent)
            }
            misses = written == nil ? misses + 1 : 0
            return written.flatMap(RelayCarNarration.tidy)
        }
        #endif
        return nil
    }

    private func modelDecision(_ prompt: String, agent: String) async -> (forward: Bool, reply: String)? {
        guard modelUsable else { return nil }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let decision = await RelayCarNarration.race(seconds: 6) {
                try await RelayCarOnDeviceVoice.decide(prompt, agent: agent)
            }
            misses = decision == nil ? misses + 1 : 0
            guard let decision, let reply = RelayCarNarration.tidy(decision.reply) else { return nil }
            return (decision.forward, reply)
        }
        #endif
        return nil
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

/// Car mode, built on the grammar of the system's Now Playing and call
/// screens, which a driver already reads without thinking.
///
/// A large tile is the state at a glance. Its glyph is what the agent is doing
/// (a terminal, a pencil, a check), and it takes a colour only when the state
/// needs the driver: amber to approve, green when it is done, red when it
/// failed. Under it, one line says what is happening and a quieter line says
/// more. A thin bar keeps time while it works. Three round controls sit where
/// the thumb lands and keep their places: a second action on the left, the
/// main one in the middle, Repeat on the right.
struct RelayCarModeView: View {
    @ObservedObject var viewModel: RelayChatViewModel
    @ObservedObject var powerModel: RelayMachinePowerModel
    var machineName: String
    let client: CodexClient
    /// Sends what was said through the chat's own send path. Returns why it
    /// could not, in words, or nil once it is on its way.
    let onSend: (String) -> String?
    let onStop: () -> Void
    /// A new chat in another folder. Without it the folder cannot change here.
    let onStartChatInFolder: ((CodexWorkspace) -> Void)?
    /// A fresh conversation in this folder with the same agent.
    let onNewChat: () -> Void
    let onExit: () -> Void

    @Environment(\.relayTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var listener = RelaySpeechTranscriber()
    @StateObject private var voice = RelayCarVoice()
    @StateObject private var narrator = RelayCarNarrator()
    @AppStorage("relay.carMode.speaksUpdates") private var speaksUpdates = true
    @State private var notice: Notice?
    /// News that arrived while the user was talking; said once they finish.
    @State private var heldAnnouncement: String?
    @State private var idleTimerWasDisabled = false
    @State private var picker: Picker?
    /// Applied once the folder list has gone, so the chat underneath is not
    /// swapped while a sheet is still on its way down.
    @State private var pendingFolder: CodexWorkspace?
    /// When the narrator last gave progress, and how many steps it covered.
    @State private var progressSpokenAt = Date.distantPast
    @State private var progressSpokenSteps = 0
    /// The narrator is working out what the driver meant.
    @State private var routing = false

    private struct Notice: Equatable {
        let id = UUID()
        let text: String
        let isProblem: Bool
        /// Overrides the usual tick or warning.
        var symbol: String? = nil
    }

    private enum Picker: String, Identifiable {
        case agent
        case folder

        var id: String { rawValue }
    }

    private enum Metric {
        static let margin: CGFloat = 24
        static let bar: CGFloat = 44
    }

    /// What the screen shows for one state, worked out once per render.
    private struct Face {
        enum Tone { case neutral, warning, success, danger }

        enum Glyph: Equatable {
            /// The agent's own mark, while nothing is happening.
            case mark
            /// The microphone's levels, while the driver talks.
            case levels
            case symbol(String)
            /// A step's symbol inside a turning ring.
            case busy(String)
        }

        struct Progress {
            /// Nil when there is no plan to measure against.
            var fraction: Double?
            var startedAt: Date?
            var trailing: String?
        }

        var tone: Tone = .neutral
        var glyph: Glyph
        var title: String
        var titleMuted = false
        var titleIsCode = false
        var subtitle: String?
        var subtitleTinted = false
        var progress: Progress?
    }

    /// One of the three round controls.
    private struct Control {
        enum Style { case plain, danger, primary, approve }

        let id: String
        let label: String
        let symbol: String
        var style: Style = .plain
        var enabled = true
        var hidden = false
        var busy = false
        /// The microphone's level, for a ring that breathes with the voice.
        var level: Double = 0
        /// Drawn instead of the symbol when set.
        var mark: CodexProvider? = nil
        let action: () -> Void
    }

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
        return viewModel.selectedChoice?.harnessTitle ?? "the agent"
    }

    /// What the agent picker can offer: inside a conversation, its own
    /// harness's models only, as in the composer's model sheet.
    private var sections: RelayModelPickerSections {
        viewModel.pickerSections.restricted(to: viewModel.currentSessionProvider)
    }

    var body: some View {
        let current = status
        let face = face(for: current)
        let provider = markProvider(for: current)
        GeometryReader { geometry in
            let size = geometry.size
            let landscape = size.width > size.height
            let compact = !landscape && size.height < 700
            VStack(spacing: 0) {
                topBar(provider: provider)
                if landscape {
                    let side = max(120, min(size.height - Metric.bar - 24, size.width * 0.4))
                    HStack(alignment: .center, spacing: 32) {
                        tile(face, provider: provider)
                            .frame(width: side, height: side)
                        VStack(alignment: .leading, spacing: 0) {
                            // Short but wide: two lines of its words fit beside the tile.
                            textBlock(face, compact: true, subtitleLines: 2)
                            progressRow(face)
                                .padding(.top, 12)
                            controlsRow(current, compact: true)
                                .padding(.top, 14)
                        }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    tile(face, provider: provider)
                        .padding(.top, compact ? 4 : 12)
                    textBlock(face, compact: compact)
                        .padding(.top, compact ? 18 : 28)
                    progressRow(face)
                        .padding(.top, compact ? 12 : 18)
                    controlsRow(current, compact: compact)
                        .padding(.top, compact ? 16 : 26)
                }
            }
            .padding(.horizontal, Metric.margin)
            .padding(.bottom, compact ? 6 : 12)
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .top) {
                banners
                    .padding(.top, Metric.bar + 6)
                    .padding(.horizontal, Metric.margin)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: current.kind)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: listener.isActive)
        }
        .background(theme.surface0.ignoresSafeArea())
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
            narrator.machine = { [client] instructions, prompt in
                try await client.narrate(instructions: instructions, prompt: prompt)
            }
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

    // MARK: Faces

    private func face(for status: RelayCarModeStatus) -> Face {
        let agent = agentName(for: status)
        if listener.isActive {
            let heard = listener.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            return Face(
                glyph: .levels,
                title: heard.isEmpty ? "Listening…" : heard,
                titleMuted: heard.isEmpty,
                subtitle: listener.phase == .finalizing ? "Catching your last words…" : "Tap Send when you're done"
            )
        }
        switch status.kind {
        case .ready:
            return Face(glyph: .mark, title: "What should \(agent) do?", subtitle: "Tap Talk and say it")
        case .sending:
            return Face(
                glyph: .symbol("arrow.up"),
                title: status.prompt.map { "“\($0)”" } ?? "Sending…",
                subtitle: "Sending to \(agent)"
            )
        case .working:
            return workingFace(status, agent: agent)
        case .needsApproval:
            guard status.approval != nil else {
                return Face(
                    tone: .warning,
                    glyph: .symbol("hand.raised"),
                    title: "Loading the request…",
                    titleMuted: true,
                    subtitle: "\(agent) needs your OK",
                    subtitleTinted: true
                )
            }
            // The command itself is the thing to approve; its reason comes
            // from what the agent said just before asking.
            let command = status.approval?.command == nil ? nil : status.progress
            return Face(
                tone: .warning,
                glyph: .symbol("hand.raised"),
                title: command ?? status.detail ?? "Approve this?",
                titleIsCode: command != nil,
                subtitle: status.message ?? "\(agent) needs your OK",
                subtitleTinted: status.message == nil
            )
        case .needsAnswer:
            return Face(
                tone: .warning,
                glyph: .symbol("questionmark"),
                title: status.detail ?? "It has a question.",
                subtitle: "Answer it on the chat screen",
                subtitleTinted: true
            )
        case .done:
            let lead = RelayCarModeText.lead(status.detail ?? "", minimum: 24, limit: 90).lead
            return Face(
                tone: .success,
                glyph: .symbol("checkmark"),
                title: lead ?? "Done.",
                subtitle: took(status).map { "Done in \($0)" } ?? "Done",
                subtitleTinted: true
            )
        case .failed:
            let lead = RelayCarModeText.lead(status.detail ?? "", minimum: 24, limit: 90).lead
            return Face(
                tone: .danger,
                glyph: .symbol("exclamationmark"),
                title: lead ?? "It stopped with an error.",
                subtitle: took(status).map { "\(status.headline) after \($0)" } ?? status.headline,
                subtitleTinted: true
            )
        case .stopped:
            return Face(glyph: .symbol("stop.fill"), title: "You stopped this run.", subtitle: "Tap Talk to start something new")
        }
    }

    private func workingFace(_ status: RelayCarModeStatus, agent: String) -> Face {
        var face: Face
        if let step = status.current {
            let title: String
            if let detail = step.detail {
                // "Editing pricing.ts"; a step already in words stands alone.
                title = step.describes ? detail : "\(step.verb) \(detail)"
            } else {
                title = "\(step.verb)…"
            }
            face = Face(glyph: .busy(step.symbol), title: title)
        } else if status.headline.hasPrefix("Stopping") {
            return Face(glyph: .symbol("stop.fill"), title: "Stopping…", titleMuted: true, subtitle: "\(agent) is wrapping up")
        } else if status.headline == "Queued" {
            face = Face(glyph: .busy("hourglass"), title: status.detail ?? "Waiting to start", subtitle: "Queued")
        } else {
            face = Face(glyph: .busy("ellipsis"), title: status.detail ?? "Thinking…")
        }
        if face.subtitle == nil, let line = narrator.progressLine, narrator.progressSteps == status.steps {
            // The narrator's own sentence, rather than the agent's raw words,
            // for as long as the run is where the sentence says it is.
            face.subtitle = line
        }
        if face.subtitle == nil {
            let busy = viewModel.subagents.filter(\.isWorking).count
            if busy > 0 {
                face.subtitle = "\(busy) subagent\(busy == 1 ? "" : "s") working"
            } else if let message = status.message {
                face.subtitle = message
            } else if let task = status.tasks?.current {
                face.subtitle = task
            } else {
                face.subtitle = "\(agent) is working"
            }
        }
        let steps = status.steps
        face.progress = Face.Progress(
            fraction: status.tasks.map(\.fraction),
            startedAt: status.startedAt,
            trailing: status.tasks.map { "\($0.done) of \($0.total) tasks" }
                ?? (steps > 0 ? "\(steps) step\(steps == 1 ? "" : "s")" : nil)
        )
        return face
    }

    /// How long a finished turn took, when it took long enough to say.
    private func took(_ status: RelayCarModeStatus) -> String? {
        status.duration.flatMap { $0 >= 1 ? RelayStepClock.short($0) : nil }
    }

    private func markProvider(for status: RelayCarModeStatus) -> CodexProvider? {
        status.agent
            ?? viewModel.activeConversationJob?.provider
            ?? viewModel.selectedChoice?.executionProvider
    }

    private func agentName(for status: RelayCarModeStatus) -> String {
        status.agent.map { RelayModelChoice.harnessTitle(for: $0) } ?? agentName
    }

    // MARK: Top bar

    private func topBar(provider: CodexProvider?) -> some View {
        HStack(spacing: 8) {
            barButton("chevron.down", tint: theme.foreground, action: exit)
                .accessibilityLabel("Exit car mode")
                .accessibilityIdentifier("relay-car-exit")

            sessionMenu(provider: provider)
                .frame(maxWidth: .infinity)

            barButton(
                speaksUpdates ? "speaker.wave.2.fill" : "speaker.slash.fill",
                tint: speaksUpdates ? theme.foreground : theme.foregroundMuted
            ) {
                speaksUpdates.toggle()
                if !speaksUpdates { voice.stop() }
                show(speaksUpdates ? "Updates will be read aloud." : "Updates won't be read aloud.", isProblem: false)
            }
            .accessibilityLabel("Read updates aloud")
            .accessibilityValue(speaksUpdates ? "On" : "Off")
            .accessibilityIdentifier("relay-car-voice")
        }
        .frame(height: Metric.bar)
    }

    /// The agent and folder are the screen's title; tapping it changes either.
    private func sessionMenu(provider: CodexProvider?) -> some View {
        Menu {
            Button {
                picker = .agent
            } label: {
                Text("Agent")
                Text(agentLine)
                Image(systemName: "cpu")
            }
            .disabled(sections.isEmpty)

            Button {
                picker = .folder
            } label: {
                Text("Folder")
                Text(folderTitle)
                Image(systemName: "folder")
            }
            .disabled(onStartChatInFolder == nil)
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 6) {
                    if let provider {
                        RelayProviderMark(provider: provider, size: 14, tint: theme.foreground)
                    }
                    Text(agentTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.foregroundMuted)
                }
                Text(sessionSubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.foregroundMuted)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, minHeight: Metric.bar)
            .contentShape(Rectangle())
        }
        .disabled(listener.isActive)
        .accessibilityLabel("\(agentLine), in \(folderTitle). Change agent or folder")
        .accessibilityIdentifier("relay-car-session")
    }

    private var agentTitle: String {
        guard let choice = viewModel.selectedChoice else { return "Car mode" }
        return choice.mode == .chat ? choice.model.provider.displayName : choice.harnessTitle
    }

    private var agentLine: String {
        viewModel.selectedChoice?.chipLabel ?? (sections.isEmpty ? "Loading agents…" : "Choose an agent")
    }

    private var folderTitle: String {
        viewModel.projectLabel?.trimmedNonEmpty ?? "No folder"
    }

    private var sessionSubtitle: String {
        guard let choice = viewModel.selectedChoice else { return folderTitle }
        let model = choice.mode == .chat
            ? "Chat · \(choice.shortModelLabel)"
            : (choice.isProviderDefault ? "Default model" : choice.shortModelLabel)
        return "\(model) · \(folderTitle)"
    }

    private func barButton(_ systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Metric.bar, height: Metric.bar)
                .contentShape(Rectangle())
        }
        .buttonStyle(RelayCarPressStyle())
    }

    // MARK: Tile

    private func tile(_ face: Face, provider: CodexProvider?) -> some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.1, style: .continuous)
                    .fill(tileFill(face.tone))
                glyph(face, side: side, provider: provider)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func glyph(_ face: Face, side: CGFloat, provider: CodexProvider?) -> some View {
        let color = toneColor(face.tone)
        switch face.glyph {
        case .mark:
            if let provider {
                RelayProviderMark(provider: provider, size: side * 0.3, tint: color)
            } else {
                symbol("mic", side: side, color: color)
            }
        case .levels:
            levels(side: side, color: color)
        case .symbol(let name):
            symbol(name, side: side, color: color)
        case .busy(let name):
            ZStack {
                spinner(side: side, color: color)
                if name == "ellipsis" {
                    // Thinking: the dots take turns, like someone typing.
                    Image(systemName: name)
                        .font(.system(size: side * 0.15, weight: .medium))
                        .foregroundStyle(color)
                        .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                } else {
                    Image(systemName: name)
                        .font(.system(size: side * 0.15, weight: .medium))
                        .foregroundStyle(color)
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .smooth, value: name)
                }
            }
        }
    }

    private func symbol(_ name: String, side: CGFloat, color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: side * 0.27, weight: .medium))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
            .animation(reduceMotion ? nil : .smooth, value: name)
    }

    /// A short arc turning around a faint track: busy, at any distance.
    private func spinner(side: CGFloat, color: Color) -> some View {
        let width = max(3, side * 0.011)
        return ZStack {
            Circle()
                .stroke(color.opacity(0.12), lineWidth: width)
            TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
                let period = 1.4
                let turn = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: period) / period
                Circle()
                    .trim(from: 0, to: 0.22)
                    .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360 - 90))
            }
        }
        .frame(width: side * 0.5, height: side * 0.5)
    }

    /// The last few seconds of loudness, newest on the right: proof the
    /// microphone is hearing the driver.
    private func levels(side: CGFloat, color: Color) -> some View {
        let samples = RelayComposerLogic.paddedLevels(listener.levels, count: 24)
        let bar = side * 0.02
        return HStack(alignment: .center, spacing: side * 0.014) {
            ForEach(samples.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: bar, height: max(bar, side * 0.44 * samples[index]))
            }
        }
        .frame(height: side * 0.44)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: samples)
    }

    private func tileFill(_ tone: Face.Tone) -> Color {
        switch tone {
        case .neutral: return theme.foreground.opacity(theme.isDark ? 0.07 : 0.045)
        case .warning: return theme.statusWarning.opacity(theme.isDark ? 0.18 : 0.14)
        case .success: return theme.statusSuccess.opacity(theme.isDark ? 0.18 : 0.14)
        case .danger: return theme.statusDanger.opacity(theme.isDark ? 0.18 : 0.12)
        }
    }

    private func toneColor(_ tone: Face.Tone) -> Color {
        switch tone {
        case .neutral: return theme.foreground
        case .warning: return theme.statusWarning
        case .success: return theme.statusSuccess
        case .danger: return theme.statusDanger
        }
    }

    // MARK: Words

    /// A title and one quieter line, in boxes of fixed height so the tile
    /// above them never shifts while the agent's words come in.
    private func textBlock(_ face: Face, compact: Bool, subtitleLines: Int? = nil) -> some View {
        let titleSize: CGFloat = compact ? 21 : 24
        let titleLines = compact ? 2 : 3
        let subtitleLines = subtitleLines ?? (compact ? 1 : 2)
        return ZStack(alignment: .topLeading) {
            // The most the words can take, so the space never changes.
            VStack(alignment: .leading, spacing: 6) {
                reserve(lines: titleLines, font: .system(size: titleSize, weight: .semibold))
                reserve(lines: subtitleLines, font: .system(size: 17))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(face.title)
                    .font(face.titleIsCode
                          ? .system(size: titleSize - 2, weight: .semibold, design: .monospaced)
                          : .system(size: titleSize, weight: .semibold))
                    .tracking(face.titleIsCode ? 0 : -0.3)
                    .foregroundStyle(face.titleMuted ? theme.foregroundMuted : theme.foreground)
                    .lineLimit(titleLines)
                    .minimumScaleFactor(0.85)
                if let subtitle = face.subtitle {
                    Text(subtitle)
                        .font(.system(size: 17, weight: face.subtitleTinted ? .semibold : .regular))
                        .foregroundStyle(face.subtitleTinted ? toneColor(face.tone) : theme.foregroundMuted)
                        .lineLimit(subtitleLines)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(listener.isActive ? "relay-car-transcript" : "relay-car-status")
    }

    /// Room for a number of lines of a font, held whatever the text is.
    private func reserve(lines: Int, font: Font) -> some View {
        Text(Array(repeating: "A", count: lines).joined(separator: "\n"))
            .font(font)
            .hidden()
            .accessibilityHidden(true)
    }

    // MARK: Progress

    private func progressRow(_ face: Face) -> some View {
        let progress = face.progress
        return VStack(spacing: 8) {
            progressTrack(progress)
            HStack(spacing: 8) {
                if let start = progress?.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        Text(RelayStepClock.clock(context.date.timeIntervalSince(start)))
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 0)
                Text(progress?.trailing ?? " ")
            }
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .foregroundStyle(theme.foregroundMuted)
            .frame(height: 16)
        }
        .opacity(progress == nil ? 0 : 1)
        .accessibilityHidden(progress == nil)
    }

    /// The plan's share done when there is a plan; otherwise a short sweep,
    /// which says "still going" without inventing a percentage.
    private func progressTrack(_ progress: Face.Progress?) -> some View {
        let track = theme.foreground.opacity(theme.isDark ? 0.14 : 0.1)
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(track)
                if let fraction = progress?.fraction {
                    Capsule(style: .continuous)
                        .fill(theme.foreground)
                        .frame(width: max(5, width * fraction))
                } else if progress != nil {
                    TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
                        let period = 1.8
                        let phase = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: period) / period
                        let segment = width * 0.28
                        Capsule(style: .continuous)
                            .fill(theme.foreground.opacity(0.75))
                            .frame(width: segment)
                            .offset(x: (width + segment) * phase - segment)
                    }
                    .clipShape(Capsule(style: .continuous))
                }
            }
        }
        .frame(height: 5)
    }

    // MARK: Controls

    private func controlsRow(_ status: RelayCarModeStatus, compact: Bool) -> some View {
        let set = controls(for: status)
        let side: CGFloat = compact ? 58 : 66
        let main: CGFloat = compact ? 72 : 82
        return HStack(alignment: .top, spacing: 0) {
            controlView(set.left, size: side, slot: main)
            controlView(set.center, size: main, slot: main)
            controlView(set.right, size: side, slot: main)
        }
    }

    /// Left, middle, right. The middle one is the thing to do now.
    private func controls(for status: RelayCarModeStatus) -> (left: Control, center: Control, right: Control) {
        let repeatControl = Control(
            id: "relay-car-repeat",
            label: "Repeat",
            symbol: "arrow.counterclockwise",
            enabled: status.kind != .ready
        ) {
            let brief = brief(for: status)
            Task {
                let line = await narrator.line(for: .status, brief: brief)
                voice.speak(line, interrupting: true)
            }
        }

        if listener.isActive {
            let finishing = listener.phase == .finalizing
            return (
                Control(id: "relay-car-cancel", label: "Cancel", symbol: "xmark") {
                    listener.cancel()
                    show("Cancelled. Nothing was sent.", isProblem: false)
                },
                Control(
                    id: "relay-car-talk",
                    label: "Send",
                    symbol: "arrow.up",
                    style: .primary,
                    enabled: !finishing,
                    busy: finishing,
                    level: listener.levels.last ?? 0,
                    action: talkTapped
                ),
                Control(id: "relay-car-repeat", label: "Repeat", symbol: "arrow.counterclockwise", hidden: true) {}
            )
        }

        let talk = Control(
            id: "relay-car-talk",
            label: routing ? "One moment" : "Talk",
            symbol: "mic.fill",
            style: .primary,
            enabled: !routing,
            busy: routing,
            action: talkTapped
        )

        if status.kind == .needsApproval, let approval = status.approval {
            let canDeny = approval.availableDecisions.contains(CodexApprovalDecision.decline.rawValue)
            let canApprove = approval.availableDecisions.contains(CodexApprovalDecision.accept.rawValue)
            return (
                Control(id: "relay-car-deny", label: "Deny", symbol: "xmark", style: .danger, enabled: canDeny) {
                    decide(approval, .decline)
                },
                Control(id: "relay-car-approve", label: "Approve", symbol: "checkmark", style: .approve, enabled: canApprove) {
                    decide(approval, .accept)
                },
                repeatControl
            )
        }

        if isRunning {
            return (
                Control(id: "relay-car-stop", label: "Stop", symbol: "stop.fill", style: .danger, action: stopRun),
                talk,
                repeatControl
            )
        }

        if viewModel.messages.isEmpty {
            // Nothing has happened yet: the choices worth making first.
            return (
                Control(
                    id: "relay-car-agent",
                    label: "Agent",
                    symbol: "cpu",
                    enabled: !sections.isEmpty,
                    mark: markProvider(for: status)
                ) {
                    picker = .agent
                },
                talk,
                Control(id: "relay-car-folder", label: "Folder", symbol: "folder", enabled: onStartChatInFolder != nil) {
                    picker = .folder
                }
            )
        }

        return (
            Control(id: "relay-car-new-chat", label: "New chat", symbol: "square.and.pencil", action: startNewChat),
            talk,
            repeatControl
        )
    }

    private func controlView(_ control: Control, size: CGFloat, slot: CGFloat) -> some View {
        Button(action: control.action) {
            VStack(spacing: 10) {
                ZStack {
                    if control.style == .primary, control.level > 0.02 {
                        // The ring breathes with the voice while it listens.
                        Circle()
                            .stroke(theme.foreground.opacity(0.3), lineWidth: 2)
                            .frame(width: size, height: size)
                            .scaleEffect(1 + 0.3 * min(1, control.level))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: control.level)
                    }
                    Circle()
                        .fill(circleFill(control.style))
                        .frame(width: size, height: size)
                    if control.busy {
                        ProgressView()
                            .tint(glyphColor(control.style))
                    } else if let mark = control.mark {
                        RelayProviderMark(provider: mark, size: size * 0.38, tint: glyphColor(control.style))
                    } else {
                        Image(systemName: control.symbol)
                            .font(.system(size: size * 0.33, weight: .semibold))
                            .foregroundStyle(glyphColor(control.style))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(height: slot)
                Text(control.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RelayCarPressStyle())
        .disabled(!control.enabled || control.hidden)
        .opacity(control.hidden ? 0 : (control.enabled ? 1 : 0.35))
        .accessibilityHidden(control.hidden)
        .accessibilityLabel(control.label)
        .accessibilityIdentifier(control.id)
    }

    private func circleFill(_ style: Control.Style) -> Color {
        switch style {
        case .plain: return theme.foreground.opacity(theme.isDark ? 0.1 : 0.06)
        case .danger: return theme.statusDanger.opacity(theme.isDark ? 0.18 : 0.12)
        case .primary: return theme.foreground
        case .approve: return theme.statusSuccess
        }
    }

    private func glyphColor(_ style: Control.Style) -> Color {
        switch style {
        case .plain: return theme.foreground
        case .danger: return theme.statusDanger
        case .primary: return theme.surface0
        case .approve: return theme.isDark ? theme.surface0 : .white
        }
    }

    // MARK: Banners

    /// Short news below the top bar: a machine that is off, or what just
    /// happened. Problems stay longer than confirmations.
    private var banners: some View {
        VStack(spacing: 8) {
            if powerModel.isDown, !listener.isActive {
                machineBanner
            }
            if let notice {
                noticeBanner(notice)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: notice)
        .task(id: notice?.id) {
            guard let shown = notice else { return }
            // An answer stays while it is being read out.
            try? await Task.sleep(for: .seconds(shown.isProblem ? 6 : (shown.symbol == nil ? 3 : 8)))
            if notice?.id == shown.id { notice = nil }
        }
    }

    private var machineBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "power")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.statusWarning)
            Text(RelayComposerMachineState(status: powerModel.status, machineName: machineName, onStart: {}).message)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineLimit(2)
            if powerModel.status == .off {
                Button("Start") {
                    Task { await powerModel.start() }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.foreground)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(theme.foreground.opacity(theme.isDark ? 0.12 : 0.08), in: Capsule(style: .continuous))
                .accessibilityIdentifier("relay-car-start-machine")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, powerModel.status == .off ? 8 : 16)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(theme.surface2, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func noticeBanner(_ notice: Notice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.symbol ?? (notice.isProblem ? "exclamationmark.circle.fill" : "checkmark.circle.fill"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(notice.isProblem ? theme.statusWarning : theme.foregroundMuted)
            Text(notice.text)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(theme.surface2, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(theme.isDark ? 0.35 : 0.1), radius: 18, y: 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("relay-car-notice")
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

    /// What the driver said goes to the narrator first: it answers
    /// questions itself, takes yes, no and stop as commands, and passes the
    /// rest to the agent.
    private func send(_ said: String) {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            show("I didn't catch that. Tap Talk and try again.", isProblem: true, speak: true)
            return
        }
        let brief = brief(for: status)
        routing = true
        Task {
            let reply = await narrator.reply(to: words, brief: brief)
            routing = false
            act(on: reply, said: words)
        }
    }

    private func act(on reply: RelayCarNarration.Reply, said: String) {
        let current = status
        switch reply.action {
        case .approve, .deny:
            if let approval = current.approval {
                decide(approval, reply.action == .approve ? .accept : .decline)
                say(reply.action == .approve ? "Approved." : "Denied.")
            } else {
                forward(said, confirmation: nil)
            }
        case .stop:
            if isRunning {
                stopRun()
            } else {
                say("Nothing is running.")
            }
        case .newChat:
            startNewChat()
        case .sayAgain:
            say(narrator.lastLine ?? RelayCarNarration.plainStatus(brief(for: current)))
        case .nevermind:
            say("Okay.")
        case .answer:
            let words = reply.words ?? RelayCarNarration.plainStatus(brief(for: current))
            notice = Notice(text: words, isProblem: false, symbol: "bubble.left.fill")
            say(words)
        case .forward:
            forward(said, confirmation: reply.words)
        }
    }

    private func forward(_ said: String, confirmation: String?) {
        if let problem = onSend(said) {
            show(problem, isProblem: true, speak: true)
            return
        }
        say(confirmation ?? "Got it.")
    }

    /// Talking back to the driver. Replies are spoken even with updates
    /// muted: the driver asked.
    private func say(_ words: String) {
        voice.speak(words, interrupting: true)
    }

    private func stopRun() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        voice.stop()
        onStop()
        show("Stopping \(agentName).", isProblem: false)
    }

    private func startNewChat() {
        voice.stop()
        onNewChat()
        show("New chat with \(agentName).", isProblem: false)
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
        let resumed = previous.kind == .working || previous.kind == .needsApproval || previous.kind == .needsAnswer
        if current.kind == .sending || (current.kind == .working && !resumed) {
            // A new run: its updates start from nothing.
            narrator.startRun()
            progressSpokenAt = Date()
            progressSpokenSteps = 0
        }
        if let moment = RelayCarNarration.moment(from: previous, to: current) {
            feel(moment)
            narrate(moment, status: current)
        } else if current.kind == .working,
                  current.steps > progressSpokenSteps,
                  Date().timeIntervalSince(progressSpokenAt) >= 40 {
            // A long run gets a sentence of news now and then, never a
            // running commentary.
            progressSpokenAt = Date()
            progressSpokenSteps = current.steps
            narrate(.progress, status: current)
        }
    }

    /// News is felt as well as heard: the same taps the system uses.
    private func feel(_ moment: RelayCarNarration.Moment) {
        let haptics = UINotificationFeedbackGenerator()
        switch moment {
        case .done: haptics.notificationOccurred(.success)
        case .needsApproval, .needsAnswer: haptics.notificationOccurred(.warning)
        case .failed: haptics.notificationOccurred(.error)
        case .progress, .status: break
        }
    }

    private func narrate(_ moment: RelayCarNarration.Moment, status: RelayCarModeStatus) {
        let brief = brief(for: status)
        Task {
            let line = await narrator.line(for: moment, brief: brief)
            guard speaksUpdates else { return }
            if listener.isActive {
                heldAnnouncement = line
            } else {
                voice.speak(line)
            }
        }
    }

    /// The run in facts, for the narrator.
    private func brief(for status: RelayCarModeStatus) -> RelayCarBrief {
        var brief = RelayCarBrief(agent: agentName(for: status), kind: status.kind)
        brief.asked = viewModel.messages.last(where: { $0.role == .user })
            .flatMap { RelayCarModeText.excerpt($0.text, limit: 240).trimmedNonEmpty }
        if let step = status.current {
            brief.now = step.detail.map { step.describes ? $0 : "\(step.verb) \($0)" } ?? step.verb
            brief.nowSpoken = RelayCarNarration.spokenActivity(step)
        }
        brief.finished = status.recent.map { step in
            let line = step.detail.map { step.describes ? $0 : "\(step.verb) \($0)" } ?? step.verb
            return step.failed ? "\(line) (failed)" : line
        }
        brief.said = status.message ?? (status.kind == .working && status.current == nil ? status.detail : nil)
        brief.plan = status.tasks.map { tasks in
            "\(tasks.done) of \(tasks.total) planned tasks done" + (tasks.current.map { "; now \($0)" } ?? "")
        }
        if let approval = status.approval, status.kind == .needsApproval {
            brief.request = approval.command.map { "run \(RelayCarModeText.excerpt($0, limit: 160))" } ?? approval.title
            brief.reason = status.message
        }
        if status.kind == .needsAnswer {
            brief.question = status.detail
        }
        brief.reply = status.reply
        brief.elapsed = status.duration ?? status.startedAt.map { Date().timeIntervalSince($0) }
        brief.steps = status.steps
        return brief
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

/// Presses read as a slight sink, so a tap registers without looking.
private struct RelayCarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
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
