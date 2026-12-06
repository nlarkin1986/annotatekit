// `annotate t3`: first-class T3 Code bridge.
// Watches `.annotate/` (Simulator and mirrored physical devices) and delivers every Send directly
// into T3 Code via the `t3` CLI (`t3 thread send` / `t3 thread start`), while publishing live
// project thread metadata to `.annotate/t3.json` so the iOS overlay lets the user choose an active
// T3 thread or spin up a fresh one right from the app.
// Dispatches run asynchronously off the poll loop so replies (`replies.json`) and subsequent Sends
// are never blocked while a T3 agent turn is running. When a T3 turn finishes without the agent
// calling `annotate status done`, this bridge writes the final status automatically so the device
// pill always completes cleanly.

#if os(macOS) || os(Linux)
import AnnotateCore
import Foundation

public struct T3RunResult: Sendable, Equatable {
    public var threadID: String?
    public var title: String?
    public var replyText: String?
    public var exitCode: Int32
    public var isError: Bool
    public var stderr: String

    public init(
        threadID: String? = nil,
        title: String? = nil,
        replyText: String? = nil,
        exitCode: Int32 = 0,
        isError: Bool = false,
        stderr: String = ""
    ) {
        self.threadID = threadID
        self.title = title
        self.replyText = replyText
        self.exitCode = exitCode
        self.isError = isError
        self.stderr = stderr
    }
}

/// Abstracts `t3` CLI calls so `T3Runner` is fully unit-testable without spawning processes.
public protocol T3CLIExecutor: Sendable {
    func listThreads(projectPath: String) async throws -> [T3ThreadSummary]
    func startThread(projectPath: String, message: String, title: String?, options: T3Runner.Options) async throws -> T3RunResult
    func sendMessage(threadID: String, message: String, wait: Bool) async throws -> T3RunResult
}

