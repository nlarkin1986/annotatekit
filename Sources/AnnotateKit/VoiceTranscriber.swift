// Built-in voice-to-text dictation for rapid in-app feedback (DEBUG + UIKit only, zero Release
// footprint).
//
// Concurrency invariant (Swift 6 strict concurrency):
// Every Apple framework callback that runs off the main thread — TCC permission completions
// (`SFSpeechRecognizer.requestAuthorization`, `AVAudioApplication.requestRecordPermission`),
// CoreAudio's realtime IO tap (`AVAudioInputNode.installTap`), and Speech recognition callbacks
// (`SFSpeechRecognizer.recognitionTask`) — MUST live in a top-level non-actor (`SpeechCaptureDriver`)
// so Swift 6 never injects `@MainActor` (`_dispatch_assert_queue(main)`) checks into non-Sendable
// Objective-C completion blocks.
//
// Scalability & resilience:
// - One-shot locked continuation guard prevents double-resume traps across OS betas.
// - Fresh `AVAudioEngine` per capture session with `format: nil` avoids sample-rate / route-change
//   ObjC exceptions when switching between Speaker, AirPods, or Bluetooth HFP.
// - Session generation tokens guard every `await` boundary so rapid taps or dismissing the overlay
//   while a permission prompt is up never races `installTap`.
// - Saves and restores the host app's `AVAudioSession` category/mode/options on stop so host game
//   audio (`.ambient`, Silent switch) is never disturbed.

#if DEBUG && canImport(UIKit)
#if canImport(AnnotateCore)
import AnnotateCore
#endif
@preconcurrency import AVFoundation
import Observation
@preconcurrency import Speech
import UIKit

@MainActor
@Observable
final class VoiceTranscriber {
    private(set) var isListening = false
    /// True while awaiting permission prompts or bringing up the audio session off-main.
    private(set) var isStarting = false
    /// Normalized smoothed microphone amplitude in `0...1` for live waveform bars.
    private(set) var audioLevel: CGFloat = 0
    /// Latest partial or final transcript for the active recording session.
    private(set) var liveTranscript = ""

    var isActive: Bool { isListening || isStarting }

    @ObservationIgnored private let driver = SpeechCaptureDriver()
    @ObservationIgnored private var sessionToken = UUID()
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?

    /// Checks Info.plist keys, requests Speech + Microphone authorization off-main, and begins
    /// streaming live partial transcripts to `onTranscript`. Returns `true` if listening started.
    @discardableResult
    func start(
        onTranscript: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) async -> Bool {
        if isActive { stop() }

        let hasMic = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        let hasSpeech = Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
        if let missing = VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: hasMic, hasSpeech: hasSpeech) {
            onError(missing)
            return false
        }

        let token = UUID()
        sessionToken = token
        isStarting = true
        liveTranscript = ""
        audioLevel = 0

        let speechAuth = await SpeechCaptureDriver.requestSpeechAuthorization()
        guard sessionToken == token, !Task.isCancelled else {
            if sessionToken == token { isStarting = false }
            return false
        }
        guard speechAuth == .authorized else {
            isStarting = false
            onError("Speech recognition permission denied — enable it in Settings for voice notes")
            return false
        }

        let micAllowed = await SpeechCaptureDriver.requestMicrophonePermission()
        guard sessionToken == token, !Task.isCancelled else {
            if sessionToken == token { isStarting = false }
            return false
        }
        guard micAllowed else {
            isStarting = false
            onError("Microphone permission denied — enable it in Settings for voice notes")
            return false
        }

        let startResult = await driver.startCapture(
            onLevel: { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token, self.isListening else { return }
                    self.audioLevel = self.audioLevel * 0.45 + level * 0.55
                }
            },
            onTranscript: { [weak self] text, isFinal in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token else { return }
                    if !text.isEmpty {
                        self.liveTranscript = text
                        onTranscript(text)
                    }
                    if isFinal {
                        self.stop()
                    }
                }
            },
            onFailure: { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token, self.isListening else { return }
                    // Only surface an error if nothing was captured yet; otherwise keep the transcript
                    if self.liveTranscript.isEmpty {
                        onError(message)
                    }
                    self.stop()
                }
            }
        )

        guard sessionToken == token, !Task.isCancelled else {
            driver.stopCapture()
            if sessionToken == token { isStarting = false }
            return false
        }

        isStarting = false
        switch startResult {
        case .success:
            isListening = true
            observeInterruptions()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return true
        case .failure(let error):
            onError(error.localizedDescription)
            return false
        }
    }

    /// Stops listening cleanly and restores the host app's previous audio session.
    func stop() {
        let wasListening = isListening
        sessionToken = UUID()
        isStarting = false
        isListening = false
        audioLevel = 0
        stopObservingInterruptions()
        driver.stopCapture()
        if wasListening {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func observeInterruptions() {
        stopObservingInterruptions()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard let typeRaw, AVAudioSession.InterruptionType(rawValue: typeRaw) == .began else { return }
                self?.stop()
            }
        }
    }

    private func stopObservingInterruptions() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
    }
}

// MARK: - Non-isolated Speech & Audio Capture Driver

