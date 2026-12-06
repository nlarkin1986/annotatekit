// Top floating studio toolbar, X-Ray element outlines overlay, T3 Code thread route picker,
// and live voice-to-text controls (mic button + animated waveform banner).
// Built with the same Liquid Glass + pure-SwiftUI popover conventions as ComposerCard so touches
// stay inside the overlay window and never bleed through to the frozen screen.

#if DEBUG && canImport(UIKit)
#if canImport(AnnotateCore)
import AnnotateCore
#endif
import SwiftUI

// MARK: - Top Studio Tool Dock

struct TopToolDock: View {
    let controller: AnnotateController

    @State private var isPickingT3Target = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let dockHeight: CGFloat = 44
    private static let toolSize: CGFloat = 34
    private static let t3PillHeight: CGFloat = 32
    private static let pickerWidth: CGFloat = 276
    private static let pickerAnimation: Animation = .snappy(duration: 0.22)

    var body: some View {
        let topInset = max(controller.safeInsets.top + 8, 16)
        let horizontalInset = max(controller.safeInsets.left, controller.safeInsets.right, 12)

        VStack(spacing: 8) {
            toolStrip

            if let t3 = controller.t3Context {
                t3RouteButton(context: t3)
            }

            if isPickingT3Target, let t3 = controller.t3Context {
                t3Dropdown(context: t3)
                    .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
            }
        }
        .padding(.top, topInset)
        .padding(.horizontal, horizontalInset)
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(Self.pickerAnimation, value: isPickingT3Target)
        .onChange(of: controller.draft?.annotation.id) {
            if isPickingT3Target { isPickingT3Target = false }
        }
    }

