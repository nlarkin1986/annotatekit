// Tests for T3 Code routing models, voice transcript merging, shape pin placement,
// shape geometry cues in prompts, T3 prompt rendering, and agent-aware launcher titles.

import Foundation
import Testing
@testable import AnnotateCore

@Suite struct T3CoreTests {
    @Test("T3Context round-trips to disk atomically and resolves threads")
    func t3ContextRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("annotate-t3core-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let threads = [
            T3ThreadSummary(id: "t1", title: "Improve In-App Feedback Tools", status: "running", model: "gemini-4-neon", settled: false, pinned: true),
            T3ThreadSummary(id: "t2", title: "Polish Settings Screen", status: "completed", model: "claude-opus", settled: false, pinned: false)
        ]
        let ctx = T3Context(project: "ilovemahj-ios", threads: threads, defaultThreadID: "t1", updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try T3Context.write(ctx, in: dir)

        let decoded = T3Context.read(in: dir)
        #expect(decoded == ctx)
        #expect(decoded?.thread(id: "t2")?.title == "Polish Settings Screen")
        #expect(decoded?.thread(id: "missing") == nil)
    }

    @Test("T3Target pill titles stay compact and human-readable")
    func t3TargetPillTitles() {
        let ctx = T3Context(
            project: "ilovemahj-ios",
            threads: [
                T3ThreadSummary(id: "t1", title: "Improve In-App Feedback Tools", status: "running"),
                T3ThreadSummary(id: "t2", title: "Short", status: "idle")
            ],
            defaultThreadID: "t1"
        )
        #expect(T3Target.newThread.pillTitle(in: ctx) == "New T3 Thread")
        #expect(T3Target.thread(id: "t2").pillTitle(in: ctx) == "Short")
        #expect(T3Target.auto.pillTitle(in: nil) == "T3 · Auto")
        let autoTitle = T3Target.auto.pillTitle(in: ctx, maxLength: 16)
        #expect(autoTitle.count <= 16)
        #expect(autoTitle.hasSuffix("…"))
    }

    @Test("VoiceTranscriptFormatter merges existing and spoken text with clean spacing")
    func voiceTranscriptMerging() {
        #expect(VoiceTranscriptFormatter.merge(prefix: "", dictated: "make this bigger") == "make this bigger")
        #expect(VoiceTranscriptFormatter.merge(prefix: "Move down", dictated: "by 12 points") == "Move down by 12 points")
        #expect(VoiceTranscriptFormatter.merge(prefix: "Move down ", dictated: "  by 12 points ") == "Move down by 12 points")
        #expect(VoiceTranscriptFormatter.merge(prefix: "Line 1\n", dictated: "Line 2") == "Line 1\nLine 2")
        #expect(VoiceTranscriptFormatter.merge(prefix: "Keep me", dictated: "   ") == "Keep me")
    }

    @Test("VoiceTranscriptFormatter flags missing privacy Info.plist keys cleanly")
    func voicePrivacyGuard() {
        #expect(VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: true, hasSpeech: true) == nil)
        #expect(VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: false, hasSpeech: false)?.contains("NSMicrophoneUsageDescription") == true)
        #expect(VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: false, hasSpeech: false)?.contains("NSSpeechRecognitionUsageDescription") == true)
        #expect(VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: false, hasSpeech: true)?.contains("NSMicrophoneUsageDescription") == true)
        #expect(VoiceTranscriptFormatter.missingPrivacyDescription(hasMicrophone: true, hasSpeech: false)?.contains("NSSpeechRecognitionUsageDescription") == true)
    }

    @Test("sketchPin places arrows near the tail and rectangles/ellipses at top-trailing corner")
    func shapePinPlacement() {
        let arrow = Stroke(tool: .arrow, points: [AnnotationPoint(x: 0, y: 0), AnnotationPoint(x: 100, y: 0)])
        #expect(OverlayPlacement.sketchPin(for: [arrow]) == CGPoint(x: 15, y: 0))

        let rect = Stroke(tool: .rectangle, points: [AnnotationPoint(x: 20, y: 40), AnnotationPoint(x: 120, y: 90)])
        #expect(OverlayPlacement.sketchPin(for: [rect]) == CGPoint(x: 120, y: 40))

        let reversedEllipse = Stroke(tool: .ellipse, points: [AnnotationPoint(x: 200, y: 150), AnnotationPoint(x: 100, y: 50)])
        #expect(OverlayPlacement.sketchPin(for: [reversedEllipse]) == CGPoint(x: 200, y: 50))
    }

    @Test("PromptRenderer includes precise arrow/box/circle geometry and T3 workflow section")
    func promptRendererShapesAndT3() {
        let arrowStroke = Stroke(tool: .arrow, points: [AnnotationPoint(x: 0, y: 0), AnnotationPoint(x: 40, y: 80)])
        let pin = Annotation(
            index: 1,
            screen: 1,
            kind: .sketch,
            comment: "Slide the rack lower",
            frame: AnnotationRect(x: 100, y: 200, width: 40, height: 80),
            sketch: Sketch(size: AnnotationSize(width: 40, height: 80), strokes: [arrowStroke]),
            crop: "crops/1.png",
            dictated: true
        )
        let session = AnnotationSession(
            id: "20261206-150000-ab12",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            app: AppInfo(bundleID: "com.ilovemahj.app", name: "Let’s Play Mahj"),
            device: DeviceInfo(model: "iPhone 17 Pro", systemName: "iOS", systemVersion: "26.0", isSimulator: true, screen: AnnotationSize(width: 402, height: 874), scale: 3, colorScheme: "dark", contentSize: "L", orientation: "portrait"),
            screens: [Screen(index: 1, capturedAt: Date(timeIntervalSince1970: 1_800_000_000), size: AnnotationSize(width: 402, height: 874), image: "screens/1.png", annotatedImage: "screens/1-annotated.png")],
            annotations: [pin],
            t3Target: .newThread
        )

        let rendered = PromptRenderer.render(session, sessionPath: "/tmp/s")
        #expect(rendered.contains("Arrow from (100, 200) → (140, 280) (Δx=+40, Δy=+80 pt)"))
        #expect(rendered.contains("Dictated via voice-to-text"))

        let t3Rendered = PromptRenderer.renderForT3(session, sessionPath: "/tmp/s")
        #expect(t3Rendered.contains("AnnotateKit → T3 Code"))
        #expect(t3Rendered.contains("`/tmp/s/screens/1-annotated.png`"))
        #expect(t3Rendered.contains("annotate resolve 20261206-150000-ab12 <n>"))
    }

    @Test("LauncherStatus.title(agent:) personalizes delivery copy for T3 Code")
    func launcherStatusAgentTitle() {
        #expect(LauncherStatus.delivery(.delivered).title(agent: "T3 Code") == "Delivered to T3 Code")
        #expect(LauncherStatus.delivery(.received).title(agent: "T3 Code") == "T3 Code looking at it")
        #expect(LauncherStatus.delivery(.working(message: nil)).title(agent: "T3 Code") == "T3 Code is working")
        #expect(LauncherStatus.delivery(.failed(message: nil)).title(agent: "T3 Code") == "T3 Code couldn't finish")
        #expect(LauncherStatus.delivery(.delivered).title(agent: "Claude Code") == "Delivered to Claude")
    }
}
