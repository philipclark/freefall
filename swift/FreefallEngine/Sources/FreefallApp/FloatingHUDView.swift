import AppKit
import FreefallCore
import SwiftUI

/// Organic, uneven "amoeba" aurora glow mounted ONLY while Freefall is actively running a goal.
/// Renders 5 asynchronous radial `CAGradientLayer` lobes driven entirely by CoreAnimation on the GPU
/// (incommensurate periods 3.7s–7.9s, independent elliptical scaling & keyframe drift) with ~0% CPU.
private final class AmoebaGlowNSView: NSView {
    private struct LobeSpec {
        let color: NSColor
        let baseAlpha: CGFloat
        let size: CGSize
        let waypoints: [CGPoint]  // Normalized (0...1, 0...1) within the expanded glow canvas
        let driftDuration: CFTimeInterval
        let scaleXRange: (CGFloat, CGFloat)
        let scaleXDuration: CFTimeInterval
        let scaleYRange: (CGFloat, CGFloat)
        let scaleYDuration: CFTimeInterval
        let opacityRange: (Float, Float)
        let opacityDuration: CFTimeInterval
        let phaseOffset: CFTimeInterval
    }

    private static let specs: [LobeSpec] = [
        // Expanded glow canvas is ~680×86; the pill occupies x ∈ [0.044, 0.956], y ∈ [0.256, 0.791] (AppKit y=0 bottom).
        // Positioning lobe centers right along the pill's outer perimeter lets luminous cores bulge organically outward!

        // 1. Vivid Cyan amoeba bulge roving along the TOP rim (left -> mid -> right)
        LobeSpec(
            color: NSColor(calibratedRed: 0.08, green: 0.88, blue: 0.98, alpha: 1.0),
            baseAlpha: 0.98,
            size: CGSize(width: 210, height: 34),
            waypoints: [
                CGPoint(x: 0.16, y: 0.77),
                CGPoint(x: 0.48, y: 0.82),
                CGPoint(x: 0.78, y: 0.76),
                CGPoint(x: 0.34, y: 0.72),
                CGPoint(x: 0.16, y: 0.77)
            ],
            driftDuration: 4.1,
            scaleXRange: (0.65, 1.38),
            scaleXDuration: 2.9,
            scaleYRange: (0.72, 1.45),
            scaleYDuration: 2.3,
            opacityRange: (0.45, 1.0),
            opacityDuration: 2.7,
            phaseOffset: 0.0
        ),
        // 2. Rich Violet amoeba bulge oozing along the BOTTOM-RIGHT rim & right cap
        LobeSpec(
            color: NSColor(calibratedRed: 0.68, green: 0.32, blue: 1.0, alpha: 1.0),
            baseAlpha: 0.96,
            size: CGSize(width: 190, height: 38),
            waypoints: [
                CGPoint(x: 0.78, y: 0.27),
                CGPoint(x: 0.93, y: 0.48),
                CGPoint(x: 0.56, y: 0.24),
                CGPoint(x: 0.84, y: 0.32),
                CGPoint(x: 0.78, y: 0.27)
            ],
            driftDuration: 5.1,
            scaleXRange: (0.62, 1.36),
            scaleXDuration: 3.4,
            scaleYRange: (0.70, 1.45),
            scaleYDuration: 2.6,
            opacityRange: (0.40, 1.0),
            opacityDuration: 3.3,
            phaseOffset: 1.3
        ),
        // 3. Electric Indigo lobe crawling around the LEFT cap & bottom-left rim
        LobeSpec(
            color: NSColor(calibratedRed: 0.36, green: 0.42, blue: 1.0, alpha: 1.0),
            baseAlpha: 0.95,
            size: CGSize(width: 215, height: 38),
            waypoints: [
                CGPoint(x: 0.08, y: 0.50),
                CGPoint(x: 0.30, y: 0.24),
                CGPoint(x: 0.58, y: 0.27),
                CGPoint(x: 0.14, y: 0.70),
                CGPoint(x: 0.08, y: 0.50)
            ],
            driftDuration: 6.3,
            scaleXRange: (0.68, 1.32),
            scaleXDuration: 3.9,
            scaleYRange: (0.72, 1.42),
            scaleYDuration: 3.1,
            opacityRange: (0.42, 0.98),
            opacityDuration: 4.1,
            phaseOffset: 2.6
        ),
        // 4. Hot Sky-Aqua focal flare wandering across TOP-RIGHT & right cap
        LobeSpec(
            color: NSColor(calibratedRed: 0.20, green: 0.80, blue: 1.0, alpha: 1.0),
            baseAlpha: 1.0,
            size: CGSize(width: 145, height: 32),
            waypoints: [
                CGPoint(x: 0.84, y: 0.77),
                CGPoint(x: 0.58, y: 0.81),
                CGPoint(x: 0.94, y: 0.56),
                CGPoint(x: 0.72, y: 0.74),
                CGPoint(x: 0.84, y: 0.77)
            ],
            driftDuration: 3.5,
            scaleXRange: (0.58, 1.42),
            scaleXDuration: 2.3,
            scaleYRange: (0.72, 1.42),
            scaleYDuration: 2.0,
            opacityRange: (0.35, 1.0),
            opacityDuration: 2.2,
            phaseOffset: 0.8
        ),
        // 5. Vibrant Magenta-Violet slow counter-drifting bulge across bottom-mid & top-left
        LobeSpec(
            color: NSColor(calibratedRed: 0.62, green: 0.36, blue: 0.98, alpha: 1.0),
            baseAlpha: 0.92,
            size: CGSize(width: 175, height: 36),
            waypoints: [
                CGPoint(x: 0.42, y: 0.25),
                CGPoint(x: 0.08, y: 0.56),
                CGPoint(x: 0.28, y: 0.79),
                CGPoint(x: 0.66, y: 0.26),
                CGPoint(x: 0.42, y: 0.25)
            ],
            driftDuration: 7.3,
            scaleXRange: (0.64, 1.36),
            scaleXDuration: 4.3,
            scaleYRange: (0.70, 1.40),
            scaleYDuration: 3.7,
            opacityRange: (0.32, 0.95),
            opacityDuration: 4.7,
            phaseOffset: 3.9
        )
    ]