    private var toolStrip: some View {
        HStack(spacing: 4) {
            toolButton(.pen, symbol: "scribble.variable", label: "Freehand pen")
            toolButton(.arrow, symbol: "arrow.up.right", label: "Arrow callout")
            toolButton(.rectangle, symbol: "rectangle", label: "Box callout")
            toolButton(.ellipse, symbol: "circle", label: "Circle callout")

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 20)
                .padding(.horizontal, 4)

            toggleButton(
                symbol: "viewfinder",
                label: "Show element outlines",
                isOn: controller.showsElementOutlines,
                activeColor: AnnotateStyle.action
            ) {
                controller.toggleElementOutlines()
            }

            toggleButton(
                symbol: controller.autoVoiceEnabled ? "waveform.circle.fill" : "waveform",
                label: "Auto-voice dictation",
                isOn: controller.autoVoiceEnabled,
                activeColor: Color(uiColor: .systemRed)
            ) {
                controller.toggleAutoVoice()
            }
        }
        .padding(.horizontal, 6)
        .frame(height: Self.dockHeight)
        .annotateGlass(in: Capsule(), interactive: true)
        .contentShape(Capsule())
    }

    private func toolButton(_ tool: Stroke.Tool, symbol: String, label: String) -> some View {
        let selected = controller.activeTool == tool
        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                controller.setTool(tool)
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : .primary)
                .frame(width: Self.toolSize, height: Self.toolSize)
                .background(
                    Circle().fill(selected ? AnnotateStyle.action : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(ChromeButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func toggleButton(
        symbol: String,
        label: String,
        isOn: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                action()
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: isOn ? .semibold : .medium))
                .foregroundStyle(isOn ? .white : .primary)
                .frame(width: Self.toolSize, height: Self.toolSize)
                .background(
                    Circle().fill(isOn ? activeColor : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(ChromeButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: T3 Route Selector

    private var t3DotColor: Color {
        switch controller.agentLink {
        case .active:
            controller.t3Target.mode == .newThread ? AnnotateStyle.action : ReviewHintLine.connectedColor
        case .resyncing:
            ConnectionDot.resyncingColor
        case .offline:
            ReviewHintLine.offlineColor
        }
    }

    private func t3RouteButton(context: T3Context) -> some View {
        Button {
            withAnimation(Self.pickerAnimation) {
                isPickingT3Target.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(t3DotColor)
                    .frame(width: 7, height: 7)
                Text("T3")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                Text(controller.t3Target.pillTitle(in: context))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isPickingT3Target ? 180 : 0))
            }
            .padding(.horizontal, 12)
            .frame(height: Self.t3PillHeight)
            .annotateGlass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(ChromeButtonStyle())
        .accessibilityLabel("T3 thread destination, \(controller.t3Target.pillTitle(in: context))")
        .accessibilityHint("Choose which T3 Code thread receives this feedback")
    }

    private func t3Dropdown(context: T3Context) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let activeDefault = context.thread(id: context.defaultThreadID) ?? context.threads.first
        return VStack(alignment: .leading, spacing: 0) {
            t3OptionRow(
                icon: "sparkles",
                title: "Auto (Active Thread)",
                subtitle: activeDefault?.title ?? "Latest or new T3 thread",
                isSelected: controller.t3Target.mode == .auto,
                dotColor: ReviewHintLine.connectedColor
            ) {
                controller.setT3Target(.auto)
                isPickingT3Target = false
            }

            t3OptionRow(
                icon: "plus.bubble",
                title: "New T3 Thread",
                subtitle: "Start a fresh thread for this Send",
                isSelected: controller.t3Target.mode == .newThread,
                dotColor: AnnotateStyle.action
            ) {
                controller.setT3Target(.newThread)
                isPickingT3Target = false
            }

            if !context.threads.isEmpty {
                Divider().padding(.horizontal, 14).padding(.vertical, 4)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        ForEach(context.threads) { thread in
                            let isPicked = controller.t3Target.mode == .thread && controller.t3Target.threadID == thread.id
                            t3OptionRow(
                                icon: thread.isRunning ? "bolt.circle.fill" : "bubble.left",
                                title: thread.title,
                                subtitle: Self.threadSubtitle(thread),
                                isSelected: isPicked,
                                dotColor: thread.isRunning ? ReviewHintLine.connectedColor : (thread.settled ? .secondary : AnnotateStyle.action)
                            ) {
                                controller.setT3Target(.thread(id: thread.id, title: thread.title))
                                isPickingT3Target = false
                            }
                        }
                    }
                }
                .frame(maxHeight: 210)
            }
        }
        .padding(.vertical, 6)
        .frame(width: Self.pickerWidth)
        .annotateGlass(in: shape)
        .contentShape(shape)
    }

    private func t3OptionRow(
        icon: String,
        title: String,
        subtitle: String,
        isSelected: Bool,
        dotColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(dotColor)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AnnotateStyle.action)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChromeButtonStyle())
    }

    private static func threadSubtitle(_ thread: T3ThreadSummary) -> String {
        var parts: [String] = []
        if thread.isRunning {
            parts.append("Running")
        } else if thread.settled {
            parts.append("Settled")
        } else {
            parts.append(thread.status.capitalized)
        }
        if let model = thread.model, !model.isEmpty {
            parts.append(model)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - X-Ray Element Outlines Overlay

/// Single-pass Canvas rendering crisp dashed bounding boxes over all detected elements on the
/// frozen screen so the user can see every tappable view at a glance.
struct ElementXRayLayer: View {
    let elements: [ScreenElement]
    let size: CGSize

    var body: some View {
        Canvas { context, _ in
            for element in elements {
                let rect = element.frame.cgRect
                guard rect.width >= 8, rect.height >= 8 else { continue }
                let path = Path(roundedRect: rect, cornerRadius: 5, style: .continuous)
                context.fill(path, with: .color(AnnotateStyle.action.opacity(0.08)))
                context.stroke(
                    path,
                    with: .color(Color.white.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }
}

// MARK: - Voice-to-Text Controls (Mic Button + Live Waveform)

/// 44pt circle mic button supporting BOTH tap-to-toggle AND hold-to-talk (walkie-talkie style).
struct VoiceMicButton: View {
    let voice: VoiceTranscriber
    let onStart: () -> Void
    let onStop: () -> Void

    @State private var isHolding = false
    @State private var startedByHold = false
    @State private var holdStartTask: Task<Void, Never>?

    var body: some View {
        let listening = voice.isListening
        let pulseScale: CGFloat = listening ? (1.0 + voice.audioLevel * 0.28) : 1.0

        ZStack {
            if listening {
                Circle()
                    .fill(Color(uiColor: .systemRed).opacity(0.28))
                    .frame(width: CircleIcon.size, height: CircleIcon.size)
                    .scaleEffect(pulseScale)
                    .animation(.easeOut(duration: 0.08), value: voice.audioLevel)
            }

            Image(systemName: listening ? "stop.fill" : "mic.fill")
                .font(.system(size: listening ? 15 : 17, weight: .medium))
                .foregroundStyle(listening ? .white : .primary)
                .frame(width: CircleIcon.size, height: CircleIcon.size)
                .background(
                    Circle().fill(listening ? Color(uiColor: .systemRed) : Color.primary.opacity(CircleIcon.fillOpacity))
                )
                .contentShape(Circle())
        }
        .frame(width: CircleIcon.size, height: CircleIcon.size)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isHolding else { return }
                    isHolding = true
                    startedByHold = false
                    if !voice.isActive {
                        holdStartTask?.cancel()
                        holdStartTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            guard !Task.isCancelled, isHolding, !voice.isActive else { return }
                            startedByHold = true
                            onStart()
                        }
                    }
                }
                .onEnded { _ in
                    holdStartTask?.cancel()
                    holdStartTask = nil
                    let wasStartedByHold = startedByHold
                    isHolding = false
                    startedByHold = false
                    if wasStartedByHold || voice.isActive {
                        onStop()
                    } else {
                        onStart()
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(listening ? "Stop voice dictation" : "Dictate voice note")
        .accessibilityHint("Tap to toggle or hold while speaking")
        .accessibilityAddTraits(.isButton)
    }
}

/// Compact live waveform strip shown inside ComposerCard and ReplyCard while recording voice.
struct LiveVoiceBanner: View {
    let voice: VoiceTranscriber
    let onDone: () -> Void

    private static let barWeights: [CGFloat] = [0.55, 0.9, 1.0, 0.8, 0.5]

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color(uiColor: .systemRed))
                .frame(width: 8, height: 8)

            HStack(spacing: 3) {
                ForEach(0..<Self.barWeights.count, id: \.self) { index in
                    let height = max(4, 4 + voice.audioLevel * 16 * Self.barWeights[index])
                    Capsule()
                        .fill(Color(uiColor: .systemRed))
                        .frame(width: 3, height: height)
                        .animation(.easeOut(duration: 0.08), value: voice.audioLevel)
                }
            }
            .frame(height: 20)

            Text(voice.liveTranscript.isEmpty ? "Listening… speak your feedback" : "Listening…")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)

            Spacer(minLength: 0)

            Button("Done", action: onDone)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color(uiColor: .systemRed)))
                .buttonStyle(ChromeButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule().fill(Color(uiColor: .systemRed).opacity(0.12))
        )
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }
}
#endif