/// Completely isolated from `@MainActor` so Swift 6 never injects main-queue assertions into
/// TCC, CoreAudio realtime tap, or Speech framework completion closures.
private final class SpeechCaptureDriver: @unchecked Sendable {
    private struct SavedAudioSession {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    private enum CaptureError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    private let queue = DispatchQueue(label: "com.annotatekit.voice.capture", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeID: UUID?
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var savedSession: SavedAudioSession?
    private var configChangeObserver: NSObjectProtocol?

    /// Non-isolated TCC speech authorization request (never inherits `@MainActor`).
    static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            let once = OnceContinuation(continuation)
            SFSpeechRecognizer.requestAuthorization { status in
                once.resume(returning: status)
            }
        }
    }

    /// Non-isolated TCC microphone permission request (never inherits `@MainActor`).
    static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                let once = OnceContinuation(continuation)
                AVAudioApplication.requestRecordPermission { granted in
                    once.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    /// Brings up a fresh `AVAudioEngine` + `SFSpeechRecognizer` off the main thread.
    func startCapture(
        onLevel: @escaping @Sendable (CGFloat) -> Void,
        onTranscript: @escaping @Sendable (String, Bool) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, Error> {
        await withCheckedContinuation { continuation in
            let once = OnceContinuation(continuation)
            queue.async { [weak self] in
                guard let self else {
                    once.resume(returning: .failure(CaptureError.message("Voice capture cancelled")))
                    return
                }
                once.resume(returning: self.startOnQueue(
                    onLevel: onLevel,
                    onTranscript: onTranscript,
                    onFailure: onFailure
                ))
            }
        }
    }

    /// Tears down the engine and restores the host app's previous audio session off the main thread.
    func stopCapture() {
        stateLock.lock()
        activeID = nil
        stateLock.unlock()

        queue.async { [weak self] in
            self?.teardownOnQueue()
        }
    }

    // MARK: Serial queue internals

    private func startOnQueue(
        onLevel: @escaping @Sendable (CGFloat) -> Void,
        onTranscript: @escaping @Sendable (String, Bool) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) -> Result<Void, Error> {
        teardownOnQueue()

        guard let recognizer = SFSpeechRecognizer(locale: .current)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            return .failure(CaptureError.message("Speech recognition is unavailable right now"))
        }

        let audioSession = AVAudioSession.sharedInstance()
        let previous = SavedAudioSession(
            category: audioSession.category,
            mode: audioSession.mode,
            options: audioSession.categoryOptions
        )

        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .mixWithOthers]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            savedSession = previous
        } catch {
            return .failure(CaptureError.message("Couldn't activate microphone: \(error.localizedDescription)"))
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            teardownOnQueue()
            return .failure(CaptureError.message("No microphone input available"))
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        // Let Speech automatically choose on-device vs server without failing if offline assets aren't cached
        request.requiresOnDeviceRecognition = false

        let captureID = UUID()
        stateLock.lock()
        activeID = captureID
        stateLock.unlock()

        let meter = MeterThrottle()
        inputNode.removeTap(onBus: 0)
        // Passing `format: nil` matches the node's live hardware format cleanly across Bluetooth/speaker routes.
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self, self.isCurrent(captureID) else { return }
            request.append(buffer)
            if let level = meter.sample(buffer) {
                onLevel(level)
            }
        }

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.isCurrent(captureID) else { return }
            onFailure("Audio route changed — tap mic to continue")
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            teardownOnQueue()
            return .failure(CaptureError.message("Couldn't start audio engine: \(error.localizedDescription)"))
        }

        audioEngine = engine
        recognitionRequest = request
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self, self.isCurrent(captureID) else { return }
            if let result {
                onTranscript(result.bestTranscription.formattedString, result.isFinal)
            }
            if let error {
                onFailure("Voice dictation stopped: \(error.localizedDescription)")
            }
        }
        return .success(())
    }

    private func teardownOnQueue() {
        stateLock.lock()
        activeID = nil
        stateLock.unlock()

        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.reset()
            audioEngine = nil
        }

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil

        if let previous = savedSession {
            savedSession = nil
            let audioSession = AVAudioSession.sharedInstance()
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            try? audioSession.setCategory(previous.category, mode: previous.mode, options: previous.options)
        }
    }

    private func isCurrent(_ id: UUID) -> Bool {
        stateLock.lock()
        let match = activeID == id
        stateLock.unlock()
        return match
    }
}

/// Ensures a `CheckedContinuation` can only ever be resumed once, even if an OS callback misfires.
private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(returning: value)
    }
}

/// Thread-safe audio RMS sampler invoked on CoreAudio's realtime tap thread; emits at most
/// ~20 updates/sec so SwiftUI waveform animations stay smooth without saturating the main actor.
private final class MeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: CFAbsoluteTime = 0

    func sample(_ buffer: AVAudioPCMBuffer) -> CGFloat? {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldEmit = now - lastEmit >= 0.05
        if shouldEmit { lastEmit = now }
        lock.unlock()
        guard shouldEmit else { return nil }

        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        var sumSquares: Float = 0
        for index in 0..<frameCount {
            let sample = channelData[index]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameCount))
        // Convert RMS to a responsive perceptual 0...1 range (-50 dB floor → -6 dB ceiling)
        let db = 20 * log10(max(rms, 0.00001))
        let normalized = (db + 50) / 44
        return CGFloat(min(max(normalized, 0), 1))
    }
}
#endif