    private var lobes: [CAGradientLayer] = []
    private var lastAnimatedSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setupLobes()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setupLobes() {
        guard let root = layer else { return }
        for spec in Self.specs {
            let g = CAGradientLayer()
            g.type = .radial
            g.startPoint = CGPoint(x: 0.5, y: 0.5)
            g.endPoint = CGPoint(x: 1.0, y: 1.0)
            g.colors = [
                spec.color.withAlphaComponent(spec.baseAlpha).cgColor,
                spec.color.withAlphaComponent(spec.baseAlpha * 0.78).cgColor,
                spec.color.withAlphaComponent(spec.baseAlpha * 0.32).cgColor,
                spec.color.withAlphaComponent(0.0).cgColor
            ]
            g.locations = [0.0, 0.38, 0.70, 1.0]
            g.bounds = CGRect(origin: .zero, size: spec.size)
            root.addSublayer(g)
            lobes.append(g)
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 10, bounds.height > 10 else { return }
        guard abs(bounds.width - lastAnimatedSize.width) > 1 || abs(bounds.height - lastAnimatedSize.height) > 1 else {
            return
        }
        lastAnimatedSize = bounds.size
        configureAnimations(for: bounds.size)
    }

    private func configureAnimations(for size: CGSize) {
        let now = CACurrentMediaTime()
        for (idx, g) in lobes.enumerated() {
            let spec = Self.specs[idx]
            g.removeAllAnimations()

            let pts = spec.waypoints.map { NSValue(point: NSPoint(x: $0.x * size.width, y: $0.y * size.height)) }
            if let first = spec.waypoints.first {
                g.position = CGPoint(x: first.x * size.width, y: first.y * size.height)
            }

            let drift = CAKeyframeAnimation(keyPath: "position")
            drift.values = pts
            drift.duration = spec.driftDuration
            drift.repeatCount = .infinity
            drift.calculationMode = .cubicPaced
            drift.beginTime = now - spec.phaseOffset
            drift.isRemovedOnCompletion = false
            g.add(drift, forKey: "amoebaDrift")

            let sx = CABasicAnimation(keyPath: "transform.scale.x")
            sx.fromValue = spec.scaleXRange.0
            sx.toValue = spec.scaleXRange.1
            sx.duration = spec.scaleXDuration
            sx.autoreverses = true
            sx.repeatCount = .infinity
            sx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sx.beginTime = now - spec.phaseOffset * 0.7
            sx.isRemovedOnCompletion = false
            g.add(sx, forKey: "amoebaScaleX")

            let sy = CABasicAnimation(keyPath: "transform.scale.y")
            sy.fromValue = spec.scaleYRange.0
            sy.toValue = spec.scaleYRange.1
            sy.duration = spec.scaleYDuration
            sy.autoreverses = true
            sy.repeatCount = .infinity
            sy.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sy.beginTime = now - spec.phaseOffset * 1.3
            sy.isRemovedOnCompletion = false
            g.add(sy, forKey: "amoebaScaleY")

            let op = CABasicAnimation(keyPath: "opacity")
            op.fromValue = spec.opacityRange.0
            op.toValue = spec.opacityRange.1
            op.duration = spec.opacityDuration
            op.autoreverses = true
            op.repeatCount = .infinity
            op.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            op.beginTime = now - spec.phaseOffset * 0.9
            op.isRemovedOnCompletion = false
            g.add(op, forKey: "amoebaOpacity")
        }
    }
}

private struct RunningAmoebaGlow: NSViewRepresentable {
    func makeNSView(context: Context) -> AmoebaGlowNSView {
        AmoebaGlowNSView(frame: .zero)
    }

