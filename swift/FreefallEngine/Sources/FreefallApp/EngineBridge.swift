import AVFoundation
import AppKit
import Foundation
import FreefallCore
import FreefallEngineRuntime

struct HUDTimelineStep: Identifiable, Equatable {
    let id = UUID()
    let step: Int
    let label: String
    let timestamp: Date
    var isDone: Bool
}

struct PendingConfirmInfo: Equatable {
    let id: String
    let message: String
}

struct HUDLayoutSignature: Equatable {
    let isRunning: Bool
    let showStepsDrawer: Bool
    let showDiagnostics: Bool
    let missingPermissions: Bool
    let missingScreenRecording: Bool
    let isInterrupted: Bool
    let hasPendingConfirmation: Bool
    let hasOutcomeToast: Bool
    let visibleStepCount: Int
}

enum ModelPreset: String, CaseIterable, Identifiable {
    case sonnet56 = "sonnet_5_6"
    case opus56 = "opus_5_6"
    case haiku55 = "haiku_5_5"
    case tiered56 = "tiered_5_6"
    case sonnet = "sonnet"
    case opus = "opus"
    case codex = "codex"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .sonnet56: return "Sonnet 5.6"
        case .opus56: return "Opus 5.6"
        case .haiku55: return "Haiku 5.5"
        case .tiered56: return "Auto 5.6"
        case .sonnet: return "Sonnet 4.6"
        case .opus: return "Opus 4.6"
        case .codex: return "Codex"
        }
    }

    var displayName: String {
        switch self {
        case .sonnet56: return "Claude Sonnet 5.6 (Fast)"
        case .opus56: return "Claude Opus 5.6 (Smart)"
        case .haiku55: return "Claude Haiku 5.5 (Turbo)"
        case .tiered56: return "Auto (Haiku 5.5 + Opus 5.6)"
        case .sonnet: return "Claude Sonnet 4.6"
        case .opus: return "Claude Opus 4.6"
        case .codex: return "OpenAI Codex (GPT-5)"
        }
    }

    func cliArgs() -> [String] {
        switch self {
        case .sonnet56:
            return [
                "--frontier-only",
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-sonnet-5-6",
                "--frontier-model", "claude-sonnet-5-6"
            ]
        case .opus56:
            return [
                "--frontier-only",
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-opus-5-6",
                "--frontier-model", "claude-opus-5-6"
            ]
        case .haiku55:
            return [
                "--frontier-only",
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-haiku-5-5",
                "--frontier-model", "claude-haiku-5-5"
            ]
        case .tiered56:
            return [
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-haiku-5-5",
                "--frontier-model", "claude-opus-5-6"
            ]
        case .sonnet:
            return [
                "--frontier-only",
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-sonnet-4-6",
                "--frontier-model", "claude-sonnet-4-6"
            ]
        case .opus:
            return [
                "--frontier-only",
                "--effort", "low",
                "--fast-provider", "anthropic",
                "--frontier-provider", "anthropic",
                "--fast-model", "claude-opus-4-6",
                "--frontier-model", "claude-opus-4-6"
            ]
        case .codex:
            return [
                "--fast-provider", "openai",
                "--frontier-provider", "openai"
            ]
        }
    }
}

enum BackendChoice: String, CaseIterable, Identifiable {
    case auto = "auto"
    case cli = "cli"
    case api = "api"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .auto: return "Auto (CLI / API)"
        case .cli: return "Subscription CLI"
        case .api: return "HTTP API"
        }
    }
}

enum PathResolver {
    private static let cachedAppIcon: NSImage? = {
        if let resURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            let img = NSImage(contentsOf: resURL)
        {
            return img
        }
        let fallback = URL(fileURLWithPath: repoRoot()).appendingPathComponent("assets/AppIcon.png")
        return NSImage(contentsOf: fallback)
    }()

