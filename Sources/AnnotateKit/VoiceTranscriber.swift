// Built-in on-device voice-to-text dictation for rapid in-app feedback (DEBUG + UIKit only, zero
// Release footprint). Uses SFSpeechRecognizer + AVAudioEngine with live partial results, automatic
// punctuation, smoothed audio-level metering for the composer waveform, and Info.plist privacy-key
// guards so an unconfigured host app gets a clear message instead of a TCC crash.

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
    /// Normalized smoothed microphone amplitude in `0...1` for live waveform bars.
    private(set) var audioLevel: CGFloat = 0
    /// Latest partial or final transcript for the active recording session.
    private(set) var liveTranscript = ""

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var sessionToken = UUID()
    @ObservationIgnored private var isTapInstalled = false

    /// Checks Info.plist keys, requests Speech + Microphone authorization on first use, and begins
    /// streaming live partial transcripts to `onTranscript`. Returns `true` if listening started.
    @discardableResult
    func start(
        onTranscript: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) async -> Bool {
        if isListening { stop() }

        let hasMic = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        let hasSpeech = Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
        if let missing = VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: hasMic, hasSpeech: hasSpeech) {
            onError(missing)
            return false
        }

        let speechAuth = await Self.requestSpeechAuthorization()
        guard speechAuth == .authorized else {
            onError("Speech recognition permission denied — enable it in Settings for voice notes")
            return false
        }

        let micAllowed = await Self.requestMicrophonePermission()
        guard micAllowed else {
            onError("Microphone permission denied — enable it in Settings for voice notes")
            return false
        }

        guard let recognizer = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            onError("Speech recognition is unavailable right now")
            return false
        }

        let token = UUID()
        sessionToken = token
        liveTranscript = ""
        audioLevel = 0

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .mixWithOthers]
            )
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            onError("Couldn't activate microphone: \(error.localizedDescription)")
            return false
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        #if !targetEnvironment(simulator)
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        #endif
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            cleanupSession()
            onError("No microphone input available")
            return false
        }

        let meterState = MeterThrottle()
        let tapRequest = request
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            tapRequest.append(buffer)
            if let level = meterState.sample(buffer) {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token, self.isListening else { return }
                    self.audioLevel = self.audioLevel * 0.45 + level * 0.55
                }
            }
        }
        isTapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            cleanupSession()
            onError("Couldn't start audio engine: \(error.localizedDescription)")
            return false
        }

        isListening = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorMessage = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token else { return }
                if let text, !text.isEmpty {
                    self.liveTranscript = text
                    onTranscript(text)
                }
                if isFinal {
                    self.stop()
                } else if let errorMessage, self.isListening {
                    // Ignore expected cancellation noise when stopping cleanly; surface real failures
                    if self.liveTranscript.isEmpty {
                        onError("Voice dictation stopped: \(errorMessage)")
                    }
                    self.stop()
                }
            }
        }
        return true
    }

    /// Stops listening cleanly and restores the app's audio session so game/app audio resumes.
    func stop() {
        let wasListening = isListening
        sessionToken = UUID()
        isListening = false
        audioLevel = 0
        cleanupSession()
        if wasListening {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func cleanupSession() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Permissions

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
}

/// Thread-safe audio RMS sampler invoked on AVAudioEngine's realtime tap thread; emits at most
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