    func updateNSView(_ nsView: AmoebaGlowNSView, context: Context) {}
}

/// Self-contained CoreAnimation pulsing halo mounted ONLY while Freefall is actively running a goal.
/// Runs entirely on the GPU via `CABasicAnimation` with zero SwiftUI state/layout invalidations.
private struct RunningPulseRing: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        view.wantsLayer = true
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        layer.cornerRadius = 14
        layer.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.30).cgColor

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.96
        scale.toValue = 1.16
        scale.duration = 1.1
        scale.autoreverses = true
        scale.repeatCount = .infinity
        scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(scale, forKey: "pulseScale")

        view.layer?.addSublayer(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Live 5-bar voice waveform observing ONLY `VoiceMeterState` so 30 Hz audio frames never re-render the HUD.
private struct VoiceWaveformBars: View {
    @ObservedObject var meter: VoiceMeterState

    private let weights: [Double] = [0.55, 0.90, 1.0, 0.85, 0.50]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<weights.count, id: \.self) { idx in
                let h = max(4.0, min(18.0, 4.0 + meter.audioLevel * 16.0 * weights[idx]))
                Capsule()
                    .fill(meter.speechActive ? Color.cyan : Color.red.opacity(0.85))
                    .frame(width: 2.8, height: h)
                    .animation(.linear(duration: 0.05), value: meter.audioLevel)
            }
        }
        .frame(width: 24, height: 20)
    }
}

/// Isolated voice pill stroke reacting to `VoiceMeterState.speechActive` without invalidating parent layout.
private struct VoicePillBorder: View {
    @ObservedObject var meter: VoiceMeterState

    var body: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .strokeBorder(
                meter.speechActive ? Color.cyan.opacity(0.70) : Color.red.opacity(0.45),
                lineWidth: 1.25
            )
            .allowsHitTesting(false)
    }
}

private struct HUDHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

struct FloatingHUDView: View {
    @ObservedObject var vm: FreefallViewModel
    var onContentHeightChanged: (CGFloat) -> Void = { _ in }

    static let hudWidth: CGFloat = 620
    static let horizontalPadding: CGFloat = 36
    static let panelWidth: CGFloat = hudWidth + (horizontalPadding * 2)

