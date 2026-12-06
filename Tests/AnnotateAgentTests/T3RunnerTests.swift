// Tests for `annotate t3` CLI parsing, T3Runner thread routing, `.annotate/t3.json` publishing,
// JSON parsing of `t3` CLI responses, reply forwarding, and auto-completion status updates.

import AnnotateCore
import Foundation
import Testing
@testable import AnnotateAgent

private actor FakeT3CLIExecutor: T3CLIExecutor {
    var threads: [T3ThreadSummary]
    var startResult: T3RunResult
    var sendResult: T3RunResult
    var startedCalls: [(projectPath: String, message: String, title: String?, options: T3Runner.Options)] = []
    var sentCalls: [(threadID: String, message: String, wait: Bool)] = []

    init(
        threads: [T3ThreadSummary] = [],
        startResult: T3RunResult = T3RunResult(threadID: "new-thread-1", title: "New Feedback", replyText: "Updated button padding."),
        sendResult: T3RunResult = T3RunResult(threadID: "t1", title: "Active Thread", replyText: "Applied all changes.")
    ) {
        self.threads = threads
        self.startResult = startResult
        self.sendResult = sendResult
    }

    func listThreads(projectPath: String) async throws -> [T3ThreadSummary] {
        threads
    }

    func startThread(projectPath: String, message: String, title: String?, options: T3Runner.Options) async throws -> T3RunResult {
        startedCalls.append((projectPath, message, title, options))
        return startResult
    }

    func sendMessage(threadID: String, message: String, wait: Bool) async throws -> T3RunResult {
        sentCalls.append((threadID, message, wait))
        return sendResult
    }
}

@Suite struct T3RunnerTests {
    private func makeTempOutput() -> (root: URL, output: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("annotate-t3runner-\(UUID().uuidString)", isDirectory: true)
        let output = root.appendingPathComponent(".annotate", isDirectory: true)
        return (root, output)
    }

    private func writeSession(id: String, comment: String = "Make tile bigger", t3Target: T3Target? = nil, to output: URL) throws {
        let session = AnnotationSession(
            id: id,
            createdAt: Date(),
            app: AppInfo(bundleID: "com.ilovemahj.app", name: "Let’s Play Mahj"),
            device: DeviceInfo(model: "iPhone", systemName: "iOS", systemVersion: "26.0", isSimulator: true, screen: AnnotationSize(width: 400, height: 800), scale: 3, colorScheme: "dark", contentSize: "L", orientation: "portrait"),
            screens: [Screen(index: 1, capturedAt: Date(), size: AnnotationSize(width: 400, height: 800), annotatedImage: "screens/1-annotated.png")],
            annotations: [Annotation(index: 1, screen: 1, kind: .point, comment: comment, frame: AnnotationRect(x: 10, y: 20, width: 44, height: 44))],
            t3Target: t3Target
        )
        let prompt = PromptRenderer.render(session, sessionPath: SessionInbox.sessionDirectory(id, in: output).path)
        try SessionWriter.write(SessionBundle(session: session, images: [:]), prompt: prompt, to: output)
    }