    static func repoRoot() -> String {
        if let env = ProcessInfo.processInfo.environment["FREEFALL_REPO_ROOT"], !env.isEmpty {
            return env
        }
        if let plistRoot = Bundle.main.object(forInfoDictionaryKey: "FreefallRepoRoot") as? String, !plistRoot.isEmpty {
            return plistRoot
        }
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var cur = exeURL.deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: cur.appendingPathComponent("dist/cli.js").path) {
                return cur.path
            }
            cur = cur.deletingLastPathComponent()
        }
        return FileManager.default.currentDirectoryPath
    }

    static func socketPath() -> String {
        if let env = ProcessInfo.processInfo.environment["FREEFALL_SOCKET"], !env.isEmpty {
            return env
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".freefall/engine.sock").path
    }

    static func cliScript() -> String {
        URL(fileURLWithPath: repoRoot()).appendingPathComponent("dist/cli.js").path
    }

    static func nodeBinary() -> String {
        let candidates = [
            ProcessInfo.processInfo.environment["FREEFALL_NODE_BIN"],
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node"
        ].compactMap { $0 }
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return "/usr/bin/env"
    }

    static func appIconImage() -> NSImage? {
        cachedAppIcon
    }
}

/// Minimal non-blocking Unix-socket JSON-RPC client for talking to `freefall-engine`.
enum EngineSocketRPC {
    enum RPCClientError: Error, LocalizedError {
        case cannotConnect(String)
        case invalidResponse(String)
        case serverError(String)

        var errorDescription: String? {
            switch self {
            case .cannotConnect(let m): return m
            case .invalidResponse(let m): return m
            case .serverError(let m): return m
            }
        }
    }

    static func call(method: String, params: [String: Any] = [:], timeoutSec: Double = 2.0) async throws -> [String:
        Any]
    {
        let sockPath = PathResolver.socketPath()
        let payloadObj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params
        ]
        var reqData = try JSONSerialization.data(withJSONObject: payloadObj, options: [])
        reqData.append(0x0a)

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try performSyncCall(socketPath: sockPath, reqData: reqData, timeoutSec: timeoutSec)
                    cont.resume(returning: result)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func performSyncCall(socketPath: String, reqData: Data, timeoutSec: Double) throws -> [String: Any] {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw RPCClientError.cannotConnect("Unable to create Unix socket.")
        }
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: Int(timeoutSec), tv_usec: Int32((timeoutSec.truncatingRemainder(dividingBy: 1.0)) * 1_000_000))
        _ = withUnsafePointer(to: &tv) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw RPCClientError.cannotConnect("Socket path too long.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in pathBytes.enumerated() {
                raw[i] = b
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connRes == 0 else {
            throw RPCClientError.cannotConnect("Daemon not running.")
        }

        // Write full NDJSON request
        try reqData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < reqData.count {
                let n = Darwin.write(fd, base.advanced(by: sent), reqData.count - sent)
                if n <= 0 {
                    throw RPCClientError.cannotConnect("Failed to write RPC request.")
                }
                sent += n
            }
        }

        // Read until newline
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                throw RPCClientError.cannotConnect("RPC read timed out.")
            }
            if n == 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if let nl = buf.firstIndex(of: 0x0a) {
                buf = buf.subdata(in: 0..<nl)
                break
            }
            if buf.count > 4 * 1024 * 1024 {
                throw RPCClientError.invalidResponse("Response exceeded limit.")
            }
        }

        guard let obj = try JSONSerialization.jsonObject(with: buf, options: []) as? [String: Any] else {
            throw RPCClientError.invalidResponse("Non-object JSON-RPC response.")
        }
        if let errObj = obj["error"] as? [String: Any] {
            let msg = errObj["message"] as? String ?? "Engine error"
            throw RPCClientError.serverError(msg)
        }
        if let res = obj["result"] as? [String: Any] {
            return res
        }
        return [:]
    }
}

private final class StderrAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ s: String) {
        lock.lock()
        if text.count < 4000 { text += s }
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Isolated high-frequency (~30 Hz) microphone meter state so waveform & border animations
/// NEVER trigger full `FloatingHUDView` / `GeometryReader` / menu bar redraws on every audio frame.
@MainActor
final class VoiceMeterState: ObservableObject {
    @Published var audioLevel: Double = 0.0
    @Published var speechActive = false
}

@MainActor
final class FreefallViewModel: ObservableObject {
    @Published var daemonRunning = false
    @Published var accessibilityGranted = true
    @Published var screenRecordingGranted = true
    @Published var microphoneGranted = true
    @Published var inputMonitoringGranted = false
    @Published var inputGuardActive = false
    @Published var isInterrupted = false
    @Published var interruptReason = ""
    @Published var pendingConfirmation: PendingConfirmInfo? = nil