public actor T3Runner {
    public struct Options: Equatable, Sendable {
        public var threadTarget: T3Target
        public var title: String?
        public var provider: String?
        public var model: String?
        public var modelOptions: [String]
        public var worktree: String?
        public var branch: String?
        public var waitForCompletion: Bool
        public var t3Executable: String?

        public init(
            threadTarget: T3Target = .auto,
            title: String? = nil,
            provider: String? = nil,
            model: String? = nil,
            modelOptions: [String] = [],
            worktree: String? = nil,
            branch: String? = nil,
            waitForCompletion: Bool = true,
            t3Executable: String? = nil
        ) {
            self.threadTarget = threadTarget
            self.title = title
            self.provider = provider
            self.model = model
            self.modelOptions = modelOptions
            self.worktree = worktree
            self.branch = branch
            self.waitForCompletion = waitForCompletion
            self.t3Executable = t3Executable
        }
    }

    public static let sessionMapFileName = "t3-sessions.json"
    static let contextRefreshInterval: TimeInterval = 5
    static let maxPublishedThreads = 12

    public let workingDirectory: URL
    public let options: Options
    let executor: any T3CLIExecutor
    let annotateCommand: String

    private var cachedThreads: [T3ThreadSummary] = []
    private var lastContextRefresh: Date = .distantPast
    private var lastPublishedContext: T3Context?
    private var lastThreadID: String?
    private var sessionToThread: [String: String] = [:]
    private var inFlightTasks: [UUID: Task<Void, Never>] = [:]

    public init(
        workingDirectory: URL,
        options: Options = Options(),
        executor: (any T3CLIExecutor)? = nil,
        annotateCommand: String = "annotate"
    ) {
        self.workingDirectory = workingDirectory
        self.options = options
        self.executor = executor ?? ProcessT3CLIExecutor(executablePath: options.t3Executable)
        self.annotateCommand = annotateCommand
        if options.threadTarget.mode == .thread, let explicit = options.threadTarget.threadID {
            self.lastThreadID = explicit
        }
    }

    // MARK: Main loop

    /// Watches `feed` forever, refreshing `.annotate/t3.json` and dispatching every Send and reply
    /// into T3 Code without stalling the poll loop.
    public func serve(feed: SessionFeed, log: @escaping @Sendable (String) -> Void) async {
        loadSessionMap(in: feed.outputDirectory)
        await refreshContextIfDue(outputDirectory: feed.outputDirectory, force: true, log: log)

        while !Task.isCancelled {
            await refreshContextIfDue(outputDirectory: feed.outputDirectory, force: false, log: log)

            for sessionID in feed.claimPending(as: .delivered) {
                spawnTask {
                    await self.deliverSession(sessionID, feed: feed, log: log)
                }
            }

            for pending in feed.pendingReplies() {
                feed.consume(pending.reply, sessionID: pending.sessionID)
                spawnTask {
                    await self.deliverReply(pending.reply, sessionID: pending.sessionID, feed: feed, log: log)
                }
            }

            try? await Task.sleep(for: .milliseconds(500))
        }

        for task in inFlightTasks.values {
            task.cancel()
        }
        for task in inFlightTasks.values {
            await task.value
        }
        inFlightTasks.removeAll()
    }

    private func spawnTask(_ body: @escaping @Sendable () async -> Void) {
        let id = UUID()
        let task = Task {
            await body()
            self.clearTask(id)
        }
        inFlightTasks[id] = task
    }

    private func clearTask(_ id: UUID) {
        inFlightTasks[id] = nil
    }

    // MARK: Context publishing (.annotate/t3.json)

    public func refreshContextIfDue(
        outputDirectory: URL,
        force: Bool = false,
        now: Date = Date(),
        log: @Sendable (String) -> Void = { _ in }
    ) async {
        guard force || now.timeIntervalSince(lastContextRefresh) >= Self.contextRefreshInterval else { return }
        lastContextRefresh = now
        do {
            let threads = try await executor.listThreads(projectPath: workingDirectory.path)
            cachedThreads = threads
            let defaultID = resolveDefaultThreadID(in: threads)
            let context = T3Context(
                project: workingDirectory.lastPathComponent,
                threads: Array(threads.prefix(Self.maxPublishedThreads)),
                defaultThreadID: defaultID,
                updatedAt: now
            )
            // Avoid rewriting disk when only updatedAt changed
            if !Self.isSameContext(lastPublishedContext, context) {
                try? T3Context.write(context, in: outputDirectory)
                lastPublishedContext = context
            }
        } catch {
            if force {
                log("annotate t3: couldn't list T3 threads yet (\(error.localizedDescription)); will retry")
            }
        }
    }

    private func resolveDefaultThreadID(in threads: [T3ThreadSummary]) -> String? {
        if options.threadTarget.mode == .thread, let explicit = options.threadTarget.threadID {
            return explicit
        }
        if options.threadTarget.mode == .newThread {
            return nil
        }
        if let lastThreadID, threads.contains(where: { $0.id == lastThreadID && !$0.settled }) {
            return lastThreadID
        }
        return threads.first(where: { !$0.settled })?.id ?? threads.first?.id
    }

    private static func isSameContext(_ lhs: T3Context?, _ rhs: T3Context) -> Bool {
        guard let lhs else { return false }
        return lhs.project == rhs.project
            && lhs.defaultThreadID == rhs.defaultThreadID
            && lhs.threads == rhs.threads
    }

    // MARK: Session delivery

    /// Delivers one claimed annotation session to T3 Code and updates `status.json` along the way.
    public func deliverSession(_ sessionID: String, feed: SessionFeed, log: @Sendable (String) -> Void) async {
        let output = feed.outputDirectory
        let sessionDir = feed.sessionDirectory(sessionID)
        let session = try? SessionInbox.loadSession(id: sessionID, in: output)
        let message: String
        if let session {
            message = PromptRenderer.renderForT3(session, sessionPath: sessionDir.path, annotateCommand: annotateCommand)
        } else if let prompt = try? SessionInbox.loadPrompt(id: sessionID, in: output) {
            message = prompt
        } else {
            return
        }

        // Refresh thread list before resolving `.auto` so we target the latest live thread
        await refreshContextIfDue(outputDirectory: output, force: cachedThreads.isEmpty, log: log)

        let destination = Self.resolveDestination(
            sessionTarget: session?.t3Target,
            cliTarget: options.threadTarget,
            lastThreadID: lastThreadID,
            threads: cachedThreads
        )

        let derivedTitle = options.title ?? Self.deriveThreadTitle(from: session)
        let label = destination.statusLabel(fallbackTitle: derivedTitle)
        try? SessionInbox.writeStatus(
            SessionStatus(state: .working, message: "T3 · \(label)"),
            id: sessionID,
            in: output
        )

        do {
            let result: T3RunResult
            switch destination {
            case .newThread:
                log("→ \(sessionID): starting T3 thread \"\(derivedTitle)\"")
                result = try await executor.startThread(
                    projectPath: workingDirectory.path,
                    message: message,
                    title: derivedTitle,
                    options: options
                )
            case .existingThread(let threadID, let title):
                log("→ \(sessionID): sending to T3 thread \(threadID) (\(title ?? "active"))")
                result = try await executor.sendMessage(
                    threadID: threadID,
                    message: message,
                    wait: options.waitForCompletion
                )
            }

            if let resolvedID = result.threadID ?? destination.threadID {
                recordThread(resolvedID, for: sessionID, in: output)
            }

            if result.isError {
                let reason = HeadlessRunner.summary(from: result.stderr.isEmpty ? result.replyText : result.stderr)
                    ?? "t3 exited with \(result.exitCode)"
                try? SessionInbox.writeStatus(SessionStatus(state: .failed, message: reason), id: sessionID, in: output)
                log("✗ \(sessionID): \(reason)")
                return
            }

            if options.waitForCompletion {
                // Respect the agent's own final status if it called `annotate status ... done|failed`
                let existing = SessionInbox.readStatus(id: sessionID, in: output)
                if existing?.isFinal != true {
                    let summary = HeadlessRunner.summary(from: result.replyText) ?? "Applied in T3 Code"
                    try? SessionInbox.writeStatus(SessionStatus(state: .done, message: summary), id: sessionID, in: output)
                    log("✓ \(sessionID): \(summary)")
                } else {
                    log("✓ \(sessionID): finished (\(existing?.message ?? "done"))")
                }
            } else {
                let threadLabel = result.title ?? destination.title ?? "T3 Code"
                try? SessionInbox.writeStatus(
                    SessionStatus(state: .working, message: "Queued in T3 · \(threadLabel)"),
                    id: sessionID,
                    in: output
                )
                log("✓ \(sessionID): queued in T3 (\(result.threadID ?? destination.threadID ?? "new"))")
            }

            // Refresh `.annotate/t3.json` so newly created threads show up immediately on the device
            await refreshContextIfDue(outputDirectory: output, force: true, log: log)
        } catch {
            let reason = "Couldn't reach T3: \(error.localizedDescription)"
            try? SessionInbox.writeStatus(SessionStatus(state: .failed, message: reason), id: sessionID, in: output)
            log("✗ \(sessionID): \(reason)")
        }
    }

    // MARK: Reply delivery

    /// Forwards an iOS user's answer to a pin question back into the T3 thread handling that session.
    public func deliverReply(_ reply: PinReply, sessionID: String, feed: SessionFeed, log: @Sendable (String) -> Void) async {
        let output = feed.outputDirectory
        if sessionToThread[sessionID] == nil {
            loadSessionMap(in: output)
        }
        await refreshContextIfDue(outputDirectory: output, force: cachedThreads.isEmpty, log: log)

        guard let threadID = sessionToThread[sessionID]
            ?? (options.threadTarget.mode == .thread ? options.threadTarget.threadID : nil)
            ?? lastThreadID
            ?? cachedThreads.first(where: { !$0.settled })?.id
            ?? cachedThreads.first?.id else {
            log("annotate t3: couldn't route reply on pin \(reply.index) of \(sessionID) — no T3 thread found")
            return
        }

        let message = """
            The user answered your question on pin \(reply.index) of annotation session `\(sessionID)`:

            > \(reply.text)

            Please continue with that pin and report progress using `\(annotateCommand) resolve \(sessionID) \(reply.index) "<summary>"` (or `dismiss`), then `\(annotateCommand) status \(sessionID) done "<one-line summary>"`.
            """
        log("→ \(sessionID) reply on pin \(reply.index) → T3 thread \(threadID)")
        do {
            let result = try await executor.sendMessage(threadID: threadID, message: message, wait: false)
            if result.isError {
                log("✗ \(sessionID) reply failed: \(result.stderr)")
            }
        } catch {
            log("✗ \(sessionID) reply failed: \(error.localizedDescription)")
        }
    }

    // MARK: Routing helpers

    public enum ResolvedDestination: Equatable, Sendable {
        case newThread
        case existingThread(id: String, title: String?)

        var threadID: String? {
            if case .existingThread(let id, _) = self { return id }
            return nil
        }

        var title: String? {
            if case .existingThread(_, let title) = self { return title }
            return nil
        }

        func statusLabel(fallbackTitle: String) -> String {
            switch self {
            case .newThread: fallbackTitle
            case .existingThread(_, let title): title ?? "Active thread"
            }
        }
    }

    /// Resolves which T3 thread gets a Send.
    /// Explicit device picks (`.newThread` or `.thread(id:)`) override CLI defaults; device `.auto`
    /// defers to CLI `--thread` flags, else reuses the latest active unsettled thread, else creates one.
    public static func resolveDestination(
        sessionTarget: T3Target?,
        cliTarget: T3Target,
        lastThreadID: String?,
        threads: [T3ThreadSummary]
    ) -> ResolvedDestination {
        let effective: T3Target
        if let sessionTarget, sessionTarget.mode != .auto {
            effective = sessionTarget
        } else {
            effective = cliTarget
        }

        switch effective.mode {
        case .newThread:
            return .newThread
        case .thread:
            if let id = effective.threadID, !id.isEmpty {
                let title = threads.first(where: { $0.id == id })?.title ?? effective.threadTitle
                return .existingThread(id: id, title: title)
            }
            return .newThread
        case .auto:
            if let lastThreadID, let match = threads.first(where: { $0.id == lastThreadID && !$0.settled }) {
                return .existingThread(id: match.id, title: match.title)
            }
            if let active = threads.first(where: { !$0.settled }) {
                return .existingThread(id: active.id, title: active.title)
            }
            if let lastThreadID {
                return .existingThread(id: lastThreadID, title: threads.first(where: { $0.id == lastThreadID })?.title)
            }
            return .newThread
        }
    }

    /// Generates a crisp T3 thread title from the session's first pin comment or app name.
    public static func deriveThreadTitle(from session: AnnotationSession?) -> String {
        guard let session else { return "In-App Visual Feedback" }
        if let first = session.annotations.first {
            let trimmed = first.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let singleLine = trimmed.split(whereSeparator: \.isNewline).joined(separator: " ")
                let maxLen = 54
                if singleLine.count <= maxLen {
                    return "Feedback: \(singleLine)"
                }
                let clipped = String(singleLine.prefix(maxLen - 1)).trimmingCharacters(in: .whitespaces)
                return "Feedback: \(clipped)…"
            }
        }
        let app = session.app.name ?? "iOS App"
        let count = session.annotations.count
        return "\(app) Feedback (\(count) \(count == 1 ? "note" : "notes"))"
    }

    // MARK: Session-to-thread persistence

    private func recordThread(_ threadID: String, for sessionID: String, in outputDirectory: URL) {
        lastThreadID = threadID
        sessionToThread[sessionID] = threadID
        // Keep the map compact (most recent 60 sessions)
        if sessionToThread.count > 60 {
            let keep = Set(sessionToThread.keys.sorted().suffix(60))
            sessionToThread = sessionToThread.filter { keep.contains($0.key) }
        }
        let url = outputDirectory.appendingPathComponent(Self.sessionMapFileName)
        if let data = try? AnnotationSession.encoder.encode(sessionToThread) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadSessionMap(in outputDirectory: URL) {
        let url = outputDirectory.appendingPathComponent(Self.sessionMapFileName)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? AnnotationSession.decoder.decode([String: String].self, from: data) else { return }
        sessionToThread = decoded
    }
}

