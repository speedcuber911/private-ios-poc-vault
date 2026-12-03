import AVFoundation
import Combine
import Foundation
import Speech

/// Turns speech into prompt text on the phone itself, with Apple's speech
/// recognizer, and publishes the words while the user is still talking.
///
/// iPhone dictation used to stream audio to the hosted Sarvam service
/// (`RelayStreamingTranscriber`). That path needs the control plane, a secret
/// baked into the build and a network connection, and when any of the three
/// was missing both voice controls failed on tap. This one needs only the
/// microphone and Speech Recognition permissions, runs on the device whenever
/// the device has a model for the language (so it also works with no signal,
/// as in a car), and keeps the audio on the phone. The watch still relays its
/// audio through the phone to the hosted service.
///
/// The published surface matches `RelayStreamingTranscriber`, so the
/// composer's dictation row reads either one the same way.
@MainActor
final class RelaySpeechTranscriber: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case listening
        /// Audio has stopped; the recognizer is settling the last words.
        case finalizing
        case failed(String)
    }

    enum TranscriberError: LocalizedError, Equatable {
        case microphoneDenied
        case speechDenied
        case unavailable
        case engineFailed

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                return "Relay needs the microphone. Allow it in Settings › Relay."
            case .speechDenied:
                return "Relay needs Speech Recognition. Allow it in Settings › Relay."
            case .unavailable:
                return "Speech recognition isn't available right now. Try again in a moment."
            case .engineFailed:
                return "The microphone could not start."
            }
        }
    }

    /// How a session uses the audio hardware.
    enum AudioRoute: Equatable {
        /// The composer: record only, like any dictation field.
        case prompt
        /// Car mode: Relay also talks back between turns, so the session plays
        /// and records. Speech goes to the speaker, or to a car over Bluetooth
        /// audio, while the phone's own microphone listens. Other audio ducks
        /// rather than stops, and comes back when Relay is done.
        case handsFree
    }

    @Published private(set) var phase: Phase = .idle
    /// Everything heard this session. The value the composer mirrors.
    @Published private(set) var transcript = ""
    @Published private(set) var elapsed: TimeInterval = 0
    /// 0...1 short-window loudness, smoothed.
    @Published private(set) var level: Double = 0
    /// Rolling loudness history, oldest first, for the waveform.
    @Published private(set) var levels: [Double] = []

    static let waveformSampleCount = RelayStreamingTranscriber.waveformSampleCount

    /// Whether this device has a recognizer for the user's language or for
    /// English. Hides the mic on the rare device that has neither.
    static let isAvailable: Bool = makeRecognizer() != nil

    var isActive: Bool {
        switch phase {
        case .listening, .finalizing: return true
        case .idle, .failed: return false
        }
    }

    private let engine = AVAudioEngine()
    private let feed = RecognitionFeed()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// The recognition task whose results count. Replaced whenever a task ends
    /// or is cancelled, so a late callback from an old one is ignored.
    private var taskToken = UUID()
    /// Words from earlier stretches of this session, already settled.
    private var settled = ""
    /// Stretches that ended in an error without hearing anything new.
    private var consecutiveFailures = 0
    private var tapInstalled = false
    private var ownsAudioSession = false
    private var ticker: Timer?
    private var startedAt: Date?
    private var finalContinuation: CheckedContinuation<String, Never>?
    private var finalizeTask: Task<Void, Never>?

    private static let finalizeGraceNanoseconds: UInt64 = 1_500_000_000
    private static let maximumConsecutiveFailures = 3

    /// Words a coding prompt uses that a general dictation model mishears.
    /// Hints only: the recognizer still writes what it hears.
    private static let vocabulary = [
        "Relay", "Claude", "Claude Code", "Codex", "Antigravity", "Gemini", "Kimi",
        "repo", "README", "commit", "pull request", "PR", "branch", "rebase", "merge",
        "refactor", "lint", "TypeScript", "JavaScript", "Swift", "SwiftUI", "Python",
        "npm", "pnpm", "git", "API", "JSON", "YAML", "Xcode", "simulator", "endpoint"
    ]

    // MARK: - Lifecycle

    func start(route: AudioRoute = .prompt) async throws {
        guard !isActive else { return }
        guard await Self.requestMicrophonePermission() else { throw TranscriberError.microphoneDenied }
        guard await Self.requestSpeechAuthorization() else { throw TranscriberError.speechDenied }
        guard let recognizer = Self.makeRecognizer() else { throw TranscriberError.unavailable }
        // Straight after the permission is granted the recognizer reports
        // itself unavailable for a moment, so the very first tap failed. It
        // gets that moment; one with an on-device model is never refused here,
        // and a real fault surfaces from the recognition task instead.
        var waited = 0
        while !recognizer.isAvailable, waited < 15 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        guard recognizer.isAvailable || recognizer.supportsOnDeviceRecognition else {
            throw TranscriberError.unavailable
        }

        // Nothing below suspends: car mode relies on the session being active
        // and the phase reading `.listening` before anything else on the main
        // actor can look at either.
        cancel()
        self.recognizer = recognizer
        settled = ""
        transcript = ""
        elapsed = 0
        level = 0
        levels = []
        consecutiveFailures = 0

        do {
            try Self.activateAudioSession(for: route)
            ownsAudioSession = true
            beginRecognition()
            try startEngine()
        } catch {
            endRecognition()
            stopEngine()
            throw TranscriberError.engineFailed
        }

        startedAt = Date()
        phase = .listening
        startTicking()
    }

    /// Stops listening and waits briefly for the recognizer to settle the last
    /// words. Returns everything heard, empty if nothing was.
    @discardableResult
    func stop() async -> String {
        guard phase == .listening else { return transcript }

        stopEngine()
        stopTicking()
        phase = .finalizing

        guard let request, task != nil else {
            phase = .idle
            return transcript
        }

        let token = taskToken
        let text = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            finalContinuation = continuation
            request.endAudio()
            // The final result is a courtesy, not a contract: if it does not
            // come, keep the words already on screen.
            finalizeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.finalizeGraceNanoseconds)
                guard let self, !Task.isCancelled, self.taskToken == token else { return }
                self.resumeFinal(with: self.transcript)
            }
        }

        endRecognition()
        if phase == .finalizing { phase = .idle }
        return text
    }

    func cancel() {
        endRecognition()
        stopEngine()
        stopTicking()
        resumeFinal(with: transcript)
        phase = .idle
    }

    /// The session's category and activation, shared with car mode's voice so
    /// both describe the hardware the same way.
    static func activateAudioSession(for route: AudioRoute) throws {
        let session = AVAudioSession.sharedInstance()
        switch route {
        case .prompt:
            let configuration = CodexPromptAudioRecordingConfiguration.devicePromptDefaults
            try session.setCategory(configuration.category, mode: configuration.mode, options: configuration.options)
        case .handsFree:
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothA2DP, .duckOthers]
            )
        }
        try session.setActive(true, options: [])
    }

    // MARK: - Recognition

    /// One stretch of recognition. The recognizer ends a stretch on its own
    /// after a long pause or a time limit; `receive` starts the next one, so a
    /// session lasts as long as the user keeps talking.
    private func beginRecognition() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.contextualStrings = Self.vocabulary
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let token = UUID()
        taskToken = token
        self.request = request
        feed.set(request)
        task = recognizer.recognitionTask(with: request, resultHandler: Self.resultHandler(token: token, owner: self))
    }

    /// Built outside the main actor: the recognizer calls it on its own queue.
    private nonisolated static func resultHandler(
        token: UUID,
        owner: RelaySpeechTranscriber
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak owner] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { $0 as NSError }
            Task { @MainActor in
                owner?.receive(text: text, isFinal: isFinal, error: failure, token: token)
            }
        }
    }

    private func receive(text: String?, isFinal: Bool, error: NSError?, token: UUID) {
        guard token == taskToken else { return }

        if let text {
            if !text.isEmpty { consecutiveFailures = 0 }
            transcript = Self.joined(settled, text)
        }
        guard isFinal || error != nil else { return }

        // This stretch is over; what it heard is kept.
        settled = transcript
        taskToken = UUID()
        feed.set(nil)
        task = nil
        request = nil

        switch phase {
        case .finalizing:
            resumeFinal(with: transcript)
        case .listening:
            if let error, !Self.isSilence(error) {
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maximumConsecutiveFailures {
                    fail(Self.failureMessage(for: error))
                    return
                }
            }
            beginRecognition()
        case .idle, .failed:
            break
        }
    }

    private func endRecognition() {
        taskToken = UUID()
        feed.set(nil)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    private func fail(_ message: String) {
        endRecognition()
        stopEngine()
        stopTicking()
        resumeFinal(with: transcript)
        phase = .failed(message)
    }

    /// Single resume path for the finalize continuation, so the final result
    /// and the grace timer cannot both resume it.
    private func resumeFinal(with text: String) {
        finalizeTask?.cancel()
        finalizeTask = nil
        guard let continuation = finalContinuation else { return }
        finalContinuation = nil
        continuation.resume(returning: text)
    }

    nonisolated static func joined(_ settled: String, _ live: String) -> String {
        let head = settled.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = live.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty { return tail }
        if tail.isEmpty { return head }
        return "\(head) \(tail)"
    }

    /// A stretch that heard nothing ends with "no speech detected". That is a
    /// pause, not a fault.
    private nonisolated static func isSilence(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain" && error.code == 1110
    }

    private nonisolated static func failureMessage(for error: NSError) -> String {
        let system = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !system.isEmpty, !system.contains("error ") else {
            return "Dictation stopped. Check that Dictation is on in Settings › General › Keyboard."
        }
        return "Dictation stopped: \(system)"
    }

    // MARK: - Audio

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw TranscriberError.engineFailed }

        // ~100 ms per tap: partials feel immediate and the meter moves smoothly.
        let tapSize = AVAudioFrameCount(format.sampleRate / 10)
        input.installTap(onBus: 0, bufferSize: tapSize, format: format, block: Self.tap(feed: feed, owner: self))
        tapInstalled = true

        engine.prepare()
        do { try engine.start() }
        catch { stopEngine(); throw error }
    }

    /// Built outside the main actor: the engine calls it on the audio thread.
    private nonisolated static func tap(feed: RecognitionFeed, owner: RelaySpeechTranscriber) -> AVAudioNodeTapBlock {
        { [weak owner] buffer, _ in
            feed.append(buffer)
            let loudness = loudness(of: buffer)
            Task { @MainActor in owner?.meter(loudness) }
        }
    }

    private func meter(_ loudness: Double) {
        guard phase == .listening else { return }
        // Rise fast so speech registers at once, fall slowly so the bars settle.
        level = max(loudness, level * 0.82)
        levels.append(loudness)
        if levels.count > Self.waveformSampleCount {
            levels.removeFirst(levels.count - Self.waveformSampleCount)
        }
    }

    private func stopEngine() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        if ownsAudioSession {
            ownsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    /// RMS mapped through a decibel curve: linear amplitude looks dead at
    /// conversational volume.
    private nonisolated static func loudness(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sumSquares: Float = 0
        for index in 0..<count {
            let sample = channel[index]
            sumSquares += sample * sample
        }
        let rms = Double((sumSquares / Float(count)).squareRoot())
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 50) / 50))
    }

    // MARK: - Timing

    private func startTicking() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicking() {
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: - Permissions and recognizer

    /// The user's language when the device can recognize it, else English.
    nonisolated static func makeRecognizer() -> SFSpeechRecognizer? {
        SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    private static func requestSpeechAuthorization() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
    }
}

/// The request the audio tap feeds. The tap runs on the audio thread and the
/// request is replaced on the main actor each time a stretch of recognition
/// ends, so the hand-over is locked.
private final class RecognitionFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ newValue: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = newValue
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
    }
}