    // Isolated high-frequency voice meter (observed only by waveform & border subviews)
    let voiceMeter = VoiceMeterState()

    // Live Voice-to-Text & Instant Reaction state (pushed zero-IPC from embedded VoiceEngine)
    @Published var voiceListening = false
    @Published var voiceWarmedUp = false
    @Published var voiceBackendLabel = "Apple Neural Engine"
    @Published var voiceMode: VoiceListenMode = .liveReact
    @Published var voiceSpokenFeedback = false
    @Published var voiceConfirmedText = ""
    @Published var voiceVolatileText = ""
    @Published var voiceLastFinalText: String? = nil
    @Published var voiceIntentSummary = ""
    @Published var voiceIntentTier: VoiceIntentTier = .none
    @Published var voiceLastReaction: String? = nil
    @Published var voiceLatencyBadge: String? = nil

    @Published var goalText = ""
    @Published var activeGoal = ""
    @Published var isRunning = false
    @Published var currentActionLabel = "Ready"
    @Published var currentStep = 0
    @Published var maxSteps: Int? = nil
    @Published var maxDurationMs = 600_000
    @Published var steps: [HUDTimelineStep] = []
    @Published var lastOutcomeMessage: String? = nil
    @Published var lastOutcomeSucceeded = true

    @Published var showStepsDrawer = false
    @Published var showDiagnostics = false
    @Published var modelPreset: ModelPreset = {
        if let raw = UserDefaults.standard.string(forKey: "freefall.modelPreset"),
            let preset = ModelPreset(rawValue: raw)
        {
            return preset
        }
        return .sonnet56
    }()
    {
        didSet {
            UserDefaults.standard.set(modelPreset.rawValue, forKey: "freefall.modelPreset")
        }
    }
    @Published var backendChoice: BackendChoice = .auto
    @Published var verifyFinish = true
    @Published var testHighlightActive = false

    var onStatusChanged: (() -> Void)?
    var onRestoreExternalFocusForVoice: (() -> Void)?
    var onActivateForTextInput: (() -> Void)?

    func activateForTextInput() {
        onActivateForTextInput?()
    }

    private var embeddedEngine: FreefallEngineHost?
    private var pollTimer: Timer?
    private var runnerProcess: Process?
    private var stdoutLineBuffer = ""
    private var lastReportedVoiceError: String? = nil

    var missingPermissions: Bool {
        daemonRunning && (!accessibilityGranted || !screenRecordingGranted)
    }

    var layoutSignature: HUDLayoutSignature {
        HUDLayoutSignature(
            isRunning: isRunning,
            showStepsDrawer: showStepsDrawer,
            showDiagnostics: showDiagnostics,
            missingPermissions: missingPermissions,
            missingScreenRecording: !screenRecordingGranted,
            isInterrupted: isInterrupted,
            hasPendingConfirmation: pendingConfirmation != nil,
            hasOutcomeToast: !isRunning && lastOutcomeMessage != nil && !showStepsDrawer && !showDiagnostics,
            visibleStepCount: showStepsDrawer && !showDiagnostics ? min(steps.count, 6) : 0
        )
    }

    var menuBarStatusText: String {
        if pendingConfirmation != nil { return "Freefall · Needs OK" }
        if isInterrupted { return "Freefall · Paused" }
        if voiceListening { return "Freefall · Listening" }
        if isRunning { return "Freefall · Working" }
        if missingPermissions { return "Freefall · Setup Needed" }
        return daemonRunning ? "Freefall · Ready" : "Freefall · Offline"
    }

