import SwiftUI
import AppKit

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

    static let hudWidth: CGFloat = 540
    static let horizontalPadding: CGFloat = 24
    static let panelWidth: CGFloat = hudWidth + (horizontalPadding * 2)

    var body: some View {
        VStack(spacing: 8) {
            // 1. Optional Safety Confirmation Card (only when a destructive action awaits approval)
            if let conf = vm.pendingConfirmation {
                confirmationCard(conf)
            }

            // 2. Optional InputGuard Paused Banner (only when human interrupted)
            if vm.isInterrupted && vm.pendingConfirmation == nil {
                interruptedCard
            }

            // 3. Optional Missing Permissions Banner (only shown if Screen Recording or Accessibility is missing)
            if vm.missingPermissions {
                missingPermissionsCard
            }

            // 4. Optional Diagnostics Panel (hidden by default; opened via `Diagnostics ▸`)
            if vm.showDiagnostics {
                diagnosticsCard
            }

            // 5. Optional Plain-English Activity Drawer (opened via `Steps ▴`)
            if vm.showStepsDrawer && !vm.showDiagnostics {
                activityDrawer
            }

            // 6. Main Floating HUD Pill (Working vs Idle Prompt)
            if vm.isRunning {
                workingPill
            } else {
                idlePill
            }
        }
        .frame(width: Self.hudWidth)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.top, 18)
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
                            colors: [Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.39, green: 0.40, blue: 0.95)],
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
                    .onSubmit {
                        vm.runGoal()
                    }

                HStack(spacing: 6) {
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

    // MARK: - Working Pill

    private var workingPill: some View {
        HStack(spacing: 10) {
            brandOrb

            VStack(alignment: .leading, spacing: 1) {
                Text(vm.currentActionLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("Step \(max(1, vm.currentStep)) · Press Esc twice to pause")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                vm.showDiagnostics = false
                vm.showStepsDrawer.toggle()
            } label: {
                Text(vm.showStepsDrawer ? "Hide ▾" : "Steps ▴")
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
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.32), lineWidth: 1))
        .shadow(color: .black.opacity(0.34), radius: 14, x: 0, y: 6)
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
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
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
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.5), lineWidth: 1))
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
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
    }

    private var missingPermissionsCard: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("macOS Permissions Needed")
                    .font(.system(size: 12, weight: .semibold))
                Text(
                    "Missing: " +
                    [
                        vm.accessibilityGranted ? nil : "Accessibility",
                        vm.screenRecordingGranted ? nil : "Screen Recording"
                    ].compactMap { $0 }.joined(separator: " & ") +
                    ". If already ON after a rebuild, remove (−) and re-add Freefall, then relaunch."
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
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.4), lineWidth: 1))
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

            HStack(spacing: 8) {
                statusDotPill("Engine", ok: vm.daemonRunning)
                statusDotPill("Accessibility", ok: vm.accessibilityGranted)
                statusDotPill("Screen", ok: vm.screenRecordingGranted)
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
                Picker("Backend", selection: $vm.backendChoice) {
                    ForEach(BackendChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 210)

                Toggle("Verify Finish", isOn: $vm.verifyFinish)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))

                Spacer()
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
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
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