// MARK: - Process-backed `t3` CLI executor

public struct ProcessT3CLIExecutor: T3CLIExecutor {
    public var executablePath: String?

    public init(executablePath: String? = nil) {
        self.executablePath = executablePath
    }

    /// Resolves the `t3` binary path cleanly across PATH, `T3CODE_CLI_PATH`, `~/.local/bin/t3`, and `~/.t3/bin/t3`.
    public static func resolveExecutable(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default
    ) -> (executable: String, prefixArguments: [String]) {
        let candidates = [
            explicit,
            environment["T3CODE_CLI_PATH"],
            (homeDirectory as NSString).appendingPathComponent(".local/bin/t3"),
            (homeDirectory as NSString).appendingPathComponent(".t3/bin/t3")
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
            return (candidate, [])
        }
        return ("/usr/bin/env", ["t3"])
    }

    public func listThreads(projectPath: String) async throws -> [T3ThreadSummary] {
        let raw = try await run(arguments: ["thread", "list", "--project", projectPath, "--json"], stdin: nil)
        guard raw.exitCode == 0 else {
            throw T3CLIError.failed(raw.stderr.isEmpty ? "t3 thread list exited with \(raw.exitCode)" : raw.stderr)
        }
        return Self.parseThreadList(raw.stdout)
    }