    func startPolling() {
        if ProcessInfo.processInfo.environment["FREEFALL_PREVIEW_RUNNING"] == "1" {
            isRunning = true
            currentStep = 4
            activeGoal = "Export Q4 report from Safari"
            currentActionLabel = "Clicking Export button…"
        }
        Task {
            await ensureDaemonAndRefresh()
        }
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshHealth()
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func stopEmbeddedEngineForQuit() {
        embeddedEngine?.quiesceAndReleaseAllForShutdown()
        embeddedEngine = nil
    }

    func ensureDaemonAndRefresh() async {
        // Always host the native engine in-process inside Freefall.app so macOS TCC permissions
        // granted to Freefall (`dev.freefall.app`) directly apply to ScreenCaptureKit & Accessibility
        // instead of inheriting permissions from a stale external CLI/Terminal daemon.
        await startDaemon()
    }

    func refreshHealth() async {
        var changed = false
        do {
            let safety = try await EngineSocketRPC.call(method: "safety.status", timeoutSec: 1.0)
            let newRunning = true
            let newGuardActive = (safety["inputGuardActive"] as? Bool) ?? false
            let newInterrupted = (safety["interrupted"] as? Bool) ?? false
            let newReason = (safety["interruptionReason"] as? String) ?? ""
            let newConfirm: PendingConfirmInfo?
            if let cid = safety["pendingConfirmationId"] as? String, !cid.isEmpty {
                let cmsg = (safety["pendingConfirmationMessage"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                newConfirm = PendingConfirmInfo(
                    id: cid,
                    message: (cmsg?.isEmpty == false) ? cmsg! : "Approve pending desktop action? (\(cid))"
                )
            } else {
                newConfirm = nil
            }

            var newAX = accessibilityGranted
            var newScreen = screenRecordingGranted
            var newMic = microphoneGranted
            var newInputMon = inputMonitoringGranted
            if let perms = try? await EngineSocketRPC.call(
                method: "permissions.status", params: ["prompt": false], timeoutSec: 1.0)
            {
                newAX = (perms["accessibility"] as? Bool) ?? newAX
                newScreen = (perms["screenRecording"] as? Bool) ?? newScreen
                newMic = (perms["microphone"] as? Bool) ?? newMic
                newInputMon = (perms["inputMonitoring"] as? Bool) ?? newInputMon
            }

            if daemonRunning != newRunning { daemonRunning = newRunning; changed = true }
            if inputGuardActive != newGuardActive { inputGuardActive = newGuardActive; changed = true }
            if isInterrupted != newInterrupted { isInterrupted = newInterrupted; changed = true }
            if interruptReason != newReason { interruptReason = newReason; changed = true }
            if pendingConfirmation != newConfirm { pendingConfirmation = newConfirm; changed = true }
            if accessibilityGranted != newAX { accessibilityGranted = newAX; changed = true }
            if screenRecordingGranted != newScreen { screenRecordingGranted = newScreen; changed = true }
            if microphoneGranted != newMic { microphoneGranted = newMic; changed = true }
            if inputMonitoringGranted != newInputMon { inputMonitoringGranted = newInputMon; changed = true }
        } catch {
            if daemonRunning { daemonRunning = false; changed = true }
            if inputGuardActive { inputGuardActive = false; changed = true }
            if isInterrupted { isInterrupted = false; changed = true }
            if !interruptReason.isEmpty { interruptReason = ""; changed = true }
            if pendingConfirmation != nil { pendingConfirmation = nil; changed = true }
        }
        if changed {
            onStatusChanged?()
        }
    }

    func startDaemon() async {
        if embeddedEngine?.isRunning == true {
            await refreshHealth()
            return
        }

        let sock = PathResolver.socketPath()
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)

        // If a standalone external `freefall-engine` daemon (e.g. spawned from Terminal) is already
        // squatting on the socket, cleanly shut it down so Freefall.app can own the socket under
        // its own `dev.freefall.app` TCC identity.
        if let pong = try? await EngineSocketRPC.call(method: "ping", timeoutSec: 0.4),
            let remotePID = pong["pid"] as? Int,
            remotePID != myPID
        {
            _ = try? await EngineSocketRPC.call(method: "shutdown", timeoutSec: 1.5)
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 75_000_000)
                if (try? await EngineSocketRPC.call(method: "ping", timeoutSec: 0.2)) == nil {
                    break
                }
            }
        }

        let host = FreefallEngineHost { [weak self] in
            Task { @MainActor [weak self] in
                self?.embeddedEngine = nil
                await self?.refreshHealth()
            }
        }

        var started = false
        for attempt in 0..<5 {
            do {
                try host.startUnixSocket(path: sock)
                embeddedEngine = host
                wireEmbeddedVoiceEngine(host.voiceEngine)
                started = true
                break
            } catch {
                if attempt < 4 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                } else {
                    lastOutcomeSucceeded = false
                    lastOutcomeMessage = "Engine failed to bind socket: \(error.localizedDescription)"
                }
            }
        }
        if !started {
            host.stop()
        }
        await refreshHealth()
        onStatusChanged?()
    }

