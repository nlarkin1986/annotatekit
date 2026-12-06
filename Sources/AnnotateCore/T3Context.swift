// Shared T3 Code routing metadata and voice-transcript utilities (Foundation-only, testable on Linux).
// `T3Context` is written by `annotate t3` into `.annotate/t3.json` (and mirrored to devices by
// `DeviceMirror`) so the in-app overlay knows which T3 Code threads exist in this project and lets
// the user route a Send to the active thread, a specific thread, or a brand-new T3 thread.
// `T3Target` is stored optionally on `AnnotationSession` (`session.json`) so `annotate t3` delivers
// each bundle to the exact destination chosen on the device.

import Foundation

/// Summary of one T3 Code thread in this project, published by `annotate t3` to `.annotate/t3.json`.
public struct T3ThreadSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// Thread run status from `t3 thread list`: "running", "completed", "idle", "waiting", etc.
    public var status: String
    public var model: String?
    public var settled: Bool
    public var pinned: Bool
    public var updatedAt: Date?

    public init(
        id: String,
        title: String,
        status: String = "idle",
        model: String? = nil,
        settled: Bool = false,
        pinned: Bool = false,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.model = model
        self.settled = settled
        self.pinned = pinned
        self.updatedAt = updatedAt
    }

    public var isRunning: Bool {
        status == "running" || status == "starting" || status == "queued" || status == "preparing"
    }
}

/// Snapshot of T3 Code threads for this checkout (`.annotate/t3.json`), written by `annotate t3`
/// and read by the iOS overlay so the user can see and choose the destination thread.
public struct T3Context: Codable, Sendable, Equatable {
    public static let fileName = "t3.json"

    public var project: String?
    public var threads: [T3ThreadSummary]
    /// Thread id `annotate t3` routes to when `T3Target.mode == .auto` (e.g. pinned/active/latest).
    public var defaultThreadID: String?
    public var updatedAt: Date

    public init(
        project: String? = nil,
        threads: [T3ThreadSummary] = [],
        defaultThreadID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.project = project
        self.threads = threads
        self.defaultThreadID = defaultThreadID
        self.updatedAt = updatedAt
    }

    public func thread(id: String?) -> T3ThreadSummary? {
        guard let id else { return nil }
        return threads.first { $0.id == id }
    }

    public static func fileURL(in outputDirectory: URL) -> URL {
        outputDirectory.appendingPathComponent(fileName)
    }

    public static func write(_ context: T3Context, in outputDirectory: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let data = try AnnotationSession.encoder.encode(context)
        try data.write(to: fileURL(in: outputDirectory), options: .atomic)
    }

    public static func read(in outputDirectory: URL, fileManager: FileManager = .default) -> T3Context? {
        let url = fileURL(in: outputDirectory)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? AnnotationSession.decoder.decode(T3Context.self, from: data)
    }
}

/// Where a Send should be delivered in T3 Code, chosen on the device and carried in `session.json`.
public struct T3Target: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        /// Route to the runner's active/latest thread (creating one if none exists).
        case auto
        /// Always start a fresh T3 thread for this Send.
        case newThread = "new"
        /// Deliver directly to `threadID`.
        case thread
    }

    public var mode: Mode
    public var threadID: String?
    public var threadTitle: String?

    public init(mode: Mode, threadID: String? = nil, threadTitle: String? = nil) {
        self.mode = mode
        self.threadID = threadID
        self.threadTitle = threadTitle
    }

    public static let auto = T3Target(mode: .auto)
    public static let newThread = T3Target(mode: .newThread)

    public static func thread(id: String, title: String? = nil) -> T3Target {
        T3Target(mode: .thread, threadID: id, threadTitle: title)
    }

    /// Compact label for the overlay pill, e.g. "T3 · Auto", "New T3 Thread", or "T3 · Polish UI".
    public func pillTitle(in context: T3Context?, maxLength: Int = 22) -> String {
        switch mode {
        case .newThread:
            return "New T3 Thread"
        case .thread:
            let title = context?.thread(id: threadID)?.title ?? threadTitle ?? "Thread"
            return Self.compact(title, maxLength: maxLength)
        case .auto:
            if let fallback = context?.thread(id: context?.defaultThreadID) ?? context?.threads.first {
                return Self.compact(fallback.title, maxLength: maxLength)
            }
            return "T3 · Auto"
        }
    }

    private static func compact(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "T3 Thread" }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Pure helpers for combining voice-dictated transcripts into comment fields and validating
/// iOS privacy keys before invoking speech APIs.
public enum VoiceTranscriptFormatter {
    /// Appends a live or finalized `dictated` transcript onto `prefix` (what was in the field
    /// before dictation started), adding a single space when needed and avoiding double spaces.
    public static func merge(prefix: String, dictated: String) -> String {
        let spoken = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return prefix }
        let trimmedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrefix.isEmpty else { return spoken }
        if prefix.last?.isWhitespace == true || prefix.last?.isNewline == true {
            return prefix + spoken
        }
        return prefix + " " + spoken
    }

    /// Returns a helpful message if the host app's Info.plist is missing keys required by iOS
    /// before accessing the microphone or Speech framework, or nil when both are present.
    public static func missingPrivacyDescription(hasMicrophone: Bool, hasSpeech: Bool) -> String? {
        switch (hasMicrophone, hasSpeech) {
        case (true, true):
            return nil
        case (false, false):
            return "Add NSMicrophoneUsageDescription & NSSpeechRecognitionUsageDescription to Info.plist for voice notes"
        case (false, true):
            return "Add NSMicrophoneUsageDescription to Info.plist for voice notes"
        case (true, false):
            return "Add NSSpeechRecognitionUsageDescription to Info.plist for voice notes"
        }
    }
}