    public func startThread(
        projectPath: String,
        message: String,
        title: String?,
        options: T3Runner.Options
    ) async throws -> T3RunResult {
        var args = ["thread", "start", "--json", "--generate-title"]
        if let title, !title.isEmpty { args += ["--title", title] }
        if let provider = options.provider, !provider.isEmpty { args += ["--provider", provider] }
        if let model = options.model, !model.isEmpty { args += ["--model", model] }
        for opt in options.modelOptions where !opt.isEmpty {
            args += ["--option", opt]
        }
        if let worktree = options.worktree, !worktree.isEmpty { args += ["--worktree", worktree] }
        if let branch = options.branch, !branch.isEmpty { args += ["--branch", branch] }
        if options.waitForCompletion { args.append("--wait") }
        args += [projectPath, "-"]

        let raw = try await run(arguments: args, stdin: Data(message.utf8))
        return Self.parseRunResult(stdout: raw.stdout, stderr: raw.stderr, exitCode: raw.exitCode)
    }

    public func sendMessage(threadID: String, message: String, wait: Bool) async throws -> T3RunResult {
        var args = ["thread", "send", "--json"]
        if wait { args.append("--wait") }
        args += [threadID, "-"]

        let raw = try await run(arguments: args, stdin: Data(message.utf8))
        var result = Self.parseRunResult(stdout: raw.stdout, stderr: raw.stderr, exitCode: raw.exitCode)
        if result.threadID == nil { result.threadID = threadID }
        return result
    }