    func stopDaemon() async {
        if isRunning {
            stopGoal()
        }
        if let host = embeddedEngine {
            host.stop()
            embeddedEngine = nil
        } else {
            _ = try? await EngineSocketRPC.call(method: "shutdown", timeoutSec: 1.5)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        await refreshHealth()
        onStatusChanged?()
    }

    func promptPermissions() {
        Task {
            if !daemonRunning {
                await startDaemon()
            }
            let report = try? PermissionsChecker.status(prompt: true)
            if let report {
                if accessibilityGranted != report.accessibility { accessibilityGranted = report.accessibility }
                if screenRecordingGranted != report.screenRecording { screenRecordingGranted = report.screenRecording }
                if inputMonitoringGranted != report.inputMonitoring { inputMonitoringGranted = report.inputMonitoring }
                if !report.screenRecording,
                    let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                {
                    NSWorkspace.shared.open(url)
                } else if !report.accessibility,
                    let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                {
                    NSWorkspace.shared.open(url)
                } else if !report.inputMonitoring,
                    let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
                {
                    NSWorkspace.shared.open(url)
                }
            }
            await refreshHealth()
            onStatusChanged?()
        }
    }

    func openInputMonitoringSettings() {
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    func relaunchApp() {
        stopEmbeddedEngineForQuit()
        let bundlePath = Bundle.main.bundlePath
        let target: String
        if bundlePath.hasSuffix(".app") {
            target = bundlePath
        } else {
            target = CommandLine.arguments[0]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        if target.hasSuffix(".app") {
            proc.arguments = ["-c", "sleep 0.35 && /usr/bin/open -n \"$1\"", "_", target]
        } else {
            proc.arguments = ["-c", "sleep 0.35 && \"$1\" &", "_", target]
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        NSApp.terminate(nil)
    }

    func clearInterrupt() {
        Task {
            _ = try? await EngineSocketRPC.call(method: "safety.clear_interrupt", timeoutSec: 1.5)
            await refreshHealth()
        }
    }

    func emergencyRelease() {
        if isRunning {
            stopGoal()
        }
        Task {
            _ = try? await EngineSocketRPC.call(method: "input.release", timeoutSec: 1.5)
            _ = try? await EngineSocketRPC.call(method: "overlay.clear", timeoutSec: 1.5)
            await refreshHealth()
        }
    }

    func respondConfirmation(allow: Bool) {
        guard let conf = pendingConfirmation else { return }
        Task {
            _ = try? await EngineSocketRPC.call(
                method: "confirm.respond",
                params: ["id": conf.id, "approve": allow],
                timeoutSec: 2.0
            )
            await refreshHealth()
        }
    }

    /// Draws a temporary 3-second click-through highlight on the desktop so the user can immediately verify Freefall is alive.
    func testOverlayHighlight() {
        Task {
            if !daemonRunning {
                await startDaemon()
            }
            testHighlightActive = true
            let script = """
                circle 720,420,46 cyan id ff-test-ring
                label 720,486 cyan id ff-test-lbl : Freefall Overlay Active
                """
            _ = try? await EngineSocketRPC.call(
                method: "overlay.draw_dsl",
                params: ["script": script, "syncRender": true],
                timeoutSec: 2.0
            )
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            _ = try? await EngineSocketRPC.call(
                method: "overlay.clear", params: ["id": "ff-test-ring"], timeoutSec: 1.5)
            _ = try? await EngineSocketRPC.call(method: "overlay.clear", params: ["id": "ff-test-lbl"], timeoutSec: 1.5)
            testHighlightActive = false
        }
    }

    func runGoal() {
        let trimmed = goalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }

        let cli = PathResolver.cliScript()
        guard FileManager.default.fileExists(atPath: cli) else {
            lastOutcomeSucceeded = false
            lastOutcomeMessage = "CLI not built — run `npm run build` first."
            onStatusChanged?()
            return
        }

        activeGoal = trimmed
        goalText = ""
        isRunning = true
        embeddedEngine?.voiceEngine.setGoalRunning(true)
        lastOutcomeMessage = nil
        steps = []
        currentStep = 1
        maxSteps = nil
        currentActionLabel = "Starting…"
        stdoutLineBuffer = ""
        onStatusChanged?()

        let proc = Process()
        let nodeBin = PathResolver.nodeBinary()
        var args: [String] = []
        if nodeBin == "/usr/bin/env" {
            args.append("node")
        }
        args.append(contentsOf: [
            cli,
            "run",
            "--stream-events",
            "--backend",
            backendChoice.rawValue
        ])
        args.append(contentsOf: modelPreset.cliArgs())
        if verifyFinish {
            args.append("--verify-finish")
        }
        args.append("--")
        args.append(trimmed)

        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: PathResolver.repoRoot())

        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = (env["PATH"] ?? "").isEmpty ? extraPaths : "\(extraPaths):\(env["PATH"]!)"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            if let chunk = String(data: data, encoding: .utf8) {
                Task { @MainActor [weak self] in
                    self?.consumeStdoutChunk(chunk)
                }
            }
        }

        let stderrAcc = StderrAccumulator()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            if let s = String(data: data, encoding: .utf8) {
                stderrAcc.append(s)
            }
        }

        proc.terminationHandler = { [weak self] finishedProc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let errText = stderrAcc.snapshot()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.stdoutLineBuffer.isEmpty {
                    self.handleStreamLine(self.stdoutLineBuffer)
                    self.stdoutLineBuffer = ""
                }
                let wasRunning = self.isRunning
                self.isRunning = false
                self.embeddedEngine?.voiceEngine.setGoalRunning(false)
                self.runnerProcess = nil
                if wasRunning && self.lastOutcomeMessage == nil {
                    if finishedProc.terminationStatus == 0 {
                        self.lastOutcomeSucceeded = true
                        self.lastOutcomeMessage = "Done."
                    } else {
                        self.lastOutcomeSucceeded = false
                        self.lastOutcomeMessage = errText.isEmpty ? "Stopped." : String(errText.prefix(160))
                    }
                }
                for idx in self.steps.indices {
                    self.steps[idx].isDone = true
                }
                self.onStatusChanged?()
                await self.refreshHealth()
            }
        }

