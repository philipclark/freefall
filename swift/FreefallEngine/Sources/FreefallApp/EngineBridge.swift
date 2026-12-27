import Foundation
import AppKit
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
           let img = NSImage(contentsOf: resURL) {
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

    static func call(method: String, params: [String: Any] = [:], timeoutSec: Double = 2.0) async throws -> [String: Any] {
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

        var tv = timeval(tv_sec: Int(timeoutSec), tv_usec: Int32((timeoutSec.truncatingRemainder(dividingBy: 1.0)) * 1_000_000))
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

@MainActor
final class FreefallViewModel: ObservableObject {
    @Published var daemonRunning = false
    @Published var accessibilityGranted = true
    @Published var screenRecordingGranted = true
    @Published var isInterrupted = false
    @Published var interruptReason = ""
    @Published var pendingConfirmation: PendingConfirmInfo? = nil

    @Published var goalText = ""
    @Published var activeGoal = ""
    @Published var isRunning = false
    @Published var currentActionLabel = "Ready"
    @Published var currentStep = 0
    @Published var maxSteps = 40
    @Published var steps: [HUDTimelineStep] = []
    @Published var lastOutcomeMessage: String? = nil
    @Published var lastOutcomeSucceeded = true

    @Published var showStepsDrawer = false
    @Published var showDiagnostics = false
    @Published var backendChoice: BackendChoice = .auto
    @Published var verifyFinish = true
    @Published var testHighlightActive = false

    var onStatusChanged: (() -> Void)?

    private var embeddedEngine: FreefallEngineHost?
    private var pollTimer: Timer?
    private var runnerProcess: Process?
    private var stdoutLineBuffer = ""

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
        if isRunning { return "Freefall · Working" }
        if missingPermissions { return "Freefall · Setup Needed" }
        return daemonRunning ? "Freefall · Ready" : "Freefall · Offline"
    }

    func startPolling() {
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
            let newInterrupted = (safety["interrupted"] as? Bool) ?? false
            let newReason = (safety["interruptionReason"] as? String) ?? ""
            let newConfirm: PendingConfirmInfo?
            if let cid = safety["pendingConfirmationId"] as? String, !cid.isEmpty {
                newConfirm = PendingConfirmInfo(id: cid, message: "Approve pending desktop action? (\(cid))")
            } else {
                newConfirm = nil
            }

            var newAX = accessibilityGranted
            var newScreen = screenRecordingGranted
            if let perms = try? await EngineSocketRPC.call(method: "permissions.status", params: ["prompt": false], timeoutSec: 1.0) {
                newAX = (perms["accessibility"] as? Bool) ?? newAX
                newScreen = (perms["screenRecording"] as? Bool) ?? newScreen
            }

            if daemonRunning != newRunning { daemonRunning = newRunning; changed = true }
            if isInterrupted != newInterrupted { isInterrupted = newInterrupted; changed = true }
            if interruptReason != newReason { interruptReason = newReason; changed = true }
            if pendingConfirmation != newConfirm { pendingConfirmation = newConfirm; changed = true }
            if accessibilityGranted != newAX { accessibilityGranted = newAX; changed = true }
            if screenRecordingGranted != newScreen { screenRecordingGranted = newScreen; changed = true }
        } catch {
            if daemonRunning { daemonRunning = false; changed = true }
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
           remotePID != myPID {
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
                if !report.screenRecording,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                } else if !report.accessibility,
                          let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            await refreshHealth()
            onStatusChanged?()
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
            _ = try? await EngineSocketRPC.call(method: "overlay.clear", params: ["id": "ff-test-ring"], timeoutSec: 1.5)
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
        lastOutcomeMessage = nil
        steps = []
        currentStep = 1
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
        lastOutcomeSucceeded = false
        lastOutcomeMessage = "Stopped."
        onStatusChanged?()
        Task {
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
              let type = obj["type"] as? String else {
            return
        }
        if let maxS = obj["maxSteps"] as? Int {
            maxSteps = maxS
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
        default:
            break
        }
        onStatusChanged?()
    }
}