    // MARK: JSON parsing (pure, unit-tested)

    /// Parses `t3 thread list --json` output into clean `T3ThreadSummary` rows (skipping subagents and archived threads).
    public static func parseThreadList(_ data: Data) -> [T3ThreadSummary] {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let items: [[String: Any]]
        if let array = parsed as? [[String: Any]] {
            items = array
        } else if let dict = parsed as? [String: Any], let array = dict["threads"] as? [[String: Any]] {
            items = array
        } else {
            return []
        }

        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        var summaries: [T3ThreadSummary] = []
        for item in items {
            if item["parentThreadId"] is String { continue }
            if (item["archived"] as? Bool) == true { continue }
            guard let id = (item["threadId"] as? String) ?? (item["id"] as? String), !id.isEmpty else { continue }
            let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? "Untitled Thread" : rawTitle
            let status = (item["status"] as? String) ?? "idle"
            let model = item["model"] as? String
            let settled = (item["settled"] as? Bool) ?? false
            let pinned = (item["pinned"] as? Bool) ?? false
            let updatedAt: Date? = (item["updatedAt"] as? String).flatMap {
                isoWithFrac.date(from: $0) ?? isoPlain.date(from: $0)
            }
            summaries.append(T3ThreadSummary(
                id: id,
                title: title,
                status: status,
                model: model,
                settled: settled,
                pinned: pinned,
                updatedAt: updatedAt
            ))
        }
        return summaries.sorted { lhs, rhs in
            if lhs.settled != rhs.settled { return !lhs.settled }
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
        }
    }