        do {
            runnerProcess = proc
            try proc.run()
        } catch {
            isRunning = false
            runnerProcess = nil
            lastOutcomeSucceeded = false
            lastOutcomeMessage = "Could not launch runner: \(error.localizedDescription)"
            onStatusChanged?()
        }
    }

    func stopGoal() {
        guard let proc = runnerProcess else {
            isRunning = false
            return
        }
        proc.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
            if proc.isRunning {
                proc.terminate()
            }
        }
        isRunning = false
        embeddedEngine?.voiceEngine.setGoalRunning(false)
        lastOutcomeSucceeded = false
        lastOutcomeMessage = "Stopped."
        onStatusChanged?()
        let pendingCid = pendingConfirmation?.id
        Task {
            if let cid = pendingCid {
                _ = try? await EngineSocketRPC.call(
                    method: "confirm.respond",
                    params: ["id": cid, "approve": false],
                    timeoutSec: 1.0
                )
            }
            _ = try? await EngineSocketRPC.call(method: "input.release", timeoutSec: 1.0)
            _ = try? await EngineSocketRPC.call(method: "overlay.clear", params: ["id": "ff-hud-ring"], timeoutSec: 1.0)
        }
    }

    private func consumeStdoutChunk(_ chunk: String) {
        stdoutLineBuffer += chunk
        while let nl = stdoutLineBuffer.firstIndex(of: "\n") {
            let line = String(stdoutLineBuffer[..<nl])
            stdoutLineBuffer.removeSubrange(...nl)
            handleStreamLine(line)
        }
    }

    private func handleStreamLine(_ rawLine: String) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let data = trimmed.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = obj["type"] as? String
        else {
            return
        }
        if let maxS = obj["maxSteps"] as? Int {
            maxSteps = maxS
        }
        if let maxDur = obj["maxDurationMs"] as? Int {
            maxDurationMs = maxDur
        }
        if let step = obj["step"] as? Int {
            currentStep = step
        }
        switch type {
        case "start":
            currentActionLabel = "Planning steps…"
        case "step_start":
            if let lbl = obj["label"] as? String, !lbl.isEmpty {
                currentActionLabel = lbl
            }
        case "approval_needed":
            if let lbl = obj["label"] as? String, !lbl.isEmpty {
                currentActionLabel = "Approval needed: \(lbl)"
            } else {
                currentActionLabel = "Waiting for approval…"
            }
            Task { @MainActor [weak self] in
                await self?.refreshHealth()
                try? await Task.sleep(nanoseconds: 120_000_000)
                await self?.refreshHealth()
            }
        case "action":
            if let lbl = obj["label"] as? String, !lbl.isEmpty {
                currentActionLabel = lbl
                for idx in steps.indices {
                    steps[idx].isDone = true
                }
                steps.append(HUDTimelineStep(step: currentStep, label: lbl, timestamp: Date(), isDone: false))
                if steps.count > 12 {
                    steps.removeFirst(steps.count - 12)
                }
            }
        case "done":
            let completed = (obj["completed"] as? Bool) ?? false
            let summary = (obj["summary"] as? String) ?? (completed ? "Done." : "Did not finish.")
            for idx in steps.indices {
                steps[idx].isDone = true
            }
            lastOutcomeSucceeded = completed
            lastOutcomeMessage = String(summary.prefix(160))
            currentActionLabel = completed ? "Done" : "Stopped"
            isRunning = false
            embeddedEngine?.voiceEngine.setGoalRunning(false)
        default:
            break
        }
        onStatusChanged?()
    }

    // MARK: - Live Voice-to-Text Integration (Zero-IPC In-Process Bridge)

    private func wireEmbeddedVoiceEngine(_ voice: VoiceEngine) {
        voiceBackendLabel = voice.backendDescription
        voice.onStatusUpdate = { [weak self] snap in
            DispatchQueue.main.async { [weak self] in
                self?.applyVoiceSnapshot(snap)
            }
        }
        voice.onStopGoalRequested = { [weak self] raw in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isRunning {
                    self.stopGoal()
                    self.lastOutcomeSucceeded = false
                    self.lastOutcomeMessage = "Stopped by voice (\"\(raw)\")."
                }
            }
        }
        voice.onAgentGoalDispatched = { [weak self] spokenGoal, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let trimmed = spokenGoal.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if self.isRunning {
                    self.goalText = trimmed
                    self.voiceLastReaction = "Drafted for next run: \(trimmed)"
                } else {
                    self.goalText = trimmed
                    self.runGoal()
                }
            }
        }
        // Background pre-warm so the very first mic click / hotkey starts in ~1-5 ms!
        Task(priority: .utility) { [weak voice] in
            _ = try? await voice?.warmup(locale: "en_US")
        }
    }

    private func applyVoiceSnapshot(_ snap: VoiceStatusSnapshot) {
        // Push high-frequency meter updates into isolated VoiceMeterState (zero main-HUD invalidation)
        if abs(voiceMeter.audioLevel - snap.audioLevel) >= 0.015
            || (snap.audioLevel == 0.0 && voiceMeter.audioLevel != 0.0)
        {
            voiceMeter.audioLevel = snap.audioLevel
        }
        if voiceMeter.speechActive != snap.speechActive {
            voiceMeter.speechActive = snap.speechActive
        }

        // Only mutate @Published properties on FreefallViewModel when values actually changed!
        let listeningChanged = (voiceListening != snap.listening)
        if listeningChanged { voiceListening = snap.listening }
        if voiceWarmedUp != snap.warmedUp { voiceWarmedUp = snap.warmedUp }
        if voiceBackendLabel != snap.backend { voiceBackendLabel = snap.backend }
        if voiceMode != snap.mode { voiceMode = snap.mode }
        if voiceConfirmedText != snap.confirmedText { voiceConfirmedText = snap.confirmedText }
        if voiceVolatileText != snap.volatileText { voiceVolatileText = snap.volatileText }
        if voiceLastFinalText != snap.lastFinalText { voiceLastFinalText = snap.lastFinalText }
        if microphoneGranted != snap.microphoneGranted { microphoneGranted = snap.microphoneGranted }

        let newIntentSummary: String
        let newIntentTier: VoiceIntentTier
        if let intent = snap.activeIntent, intent.kind != .none {
            newIntentSummary = intent.summary
            newIntentTier = intent.tier
        } else {
            newIntentSummary = ""
            newIntentTier = .none
        }
        if voiceIntentSummary != newIntentSummary { voiceIntentSummary = newIntentSummary }
        if voiceIntentTier != newIntentTier { voiceIntentTier = newIntentTier }
        if voiceLastReaction != snap.lastReactionMessage { voiceLastReaction = snap.lastReactionMessage }

        // Build crisp human-readable latency badge (only when real speech latency was recorded)
        var parts: [String] = []
        if let fp = snap.lastLatency.speechOnsetToFirstPartialMs {
            parts.append("\(Int(fp.rounded()))ms 1st")
        }
        if let fin = snap.lastLatency.speechEndToFinalMs {
            parts.append("\(Int(fin.rounded()))ms fin")
        } else if let rd = snap.lastLatency.reactionDispatchMs {
            parts.append("\(String(format: "%.1f", rd))ms act")
        }
        let newBadge = parts.isEmpty ? nil : parts.joined(separator: " · ")
        if voiceLatencyBadge != newBadge { voiceLatencyBadge = newBadge }

        if let err = snap.error, !err.isEmpty {
            if lastReportedVoiceError != err {
                lastReportedVoiceError = err
                lastOutcomeSucceeded = false
                lastOutcomeMessage = err
            }
        } else if lastReportedVoiceError != nil {
            lastReportedVoiceError = nil
        }

        if listeningChanged {
            onStatusChanged?()
        }
    }

    func toggleVoiceListening() {
        Task {
            if voiceListening {
                await stopVoiceListening(finalize: false)
            } else {
                await startVoiceListening(continuous: true)
            }
        }
    }

    func setVoiceMode(_ mode: VoiceListenMode) {
        if voiceMode != mode {
            voiceMode = mode
        }
        if let voice = embeddedEngine?.voiceEngine, voiceListening {
            let snap = voice.setMode(mode)
            applyVoiceSnapshot(snap)
        }
    }

    func startVoiceListening(continuous: Bool = true) async {
        // Yield focus back to the user's active workspace app if Freefall happened to be frontmost,
        // so Direct Dictate, `type`, `undo`, and `click <button>` target the user's app instead of our HUD!
        onRestoreExternalFocusForVoice?()
        if embeddedEngine == nil || !daemonRunning {
            await startDaemon()
        }
        guard let voice = embeddedEngine?.voiceEngine else { return }
        let opts = VoiceStartOptions(
            mode: voiceMode,
            locale: "en_US",
            autoEndpointMs: 700,
            partialReact: true,
            continuous: continuous,
            spokenFeedback: voiceSpokenFeedback,
            speculativeFirstPartial: true
        )
        do {
            let snap = try await voice.start(options: opts)
            applyVoiceSnapshot(snap)
        } catch {
            lastOutcomeSucceeded = false
            lastOutcomeMessage = error.localizedDescription
            microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            if !microphoneGranted,
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            {
                NSWorkspace.shared.open(url)
            }
            onStatusChanged?()
        }
    }

    func stopVoiceListening(finalize: Bool = false) async {
        guard let voice = embeddedEngine?.voiceEngine else { return }
        let snap = await voice.stop(finalize: finalize)
        applyVoiceSnapshot(snap)
    }

    func warmupVoice() {
        Task {
            if !daemonRunning {
                await startDaemon()
            }
            if let res = try? await embeddedEngine?.voiceEngine.warmup(locale: "en_US"),
                let ms = res["warmupMs"] as? Double
            {
                voiceWarmedUp = true
                lastOutcomeSucceeded = true
                lastOutcomeMessage = "Voice Neural Engine warmed in \(Int(ms.rounded())) ms."
                onStatusChanged?()
            }
        }
    }
}