    var body: some View {
        VStack(spacing: 8) {
            // 1. Main Floating HUD Pill anchored at the TOP (underneath the macOS menu bar)
            if vm.isRunning {
                workingPill
            } else if vm.voiceListening {
                voiceListeningPill
            } else {
                idlePill
            }

            // 2. Live Voice-to-Text Streaming Bar (when listening while an agent goal is running)
            if vm.voiceListening && vm.isRunning {
                liveVoiceStrip
            }

            // 3. Optional Safety Confirmation Card (expands downward)
            if let conf = vm.pendingConfirmation {
                confirmationCard(conf)
            }

            // 4. Optional InputGuard Paused Banner (expands downward)
            if vm.isInterrupted && vm.pendingConfirmation == nil {
                interruptedCard
            }

            // 5. Optional Missing Permissions Banner (expands downward)
            if vm.missingPermissions {
                missingPermissionsCard
            }

            // 6. Optional Diagnostics Panel (expands downward)
            if vm.showDiagnostics {
                diagnosticsCard
            }

            // 7. Optional Plain-English Activity Drawer (expands downward)
            if vm.showStepsDrawer && !vm.showDiagnostics {
                activityDrawer
            }
        }
        .frame(width: Self.hudWidth)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, 20)
        .padding(.bottom, 26)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: HUDHeightPreferenceKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(HUDHeightPreferenceKey.self) { height in
            if height > 0 {
                onContentHeightChanged(height)
            }
        }
    }

    // MARK: - Brand Orb

    @ViewBuilder
    private var brandOrb: some View {
        ZStack {
            if vm.isRunning {
                RunningPulseRing()
            }
            if let icon = PathResolver.appIconImage() {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.39, green: 0.40, blue: 0.95)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 24, height: 24)
                    .overlay(
                        Image(systemName: "chevron.down.2")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    )
            }
        }
        .frame(width: 28, height: 28)
    }

    // MARK: - Idle Prompt Pill

    private var idlePill: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                brandOrb

                TextField("Ask Freefall to do something on your Mac…", text: $vm.goalText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, weight: .regular))
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            vm.activateForTextInput()
                        }
                    )
                    .onSubmit {
                        vm.runGoal()
                    }

                HStack(spacing: 6) {
                    Menu {
                        ForEach(ModelPreset.allCases) { preset in
                            Button {
                                vm.modelPreset = preset
                            } label: {
                                HStack {
                                    Text(preset.displayName)
                                    if vm.modelPreset == preset {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(vm.modelPreset.shortLabel)
                                .font(.system(size: 11, weight: .semibold))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Switch model (\(vm.modelPreset.displayName))")

                    Button {
                        vm.toggleVoiceListening()
                    } label: {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(vm.voiceWarmedUp ? Color.cyan : Color.primary)
                            .frame(width: 26, height: 26)
                            .background(Color.cyan.opacity(0.14), in: Circle())
                            .overlay(Circle().strokeBorder(Color.cyan.opacity(0.32), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Talk to Freefall (⌥Space — tap to toggle or hold to push-to-talk)")

                    Button {
                        vm.showDiagnostics = false
                        vm.showStepsDrawer.toggle()
                    } label: {
                        Image(systemName: vm.showStepsDrawer ? "chevron.down" : "ellipsis")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Recent activity & diagnostics")

                    Button {
                        vm.runGoal()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Run")
                            Image(systemName: "return")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            vm.goalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Color.blue.opacity(0.45)
                                : Color.blue,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.goalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 9)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 14, x: 0, y: 6)

            // Subtle completion toast (auto-clears when next goal starts)
            if let outcome = vm.lastOutcomeMessage, !vm.showStepsDrawer, !vm.showDiagnostics {
                HStack(spacing: 6) {
                    Image(systemName: vm.lastOutcomeSucceeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(vm.lastOutcomeSucceeded ? Color.green : Color.orange)
                        .font(.system(size: 11))
                    Text(outcome)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Dismiss") {
                        vm.lastOutcomeMessage = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            }
        }
    }

    // MARK: - Live Voice Listening Pill

    private var voiceListeningPill: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                VoiceWaveformBars(meter: vm.voiceMeter)

                VStack(alignment: .leading, spacing: 2) {
                    if vm.voiceConfirmedText.isEmpty && vm.voiceVolatileText.isEmpty {
                        if let last = vm.voiceLastFinalText, !last.isEmpty {
                            Text(last)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(
                                vm.voiceMode == .dictate
                                    ? "Dictating — speak now…"
                                    : (vm.voiceMode == .transcribeOnly
                                        ? "Transcribing — speak now…"
                                        : "Listening — say a command or ask Freefall…")
                            )
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                    } else {
                        (Text(vm.voiceConfirmedText)
                            .foregroundColor(.primary)
                            + Text(vm.voiceConfirmedText.isEmpty || vm.voiceVolatileText.isEmpty ? "" : " ")
                            + Text(vm.voiceVolatileText)
                            .foregroundColor(.secondary))
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 6) {
                        if !vm.voiceIntentSummary.isEmpty {
                            let badgeColor: Color = {
                                switch vm.voiceIntentTier {
                                case .safetyReflex: return .orange
                                case .desktopReflex: return .cyan
                                case .agentGoal: return .blue
                                case .none: return .secondary
                                }
                            }()
                            Text(vm.voiceIntentSummary)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(badgeColor)
                                .lineLimit(1)
                        } else if let reacted = vm.voiceLastReaction, !reacted.isEmpty {
                            Text("⚡ \(reacted)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.green)
                                .lineLimit(1)
                        } else {
                            Text(
                                vm.voiceMode == .liveReact
                                    ? "Live React · Say \"stop\" anytime"
                                    : (vm.voiceMode == .dictate ? "Direct Dictation" : "Transcribe Only")
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }

                        if let lat = vm.voiceLatencyBadge {
                            Text(lat)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                    }
                }

                Spacer(minLength: 6)

                Button {
                    let nextMode: VoiceListenMode = (vm.voiceMode == .liveReact) ? .dictate : .liveReact
                    vm.setVoiceMode(nextMode)
                } label: {
                    Text(vm.voiceMode == .liveReact ? "React" : (vm.voiceMode == .dictate ? "Dictate" : "Text"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Switch between Live React and Direct Dictation (in-place, without restarting)")

                Button {
                    vm.toggleVoiceListening()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "mic.slash.fill")
                            .font(.system(size: 10))
                        Text("Done")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.85), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Stop listening without submitting unfinished speech")
            }
            .padding(.leading, 13)
            .padding(.trailing, 9)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(VoicePillBorder(meter: vm.voiceMeter).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.34), radius: 14, x: 0, y: 6)
        }
    }

    private var liveVoiceStrip: some View {
        HStack(spacing: 8) {
            VoiceWaveformBars(meter: vm.voiceMeter)
            Text(
                (vm.voiceConfirmedText.isEmpty && vm.voiceVolatileText.isEmpty)
                    ? (vm.voiceLastReaction ?? "Voice barge-in active — say \"stop\" to interrupt")
                    : "\(vm.voiceConfirmedText) \(vm.voiceVolatileText)".trimmingCharacters(in: .whitespaces)
            )
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !vm.voiceIntentSummary.isEmpty {
                Text(vm.voiceIntentSummary)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
            }
            Button {
                vm.toggleVoiceListening()
            } label: {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.cyan.opacity(0.35), lineWidth: 1))
    }

    // MARK: - Working Pill

    private var workingPill: some View {
        HStack(spacing: 10) {
            brandOrb

            VStack(alignment: .leading, spacing: 1) {
                Text(vm.currentActionLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("Step \(max(1, vm.currentStep)) · Press Esc twice or say \"stop\"")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                vm.toggleVoiceListening()
            } label: {
                Image(systemName: vm.voiceListening ? "mic.fill" : "mic")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(vm.voiceListening ? Color.red : Color.cyan)
                    .frame(width: 24, height: 24)
                    .background(
                        (vm.voiceListening ? Color.red : Color.cyan).opacity(0.15),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle live voice barge-in")

            Button {
                vm.showDiagnostics = false
                vm.showStepsDrawer.toggle()
            } label: {
                Text(vm.showStepsDrawer ? "Hide ▴" : "Steps ▾")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                vm.stopGoal()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                    Text("Stop")
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(red: 1.0, green: 0.65, blue: 0.65))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.22), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.red.opacity(0.45), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .background {
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.62))
            }
        }
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.cyan.opacity(0.55),
                            Color(red: 0.39, green: 0.40, blue: 0.95).opacity(0.45),
                            Color.purple.opacity(0.42)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
                .allowsHitTesting(false)
        )
        .background(
            RunningAmoebaGlow()
                .padding(.horizontal, -30)
                .padding(.top, -18)
                .padding(.bottom, -22)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.38), radius: 14, x: 0, y: 6)
    }

    // MARK: - Activity Drawer (Plain English)

    private var activityDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(vm.activeGoal.isEmpty ? "Recent Activity" : vm.activeGoal)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                if vm.isRunning {
                    Text("Step \(max(1, vm.currentStep))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if vm.steps.isEmpty {
                Text(vm.isRunning ? "Preparing steps…" : "No steps yet. Type a goal below and press Return.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(vm.steps.suffix(6)) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle.inset.filled")
                                .font(.system(size: 11))
                                .foregroundStyle(item.isDone ? Color.green : Color.cyan)
                            Text(item.label)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Spacer()
                        }
                    }
                }
            }

            Divider().opacity(0.25)

            HStack {
                Text("Press Esc twice anytime to take back control")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    vm.showStepsDrawer = false
                    vm.showDiagnostics = true
                } label: {
                    Text("Diagnostics ▸")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.cyan)
                }
                .buttonStyle(.plain)

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Text("Quit")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Quit Freefall (⌘Q)")
            }
        }
        .padding(13)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.30), radius: 14, x: 0, y: 6)
    }

    // MARK: - Safety Approval & Paused Cards

    private func confirmationCard(_ conf: PendingConfirmInfo) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Approval Needed")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(Color.orange)
                Text(conf.message)
                    .font(.system(size: 12))
                    .lineLimit(2)
            }
            Spacer()
            Button("Cancel") {
                vm.respondConfirmation(allow: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Allow Once") {
                vm.respondConfirmation(allow: true)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
        .padding(13)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.5), lineWidth: 1)
        )
    }

    private var interruptedCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Paused — You Have Control")
                    .font(.system(size: 12, weight: .semibold))
                if !vm.interruptReason.isEmpty {
                    Text(vm.interruptReason)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button("Resume") {
                vm.clearInterrupt()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(
                Color.orange.opacity(0.45), lineWidth: 1))
    }

    private var missingPermissionsCard: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("macOS Permissions Needed")
                    .font(.system(size: 12, weight: .semibold))
                Text(
                    "Missing: "
                        + [
                            vm.accessibilityGranted ? nil : "Accessibility",
                            vm.screenRecordingGranted ? nil : "Screen Recording"
                        ].compactMap { $0 }.joined(separator: " & ")
                        + ". If already ON after a rebuild, remove (−) and re-add Freefall, then relaunch."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                Button("Relaunch") {
                    vm.relaunchApp()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Grant Access") {
                    vm.promptPermissions()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .fixedSize()
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
        )
    }

    // MARK: - Optional Diagnostics Card (Hidden by Default)

    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Diagnostics & Settings")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                Button("Done") {
                    vm.showDiagnostics = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.cyan)
            }

            HStack(spacing: 6) {
                statusDotPill("Engine", ok: vm.daemonRunning)
                statusDotPill("AX", ok: vm.accessibilityGranted)
                statusDotPill("Screen", ok: vm.screenRecordingGranted)
                statusDotPill("Mic", ok: vm.microphoneGranted)
                Button {
                    if !vm.inputMonitoringGranted {
                        vm.openInputMonitoringSettings()
                    }
                } label: {
                    statusDotPill("Input", ok: vm.inputGuardActive || vm.inputMonitoringGranted)
                }
                .buttonStyle(.plain)
                .help(
                    vm.inputMonitoringGranted
                        ? "Input Monitoring granted (Double-Escape & human-conflict InputGuard active)"
                        : vm.inputGuardActive
                            ? "InputGuard active via Accessibility (if Input Monitoring stays off in System Settings, remove (−) and re-add Freefall, then relaunch)"
                            : "Click to request Input Monitoring (if already ON after a rebuild, remove (−) and re-add Freefall, then relaunch)"
                )
                Spacer()
                Button(vm.daemonRunning ? "Stop Engine" : "Start Engine") {
                    Task {
                        if vm.daemonRunning {
                            await vm.stopDaemon()
                        } else {
                            await vm.startDaemon()
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 10) {
                Picker("Model", selection: $vm.modelPreset) {
                    ForEach(ModelPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 230)

                Picker("Backend", selection: $vm.backendChoice) {
                    ForEach(BackendChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 185)

                Toggle("Verify", isOn: $vm.verifyFinish)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))

                Spacer()
            }

            HStack(spacing: 10) {
                Picker(
                    "Voice",
                    selection: Binding(
                        get: { vm.voiceMode },
                        set: { vm.setVoiceMode($0) }
                    )
                ) {
                    Text("Live React").tag(VoiceListenMode.liveReact)
                    Text("Direct Dictate").tag(VoiceListenMode.dictate)
                    Text("Transcribe Only").tag(VoiceListenMode.transcribeOnly)
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 190)

                Toggle("Spoken Feedback", isOn: $vm.voiceSpokenFeedback)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))

                Spacer()

                Button(vm.voiceWarmedUp ? "Voice Hot" : "Warm Voice") {
                    vm.warmupVoice()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Button(vm.testHighlightActive ? "Highlight Shown…" : "Test Screen Highlight") {
                    vm.testOverlayHighlight()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.testHighlightActive)

                Button("Check Permissions") {
                    vm.promptPermissions()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Release Keys") {
                    vm.emergencyRelease()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(13)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.30), radius: 14, x: 0, y: 6)
    }

    private func statusDotPill(_ label: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }
}