    @Test("Command.parse parses annotate t3 flags cleanly")
    func parseT3Command() throws {
        let def = try Command.parse(["t3"])
        #expect(def.command == .t3(Command.T3Options()))

        let full = try Command.parse([
            "t3",
            "--thread", "new",
            "--title", "UI Polish",
            "--provider", "antigravity",
            "--model", "gemini-4-neon",
            "--option", "effort=high",
            "--worktree", "main",
            "--branch", "feat/ui-polish",
            "--no-wait",
            "--t3-bin", "/usr/local/bin/t3"
        ])
        #expect(full.command == .t3(Command.T3Options(
            threadTarget: .newThread,
            title: "UI Polish",
            provider: "antigravity",
            model: "gemini-4-neon",
            modelOptions: ["effort=high"],
            worktree: "main",
            branch: "feat/ui-polish",
            waitForCompletion: false,
            t3Executable: "/usr/local/bin/t3"
        )))

        let explicit = try Command.parse(["t3", "--thread", "abc-123"])
        #expect(explicit.command == .t3(Command.T3Options(threadTarget: .thread(id: "abc-123"))))
    }

    @Test("AgentIdentity detects T3 Code from environment and ancestor names")
    func detectsT3CodeIdentity() {
        #expect(AgentIdentity.name(environment: ["T3CODE_THREAD_ID": "abc"], ancestors: []) == "T3 Code")
        #expect(AgentIdentity.name(environment: ["T3CODE_CLI_PATH": "/Users/x/.t3/bin/t3"], ancestors: []) == "T3 Code")
        #expect(AgentIdentity.name(environment: [:], ancestors: ["zsh", "T3 Code (Beta)"]) == "T3 Code")
    }

    @Test("ProcessT3CLIExecutor parses t3 thread list JSON and filters subagents/archived")
    func parsesT3ThreadListJSON() {
        let json = """
        [
          {"threadId":"sub-1","title":"Child","status":"running","parentThreadId":"t1","settled":false,"pinned":false,"updatedAt":"2026-12-06T14:55:00.000Z"},
          {"threadId":"arch-1","title":"Old","status":"completed","archived":true,"settled":true,"pinned":false,"updatedAt":"2026-12-06T14:54:00.000Z"},
          {"threadId":"t2","title":"Settled Thread","status":"completed","settled":true,"pinned":false,"updatedAt":"2026-12-06T14:56:00.000Z"},
          {"threadId":"t1","title":"Active Thread","status":"running","model":"gemini-4-neon","settled":false,"pinned":false,"updatedAt":"2026-12-06T14:51:00.000Z"}
        ]
        """
        let list = ProcessT3CLIExecutor.parseThreadList(Data(json.utf8))
        #expect(list.count == 2)
        #expect(list[0].id == "t1")
        #expect(list[0].isRunning)
        #expect(list[1].id == "t2")
        #expect(list[1].settled)
    }

    @Test("T3Runner routes to active thread, publishes t3.json, and auto-marks done")
    func routesToActiveThreadAndMarksDone() async throws {
        let (root, output) = makeTempOutput()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSession(id: "20261206-150100-aaaa", to: output)

        let fake = FakeT3CLIExecutor(threads: [
            T3ThreadSummary(id: "t1", title: "Improve Feedback", status: "running")
        ])
        let runner = T3Runner(workingDirectory: root, executor: fake)
        let feed = SessionFeed(outputDirectory: output)

        await runner.refreshContextIfDue(outputDirectory: output, force: true)
        let context = T3Context.read(in: output)
        #expect(context?.defaultThreadID == "t1")
        #expect(context?.threads.first?.title == "Improve Feedback")

        await runner.deliverSession("20261206-150100-aaaa", feed: feed) { _ in }

        let sent = await fake.sentCalls
        #expect(sent.count == 1)
        #expect(sent[0].threadID == "t1")
        #expect(sent[0].wait == true)
        #expect(sent[0].message.contains("AnnotateKit → T3 Code"))

        let status = SessionInbox.readStatus(id: "20261206-150100-aaaa", in: output)
        #expect(status?.state == .done)
        #expect(status?.message == "Applied all changes.")
    }

    @Test("Device-chosen New T3 Thread overrides default auto routing and forwards replies to created thread")
    func deviceNewThreadAndReplyRouting() async throws {
        let (root, output) = makeTempOutput()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSession(id: "20261206-150200-bbbb", comment: "Center the discard rack", t3Target: .newThread, to: output)

        let fake = FakeT3CLIExecutor(
            threads: [T3ThreadSummary(id: "t1", title: "Other Thread", status: "idle")],
            startResult: T3RunResult(threadID: "t-fresh", title: "Feedback: Center the discard rack", replyText: "Centered rack.")
        )
        let runner = T3Runner(workingDirectory: root, executor: fake)
        let feed = SessionFeed(outputDirectory: output)

        await runner.deliverSession("20261206-150200-bbbb", feed: feed) { _ in }
        let started = await fake.startedCalls
        #expect(started.count == 1)
        #expect(started[0].title == "Feedback: Center the discard rack")

        // Now deliver a reply to pin 1 — it must go to "t-fresh", not "t1"
        await runner.deliverReply(PinReply(index: 1, text: "Use 16pt padding"), sessionID: "20261206-150200-bbbb", feed: feed) { _ in }
        let sent = await fake.sentCalls
        #expect(sent.count == 1)
        #expect(sent[0].threadID == "t-fresh")
        #expect(sent[0].message.contains("Use 16pt padding"))
    }
}
