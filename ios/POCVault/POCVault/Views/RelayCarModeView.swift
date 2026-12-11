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
    /// Set when speech is stopped to hand the audio session immediately to the mic.
    private var suppressSessionDeactivation = false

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
        suppressSessionDeactivation = false
        if interrupting, synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        try? RelaySpeechTranscriber.activateAudioSession(for: .handsFree)
        let utterance = AVSpeechUtterance(string: RelayCarModeText.speakable(words))
        utterance.voice = Self.voice
        synthesizer.speak(utterance)
        isSpeaking = true
    }

    func stop(releaseAudioSession: Bool = true) {
        suppressSessionDeactivation = !releaseAudioSession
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
        // Ducked music and podcasts come back once Relay stops talking —
        // unless we are handing the audio session straight to the microphone.
        guard !suppressSessionDeactivation, !isMicrophoneLive() else { return }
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
        case switchFolder, switchChat, retry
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
        if ["switch folder", "change folder", "pick a folder", "choose a folder", "open folders"].contains(words) {
            return .switchFolder
        }
        if ["switch chat", "switch session", "recent chats", "show chats", "open chats"].contains(words) {
            return .switchChat
        }
        if (brief.kind == .failed || brief.kind == .stopped),
           ["retry", "try again", "run it again", "redo that"].contains(words) {
            return .retry
        }
        return nil
    }

    /// Matches a spoken reply against a single-choice question's options, by label or ordinal ("first", "option 2").
    static func matchedOption(
        for said: String,
        options: [CodexApprovalQuestion.Option]
    ) -> CodexApprovalQuestion.Option? {
        guard !options.isEmpty else { return nil }
        let words = normalized(said)
        guard !words.isEmpty else { return nil }

        // 1. Exact label match
        if let exact = options.first(where: { normalized($0.label) == words }) {
            return exact
        }
        // 2. Spoken phrase contains an option label (prefer longest label so "Postgres 16" beats "Postgres")
        let byLength = options.sorted { $0.label.count > $1.label.count }
        for option in byLength {
            let label = normalized(option.label)
            guard label.count >= 2 else { continue }
            if words == label
                || words.hasPrefix(label + " ")
                || words.hasSuffix(" " + label)
                || words.contains(" " + label + " ") {
                return option
            }
        }
        // 3. Explicit ordinal ("option 1", "first one", "second", "last one")
        if ["last", "last one", "the last", "the last one"].contains(words) {
            return options.last
        }
        let multiWordOrdinals: [(Int, [String])] = [
            (0, ["first one", "option 1", "option one", "number 1", "number one", "choice 1", "choice one"]),
            (1, ["second one", "option 2", "option two", "number 2", "number two", "choice 2", "choice two"]),
            (2, ["third one", "option 3", "option three", "number 3", "number three", "choice 3", "choice three"]),
            (3, ["fourth one", "option 4", "option four", "number 4", "number four", "choice 4", "choice four"]),
        ]
        for (index, cues) in multiWordOrdinals where index < options.count {
            if cues.contains(where: { words == $0 || words.hasSuffix(" " + $0) || words.hasPrefix($0 + " ") }) {
                return options[index]
            }
        }
        let exactSingleOrdinals: [(Int, [String])] = [
            (0, ["1", "one", "first", "the first"]),
            (1, ["2", "two", "second", "the second"]),
            (2, ["3", "three", "third", "the third"]),
            (3, ["4", "four", "fourth", "the fourth"]),
        ]
        for (index, cues) in exactSingleOrdinals where index < options.count {
            if cues.contains(words) {
                return options[index]
            }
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
    var sessions: [CodexThreadFeedItem] = []
    var preloadedWorkspaces: [CodexWorkspace] = []
    var onSelectSession: ((CodexThreadFeedItem) -> Void)? = nil
    var onRefreshSessions: (() -> Void)? = nil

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
                    onExit: { isPresented.wrappedValue = false },
                    sessions: sessions,
                    preloadedWorkspaces: preloadedWorkspaces,
                    onSelectSession: onSelectSession,
                    onRefreshSessions: onRefreshSessions
                )
                .environment(\.relayTheme, theme)
            }
            .onChange(of: isPresented.wrappedValue) { _, presenting in
                if presenting { onPresent() }
            }
    }
}

// MARK: - Screen