    /// Parses `t3 thread start|send [--wait] --json` output across known shapes.
    public static func parseRunResult(stdout: Data, stderr: String, exitCode: Int32) -> T3RunResult {
        guard let object = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else {
            let raw = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return T3RunResult(
                threadID: nil,
                title: nil,
                replyText: raw.isEmpty ? nil : raw,
                exitCode: exitCode,
                isError: exitCode != 0,
                stderr: stderr
            )
        }
        let threadObj = object["thread"] as? [String: Any]
        let threadID = (object["threadId"] as? String)
            ?? (object["id"] as? String)
            ?? (threadObj?["threadId"] as? String)
            ?? (threadObj?["id"] as? String)
        let title = (object["title"] as? String) ?? (threadObj?["title"] as? String)

        var replyText = (object["reply"] as? String)
            ?? (object["text"] as? String)
            ?? (object["result"] as? String)
            ?? (object["lastAssistantMessage"] as? String)
            ?? (object["message"] as? String)
        if replyText == nil, let messages = object["messages"] as? [[String: Any]] {
            replyText = messages.last(where: { ($0["role"] as? String) == "assistant" })?["text"] as? String
        }
        let errorText: String? = {
            if let str = object["error"] as? String, !str.isEmpty { return str }
            if let dict = object["error"] as? [String: Any], let msg = dict["message"] as? String, !msg.isEmpty { return msg }
            return nil
        }()
        let isError = exitCode != 0 || errorText != nil
        let combinedStderr = [stderr.trimmingCharacters(in: .whitespacesAndNewlines), errorText ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        return T3RunResult(
            threadID: threadID,
            title: title,
            replyText: replyText,
            exitCode: exitCode,
            isError: isError,
            stderr: combinedStderr
        )
    }

    // MARK: Process execution

    private struct RawOutput: Sendable {
        var stdout: Data
        var stderr: String
        var exitCode: Int32
    }

    private func run(arguments: [String], stdin: Data?) async throws -> RawOutput {
        let resolved = Self.resolveExecutable(explicit: executablePath)
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: resolved.executable)
            process.arguments = resolved.prefixArguments + arguments

            let stdoutPipe = Pipe()
            let stderrURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("annotate-t3-\(UUID().uuidString).log")
            _ = FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            defer {
                try? stderrHandle.close()
                try? FileManager.default.removeItem(at: stderrURL)
            }

            process.standardOutput = stdoutPipe
            process.standardError = stderrHandle

            let stdinPipe: Pipe?
            if stdin != nil {
                let pipe = Pipe()
                process.standardInput = pipe
                stdinPipe = pipe
            } else {
                process.standardInput = FileHandle.nullDevice
                stdinPipe = nil
            }

            try process.run()
            if let stdin, let stdinPipe {
                stdinPipe.fileHandleForWriting.write(stdin)
                try? stdinPipe.fileHandleForWriting.close()
            }

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stderrString = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
            return RawOutput(stdout: stdoutData, stderr: stderrString, exitCode: process.terminationStatus)
        }.value
    }
}

public enum T3CLIError: Error, LocalizedError {
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .failed(let message): message
        }
    }
}
#endif