/// Car mode: a calm, glanceable voice interface built for a mounted phone.
///
/// Three clear regions keep every tap target unmistakable at arm's length:
/// 1. Top bar: dismiss, active folder & agent header (opens Agent & Voice), and spoken updates toggle.
/// 2. Center stage: single state indicator with open typography (idle/listening) or an elevated
///    card (working, approvals, questions, and results).
/// 3. Bottom controls: unified rounded-20 bar with labeled side buttons (Chats / Folders when idle,
///    Stop / Status while running) flanking the primary Talk / Send / Approve controls.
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
    /// Recent chats and active runs across the machine for seamless in-car switching.
    var sessions: [CodexThreadFeedItem] = []
    /// Preloaded workspaces from the sidebar store so Folders opens instantly with no spinner.
    var preloadedWorkspaces: [CodexWorkspace] = []
    var onSelectSession: ((CodexThreadFeedItem) -> Void)? = nil
    var onRefreshSessions: (() -> Void)? = nil

    @Environment(\.relayTheme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var listener = RelaySpeechTranscriber()
    @StateObject private var voice = RelayCarVoice()
    @StateObject private var narrator = RelayCarNarrator()
    @AppStorage("relay.carMode.speaksUpdates") private var speaksUpdates = true
    @AppStorage("relay.carMode.autoSend") private var autoSendEnabled = true
    @State private var notice: Notice?
    /// The sentence currently being spoken so the driver can glance over road noise.
    @State private var activeSpokenLine: String?
    /// News that arrived while the user was talking; said once they finish.
    @State private var heldAnnouncement: String?
    @State private var idleTimerWasDisabled = false
    @State private var activeSheet: CockpitSheet?
    /// Applied once the switcher sheet dismisses cleanly.
    @State private var pendingFolder: CodexWorkspace?
    @State private var pendingSession: CodexThreadFeedItem?
    @State private var pendingConsentPrompt: (provider: CodexProvider, text: String)?
    /// Smooth 0...1 countdown sweep for hands-free silence auto-send.
    @State private var autoSendProgress: Double = 0
    /// When the narrator last gave progress, and how many steps it covered.
    @State private var progressSpokenAt = Date.distantPast
    @State private var progressSpokenSteps = 0
    /// The narrator is working out what the driver meant.
    @State private var routing = false

    private struct Notice: Equatable {
        let id = UUID()
        let text: String
        let isProblem: Bool
        var symbol: String? = nil
    }

    private enum CockpitSheet: Identifiable {
        case chats
        case folders
        case agent
        case activity
        case fullReply(title: String, body: String)
        case consent(CodexProvider)

        var id: String {
            switch self {
            case .chats: return "chats"
            case .folders: return "folders"
            case .agent: return "agent"
            case .activity: return "activity"
            case .fullReply: return "full-reply"
            case .consent(let provider): return "consent-\(provider.rawValue)"
            }
        }
    }

    private enum Metric {
        static let margin: CGFloat = 20
        static let bar: CGFloat = 48
    }

    private struct QuickAction: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var emphasized = false
        let action: () -> Void
    }

    /// What the cockpit displays for one state, derived once per render.
    private struct Face {
        enum Tone: Equatable { case neutral, active, listening, warning, success, danger }

        enum Glyph: Equatable {
            case readyAcoustic
            case levels
            case symbol(String)
            case busy(String)
        }

        enum Presentation: Equatable {
            /// Open, breathable typography directly on the atmospheric stage (idle/listening).
            case editorial
            /// Elevated layered glass telemetry or decision card (working/approval/question/done/failed).
            case elevatedCard
        }

        struct Progress {
            var fraction: Double?
            var startedAt: Date?
            var trailing: String?
            var taskCount: (done: Int, total: Int)?
            var activeSubagents: Int = 0
        }

        var tone: Tone = .neutral
        var presentation: Presentation = .editorial
        var badge: String
        var glyph: Glyph
        var title: String
        var titleMuted = false
        var subtitle: String?
        var subtitleTinted = false
        var commandPreview: String? = nil
        var recentSteps: [RelayCarModeStatus.Step] = []
        var progress: Progress? = nil
        var questionPrompt: (approval: CodexApproval, question: CodexApprovalQuestion)? = nil
        var fullReplyText: String? = nil
        var canInspectActivity = false
        var canRetry = false
        var needsFolderAction = false
        var needsExitToAnswer = false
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

    private var hasBoundFolder: Bool {
        viewModel.workspacePath?.trimmedNonEmpty != nil || viewModel.workspaceID?.trimmedNonEmpty != nil
    }

    private var isChatOnlyMode: Bool {
        viewModel.selectedChoice?.mode == .chat && !hasBoundFolder
    }

    private var needsFolderSelection: Bool {
        (viewModel.needsProjectForTask || viewModel.workspaceFolderMissing)
            && onStartChatInFolder != nil
            && !isRunning
    }

    private var backgroundNeedsAttention: Bool {
        let currentSession = viewModel.nativeSessionID
        return sessions.contains { item in
            guard item.status == .waitingForApproval else { return false }
            if let currentSession, item.sessionID == currentSession { return false }
            return true
        }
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

    private var lastUserPrompt: String? {
        viewModel.messages.last(where: { $0.role == .user })?.text.trimmedNonEmpty
    }

    var body: some View {
        let current = status
        let face = face(for: current)
        let provider = markProvider(for: current)
        GeometryReader { geometry in
            let size = geometry.size
            let landscape = size.width > size.height
            let compact = !landscape && size.height < 740

            ZStack {
                // Layer 0: Atmospheric dual-bloom telemetry backdrop
                cockpitBackdrop(tone: face.tone, provider: provider, landscape: landscape)

                VStack(spacing: 0) {
                    // Layer 1: Minimal zero-truncation top bar
                    topBar(provider: provider, tone: face.tone)
                        .padding(.bottom, landscape ? 8 : (compact ? 6 : 10))

                    // Layer 2 & 3: Stage + Anchored Frosted Cockpit Console
                    if landscape {
                        landscapeStage(face: face, status: current, provider: provider, size: size)
                    } else {
                        portraitStage(face: face, status: current, provider: provider, size: size, compact: compact)
                    }
                }
                .padding(.horizontal, Metric.margin)
                .padding(.top, landscape ? 4 : 6)
                .padding(.bottom, landscape ? 8 : (compact ? 6 : 12))
                .frame(width: size.width, height: size.height)
            }
            .overlay(alignment: .top) {
                banners
                    .padding(.top, Metric.bar + (landscape ? 10 : 12))
                    .padding(.horizontal, Metric.margin)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: current.kind)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: listener.isActive)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: voice.isSpeaking)
        }
        .preferredColorScheme(theme.colorScheme)
        .sheet(item: $activeSheet, onDismiss: applyPendingSwitch) { sheet in
            switch sheet {
            case .chats:
                RelayCarChatsSheet(
                    currentFolderPath: viewModel.workspacePath,
                    currentFolderTitle: headerTitle,
                    currentWorkspaceID: viewModel.workspaceID,
                    currentSessionID: viewModel.nativeSessionID,
                    currentJobID: viewModel.activeConversationJob?.id,
                    sessions: sessions,
                    canSwitchSession: onSelectSession != nil,
                    onNewChat: { startNewChat() },
                    onPickSession: { pendingSession = $0 },
                    onRefreshSessions: onRefreshSessions
                )
                .environment(\.relayTheme, theme)
            case .folders:
                RelayCarFoldersSheet(
                    client: client,
                    preloaded: preloadedWorkspaces,
                    sessions: sessions,
                    currentFolderPath: viewModel.workspacePath,
                    currentWorkspaceID: viewModel.workspaceID,
                    startsNewChat: !viewModel.messages.isEmpty,
                    onPickFolder: { pendingFolder = $0 },
                    onResumeSession: onSelectSession != nil ? { pendingSession = $0 } : nil
                )
                .environment(\.relayTheme, theme)
            case .agent:
                RelayCarAgentSheet(
                    sections: sections,
                    selectedChoice: viewModel.selectedChoice,
                    lockedProvider: viewModel.currentSessionProvider,
                    autoSendEnabled: $autoSendEnabled,
                    speaksUpdates: $speaksUpdates,
                    onPickChoice: { viewModel.selectChoice($0) }
                )
                .environment(\.relayTheme, theme)
            case .activity:
                RelayCarActivitySheet(
                    agentName: agentName,
                    folderName: headerTitle,
                    status: current,
                    timeline: activeRunTimeline
                )
                .environment(\.relayTheme, theme)
            case .fullReply(let title, let body):
                RelayCarReplySheet(
                    title: title,
                    bodyText: body,
                    onReadAloud: { say(body) }
                )
                .environment(\.relayTheme, theme)
            case .consent(let provider):
                RelayAIDataConsentSheet(
                    provider: provider,
                    purpose: .sendPrompt,
                    isConsentGranted: RelayAIDataConsentStore.hasConsent(for: provider),
                    onAllow: {
                        RelayAIDataConsentStore.grantConsent(for: provider)
                        let pending = pendingConsentPrompt
                        pendingConsentPrompt = nil
                        activeSheet = nil
                        if let pending {
                            forward(pending.text, confirmation: nil)
                        }
                    },
                    onCancel: {
                        pendingConsentPrompt = nil
                        activeSheet = nil
                    }
                )
                .environment(\.relayTheme, theme)
            }
        }
        .onAppear {
            idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            // A dashboard-mounted phone must not lock mid-drive.
            UIApplication.shared.isIdleTimerDisabled = true
            voice.isMicrophoneLive = { [weak listener] in listener?.claimsMicrophone ?? false }
            narrator.machine = { [client] instructions, prompt in
                try await client.narrate(instructions: instructions, prompt: prompt)
            }
            if viewModel.models.isEmpty, !powerModel.isDown {
                Task { await viewModel.refreshModels() }
            }
            onRefreshSessions?()
        }
        .onDisappear {
            listener.cancel()
            voice.stop()
            autoSendProgress = 0
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
        }
        .onChange(of: status) { previous, current in
            announce(from: previous, to: current)
        }
        .onChange(of: viewModel.errorMessage) { _, message in
            guard let text = message?.trimmedNonEmpty else { return }
            show(text, isProblem: true, speak: true)
        }
        .onChange(of: listener.phase) { _, phase in
            if phase != .listening {
                autoSendProgress = 0
            }
            if case .failed(let message) = phase {
                show(message, isProblem: true)
            }
            if !listener.isActive, let held = heldAnnouncement {
                heldAnnouncement = nil
                if speaksUpdates { speakLine(held) }
            }
        }
        .onChange(of: voice.isSpeaking) { _, speaking in
            if !speaking {
                activeSpokenLine = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS takes the microphone from an app that leaves the screen.
            if phase != .active {
                listener.cancel()
                voice.stop()
                autoSendProgress = 0
            }
        }
        // Hands-free silence auto-send: resets cleanly on every new spoken word.
        .task(id: "\(listener.phase == .listening)|\(autoSendEnabled)|\(listener.transcript)") {
            await runAutoSendCountdownIfNeeded()
        }
        // When switching folders or sessions in-place, ensure the new chat loads models immediately.
        .task(id: ObjectIdentifier(viewModel)) {
            if viewModel.models.isEmpty, !powerModel.isDown {
                await viewModel.refreshModels()
            }
        }
    }

    private var activeRunTimeline: RelayTimeline? {
        if let jobID = viewModel.activeConversationJob?.id {
            return viewModel.timeline(forJobID: jobID)
        }
        if let lastJob = viewModel.messages.last(where: { $0.job != nil })?.job {
            return viewModel.timeline(forJobID: lastJob.id) ?? viewModel.messages.last(where: { $0.job?.id == lastJob.id })?.historyTimeline
        }
        return nil
    }

    // MARK: Cockpit Layouts

    private func portraitStage(
        face: Face,
        status: RelayCarModeStatus,
        provider: CodexProvider?,
        size: CGSize,
        compact: Bool
    ) -> some View {
        let isCard = face.presentation == .elevatedCard
        let dialSize: CGFloat = {
            if isCard {
                return min(max(compact ? 124 : 142, size.height * (compact ? 0.16 : 0.18)), 164)
            }
            return min(max(compact ? 150 : 172, size.height * (compact ? 0.19 : 0.215)), 192)
        }()
        return VStack(spacing: 0) {
            Spacer(minLength: compact ? 12 : 16)

            instrumentCluster(face: face, status: status, dialSize: dialSize, compact: compact)

            Spacer(minLength: compact ? 16 : 24)

            midStageContent(face: face, status: status, compact: compact)

            Spacer(minLength: compact ? 18 : 26)

            cockpitConsole(status: status, compact: compact)
        }
    }

    private func landscapeStage(
        face: Face,
        status: RelayCarModeStatus,
        provider: CodexProvider?,
        size: CGSize
    ) -> some View {
        let dialSize = min(max(124, size.height - Metric.bar - 102), 180)
        return HStack(alignment: .center, spacing: 22) {
            VStack(spacing: 10) {
                instrumentCluster(face: face, status: status, dialSize: dialSize, compact: true)
            }
            .frame(width: min(max(size.width * 0.36, 210), 290))
            .frame(maxHeight: .infinity)

            VStack(spacing: 12) {
                midStageContent(face: face, status: status, compact: true)
                    .frame(maxHeight: .infinity)

                cockpitConsole(status: status, compact: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: Backdrop

    private func cockpitBackdrop(tone: Face.Tone, provider: CodexProvider?, landscape: Bool) -> some View {
        let glowTint: Color = switch tone {
        case .listening: listeningAccent
        case .warning: theme.statusWarning
        case .danger: theme.statusDanger
        case .success: theme.statusSuccess
        case .neutral, .active: theme.accent
        }
        let glowOpacity: Double = switch tone {
        case .neutral: theme.isDark ? 0.11 : 0.055
        case .active, .success: theme.isDark ? 0.13 : 0.065
        case .listening, .warning, .danger: theme.isDark ? 0.18 : 0.09
        }
        return ZStack {
            theme.surface0.ignoresSafeArea()

            // Primary focal aura anchored behind the acoustic instrument dial
            RadialGradient(
                colors: [
                    glowTint.opacity(glowOpacity),
                    glowTint.opacity(glowOpacity * 0.35),
                    Color.clear
                ],
                center: landscape ? UnitPoint(x: 0.25, y: 0.45) : UnitPoint(x: 0.5, y: 0.27),
                startRadius: 16,
                endRadius: landscape ? 320 : 380
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Subtle lower ambient wash that grounds the cockpit console
            LinearGradient(
                colors: [
                    Color.clear,
                    (theme.isDark ? Color.black.opacity(0.24) : theme.foreground.opacity(0.03))
                ],
                startPoint: UnitPoint(x: 0.5, y: 0.65),
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    // MARK: Faces

    private func face(for status: RelayCarModeStatus) -> Face {
        let agent = agentName(for: status)

        if listener.isActive {
            let heard = listener.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            let sub: String = {
                if listener.phase == .finalizing { return "Catching your last words…" }
                if autoSendProgress > 0.05 { return "Sending in a moment. Keep speaking to add more." }
                if status.kind == .needsApproval { return "Say “Yes” to approve, “No” to deny, or ask a question" }
                if status.kind == .needsAnswer { return "Say your choice or “option 1”" }
                if isRunning { return "Ask “How’s it going?”, say “Stop”, or steer the run" }
                return autoSendEnabled ? "Pause when done to send automatically" : "Tap Send when you finish speaking"
            }()
            return Face(
                tone: .listening,
                presentation: .editorial,
                badge: listener.phase == .finalizing ? "FINISHING" : (autoSendProgress > 0.05 ? "AUTO-SENDING" : "LISTENING"),
                glyph: .levels,
                title: heard.isEmpty ? "Listening…" : heard,
                titleMuted: heard.isEmpty,
                subtitle: sub
            )
        }

        if needsFolderSelection && viewModel.messages.isEmpty {
            return Face(
                tone: .warning,
                presentation: .editorial,
                badge: "FOLDER NEEDED",
                glyph: .symbol("folder.badge.plus"),
                title: viewModel.workspaceFolderMissing ? "That folder wasn’t found" : "Pick a folder to code",
                subtitle: "Choose a workspace so \(agent) can read files, run tests, and ship changes.",
                needsFolderAction: true
            )
        }

        switch status.kind {
        case .ready:
            if isChatOnlyMode {
                return Face(
                    tone: .neutral,
                    presentation: .editorial,
                    badge: "READY",
                    glyph: .readyAcoustic,
                    title: "Ask anything, hands-free",
                    subtitle: "Tap to speak, or pick a folder to code with an agent."
                )
            }
            return Face(
                tone: .neutral,
                presentation: .editorial,
                badge: "READY",
                glyph: .readyAcoustic,
                title: "What should \(agent) do?",
                subtitle: "Tap to speak, or run a quick check below."
            )
        case .sending:
            return Face(
                tone: .active,
                presentation: .elevatedCard,
                badge: "SENDING",
                glyph: .busy("arrow.up"),
                title: status.prompt.map { "“\($0)”" } ?? "Sending…",
                subtitle: "Handing off to \(agent)"
            )
        case .working:
            return workingFace(status, agent: agent)
        case .needsApproval:
            guard let approval = status.approval else {
                return Face(
                    tone: .warning,
                    presentation: .elevatedCard,
                    badge: "APPROVAL",
                    glyph: .busy("hand.raised.fill"),
                    title: "Loading permission request…",
                    titleMuted: true,
                    subtitle: "\(agent) paused and wants your OK",
                    subtitleTinted: true
                )
            }
            let command = approval.command?.trimmedNonEmpty
            return Face(
                tone: .warning,
                presentation: .elevatedCard,
                badge: "APPROVAL NEEDED",
                glyph: .symbol("hand.raised.fill"),
                title: command != nil ? (status.detail ?? "Approve command?") : (status.detail ?? "Approve this action?"),
                subtitle: status.message ?? "\(agent) paused before continuing. Tap below or speak “Yes” / “No”.",
                subtitleTinted: status.message == nil,
                commandPreview: command ?? (approval.command != nil ? status.progress : nil)
            )
        case .needsAnswer:
            let interactiveQuestion: (CodexApproval, CodexApprovalQuestion)? = {
                guard let approval = status.approval,
                      let questions = approval.questions,
                      questions.count == 1,
                      let first = questions.first,
                      !first.isOpenEnded,
                      !first.allowsMultiple,
                      !first.options.isEmpty,
                      first.options.count <= 4 else { return nil }
                return (approval, first)
            }()
            return Face(
                tone: .warning,
                presentation: .elevatedCard,
                badge: "QUESTION",
                glyph: .symbol("questionmark.bubble.fill"),
                title: status.detail ?? "\(agent) has a question.",
                subtitle: interactiveQuestion != nil
                    ? "Tap a choice below, or tap Talk and say it."
                    : "This needs a detailed answer on the chat screen.",
                subtitleTinted: interactiveQuestion == nil,
                questionPrompt: interactiveQuestion,
                needsExitToAnswer: interactiveQuestion == nil
            )
        case .done:
            let parts = RelayCarModeText.lead(status.detail ?? "", minimum: 24, limit: 110)
            let badgeText = took(status).map { "DONE · \($0.uppercased())" } ?? "DONE"
            let secondary = parts.rest.flatMap { RelayCarModeText.excerpt($0, limit: 130).trimmedNonEmpty }
                ?? (status.steps > 0 ? "\(status.steps) step\(status.steps == 1 ? "" : "s") completed" : nil)
            return Face(
                tone: .success,
                presentation: .elevatedCard,
                badge: badgeText,
                glyph: .symbol("checkmark"),
                title: parts.lead ?? "All done.",
                subtitle: secondary,
                recentSteps: Array(status.recent.suffix(2)),
                fullReplyText: status.reply
            )
        case .failed:
            let parts = RelayCarModeText.lead(status.detail ?? "", minimum: 24, limit: 110)
            let badgeText = took(status).map { "\(status.headline.uppercased()) · \($0.uppercased())" } ?? status.headline.uppercased()
            return Face(
                tone: .danger,
                presentation: .elevatedCard,
                badge: badgeText,
                glyph: .symbol("exclamationmark.triangle.fill"),
                title: parts.lead ?? "Stopped with an error.",
                subtitle: parts.rest.flatMap { RelayCarModeText.excerpt($0, limit: 110).trimmedNonEmpty }
                    ?? "Tap Retry or Talk to try a different approach.",
                subtitleTinted: parts.rest == nil,
                fullReplyText: status.reply,
                canRetry: lastUserPrompt != nil
            )
        case .stopped:
            return Face(
                tone: .neutral,
                presentation: .elevatedCard,
                badge: "STOPPED",
                glyph: .symbol("stop.fill"),
                title: "Run stopped",
                subtitle: "Tap Retry, give \(agent) a new instruction, or start fresh.",
                canRetry: lastUserPrompt != nil
            )
        }
    }

    private func workingFace(_ status: RelayCarModeStatus, agent: String) -> Face {
        let activeSubagents = viewModel.subagents.filter(\.isWorking).count
        var face: Face
        if let step = status.current {
            let title: String
            if let detail = step.detail {
                title = step.describes ? detail : "\(step.verb) \(detail)"
            } else {
                title = "\(step.verb)…"
            }
            face = Face(
                tone: .active,
                presentation: .elevatedCard,
                badge: step.verb.uppercased(),
                glyph: .busy(step.symbol),
                title: title
            )
        } else if status.headline.hasPrefix("Stopping") {
            return Face(
                tone: .neutral,
                presentation: .elevatedCard,
                badge: "STOPPING",
                glyph: .symbol("stop.fill"),
                title: "Wrapping up…",
                titleMuted: true,
                subtitle: "\(agent) is stopping"
            )
        } else if status.headline == "Queued" {
            face = Face(
                tone: .active,
                presentation: .elevatedCard,
                badge: "QUEUED",
                glyph: .busy("hourglass"),
                title: status.detail ?? "Waiting to start",
                subtitle: "\(agent) is queued on \(machineName)"
            )
        } else {
            face = Face(
                tone: .active,
                presentation: .elevatedCard,
                badge: "THINKING",
                glyph: .busy("ellipsis"),
                title: status.detail ?? "Thinking…"
            )
        }
        if face.subtitle == nil, let line = narrator.progressLine, narrator.progressSteps == status.steps {
            face.subtitle = line
        }
        if face.subtitle == nil {
            if activeSubagents > 0 {
                face.subtitle = "\(activeSubagents) subagent\(activeSubagents == 1 ? "" : "s") working in parallel"
            } else if let message = status.message {
                face.subtitle = message
            } else if let task = status.tasks?.current {
                face.subtitle = task
            } else {
                face.subtitle = "\(agent) is working in \(headerTitle)"
            }
        }
        face.recentSteps = Array(status.recent.suffix(2))
        face.canInspectActivity = activeRunTimeline != nil && (!status.recent.isEmpty || status.tasks != nil || status.current != nil)
        let steps = status.steps
        face.progress = Face.Progress(
            fraction: status.tasks.map(\.fraction),
            startedAt: status.startedAt,
            trailing: status.tasks.map { "\($0.done) / \($0.total) tasks" }
                ?? (steps > 0 ? "\(steps) step\(steps == 1 ? "" : "s")" : nil),
            taskCount: status.tasks.map { ($0.done, $0.total) },
            activeSubagents: activeSubagents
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

    // MARK: Layer 1 — Liquid Glass Cockpit Top Chrome

    private func topBar(provider: CodexProvider?, tone: Face.Tone) -> some View {
        RelayGlassGroup(spacing: 12) {
            HStack(spacing: 10) {
                cockpitCircleBarButton(
                    systemImage: "chevron.down",
                    tint: theme.foreground,
                    highlighted: false,
                    action: exit
                )
                .accessibilityLabel("Exit car mode")
                .accessibilityIdentifier("relay-car-exit")

                contextHeaderButton(provider: provider)
                    .frame(maxWidth: .infinity)

                cockpitVoiceButton
            }
        }
        .frame(height: Metric.bar)
    }

    private func contextHeaderButton(provider: CodexProvider?) -> some View {
        let warnFolder = needsFolderSelection && viewModel.messages.isEmpty
        return Button {
            activeSheet = warnFolder ? .folders : .agent
        } label: {
            HStack(spacing: 8) {
                if warnFolder {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.statusWarning)
                } else if let provider {
                    RelayProviderMark(provider: provider, size: 15, tint: theme.accent)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(headerTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(warnFolder ? theme.statusWarning : theme.foreground)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(headerSubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 2)

                Image(systemName: "chevron.down")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundExtraMuted)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: Metric.bar)
            .relayFloatingChrome(in: Capsule(), fillOpacity: 0.90, shadowRadius: 8)
            .overlay {
                if warnFolder {
                    Capsule(style: .continuous)
                        .strokeBorder(theme.statusWarning.opacity(0.45), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(RelayCarPressStyle())
        .disabled(listener.isActive)
        .accessibilityLabel(warnFolder ? "Choose a folder" : "\(headerTitle), \(headerSubtitle). Change agent or voice settings")
        .accessibilityIdentifier("relay-car-session")
    }

    private var cockpitVoiceButton: some View {
        Button {
            if voice.isSpeaking {
                voice.stop()
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                speaksUpdates.toggle()
                if !speaksUpdates { voice.stop() }
                show(speaksUpdates ? "Co-pilot voice on." : "Co-pilot voice muted.", isProblem: false)
            }
        } label: {
            let icon = Image(systemName: voice.isSpeaking ? "waveform" : (speaksUpdates ? "speaker.wave.2.fill" : "speaker.slash.fill"))
                .font(.system(size: 19.5, weight: .medium))
                .foregroundStyle(
                    voice.isSpeaking
                        ? listeningAccent
                        : (speaksUpdates ? theme.foreground : theme.foregroundMuted)
                )
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: voice.isSpeaking && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Metric.bar, height: Metric.bar)

            Group {
                if voice.isSpeaking {
                    icon
                        .background(listeningAccent.opacity(theme.isDark ? 0.24 : 0.16), in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(listeningAccent.opacity(0.65), lineWidth: 1)
                        }
                } else {
                    icon
                        .relayFloatingChrome(in: Circle(), fillOpacity: 0.90, shadowRadius: 8)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(RelayCarPressStyle())
        .sensoryFeedback(.selection, trigger: speaksUpdates)
        .accessibilityLabel(voice.isSpeaking ? "Stop speaking" : "Read updates aloud")
        .accessibilityValue(voice.isSpeaking ? "Speaking" : (speaksUpdates ? "On" : "Off"))
        .accessibilityIdentifier("relay-car-voice")
    }

    private func cockpitCircleBarButton(
        systemImage: String,
        tint: Color,
        highlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19.5, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Metric.bar, height: Metric.bar)
                .relayFloatingChrome(in: Circle(), fillOpacity: highlighted ? 1.0 : 0.90, shadowRadius: 8)
                .contentShape(Circle())
        }
        .buttonStyle(RelayCarPressStyle())
    }

    private var headerTitle: String {
        if let label = viewModel.projectLabel?.trimmedNonEmpty { return label }
        if needsFolderSelection { return "Choose a folder" }
        return "Quick Chat"
    }

    private var headerSubtitle: String {
        guard let choice = viewModel.selectedChoice else {
            return sections.isEmpty ? "Loading…" : "Select agent"
        }
        if choice.mode == .chat {
            return choice.shortModelLabel
        }
        if choice.isProviderDefault {
            return choice.harnessTitle
        }
        return "\(choice.harnessTitle) · \(choice.shortModelLabel)"
    }

    // MARK: Center Stage Indicator

    private func instrumentCluster(
        face: Face,
        status: RelayCarModeStatus,
        dialSize: CGFloat,
        compact: Bool
    ) -> some View {
        let canTapDial = !routing && !listener.isStarting && status.kind != .needsApproval
        let size = min(dialSize, compact ? 142 : 168)
        return VStack(spacing: compact ? 14 : 18) {
            Button {
                dialTapped(status: status)
            } label: {
                dialSurface(face: face, dialSize: size, isInteractive: canTapDial)
            }
            .buttonStyle(RelayCarPressStyle())
            .disabled(!canTapDial)
            .accessibilityLabel(dialAccessibilityLabel(status: status))
            .accessibilityIdentifier("relay-car-dial")

            telemetryStrip(face: face, status: status, compact: compact)
        }
    }

    private func dialTapped(status: RelayCarModeStatus) {
        if listener.isActive {
            talkTapped()
        } else if needsFolderSelection && viewModel.messages.isEmpty {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            activeSheet = .folders
        } else {
            talkTapped()
        }
    }

    private func dialAccessibilityLabel(status: RelayCarModeStatus) -> String {
        if listener.isActive { return "Send voice message" }
        if needsFolderSelection && viewModel.messages.isEmpty { return "Choose a folder" }
        return "Tap to talk"
    }

    private func dialSurface(face: Face, dialSize: CGFloat, isInteractive: Bool) -> some View {
        let accent = toneAccentColor(face.tone)
        let ringWidth: CGFloat = 3.5
        let haloColor: Color = switch face.tone {
        case .neutral: theme.accent
        case .active: theme.statusDotRunning
        case .listening: listeningAccent
        case .warning: theme.statusWarning
        case .success: theme.statusSuccess
        case .danger: theme.statusDanger
        }
        let borderColor: Color = switch face.tone {
        case .neutral: theme.border
        case .listening: listeningAccent.opacity(0.55)
        case .active: theme.statusDotRunning.opacity(0.45)
        case .warning: theme.statusWarning.opacity(0.60)
        case .success: theme.statusSuccess.opacity(0.55)
        case .danger: theme.statusDanger.opacity(0.60)
        }

        return ZStack {
            // Outer architectural precision halo ring
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            haloColor.opacity(face.tone == .neutral ? (theme.isDark ? 0.22 : 0.16) : 0.36),
                            haloColor.opacity(0.03)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
                .frame(width: dialSize + 18, height: dialSize + 18)

            // Main sculpted Liquid Glass acoustic dial
            Circle()
                .fill(
                    LinearGradient(
                        colors: theme.isDark
                            ? [theme.surface2.opacity(0.95), theme.surface1.opacity(0.92)]
                            : [Color.white, theme.surface2.opacity(0.65)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay {
                    RadialGradient(
                        colors: [
                            haloColor.opacity(face.tone == .neutral ? (theme.isDark ? 0.14 : 0.09) : 0.22),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 4,
                        endRadius: dialSize * 0.55
                    )
                    .clipShape(Circle())
                }
                .relayFloatingChrome(in: Circle(), fillOpacity: 0.88, shadowRadius: 18, interactive: isInteractive)
                .overlay {
                    if face.tone == .neutral {
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: theme.isDark
                                        ? [Color.white.opacity(0.18), Color.white.opacity(0.03)]
                                        : [Color.black.opacity(0.06), Color.black.opacity(0.12)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    } else {
                        Circle().strokeBorder(borderColor, lineWidth: 1.5)
                    }
                }
                .shadow(
                    color: (theme.isDark ? haloColor : Color.black).opacity(
                        face.tone == .neutral ? (theme.isDark ? 0.14 : 0.08) : (theme.isDark ? 0.22 : 0.10)
                    ),
                    radius: theme.isDark ? 26 : 18,
                    x: 0,
                    y: theme.isDark ? 10 : 8
                )

            if face.glyph == .levels && autoSendProgress > 0.01 {
                Circle()
                    .trim(from: 0, to: min(1, autoSendProgress))
                    .stroke(listeningAccent, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(7)
                    .animation(.linear(duration: 0.08), value: autoSendProgress)
            } else if case .busy = face.glyph {
                orbitalRing(progress: face.progress, accent: accent, width: ringWidth)
                    .padding(7)
            }

            instrumentGlyph(face: face, dialSize: dialSize, accent: accent)
        }
        .frame(width: dialSize, height: dialSize)
        .contentShape(Circle())
    }

    @ViewBuilder
    private func instrumentGlyph(
        face: Face,
        dialSize: CGFloat,
        accent: Color
    ) -> some View {
        switch face.glyph {
        case .readyAcoustic:
            Image(systemName: "waveform")
                .font(.system(size: dialSize * 0.34, weight: .medium))
                .foregroundStyle(theme.accent)
        case .levels:
            voiceWaveform(orbSize: dialSize, color: listeningAccent)
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: dialSize * 0.32, weight: .medium))
                .foregroundStyle(face.tone == .neutral ? theme.foreground : accent)
                .contentTransition(.symbolEffect(.replace))
                .animation(reduceMotion ? nil : .smooth, value: name)
        case .busy(let name):
            if name == "ellipsis" {
                Image(systemName: name)
                    .font(.system(size: dialSize * 0.28, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
            } else {
                Image(systemName: name)
                    .font(.system(size: dialSize * 0.28, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .contentTransition(.symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .smooth, value: name)
            }
        }
    }

    private func orbitalRing(progress: Face.Progress?, accent: Color, width: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(theme.foreground.opacity(theme.isDark ? 0.08 : 0.07), lineWidth: width)
            if let fraction = progress?.fraction, fraction > 0 {
                Circle()
                    .trim(from: 0, to: max(0.06, min(1, fraction)))
                    .stroke(accent, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: fraction)
            } else {
                TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
                    let period = 1.65
                    let turn = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period) / period
                    Circle()
                        .trim(from: 0, to: 0.26)
                        .stroke(accent, style: StrokeStyle(lineWidth: width, lineCap: .round))
                        .rotationEffect(.degrees(turn * 360 - 90))
                }
            }
        }
    }

    /// Mirrored acoustic equalizer inside the voice dial: unmistakably live.
    private func voiceWaveform(orbSize: CGFloat, color: Color) -> some View {
        let samples = RelayComposerLogic.paddedLevels(listener.levels, count: 13)
        let barWidth = max(3.5, orbSize * 0.028)
        let spacing = max(2.5, orbSize * 0.020)
        return HStack(alignment: .center, spacing: spacing) {
            ForEach(samples.indices, id: \.self) { index in
                let centerDistance = abs(Double(index) - 6.0) / 6.0
                let taper = max(0.32, 1.0 - centerDistance * 0.52)
                let height = max(barWidth * 1.4, orbSize * 0.42 * max(0.14, samples[index]) * taper)
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: barWidth, height: height)
            }
        }
        .frame(height: orbSize * 0.44)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: samples)
    }

    /// Quiet, refined status telemetry below the instrument dial.
    @ViewBuilder
    private func telemetryStrip(face: Face, status: RelayCarModeStatus, compact: Bool) -> some View {
        if listener.isActive {
            HStack(spacing: 12) {
                Text(listener.phase == .finalizing ? "Finishing…" : (autoSendProgress > 0.05 ? "Sending…" : "Listening"))
                    .font(.system(size: compact ? 13.5 : 14.5, weight: .semibold).smallCaps())
                    .tracking(0.6)
                    .foregroundStyle(listeningAccent)

                Button {
                    autoSendEnabled.toggle()
                    autoSendProgress = 0
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: autoSendEnabled ? "bolt.fill" : "hand.tap")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(autoSendEnabled ? "Auto-send on" : "Auto-send off")
                            .font(.system(size: compact ? 13 : 13.5, weight: .medium))
                    }
                    .foregroundStyle(autoSendEnabled ? theme.foreground : theme.foregroundMuted)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .relayFloatingChrome(in: Capsule(), fillOpacity: 0.90, shadowRadius: 6)
                }
                .buttonStyle(RelayCarPressStyle())
                .sensoryFeedback(.selection, trigger: autoSendEnabled)
            }
        } else if face.progress != nil {
            HStack(spacing: 8) {
                Text(face.badge.capitalized)
                    .font(.system(size: compact ? 13.5 : 14.5, weight: .semibold))
                    .foregroundStyle(theme.foreground)

                if let start = face.progress?.startedAt {
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        Text(RelayStepClock.clock(context.date.timeIntervalSince(start)))
                            .font(.system(size: compact ? 13.5 : 14.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.foregroundMuted)
                            .contentTransition(.numericText())
                    }
                }

                if let trailing = face.progress?.trailing {
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                    Text(trailing)
                        .font(.system(size: compact ? 13.5 : 14.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.foregroundMuted)
                }
            }
            .lineLimit(1)
        } else if status.kind != .ready && !face.needsFolderAction {
            Text(plainStateLabel(for: status, face: face))
                .font(.system(size: compact ? 13.5 : 14.5, weight: .semibold))
                .foregroundStyle(face.tone == .neutral ? theme.foregroundMuted : toneAccentColor(face.tone))
                .lineLimit(1)
        } else {
            Text(face.needsFolderAction ? "Workspace required" : "Hands-free ready")
                .font(.system(size: compact ? 13 : 13.5, weight: .medium).smallCaps())
                .tracking(0.8)
                .foregroundStyle(face.needsFolderAction ? theme.statusWarning : theme.foregroundMuted)
                .lineLimit(1)
        }
    }

    private func plainStateLabel(for status: RelayCarModeStatus, face: Face) -> String {
        switch status.kind {
        case .needsApproval: return "Approval needed"
        case .needsAnswer: return "Question"
        case .done:
            if let elapsed = took(status) { return "Completed in \(elapsed)" }
            return "Completed"
        case .failed:
            if let elapsed = took(status) { return "\(status.headline) after \(elapsed)" }
            return status.headline
        case .stopped: return "Stopped"
        case .sending: return "Sending"
        default: return face.badge.capitalized
        }
    }

    // MARK: Layer 2B — Mid-Stage Editorial Canvas vs. Elevated Glass Card

    @ViewBuilder
    private func midStageContent(face: Face, status: RelayCarModeStatus, compact: Bool) -> some View {
        switch face.presentation {
        case .editorial:
            editorialStage(face: face, status: status, compact: compact)
        case .elevatedCard:
            let card = elevatedTelemetryCard(face: face, status: status, compact: compact)
            ViewThatFits(in: .vertical) {
                card
                ScrollView(.vertical, showsIndicators: false) {
                    card
                        .padding(.vertical, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    /// Open, breathable editorial stage for Ready, Folder Needed, and Listening states.
    /// High-contrast New York display typography paired with driving-grade quick action tiles.
    private func editorialStage(face: Face, status: RelayCarModeStatus, compact: Bool) -> some View {
        let isListening = face.glyph == .levels
        let titleSize: CGFloat = isListening ? (compact ? 27 : 31) : (compact ? 29 : 34)
        let actions = readyQuickActions(face: face)

        return VStack(spacing: compact ? 10 : 14) {
            Text(face.title)
                .font(RelayTheme.editorialSerif(titleSize, weight: .regular))
                .tracking(-0.45)
                .foregroundStyle(face.titleMuted ? theme.foregroundMuted : theme.foreground)
                .multilineTextAlignment(.center)
                .lineLimit(isListening ? 4 : 2)
                .minimumScaleFactor(0.80)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)

            if let subtitle = face.subtitle {
                Text(subtitle)
                    .font(.system(size: compact ? 15 : 16, weight: .regular))
                    .foregroundStyle(theme.foregroundMuted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
            }

            if !isListening && !actions.isEmpty {
                quickActionsRow(actions, compact: compact)
                    .padding(.top, compact ? 10 : 16)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isListening ? "relay-car-transcript" : "relay-car-status")
    }

    /// Context-aware, REAL tappable quick actions (never fake static quote badges).
    private func readyQuickActions(face: Face) -> [QuickAction] {
        if face.needsFolderAction {
            // The primary amber console button and dial already choose a folder; only surface
            // recent chats here when available so there is zero duplicated CTA clutter.
            if onSelectSession != nil && !sessions.isEmpty {
                return [
                    QuickAction(id: "open-chats", title: "Open a recent chat", symbol: "bubble.left.and.bubble.right.fill") {
                        activeSheet = .chats
                        onRefreshSessions?()
                    }
                ]
            }
            return []
        }

        if isChatOnlyMode {
            var list: [QuickAction] = []
            if onStartChatInFolder != nil {
                list.append(
                    QuickAction(id: "pick-folder-code", title: "Pick folder to code", symbol: "folder.badge.plus") {
                        activeSheet = .folders
                    }
                )
            }
            if onSelectSession != nil && !sessions.isEmpty {
                list.append(
                    QuickAction(id: "recent-chats", title: "Recent chats", symbol: "bubble.left.and.bubble.right.fill") {
                        activeSheet = .chats
                        onRefreshSessions?()
                    }
                )
            }
            return list
        }

        return [
            QuickAction(id: "run-tests", title: "Run tests", symbol: "play.fill") {
                dispatchQuickAction("Run the test suite and give me a short summary of what passes or fails.")
            },
            QuickAction(id: "git-status", title: "Git status", symbol: "arrow.triangle.branch") {
                dispatchQuickAction("Check git status and summarize any uncommitted changes.")
            },
            QuickAction(id: "recent-changes", title: "Summary", symbol: "clock.arrow.circlepath") {
                dispatchQuickAction("Summarize the most recent commits and where we left off.")
            }
        ]
    }

    private func quickActionsRow(_ actions: [QuickAction], compact: Bool) -> some View {
        RelayGlassGroup(spacing: 10) {
            if actions.count >= 3 {
                // Driving-grade symmetric 3-tile Liquid Glass grid: generous tap targets,
                // bold 20pt symbols, and zero horizontal crowding or text truncation.
                HStack(spacing: 10) {
                    ForEach(actions) { item in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            item.action()
                        } label: {
                            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                            let labelContent = VStack(spacing: 8) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(item.emphasized ? (theme.isDark ? theme.surface0 : .white) : theme.accent)
                                    .frame(height: 24)
                                Text(item.title)
                                    .font(.system(size: compact ? 13 : 13.5, weight: .semibold))
                                    .foregroundStyle(item.emphasized ? (theme.isDark ? theme.surface0 : .white) : theme.foreground)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: compact ? 70 : 78)
                            .padding(.horizontal, 8)

                            Group {
                                if item.emphasized {
                                    labelContent
                                        .background(theme.statusWarning, in: shape)
                                } else {
                                    labelContent
                                        .relayFloatingChrome(in: shape, fillOpacity: 0.92, shadowRadius: 8)
                                }
                            }
                            .contentShape(shape)
                        }
                        .buttonStyle(RelayCarPressStyle())
                    }
                }
            } else {
                HStack(spacing: compact ? 8 : 12) {
                    ForEach(actions) { item in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            item.action()
                        } label: {
                            let labelContent = HStack(spacing: 7) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: compact ? 15.5 : 17, weight: .medium))
                                    .foregroundStyle(item.emphasized ? (theme.isDark ? theme.surface0 : .white) : theme.accent)
                                Text(item.title)
                                    .font(.system(size: compact ? 14 : 15, weight: .semibold))
                                    .foregroundStyle(item.emphasized ? (theme.isDark ? theme.surface0 : .white) : theme.foreground)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.80)
                            }
                            .padding(.horizontal, compact ? 14 : 16)
                            .frame(height: compact ? 46 : 50)

                            Group {
                                if item.emphasized {
                                    labelContent
                                        .background(theme.statusWarning, in: Capsule(style: .continuous))
                                } else {
                                    labelContent
                                        .relayFloatingChrome(in: Capsule(), fillOpacity: 0.92, shadowRadius: 8)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(RelayCarPressStyle())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Elevated layered glass telemetry & decision card for active work, approvals, questions, and results.
    private func elevatedTelemetryCard(face: Face, status: RelayCarModeStatus, compact: Bool) -> some View {
        let accent = toneAccentColor(face.tone)
        let titleSize: CGFloat = compact ? 20.5 : 23
        let titleLines = compact ? 2 : 3
        let subtitleLines = compact ? 2 : 3
        let useEditorialTitle = status.kind == .done || status.kind == .failed || status.kind == .stopped || status.kind == .needsAnswer

        return VStack(alignment: .leading, spacing: compact ? 12 : 14) {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(accent)
                    .frame(width: 3.5, height: compact ? 22 : 26)
                    .padding(.top, 2)

                Text(face.title)
                    .font(useEditorialTitle
                        ? RelayTheme.editorialSerif(titleSize + 2, weight: .medium)
                        : .system(size: titleSize, weight: .semibold))
                    .tracking(-0.35)
                    .foregroundStyle(face.titleMuted ? theme.foregroundMuted : theme.foreground)
                    .lineLimit(titleLines)
                    .minimumScaleFactor(0.84)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if face.canInspectActivity {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        activeSheet = .activity
                    } label: {
                        Image(systemName: "list.bullet.rectangle.portrait")
                            .font(.system(size: 17.5, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .frame(width: 40, height: 40)
                            .relayFloatingChrome(in: Circle(), fillOpacity: 0.90, shadowRadius: 6)
                    }
                    .buttonStyle(RelayCarPressStyle())
                    .accessibilityLabel("View live activity log")
                }
            }

            if let command = face.commandPreview {
                HStack(alignment: .top, spacing: 8) {
                    Text("$")
                        .font(.system(size: 14.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.statusWarning)
                    Text(command)
                        .font(.system(size: 14.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(compact ? 2 : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(
                    (theme.isDark ? Color(red: 0.05, green: 0.05, blue: 0.06) : theme.surface0).opacity(0.95),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(theme.statusWarning.opacity(0.32), lineWidth: 0.85)
                }
            }

            if let subtitle = face.subtitle {
                Text(subtitle)
                    .font(.system(size: compact ? 15 : 16, weight: face.subtitleTinted ? .medium : .regular))
                    .foregroundStyle(face.subtitleTinted ? accent : theme.foregroundMuted)
                    .lineLimit(subtitleLines)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let fraction = face.progress?.fraction {
                taskProgressTrack(fraction: fraction, accent: accent)
            }

            if !face.recentSteps.isEmpty {
                recentStepsStrip(face.recentSteps)
            }

            // Interactive single-choice question options right inside Car Mode!
            if let prompt = face.questionPrompt {
                VStack(spacing: 10) {
                    ForEach(Array(prompt.question.options.enumerated()), id: \.offset) { index, option in
                        Button {
                            answerQuestion(prompt.approval, question: prompt.question, option: option)
                        } label: {
                            HStack(spacing: 12) {
                                Text("\(index + 1)")
                                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                                    .foregroundStyle(theme.statusWarning)
                                    .frame(width: 30, height: 30)
                                    .background(theme.statusWarning.opacity(0.16), in: Circle())
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.system(size: 16.5, weight: .semibold))
                                        .foregroundStyle(theme.foreground)
                                        .lineLimit(1)
                                    if let desc = option.description?.trimmedNonEmpty {
                                        Text(desc)
                                            .font(.system(size: 13))
                                            .foregroundStyle(theme.foregroundMuted)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(theme.foregroundExtraMuted)
                            }
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: compact ? 52 : 58)
                            .background(theme.surface2.opacity(0.92), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(theme.border.opacity(0.75), lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(RelayCarPressStyle())
                    }
                }
                .padding(.top, 2)
            } else if face.needsExitToAnswer {
                Button(action: exit) {
                    HStack(spacing: 9) {
                        Image(systemName: "bubble.left.and.text.bubble.right.fill")
                            .font(.system(size: 18, weight: .semibold))
                        Text("Open chat to answer")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    .foregroundStyle(theme.isDark ? theme.surface0 : .white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(theme.statusWarning, in: Capsule(style: .continuous))
                }
                .buttonStyle(RelayCarPressStyle())
            }

            // Actionable footer strip on Done / Failed / Stopped cards
            if status.kind == .done || status.kind == .failed || status.kind == .stopped {
                cardFooterActions(face: face, status: status)
            }
        }
        .padding(.horizontal, compact ? 18 : 22)
        .padding(.vertical, compact ? 18 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(theme.surface1)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    face.tone == .warning
                        ? LinearGradient(colors: [theme.statusWarning.opacity(0.55), theme.statusWarning.opacity(0.22)], startPoint: .top, endPoint: .bottom)
                        : LinearGradient(
                            colors: theme.isDark
                                ? [Color.white.opacity(0.11), Color.white.opacity(0.02)]
                                : [Color.black.opacity(0.05), Color.black.opacity(0.09)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                    lineWidth: face.tone == .warning ? 1.25 : 0.75
                )
        }
        .shadow(color: Color.black.opacity(theme.isDark ? 0.30 : 0.07), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-car-status")
    }

    @ViewBuilder
    private func cardFooterActions(face: Face, status: RelayCarModeStatus) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            RelayGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    if face.canRetry {
                        cardInlineButton(title: "Retry", symbol: "arrow.clockwise", tint: theme.foreground) {
                            retryLastPrompt()
                        }
                    }
                    if status.kind == .done {
                        cardInlineButton(title: "Speak", symbol: "speaker.wave.2.fill", tint: theme.foreground) {
                            repeatStatus(for: status)
                        }
                    }
                    if let full = face.fullReplyText?.trimmedNonEmpty, full.count > 90 {
                        cardInlineButton(title: "Full reply", symbol: "doc.plaintext", tint: theme.foreground) {
                            activeSheet = .fullReply(title: status.headline, body: full)
                        }
                    }
                    if status.kind == .done && hasBoundFolder && !isChatOnlyMode {
                        cardInlineButton(title: "Run tests", symbol: "play.fill", tint: theme.statusSuccess) {
                            dispatchQuickAction("Run the test suite and tell me if everything passes.")
                        }
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.top, 2)
    }

    private func cardInlineButton(
        title: String,
        symbol: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 14.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 14)
            .frame(height: 40)
            .relayFloatingChrome(in: Capsule(), fillOpacity: 0.90, shadowRadius: 6)
        }
        .buttonStyle(RelayCarPressStyle())
    }

    private func taskProgressTrack(fraction: Double, accent: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(theme.foreground.opacity(theme.isDark ? 0.12 : 0.08))
                Capsule(style: .continuous)
                    .fill(accent)
                    .frame(width: max(6, proxy.size.width * min(1, max(0, fraction))))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: fraction)
            }
        }
        .frame(height: 6)
        .padding(.top, 2)
    }

    private func recentStepsStrip(_ steps: [RelayCarModeStatus.Step]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(steps) { step in
                HStack(spacing: 7) {
                    Image(systemName: step.failed ? "xmark" : "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(step.failed ? theme.statusDanger : theme.foregroundExtraMuted)
                    Text(step.detail.map { step.describes ? $0 : "\(step.verb) \($0)" } ?? step.verb)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                }
            }
        }
        .padding(.top, 2)
    }

    // MARK: Bottom Controls

    @ViewBuilder
    private func cockpitConsole(status: RelayCarModeStatus, compact: Bool) -> some View {
        if listener.isActive {
            listeningConsole(compact: compact)
        } else if status.kind == .needsApproval, let approval = status.approval {
            approvalConsole(approval: approval, status: status, compact: compact)
        } else {
            standardConsole(status: status, compact: compact)
        }
    }

    /// Listening controls: Liquid Glass Cancel + wide Send hero button with auto-send progress fill.
    private func listeningConsole(compact: Bool) -> some View {
        let finishing = listener.phase == .finalizing
        let height: CGFloat = compact ? 64 : 70
        let corner: CGFloat = 24
        let sendLabel: String = {
            if finishing { return "Finishing…" }
            if autoSendProgress > 0.05 { return "Send now" }
            return "Send"
        }()

        return RelayGlassGroup(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    autoSendProgress = 0
                    listener.cancel()
                    show("Cancelled. Nothing was sent.", isProblem: false)
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "xmark")
                            .font(.system(size: 19.5, weight: .semibold))
                            .frame(height: 22)
                        Text("Cancel")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(theme.foreground)
                    .frame(width: compact ? 82 : 92, height: height)
                    .relayFloatingChrome(in: RoundedRectangle(cornerRadius: corner, style: .continuous), fillOpacity: 0.92, shadowRadius: 10)
                    .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                }
                .buttonStyle(RelayCarPressStyle())
                .accessibilityLabel("Cancel")
                .accessibilityIdentifier("relay-car-cancel")

                Button(action: talkTapped) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: corner, style: .continuous)
                                .fill(theme.foreground)

                            if autoSendProgress > 0.01 && !finishing {
                                RoundedRectangle(cornerRadius: corner, style: .continuous)
                                    .fill(listeningAccent.opacity(0.28))
                                    .frame(width: proxy.size.width * min(1, autoSendProgress))
                                    .animation(.linear(duration: 0.08), value: autoSendProgress)
                            }

                            HStack(spacing: 10) {
                                if finishing {
                                    ProgressView()
                                        .tint(theme.surface0)
                                } else {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 20, weight: .bold))
                                }
                                Text(sendLabel)
                                    .font(.system(size: compact ? 17 : 18.5, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                            }
                            .foregroundStyle(theme.surface0)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .shadow(color: Color.black.opacity(theme.isDark ? 0.30 : 0.10), radius: 14, y: 6)
                }
                .buttonStyle(RelayCarPressStyle())
                .disabled(finishing)
                .opacity(finishing ? 0.72 : 1)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("relay-car-talk")
            }
        }
    }

    /// Approval controls: Deny + Approve + Liquid Glass Voice button.
    private func approvalConsole(approval: CodexApproval, status: RelayCarModeStatus, compact: Bool) -> some View {
        let canDeny = approval.availableDecisions.contains(CodexApprovalDecision.decline.rawValue)
        let canApprove = approval.availableDecisions.contains(CodexApprovalDecision.accept.rawValue)
        let height: CGFloat = compact ? 64 : 70
        let corner: CGFloat = 24
        return RelayGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    decide(approval, .decline)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "xmark")
                            .font(.system(size: 18.5, weight: .bold))
                        Text("Deny")
                            .font(.system(size: compact ? 16.5 : 17.5, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .foregroundStyle(theme.statusDanger)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .background(theme.statusDanger.opacity(theme.isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .strokeBorder(theme.statusDanger.opacity(0.45), lineWidth: 1)
                    }
                }
                .buttonStyle(RelayCarPressStyle())
                .disabled(!canDeny)
                .opacity(canDeny ? 1 : 0.35)
                .accessibilityLabel("Deny")
                .accessibilityIdentifier("relay-car-deny")

                Button {
                    decide(approval, .accept)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 18.5, weight: .bold))
                        Text("Approve")
                            .font(.system(size: compact ? 16.5 : 17.5, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .foregroundStyle(theme.isDark ? theme.surface0 : .white)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .background(theme.statusSuccess, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .shadow(color: theme.statusSuccess.opacity(0.28), radius: 14, y: 6)
                }
                .buttonStyle(RelayCarPressStyle())
                .disabled(!canApprove)
                .opacity(canApprove ? 1 : 0.35)
                .accessibilityLabel("Approve")
                .accessibilityIdentifier("relay-car-approve")

                Button(action: talkTapped) {
                    VStack(spacing: 5) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 19.5, weight: .medium))
                            .frame(height: 22)
                        Text("Voice")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(theme.foreground)
                    .frame(width: compact ? 68 : 76, height: height)
                    .relayFloatingChrome(in: RoundedRectangle(cornerRadius: corner, style: .continuous), fillOpacity: 0.92, shadowRadius: 10)
                    .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                }
                .buttonStyle(RelayCarPressStyle())
                .accessibilityLabel("Speak yes, no, or ask a question")
                .accessibilityIdentifier("relay-car-talk")
            }
        }
    }

    /// Standard bottom controls: Liquid Glass Chats / Stop on left, tactile primary Talk center, Liquid Glass Folders / Status on right.
    private func standardConsole(status: RelayCarModeStatus, compact: Bool) -> some View {
        let height: CGFloat = compact ? 64 : 70
        let sideWidth: CGFloat = compact ? 78 : 88
        let corner: CGFloat = 24
        let promptForFolder = needsFolderSelection && viewModel.messages.isEmpty

        return RelayGlassGroup(spacing: 12) {
            HStack(spacing: 12) {
                // Left functional slot
                if isRunning {
                    consoleSideButton(
                        id: "relay-car-stop",
                        title: "Stop",
                        symbol: "stop.fill",
                        accessibilityLabel: "Stop",
                        tint: theme.statusDanger,
                        fill: theme.statusDanger.opacity(theme.isDark ? 0.16 : 0.10),
                        border: theme.statusDanger.opacity(0.42),
                        width: sideWidth,
                        height: height,
                        corner: corner,
                        action: stopRun
                    )
                } else {
                    consoleSideButton(
                        id: "relay-car-chats",
                        title: "Chats",
                        symbol: "bubble.left.and.bubble.right.fill",
                        accessibilityLabel: "Chats",
                        tint: backgroundNeedsAttention ? theme.statusWarning : theme.foreground,
                        fill: theme.surface1,
                        border: backgroundNeedsAttention ? theme.statusWarning.opacity(0.45) : theme.border,
                        width: sideWidth,
                        height: height,
                        corner: corner
                    ) {
                        activeSheet = .chats
                        onRefreshSessions?()
                    }
                }

                // Center primary action — driving-grade tactile focal CTA
                Button {
                    if promptForFolder {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        activeSheet = .folders
                    } else {
                        talkTapped()
                    }
                } label: {
                    HStack(spacing: compact ? 8 : 10) {
                        if routing || listener.isStarting {
                            ProgressView()
                                .tint(theme.surface0)
                        } else {
                            Image(systemName: promptForFolder ? "folder.fill" : "mic.fill")
                                .font(.system(size: compact ? 19 : 20.5, weight: .semibold))
                        }
                        Text(
                            routing
                                ? "Thinking…"
                                : (listener.isStarting
                                    ? "Starting…"
                                    : (promptForFolder
                                        ? "Choose Folder"
                                        : (status.kind == .needsAnswer
                                            ? "Speak Choice"
                                            : (isRunning ? "Ask or Steer" : "Talk"))))
                        )
                        .font(.system(size: compact ? 17 : 18.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                    }
                    .foregroundStyle(promptForFolder ? (theme.isDark ? theme.surface0 : .white) : theme.surface0)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .background(
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .fill(promptForFolder ? theme.statusWarning : theme.foreground)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .strokeBorder(
                                Color.white.opacity(theme.isDark ? 0.22 : 0.14),
                                lineWidth: 0.75
                            )
                    }
                    .shadow(
                        color: (promptForFolder ? theme.statusWarning : Color.black).opacity(theme.isDark ? 0.30 : 0.12),
                        radius: 16,
                        y: 6
                    )
                }
                .buttonStyle(RelayCarPressStyle())
                .disabled(routing || listener.isStarting)
                .opacity((routing || listener.isStarting) ? 0.72 : 1)
                .accessibilityLabel(promptForFolder ? "Choose Folder" : (routing ? "Thinking" : "Talk"))
                .accessibilityIdentifier("relay-car-talk")

                // Right functional slot
                if isRunning {
                    consoleSideButton(
                        id: "relay-car-repeat",
                        title: "Status",
                        symbol: "waveform",
                        accessibilityLabel: "Spoken status update",
                        tint: theme.foreground,
                        fill: theme.surface1,
                        border: theme.border,
                        width: sideWidth,
                        height: height,
                        corner: corner
                    ) {
                        repeatStatus(for: status)
                    }
                } else {
                    let highlightFolders = needsFolderSelection && !promptForFolder
                    consoleSideButton(
                        id: "relay-car-folder",
                        title: "Folders",
                        symbol: "folder.fill",
                        accessibilityLabel: "Folders",
                        tint: highlightFolders ? theme.statusWarning : theme.foreground,
                        fill: theme.surface1,
                        border: highlightFolders ? theme.statusWarning.opacity(0.45) : theme.border,
                        width: sideWidth,
                        height: height,
                        corner: corner
                    ) {
                        activeSheet = .folders
                    }
                    .disabled(onStartChatInFolder == nil)
                    .opacity(onStartChatInFolder == nil ? 0.35 : 1)
                }
            }
        }
    }

    private func consoleSideButton(
        id: String,
        title: String,
        symbol: String,
        accessibilityLabel: String,
        tint: Color,
        fill: Color,
        border: Color,
        width: CGFloat,
        height: CGFloat,
        corner: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            let labelContent = VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(height: 22)
                    .contentTransition(.symbolEffect(.replace))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tint == theme.foreground ? theme.foregroundMuted : tint)
                    .lineLimit(1)
            }
            .frame(width: width, height: height)

            Group {
                if fill == theme.surface1 {
                    labelContent
                        .relayFloatingChrome(in: shape, fillOpacity: 0.94, shadowRadius: 10)
                        .overlay {
                            if border != theme.border {
                                shape.strokeBorder(border, lineWidth: 1)
                            }
                        }
                } else {
                    labelContent
                        .background(fill, in: shape)
                        .overlay {
                            shape.strokeBorder(border, lineWidth: 0.9)
                        }
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(RelayCarPressStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(id)
    }

    private var listeningAccent: Color {
        theme.isDark
            ? Color(red: 0.32, green: 0.64, blue: 1.0)
            : Color(red: 0.12, green: 0.42, blue: 0.86)
    }

    private func toneAccentColor(_ tone: Face.Tone) -> Color {
        switch tone {
        case .neutral: return theme.foregroundMuted
        case .active: return theme.statusDotRunning
        case .listening: return listeningAccent
        case .warning: return theme.statusWarning
        case .success: return theme.statusSuccess
        case .danger: return theme.statusDanger
        }
    }

    // MARK: Banners & Live Spoken Captions

    /// Machine-off alert, live co-pilot spoken caption, or brief status notice.
    private var banners: some View {
        VStack(spacing: 8) {
            if powerModel.isDown, !listener.isActive {
                machineBanner
            }
            if voice.isSpeaking, let spoken = activeSpokenLine?.trimmedNonEmpty, !listener.isActive {
                speakingCaptionBanner(spoken)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if let notice {
                noticeBanner(notice)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: notice)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: voice.isSpeaking)
        .task(id: notice?.id) {
            guard let shown = notice else { return }
            try? await Task.sleep(for: .seconds(shown.isProblem ? 6 : (shown.symbol == nil ? 3.5 : 8)))
            if notice?.id == shown.id { notice = nil }
        }
    }

    private func speakingCaptionBanner(_ text: String) -> some View {
        Button {
            voice.stop()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(listeningAccent)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                Text(text)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "xmark")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundMuted)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .relayFloatingChrome(in: RoundedRectangle(cornerRadius: 22, style: .continuous), fillOpacity: 0.96, shadowRadius: 18)
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(listeningAccent.opacity(0.45), lineWidth: 0.9)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Co-pilot speaking: \(text). Tap to hush.")
        .accessibilityIdentifier("relay-car-speaking")
    }

    private var machineBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "power")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.statusWarning)
            Text(RelayComposerMachineState(status: powerModel.status, machineName: machineName, onStart: {}).message)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineLimit(2)
            Spacer(minLength: 4)
            if powerModel.status == .off {
                Button("Start") {
                    Task { await powerModel.start() }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.isDark ? theme.surface0 : .white)
                .padding(.horizontal, 16)
                .frame(minHeight: 38)
                .background(theme.statusWarning, in: Capsule(style: .continuous))
                .accessibilityIdentifier("relay-car-start-machine")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, powerModel.status == .off ? 8 : 18)
        .padding(.vertical, 9)
        .frame(minHeight: 52)
        .relayFloatingChrome(in: Capsule(), fillOpacity: 0.96, shadowRadius: 16)
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(theme.statusWarning.opacity(0.45), lineWidth: 0.9)
        }
    }

    private func noticeBanner(_ notice: Notice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: notice.symbol ?? (notice.isProblem ? "exclamationmark.circle.fill" : "checkmark.circle.fill"))
                .font(.system(size: 17.5, weight: .semibold))
                .foregroundStyle(notice.isProblem ? theme.statusWarning : listeningAccent)
            Text(notice.text)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineLimit(2)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .relayFloatingChrome(in: Capsule(), fillOpacity: 0.96, shadowRadius: 16)
        .overlay {
            if notice.isProblem {
                Capsule(style: .continuous)
                    .strokeBorder(theme.statusWarning.opacity(0.45), lineWidth: 0.9)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("relay-car-notice")
    }

    // MARK: Actions & Hands-Free Voice Loop

    /// Hands-free silence countdown: after the user pauses speaking for ~0.75s,
    /// smoothly sweeps a 1.35s progress indicator and sends automatically unless
    /// more words arrive or the user taps Cancel / Send first.
    private func runAutoSendCountdownIfNeeded() async {
        autoSendProgress = 0
        guard listener.phase == .listening,
              autoSendEnabled,
              !listener.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(750))
            let steps = 18
            for step in 1...steps {
                try Task.checkCancellation()
                guard listener.phase == .listening, autoSendEnabled else {
                    autoSendProgress = 0
                    return
                }
                autoSendProgress = Double(step) / Double(steps)
                try await Task.sleep(for: .milliseconds(75))
            }
            guard listener.phase == .listening, autoSendEnabled else {
                autoSendProgress = 0
                return
            }
            autoSendProgress = 0
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let said = await listener.stop()
            send(said)
        } catch {
            autoSendProgress = 0
        }
    }

    private func dispatchQuickAction(_ prompt: String) {
        voice.stop()
        notice = nil
        if viewModel.messages.isEmpty,
           hasBoundFolder,
           viewModel.selectedChoice?.mode == .chat,
           let codingAgent = sections.agents.first?.choices.first {
            viewModel.selectChoice(codingAgent)
        }
        forward(prompt, confirmation: "On it.")
    }

    private func retryLastPrompt() {
        guard let prompt = lastUserPrompt else {
            show("Nothing to retry yet.", isProblem: true)
            return
        }
        voice.stop()
        forward(prompt, confirmation: "Retrying that now.")
    }

    private func answerQuestion(
        _ approval: CodexApproval,
        question: CodexApprovalQuestion,
        option: CodexApprovalQuestion.Option
    ) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        voice.stop()
        show("Answered: \(option.label)", isProblem: false)
        say("Got it, \(option.label).")
        Task {
            await viewModel.decideApproval(approval, .accept, answers: [question.question: option.label])
        }
    }

    private func repeatStatus(for status: RelayCarModeStatus) {
        let brief = brief(for: status)
        Task {
            let line = await narrator.line(for: .status, brief: brief)
            say(line)
        }
    }

    private func talkTapped() {
        guard !listener.isStarting else { return }
        switch listener.phase {
        case .listening:
            autoSendProgress = 0
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task {
                let said = await listener.stop()
                send(said)
            }
        case .finalizing:
            break
        case .idle, .failed:
            autoSendProgress = 0
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let wasSpeaking = voice.isSpeaking
            // Keep the audio session alive as we hand off from speech output to mic input.
            voice.stop(releaseAudioSession: false)
            notice = nil
            Task {
                if wasSpeaking {
                    try? await Task.sleep(for: .milliseconds(80))
                }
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
    /// questions itself, takes yes, no, choice answers and stop as commands,
    /// and passes the rest to the agent.
    private func send(_ said: String) {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            let reason = listener.lastRecognitionError ?? "I didn't catch that. Tap Talk and try again."
            show(reason, isProblem: true, speak: true)
            return
        }
        let current = status
        // If the agent asked a single-choice question, match spoken options hands-free first!
        if current.kind == .needsAnswer,
           let approval = current.approval,
           let questions = approval.questions,
           questions.count == 1,
           let first = questions.first,
           !first.isOpenEnded,
           !first.allowsMultiple,
           let matched = RelayCarNarration.matchedOption(for: words, options: first.options) {
            answerQuestion(approval, question: first, option: matched)
            return
        }
        let brief = brief(for: current)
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
        case .switchFolder:
            if onStartChatInFolder != nil {
                activeSheet = .folders
                say("Pick a folder.")
            } else {
                say("Folders aren't available here.")
            }
        case .switchChat:
            if onSelectSession != nil {
                activeSheet = .chats
                onRefreshSessions?()
                say("Opening your chats.")
            } else {
                say("Chat switching isn't available here.")
            }
        case .retry:
            retryLastPrompt()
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
        if (viewModel.needsProjectForTask || viewModel.workspaceFolderMissing), onStartChatInFolder != nil {
            activeSheet = .folders
            show("Pick a folder first, then tap Talk.", isProblem: true, speak: true)
            return
        }
        if let provider = viewModel.activeConversationJob?.provider ?? viewModel.selectedChoice?.model.provider,
           !RelayAIDataConsentStore.hasConsent(for: provider) {
            pendingConsentPrompt = (provider: provider, text: said)
            activeSheet = .consent(provider)
            show("Allow \(provider.displayName) data sharing to continue.", isProblem: false)
            return
        }
        if let problem = onSend(said) {
            show(problem, isProblem: true, speak: true)
            return
        }
        say(confirmation ?? "Got it.")
    }

    /// Talking back to the driver. Replies are spoken even with updates
    /// muted: the driver asked.
    private func say(_ words: String) {
        activeSpokenLine = words
        voice.speak(words, interrupting: true)
    }

    private func speakLine(_ words: String) {
        activeSpokenLine = words
        voice.speak(words)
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

    private func applyPendingSwitch() {
        if let session = pendingSession {
            pendingSession = nil
            voice.stop()
            onSelectSession?(session)
            return
        }
        if let folder = pendingFolder {
            pendingFolder = nil
            voice.stop()
            onStartChatInFolder?(folder)
        }
    }

    private func announce(from previous: RelayCarModeStatus, to current: RelayCarModeStatus) {
        if previous.kind != current.kind, notice?.isProblem == false {
            notice = nil
        }
        let resumed = previous.kind == .working || previous.kind == .needsApproval || previous.kind == .needsAnswer
        if current.kind == .sending || (current.kind == .working && !resumed) {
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
                speakLine(line)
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
        if speak, speaksUpdates, !listener.isActive { speakLine(text) }
    }

    private func exit() {
        autoSendProgress = 0
        listener.cancel()
        voice.stop()
        onExit()
    }
}

/// Presses read as a slight sink, so a tap registers without looking.
private struct RelayCarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Dedicated Car Mode Sheets (Chats, Folders, Agent & Voice)

private func carModeRelativeTime(_ date: Date?) -> String? {
    guard let date else { return nil }
    let seconds = max(0, Int(Date().timeIntervalSince(date)))
    if seconds < 60 { return "now" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h" }
    let days = hours / 24
    return "\(days)d"
}

private func carModeShortPath(_ path: String) -> String {
    let parts = path.split(separator: "/").map(String.init)
    guard parts.count >= 2 else { return path }
    return parts.suffix(2).joined(separator: " / ")
}

/// Dedicated Chats sheet opened from the bottom-left Chats button.
/// Groups active runs first, then chats in the current folder, then other folders.
struct RelayCarChatsSheet: View {
    let currentFolderPath: String?
    let currentFolderTitle: String
    let currentWorkspaceID: String?
    let currentSessionID: String?
    let currentJobID: String?
    let sessions: [CodexThreadFeedItem]
    let canSwitchSession: Bool
    let onNewChat: () -> Void
    let onPickSession: (CodexThreadFeedItem) -> Void
    let onRefreshSessions: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    private var activeItems: [CodexThreadFeedItem] {
        sessions.filter(\.isActive)
    }

    private var currentFolderItems: [CodexThreadFeedItem] {
        let inactive = sessions.filter { !$0.isActive }
        guard currentFolderPath != nil || currentWorkspaceID != nil else { return [] }
        return Array(inactive.filter { belongsToCurrentFolder($0) }.prefix(12))
    }

    private var otherItems: [CodexThreadFeedItem] {
        let inactive = sessions.filter { !$0.isActive }
        guard currentFolderPath != nil || currentWorkspaceID != nil else {
            return Array(inactive.prefix(20))
        }
        return Array(inactive.filter { !belongsToCurrentFolder($0) }.prefix(15))
    }

    private func belongsToCurrentFolder(_ item: CodexThreadFeedItem) -> Bool {
        if let wsID = currentWorkspaceID?.trimmedNonEmpty, let itemID = item.workspaceID?.trimmedNonEmpty, wsID == itemID {
            return true
        }
        if let path = currentFolderPath?.trimmedNonEmpty, let itemPath = item.folderPath?.trimmedNonEmpty,
           RelayWorkspaceStore.canonicalPath(path) == RelayWorkspaceStore.canonicalPath(itemPath) {
            return true
        }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Chats",
                subtitle: currentFolderPath != nil ? currentFolderTitle : nil,
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    RelaySettingsCard {
                        Button {
                            onNewChat()
                            dismiss()
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(theme.accentForeground)
                                    .frame(width: 40, height: 40)
                                    .background(theme.accent, in: Circle())
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("New chat")
                                        .font(RelayTheme.uiFont(17, weight: .semibold))
                                        .foregroundStyle(theme.foreground)
                                    Text(currentFolderPath != nil ? "Start fresh in \(currentFolderTitle)" : "Start a fresh conversation")
                                        .font(RelayTheme.uiFont(13.5))
                                        .foregroundStyle(theme.foregroundMuted)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 68)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                    }

                    if canSwitchSession {
                        if !activeItems.isEmpty {
                            sessionSection(title: "Running now", items: activeItems, showFolder: true)
                        }
                        if !currentFolderItems.isEmpty {
                            sessionSection(title: "In \(currentFolderTitle)", items: currentFolderItems, showFolder: false)
                        }
                        if !otherItems.isEmpty {
                            sessionSection(
                                title: currentFolderItems.isEmpty ? "Recent" : "Other folders",
                                items: otherItems,
                                showFolder: true
                            )
                        }
                        if activeItems.isEmpty && currentFolderItems.isEmpty && otherItems.isEmpty {
                            RelayEmptyStateView("No recent chats yet", detail: "Tap Talk to start a conversation.", systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.large])
        .task {
            onRefreshSessions?()
        }
    }

    private func sessionSection(title: String, items: [CodexThreadFeedItem], showFolder: Bool) -> some View {
        RelaySettingsSection(title, flush: true) {
            RelaySettingsCard {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        RelaySettingsDivider().padding(.leading, 68)
                    }
                    sessionRow(item, showFolder: showFolder)
                }
            }
        }
    }

    private func sessionRow(_ item: CodexThreadFeedItem, showFolder: Bool) -> some View {
        let isCurrent = (currentSessionID != nil && item.sessionID == currentSessionID)
            || (currentJobID != nil && item.jobID == currentJobID)
        let provider: CodexProvider = {
            switch item.source {
            case .thread(let thread): return thread.provider
            case .pendingJob(let job): return job.provider
            }
        }()
        let statusColor: Color? = {
            if item.status == .waitingForApproval { return theme.statusWarning }
            if item.isActive { return theme.accent }
            if item.status == .failed || item.status == .timeout { return theme.statusDanger }
            return nil
        }()

        return Button {
            onPickSession(item)
            dismiss()
        } label: {
            HStack(spacing: 14) {
                RelayProviderMark(provider: provider, size: 19, tint: isCurrent ? theme.accent : theme.foregroundMuted)
                    .frame(width: 40, height: 40)
                    .background(
                        isCurrent ? theme.accent.opacity(theme.isDark ? 0.16 : 0.11) : theme.surface2,
                        in: Circle()
                    )

                let relative = carModeRelativeTime(item.updatedAt)
                let statusText = statusColor != nil ? item.activityLabel : nil
                let hasSubtitle = statusText != nil || showFolder || relative != nil

                VStack(alignment: .leading, spacing: 3) {
                    Text(CodexInlineMarkdown.title(item.title))
                        .font(RelayTheme.uiFont(16.5, weight: isCurrent ? .semibold : .medium))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)

                    if hasSubtitle {
                        HStack(spacing: 6) {
                            if let statusColor, let statusText {
                                Text(statusText)
                                    .font(RelayTheme.uiFont(12.5, weight: .semibold))
                                    .foregroundStyle(statusColor)
                                    .layoutPriority(1)
                                if showFolder || relative != nil {
                                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                                }
                            }
                            if showFolder {
                                Text(item.workspaceLabel)
                                    .font(RelayTheme.uiFont(13))
                                    .foregroundStyle(theme.foregroundMuted)
                                    .lineLimit(1)
                                if relative != nil {
                                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                                }
                            }
                            if let relative {
                                Text(relative)
                                    .font(RelayTheme.uiFont(12.5))
                                    .foregroundStyle(theme.foregroundExtraMuted)
                                    .layoutPriority(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 66)
            .contentShape(Rectangle())
        }
        .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
    }
}

/// Dedicated Folders sheet opened from the bottom-right Folders button.
/// Renders immediately from preloaded workspaces (zero spinner), refreshes silently,
/// surfaces live chat counts/activity per folder, and lets you resume an active run in 1 tap.
struct RelayCarFoldersSheet: View {
    let client: CodexClient
    let preloaded: [CodexWorkspace]
    let sessions: [CodexThreadFeedItem]
    let currentFolderPath: String?
    let currentWorkspaceID: String?
    let startsNewChat: Bool
    let onPickFolder: (CodexWorkspace) -> Void
    let onResumeSession: ((CodexThreadFeedItem) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var folders: [CodexWorkspace]
    @State private var loading: Bool
    @State private var folderError: String?

    init(
        client: CodexClient,
        preloaded: [CodexWorkspace],
        sessions: [CodexThreadFeedItem],
        currentFolderPath: String?,
        currentWorkspaceID: String?,
        startsNewChat: Bool,
        onPickFolder: @escaping (CodexWorkspace) -> Void,
        onResumeSession: ((CodexThreadFeedItem) -> Void)?
    ) {
        self.client = client
        self.preloaded = preloaded
        self.sessions = sessions
        self.currentFolderPath = currentFolderPath
        self.currentWorkspaceID = currentWorkspaceID
        self.startsNewChat = startsNewChat
        self.onPickFolder = onPickFolder
        self.onResumeSession = onResumeSession
        self._folders = State(initialValue: preloaded)
        self._loading = State(initialValue: preloaded.isEmpty)
    }

    private func isCurrentFolder(_ folder: CodexWorkspace) -> Bool {
        if let path = folder.path?.trimmedNonEmpty, let cur = currentFolderPath?.trimmedNonEmpty,
           RelayWorkspaceStore.canonicalPath(path) == RelayWorkspaceStore.canonicalPath(cur) {
            return true
        }
        if let curID = currentWorkspaceID?.trimmedNonEmpty, folder.id == curID {
            return true
        }
        return false
    }

    private func matchingSessions(for folder: CodexWorkspace) -> [CodexThreadFeedItem] {
        let folderPath = folder.path.map(RelayWorkspaceStore.canonicalPath)
        return sessions.filter { item in
            if let itemID = item.workspaceID?.trimmedNonEmpty, itemID == folder.id { return true }
            if let folderPath, let itemPath = item.folderPath?.trimmedNonEmpty,
               RelayWorkspaceStore.canonicalPath(itemPath) == folderPath {
                return true
            }
            return false
        }
    }

    private var sortedFolders: [CodexWorkspace] {
        folders.sorted { lhs, rhs in
            let lCur = isCurrentFolder(lhs)
            let rCur = isCurrentFolder(rhs)
            if lCur != rCur { return lCur }
            let lSessions = matchingSessions(for: lhs)
            let rSessions = matchingSessions(for: rhs)
            let lActive = lSessions.contains(where: \.isActive)
            let rActive = rSessions.contains(where: \.isActive)
            if lActive != rActive { return lActive }
            let lDate = lSessions.compactMap(\.updatedAt).max() ?? .distantPast
            let rDate = rSessions.compactMap(\.updatedAt).max() ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            if lSessions.isEmpty != rSessions.isEmpty { return !lSessions.isEmpty }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func mergedFolders(remote: [CodexWorkspace], local: [CodexWorkspace]) -> [CodexWorkspace] {
        var byPath: [String: CodexWorkspace] = [:]
        var pathless: [CodexWorkspace] = []
        // Prefer remote workspaces first because they always carry registered server IDs.
        for ws in remote + local {
            if let path = ws.path?.trimmedNonEmpty {
                let key = RelayWorkspaceStore.canonicalPath(path)
                if byPath[key] == nil {
                    byPath[key] = ws
                }
            } else if !pathless.contains(where: { $0.id == ws.id }) {
                pathless.append(ws)
            }
        }
        return Array(byPath.values) + pathless
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Folders",
                subtitle: startsNewChat
                    ? "Start a fresh chat or resume a run"
                    : "Choose where your agent works",
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: RelaySpace.md) {
                    if loading && folders.isEmpty {
                        ProgressView()
                            .controlSize(.large)
                            .tint(theme.accent)
                            .frame(maxWidth: .infinity, minHeight: 140)
                    } else if let folderError, folders.isEmpty {
                        Text(folderError)
                            .font(RelayTheme.uiFont(15.5, weight: .medium))
                            .foregroundStyle(theme.statusDanger)
                            .padding(.horizontal, 8)
                    } else if sortedFolders.isEmpty {
                        RelayEmptyStateView("No folders yet", detail: "Add one from Relay's sidebar first.", systemImage: "folder")
                    } else {
                        let list = sortedFolders
                        RelaySettingsCard {
                            ForEach(Array(list.enumerated()), id: \.element.id) { index, folder in
                                if index > 0 {
                                    RelaySettingsDivider().padding(.leading, 68)
                                }
                                folderRow(folder)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.large])
        .task {
            do {
                let remote = try await client.fetchCodexWorkspaces()
                folders = mergedFolders(remote: remote, local: preloaded)
            } catch {
                if folders.isEmpty {
                    folderError = error.localizedDescription
                }
            }
            loading = false
        }
    }

    private func folderRow(_ folder: CodexWorkspace) -> some View {
        let isCurrent = isCurrentFolder(folder)
        let folderSessions = matchingSessions(for: folder)
        let activeSession = folderSessions.first(where: { $0.status == .waitingForApproval })
            ?? folderSessions.first(where: \.isActive)
        let latestDate = folderSessions.compactMap(\.updatedAt).max()

        let showsResume = activeSession != nil && onResumeSession != nil
        return HStack(spacing: 0) {
            Button {
                onPickFolder(folder)
                dismiss()
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 19.5, weight: .regular))
                        .foregroundStyle(isCurrent ? theme.accent : theme.accent.opacity(0.80))
                        .frame(width: 40, height: 40)
                        .background(
                            isCurrent ? theme.accent.opacity(theme.isDark ? 0.16 : 0.11) : theme.surface2,
                            in: Circle()
                        )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(folder.name)
                            .font(RelayTheme.uiFont(17, weight: isCurrent ? .semibold : .medium))
                            .foregroundStyle(theme.foreground)
                            .lineLimit(1)

                        folderSubtitle(
                            folder: folder,
                            activeSession: activeSession,
                            chatCount: folderSessions.count,
                            latestDate: latestDate
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !showsResume && isCurrent {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, showsResume ? 10 : 16)
                .frame(maxWidth: .infinity, minHeight: 70)
                .contentShape(Rectangle())
            }
            .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))

            if let activeSession, let onResumeSession {
                Button {
                    onResumeSession(activeSession)
                    dismiss()
                } label: {
                    Text(activeSession.status == .waitingForApproval ? "Review" : "Resume")
                        .font(RelayTheme.uiFont(13.5, weight: .semibold))
                        .foregroundStyle(activeSession.status == .waitingForApproval ? theme.statusWarning : theme.foreground)
                        .padding(.horizontal, 13)
                        .frame(height: 34)
                        .relayFloatingChrome(in: Capsule(), fillOpacity: 0.90, shadowRadius: 6)
                }
                .buttonStyle(RelayCarPressStyle())
                .padding(.trailing, 16)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 70)
    }

    @ViewBuilder
    private func folderSubtitle(
        folder: CodexWorkspace,
        activeSession: CodexThreadFeedItem?,
        chatCount: Int,
        latestDate: Date?
    ) -> some View {
        let branch = folder.summary?.trimmedNonEmpty
        if let activeSession {
            let needsOK = activeSession.status == .waitingForApproval
            HStack(spacing: 6) {
                Text(needsOK ? "Needs approval" : "Running")
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .foregroundStyle(needsOK ? theme.statusWarning : theme.statusDotRunning)
                    .fixedSize(horizontal: true, vertical: false)
                if chatCount > 0 {
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                    Text("\(chatCount) chat\(chatCount == 1 ? "" : "s")")
                        .font(RelayTheme.uiFont(13))
                        .foregroundStyle(theme.foregroundMuted)
                } else if let branch {
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                    Text(branch)
                        .font(RelayTheme.uiFont(13))
                        .foregroundStyle(theme.foregroundMuted)
                }
            }
            .lineLimit(1)
        } else if chatCount > 0 {
            HStack(spacing: 6) {
                if let branch {
                    Text(branch)
                        .font(RelayTheme.uiFont(13))
                        .foregroundStyle(theme.foregroundMuted)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                }
                Text("\(chatCount) chat\(chatCount == 1 ? "" : "s")")
                    .font(RelayTheme.uiFont(13))
                    .foregroundStyle(theme.foregroundMuted)
                    .fixedSize()
                if let relative = carModeRelativeTime(latestDate) {
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                    Text(relative)
                        .font(RelayTheme.uiFont(13))
                        .foregroundStyle(theme.foregroundExtraMuted)
                        .fixedSize()
                }
            }
            .lineLimit(1)
        } else if let path = folder.path?.trimmedNonEmpty {
            HStack(spacing: 6) {
                if let branch {
                    Text(branch)
                        .font(RelayTheme.uiFont(13))
                        .foregroundStyle(theme.foregroundMuted)
                    Text("·").foregroundStyle(theme.foregroundExtraMuted)
                }
                Text(carModeShortPath(path))
                    .font(RelayTheme.uiFont(13))
                    .foregroundStyle(theme.foregroundMuted)
            }
            .lineLimit(1)
        }
    }
}

/// Dedicated Agent & Voice sheet opened from the top header.
private struct RelayCarAgentSheet: View {
    let sections: RelayModelPickerSections
    let selectedChoice: RelayModelChoice?
    let lockedProvider: CodexProvider?
    @Binding var autoSendEnabled: Bool
    @Binding var speaksUpdates: Bool
    let onPickChoice: (RelayModelChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader("Agent & voice", onClose: { dismiss() })

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    RelaySettingsSection("Voice", flush: true) {
                        RelaySettingsCard {
                            Toggle(isOn: $autoSendEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Hands-free auto-send")
                                        .font(RelayTheme.uiFont(16, weight: .medium))
                                        .foregroundStyle(theme.foreground)
                                    Text("Send automatically when you pause speaking")
                                        .font(RelayTheme.footnoteFont)
                                        .foregroundStyle(theme.foregroundMuted)
                                }
                            }
                            .tint(theme.accent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)

                            RelaySettingsDivider().padding(.leading, 16)

                            Toggle(isOn: $speaksUpdates) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Speak updates aloud")
                                        .font(RelayTheme.uiFont(16, weight: .medium))
                                        .foregroundStyle(theme.foreground)
                                    Text("Read approvals, summaries, and status aloud")
                                        .font(RelayTheme.footnoteFont)
                                        .foregroundStyle(theme.foregroundMuted)
                                }
                            }
                            .tint(theme.accent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        }
                    }

                    ForEach(sections.agents) { group in
                        agentSection(title: group.title, provider: group.provider, choices: group.choices) {
                            $0.shortModelLabel
                        }
                    }
                    if !sections.chatModels.isEmpty {
                        agentSection(title: "Chat", provider: nil, choices: sections.chatModels) { $0.chipLabel }
                    }
                    if let lockedProvider {
                        Text("This chat stays with \(RelayModelChoice.harnessTitle(for: lockedProvider)). Start a new chat to switch agents.")
                            .font(RelayTheme.uiFont(13.5))
                            .foregroundStyle(theme.foregroundMuted)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.large])
    }

    private func agentSection(
        title: String,
        provider: CodexProvider?,
        choices: [RelayModelChoice],
        rowTitle: @escaping (RelayModelChoice) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if let provider {
                    RelayComposerProviderMark(provider: provider, size: 14, color: theme.foregroundMuted)
                }
                Text(title)
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .tracking(0.15)
                    .foregroundStyle(theme.foregroundMuted)
            }
            .padding(.horizontal, 18)

            RelaySettingsCard {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    if index > 0 {
                        RelaySettingsDivider().padding(.leading, 16)
                    }
                    Button {
                        onPickChoice(choice)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(rowTitle(choice))
                                .font(RelayTheme.uiFont(17, weight: choice == selectedChoice ? .semibold : .regular))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                            if choice == selectedChoice {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(theme.accent)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                }
            }
        }
    }
}

// MARK: - Live Activity Inspector Sheet

private struct RelayCarActivitySheet: View {
    let agentName: String
    let folderName: String
    let status: RelayCarModeStatus
    let timeline: RelayTimeline?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    private var steps: [RelayStep] {
        guard let timeline else { return [] }
        return timeline.blocks
            .flatMap { timeline.steps(in: $0) }
            .filter { $0.kind != .reasoning && $0.kind != .todo }
    }

    private var todoItems: [RelayTodoItem] {
        (timeline?.latestTodoItems ?? []).filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                agentName,
                subtitle: folderName,
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !todoItems.isEmpty {
                        RelaySettingsSection("Plan", flush: true) {
                            RelaySettingsCard {
                                ForEach(Array(todoItems.enumerated()), id: \.offset) { index, item in
                                    let state = (item.status ?? "").lowercased()
                                    let done = ["completed", "done"].contains(state)
                                    let active = ["in_progress", "doing", "running"].contains(state)
                                    if index > 0 {
                                        RelaySettingsDivider().padding(.leading, 46)
                                    }
                                    HStack(spacing: 12) {
                                        Image(systemName: done ? "checkmark.circle.fill" : (active ? "record.circle.fill" : "circle"))
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(done ? theme.accent : (active ? theme.statusDotRunning : theme.foregroundExtraMuted))
                                        Text(item.text)
                                            .font(RelayTheme.uiFont(16, weight: active ? .semibold : .regular))
                                            .foregroundStyle(done ? theme.foregroundMuted : theme.foreground)
                                            .strikethrough(done)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                }
                            }
                        }
                    }

                    RelaySettingsSection(steps.isEmpty ? "Steps" : "Steps (\(steps.count))", flush: true) {
                        if steps.isEmpty {
                            RelayEmptyStateView("No tool steps yet", detail: "\(agentName) hasn’t recorded any tool steps yet.")
                        } else {
                            RelaySettingsCard {
                                ForEach(Array(steps.reversed().enumerated()), id: \.element.id) { index, step in
                                    if index > 0 {
                                        RelaySettingsDivider().padding(.leading, 46)
                                    }
                                    HStack(spacing: 12) {
                                        Image(systemName: step.status.isRunning ? "clock.fill" : (step.status == .failed ? "xmark.circle.fill" : "checkmark.circle.fill"))
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(step.status.isRunning ? theme.accent : (step.status == .failed ? theme.statusDanger : theme.statusSuccess))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(step.liveDetail?.trimmedNonEmpty ?? step.statusWord)
                                                .font(RelayTheme.uiFont(15.5, weight: .medium))
                                                .foregroundStyle(theme.foreground)
                                                .lineLimit(2)
                                            Text(step.statusWord)
                                                .font(RelayTheme.footnoteFont)
                                                .foregroundStyle(theme.foregroundMuted)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.medium, .large])
    }
}

// MARK: - Large-Type Full Reply Reader Sheet

private struct RelayCarReplySheet: View {
    let title: String
    let bodyText: String
    let onReadAloud: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(title, onClose: { dismiss() })

            ScrollView {
                Text(bodyText)
                    .font(RelayTheme.uiFont(18.5))
                    .lineSpacing(6.5)
                    .foregroundStyle(theme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)

            RelayButton("Read aloud", variant: .primary, systemImage: "speaker.wave.2.fill", isFullWidth: true) {
                onReadAloud()
                dismiss()
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .relaySheetChrome(detents: [.medium, .large])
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
        VStack(spacing: 0) {
            RelaySheetHeader("Agent", onClose: { dismiss() })

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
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
                            .font(RelayTheme.uiFont(14))
                            .foregroundStyle(theme.foregroundMuted)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.large])
    }

    private func section(
        title: String,
        provider: CodexProvider?,
        choices: [RelayModelChoice],
        rowTitle: @escaping (RelayModelChoice) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let provider {
                    RelayComposerProviderMark(provider: provider, size: 15, color: theme.foregroundMuted)
                }
                Text(title)
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .tracking(0.15)
                    .foregroundStyle(theme.foregroundMuted)
            }
            .padding(.horizontal, 18)

            RelaySettingsCard {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    if index > 0 {
                        RelaySettingsDivider().padding(.leading, 18)
                    }
                    Button {
                        onPick(choice)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(rowTitle(choice))
                                .font(RelayTheme.uiFont(18.5, weight: choice == selected ? .semibold : .regular))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                            if choice == selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(theme.accent)
                            }
                        }
                        .padding(.horizontal, 18)
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                    .accessibilityAddTraits(choice == selected ? .isSelected : [])
                }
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
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Folder",
                subtitle: startsNewChat
                    ? "Picking a folder starts a new chat there"
                    : "Choose where your agent works",
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if loading {
                        ProgressView()
                            .controlSize(.large)
                            .tint(theme.accent)
                            .frame(maxWidth: .infinity, minHeight: 140)
                    } else if let error {
                        Text(error)
                            .font(RelayTheme.uiFont(16, weight: .medium))
                            .foregroundStyle(theme.statusDanger)
                            .padding(.horizontal, 8)
                    } else if folders.isEmpty {
                        RelayEmptyStateView("No folders yet", detail: "Add one from Relay's sidebar first.", systemImage: "folder")
                    } else {
                        RelaySettingsCard {
                            ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                                if index > 0 {
                                    RelaySettingsDivider().padding(.leading, 70)
                                }
                                row(folder)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.large])
        .task {
            do {
                folders = try await client.fetchCodexWorkspaces()
            } catch {
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    private func row(_ folder: CodexWorkspace) -> some View {
        let isCurrent = folder.path != nil && folder.path == currentPath
        return Button {
            onPick(folder)
            dismiss()
        } label: {
            HStack(spacing: 14) {
                RelayProjectIcon(name: folder.name, seed: folder.path ?? folder.name, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(folder.name)
                        .font(RelayTheme.uiFont(18, weight: .semibold))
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
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
