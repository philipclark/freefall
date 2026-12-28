import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import FreefallCore
import Speech

// MARK: - Public Voice Types

public struct VoiceStartOptions: Sendable {
    public var mode: VoiceListenMode
    public var locale: String
    public var autoEndpointMs: Int
    public var partialReact: Bool
    public var continuous: Bool
    public var spokenFeedback: Bool
    public var speculativeFirstPartial: Bool

    public init(
        mode: VoiceListenMode = .liveReact,
        locale: String = "en_US",
        autoEndpointMs: Int = 700,
        partialReact: Bool = true,
        continuous: Bool = true,
        spokenFeedback: Bool = false,
        speculativeFirstPartial: Bool = true
    ) {
        self.mode = mode
        self.locale = locale
        self.autoEndpointMs = max(140, min(3000, autoEndpointMs))
        self.partialReact = partialReact
        self.continuous = continuous
        self.spokenFeedback = spokenFeedback
        self.speculativeFirstPartial = speculativeFirstPartial
    }
}

public struct VoiceStatusSnapshot: Codable, Equatable, Sendable {
    public let listening: Bool
    public let warmedUp: Bool
    public let backend: String
    public let mode: VoiceListenMode
    public let locale: String
    public let audioLevel: Double
    public let speechActive: Bool
    public let confirmedText: String
    public let volatileText: String
    public let fullText: String
    public let lastFinalText: String?
    public let activeIntent: VoiceIntent?
    public let lastReactionMessage: String?
    public let lastLatency: VoiceLatencyMetrics
    public let latestSeq: UInt64
    public let utteranceId: UInt64
    public let microphoneGranted: Bool
    public let speechGranted: Bool
    public let isSpeaking: Bool
    public let spokenFeedbackEnabled: Bool
    public let error: String?
}

public struct VoiceBenchmarkClipResult: Codable, Sendable {
    public let clipName: String
    public let audioDurationMs: Double
    public let acousticOnsetMs: Double
    public let acousticOffsetMs: Double
    public let startToListeningMs: Double
    public let frameDispatchP50Ms: Double
    public let frameDispatchP95Ms: Double
    public let speechOnsetToFirstPartialMs: Double?
    public let speechEndToFinalMs: Double
    public let interpretMs: Double
    public let partialToInterruptMs: Double?
    public let onsetToInterruptMs: Double?
    public let reactionDispatchMs: Double?
    public let endToReactionMs: Double?
    public let usedSpeculativeFirstPartial: Bool
    public let firstPartialText: String
    public let finalText: String
    public let intentKind: String
    public let intentTier: String
    public let reactionExecuted: Bool
    public let reactionMessage: String?
    public let renderedGenerationDelta: UInt64
}

// MARK: - Monotonic Clock Helper

@inline(__always)
private func voiceNowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

// MARK: - Optional Native Low-Latency TTS with Instant Barge-In

public final class VoiceSpeaker: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var _isSpeaking = false
    private let preferredVoice: AVSpeechSynthesisVoice?

    public override init() {
        let enVoices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        self.preferredVoice =
            enVoices.first(where: { $0.quality == .premium })
            ?? enVoices.first(where: { $0.quality == .enhanced })
            ?? AVSpeechSynthesisVoice(language: "en-US")
        super.init()
        synthesizer.delegate = self
    }

    public var isSpeaking: Bool {
        lock.withLock { _isSpeaking }
    }

    public func speak(_ text: String, rate: Float? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
            let utt = AVSpeechUtterance(string: trimmed)
            utt.voice = self.preferredVoice
            // Crisp, natural speaking rate slightly brisker than default for responsive feedback
            utt.rate = rate ?? (AVSpeechUtteranceDefaultSpeechRate * 1.08)
            utt.preUtteranceDelay = 0.0
            utt.postUtteranceDelay = 0.0
            self.lock.withLock { self._isSpeaking = true }
            self.synthesizer.speak(utt)
        }
    }

    public func stopImmediately() {
        let wasSpeaking = lock.withLock { () -> Bool in
            let s = _isSpeaking
            _isSpeaking = false
            return s
        }
        guard wasSpeaking else { return }
        DispatchQueue.main.async { [weak self] in
            self?.synthesizer.stopSpeaking(at: .immediate)
        }
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        lock.withLock { _isSpeaking = false }
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        lock.withLock { _isSpeaking = false }
    }
}

// MARK: - macOS 26 Pre-Warmed Dual-Path Standby Analyzer Pool

@available(macOS 26, *)
private struct PreparedPrimaryAnalyzer: @unchecked Sendable {
    let transcriber: DictationTranscriber
    let analyzer: SpeechAnalyzer
    let locale: Locale
}

@available(macOS 26, *)
private struct PreparedSpeculativeAnalyzer: @unchecked Sendable {
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let locale: Locale
}

@available(macOS 26, *)
private actor StandbyAnalyzerPool {
    private let pcmFormat: AVAudioFormat
    private var resolvedLocale: Locale?
    private var primaryStandbys: [PreparedPrimaryAnalyzer] = []
    private var speculativeStandbys: [PreparedSpeculativeAnalyzer] = []
    private let targetPoolDepth = 3
    private var xpcStreamPrimed = false
    private var inFlightPrimaryTasks: [UUID: Task<PreparedPrimaryAnalyzer?, Never>] = [:]
    private var inFlightSpeculativeTasks: [UUID: Task<PreparedSpeculativeAnalyzer?, Never>] = [:]
    private var isWarmed = false
    private var lastWarmupMs: Double = 0

    private static let freefallVocabulary: [String] = [
        "Freefall", "Safari", "Finder", "Terminal", "Chrome", "Cursor", "Xcode", "Slack", "Notes",
        "scroll down", "scroll up", "scroll left", "scroll right", "page down", "page up",
        "clear annotations", "clear screen", "highlight here", "release keys", "stop listening",
        "allow once", "approve", "deny", "Mission Control", "Show Desktop", "Spotlight",
        "click export", "click submit", "click save", "double click", "right click", "undo", "type"
    ]

    init() {
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        )!
    }

    func audioFormat() -> AVAudioFormat {
        pcmFormat
    }

    func warmedState() -> (warmed: Bool, warmupMs: Double, localeId: String) {
        (isWarmed, lastWarmupMs, resolvedLocale?.identifier ?? "en_US")
    }

    private nonisolated static func makeAnalysisContext() -> AnalysisContext {
        let ctx = AnalysisContext()
        ctx.contextualStrings[.general] = freefallVocabulary
        return ctx
    }

    private func resolveAndReserveLocale(_ rawId: String) async throws -> Locale {
        if let cached = resolvedLocale,
            cached.identifier.replacingOccurrences(of: "-", with: "_") == rawId.replacingOccurrences(of: "-", with: "_")
        {
            return cached
        }
        let target = Locale(identifier: rawId)
        let loc: Locale
        if let dtLoc = await DictationTranscriber.supportedLocale(equivalentTo: target) {
            loc = dtLoc
        } else if let stLoc = await SpeechTranscriber.supportedLocale(equivalentTo: target) {
            loc = stLoc
        } else {
            loc = Locale(identifier: "en_US")
        }
        _ = try? await AssetInventory.reserve(locale: loc)
        resolvedLocale = loc
        return loc
    }

    /// Runs completely outside actor isolation so replenishing never blocks `takePrimary()` / `takeSpeculative()`!
    private nonisolated static func buildPrimaryOffActor(locale: Locale, format: AVAudioFormat) async throws
        -> PreparedPrimaryAnalyzer
    {
        let dt = DictationTranscriber(
            locale: locale,
            contentHints: [.shortForm],
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: []
        )
        let opts = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        let analyzer = SpeechAnalyzer(modules: [dt], options: opts)
        try? await analyzer.setContext(makeAnalysisContext())
        try await analyzer.prepareToAnalyze(in: format)
        return PreparedPrimaryAnalyzer(transcriber: dt, analyzer: analyzer, locale: locale)
    }

    private nonisolated static func buildSpeculativeOffActor(locale: Locale, format: AVAudioFormat) async throws
        -> PreparedSpeculativeAnalyzer
    {
        let st = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
        let opts = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        let analyzer = SpeechAnalyzer(modules: [st], options: opts)
        try? await analyzer.setContext(makeAnalysisContext())
        try await analyzer.prepareToAnalyze(in: format)
        return PreparedSpeculativeAnalyzer(transcriber: st, analyzer: analyzer, locale: locale)
    }

    /// Pre-warms Neural Engine models, primes Apple's speechd XPC stream once,
    /// and populates a 3-slot standby pool for BOTH paths in parallel.
    func warmup(localeId: String) async throws -> Double {
        let t0 = voiceNowMs()
        let loc = try await resolveAndReserveLocale(localeId)
        let fmt = pcmFormat

        // Prime speechd XPC streaming pipeline once during warmup so the VERY FIRST real
        // voice.start() never pays the ~170ms one-time XPC stream connection setup cost!
        if !xpcStreamPrimed {
            let prime = try await Self.buildPrimaryOffActor(locale: loc, format: fmt)
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
            try await prime.analyzer.start(inputSequence: stream)
            if let sil = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 320) {
                sil.frameLength = 320
                if let ptr = sil.int16ChannelData?[0] {
                    memset(ptr, 0, 320 * MemoryLayout<Int16>.size)
                }
                cont.yield(AnalyzerInput(buffer: sil))
            }
            cont.finish()
            await prime.analyzer.cancelAndFinishNow()
            xpcStreamPrimed = true
        }

        let needP = max(0, targetPoolDepth - primaryStandbys.count)
        let needS = max(0, targetPoolDepth - speculativeStandbys.count)

        if needP > 0 || needS > 0 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<needP {
                    group.addTask(priority: .userInitiated) {
                        let built = try await Self.buildPrimaryOffActor(locale: loc, format: fmt)
                        await self.depositPrimary(built)
                    }
                }
                for _ in 0..<needS {
                    group.addTask(priority: .userInitiated) {
                        if let built = try? await Self.buildSpeculativeOffActor(locale: loc, format: fmt) {
                            await self.depositSpeculative(built)
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        let elapsed = voiceNowMs() - t0
        isWarmed = true
        lastWarmupMs = elapsed
        return elapsed
    }

    private func depositPrimary(_ item: PreparedPrimaryAnalyzer) {
        if primaryStandbys.count < targetPoolDepth {
            primaryStandbys.append(item)
        }
    }

    private func depositSpeculative(_ item: PreparedSpeculativeAnalyzer) {
        if speculativeStandbys.count < targetPoolDepth {
            speculativeStandbys.append(item)
        }
    }

    /// Acquires a pre-prepared primary `DictationTranscriber` analyzer in ~0.03 ms without waiting on replenishment.
    /// If rapid bursts ever drain the pool, coalesces onto an already-in-flight build task instead of starting from scratch!
    func takePrimary(localeId: String) async throws -> PreparedPrimaryAnalyzer {
        let loc = try await resolveAndReserveLocale(localeId)
        let taken: PreparedPrimaryAnalyzer
        if let idx = primaryStandbys.firstIndex(where: { $0.locale.identifier == loc.identifier }) {
            taken = primaryStandbys.remove(at: idx)
        } else if let (taskId, existingTask) = inFlightPrimaryTasks.first {
            inFlightPrimaryTasks.removeValue(forKey: taskId)
            if let built = await existingTask.value, built.locale.identifier == loc.identifier {
                taken = built
            } else {
                taken = try await Self.buildPrimaryOffActor(locale: loc, format: pcmFormat)
            }
            isWarmed = true
        } else {
            taken = try await Self.buildPrimaryOffActor(locale: loc, format: pcmFormat)
            isWarmed = true
        }
        schedulePrimaryReplenish(locale: loc)
        return taken
    }

    /// Acquires a pre-prepared speculative `SpeechTranscriber(.fastResults)` analyzer in ~0.03 ms.
    func takeSpeculative(localeId: String) async throws -> PreparedSpeculativeAnalyzer {
        let loc = try await resolveAndReserveLocale(localeId)
        let taken: PreparedSpeculativeAnalyzer
        if let idx = speculativeStandbys.firstIndex(where: { $0.locale.identifier == loc.identifier }) {
            taken = speculativeStandbys.remove(at: idx)
        } else if let (taskId, existingTask) = inFlightSpeculativeTasks.first {
            inFlightSpeculativeTasks.removeValue(forKey: taskId)
            if let built = await existingTask.value, built.locale.identifier == loc.identifier {
                taken = built
            } else {
                taken = try await Self.buildSpeculativeOffActor(locale: loc, format: pcmFormat)
            }
            isWarmed = true
        } else {
            taken = try await Self.buildSpeculativeOffActor(locale: loc, format: pcmFormat)
            isWarmed = true
        }
        scheduleSpeculativeReplenish(locale: loc)
        return taken
    }

    private func schedulePrimaryReplenish(locale: Locale) {
        let deficit = targetPoolDepth - (primaryStandbys.count + inFlightPrimaryTasks.count)
        guard deficit > 0 else { return }
        let fmt = pcmFormat
        for _ in 0..<deficit {
            let taskId = UUID()
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> PreparedPrimaryAnalyzer? in
                let built = try? await Self.buildPrimaryOffActor(locale: locale, format: fmt)
                await self?.finishPrimaryBuild(taskId: taskId, built: built)
                return built
            }
            inFlightPrimaryTasks[taskId] = task
        }
    }

    private func finishPrimaryBuild(taskId: UUID, built: PreparedPrimaryAnalyzer?) {
        // Only deposit if not already claimed by a coalescing `takePrimary` caller!
        guard inFlightPrimaryTasks.removeValue(forKey: taskId) != nil else { return }
        if let b = built, primaryStandbys.count < targetPoolDepth {
            primaryStandbys.append(b)
        }
    }

    private func scheduleSpeculativeReplenish(locale: Locale) {
        let deficit = targetPoolDepth - (speculativeStandbys.count + inFlightSpeculativeTasks.count)
        guard deficit > 0 else { return }
        let fmt = pcmFormat
        for _ in 0..<deficit {
            let taskId = UUID()
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> PreparedSpeculativeAnalyzer? in
                let built = try? await Self.buildSpeculativeOffActor(locale: locale, format: fmt)
                await self?.finishSpeculativeBuild(taskId: taskId, built: built)
                return built
            }
            inFlightSpeculativeTasks[taskId] = task
        }
    }

    private func finishSpeculativeBuild(taskId: UUID, built: PreparedSpeculativeAnalyzer?) {
        guard inFlightSpeculativeTasks.removeValue(forKey: taskId) != nil else { return }
        if let b = built, speculativeStandbys.count < targetPoolDepth {
            speculativeStandbys.append(b)
        }
    }
}

// MARK: - Core VoiceEngine

/// Ultra-low-latency on-device Voice-to-Text + Live Interpretation & Reaction Engine for Freefall.
///
/// Architecture:
/// - **Path A (Primary Continuous Stream)**: Pre-warmed macOS 26 `SpeechAnalyzer` + `DictationTranscriber`
///   (`.volatileResults`, `.frequentFinalization`, `.shortForm`, `modelRetention: .processLifetime`) for smooth
///   word-by-word streaming and ~15–20 ms finalization.
/// - **Path B (Speculative First-Word Accelerator)**: Pre-warmed `SpeechTranscriber(.fastResults)` burst fired
///   ~240 ms after acoustic speech onset (if Path A hasn't emitted yet), delivering first partial words and
///   barge-in safety interrupts (`"stop"`, `"pause"`, `"cancel"`) in ~280–340 ms from speech onset!
/// - **Path C (macOS 14–15 Fallback)**: `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`.
public final class VoiceEngine: @unchecked Sendable {
    private let inputEngine: DesktopInputEngine
    private let overlayManager: DrawingOverlayManager
    private let axEngine: AccessibilityEngine
    private let inputGuard: InputGuard
    public let speaker = VoiceSpeaker()

    private let lock = NSLock()
    private let reactionQueue = DispatchQueue(label: "dev.freefall.voice.reaction", qos: .userInteractive)
    private let pcmFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )!

    // macOS 26 pre-warmed pool (type-erased storage for availability compatibility)
    private let standbyPoolBox: Any?

    // Live audio capture state
    private var audioEngine: AVAudioEngine?
    private var audioConverter: AVAudioConverter?
    private var sessionToken: UInt64 = 0

    // macOS 26 active analyzer handle (stored as Any for @available compatibility)
    private var activeAnalyzerBox: Any?
    private var activeContinuationBox: Any?
    private var activeReaderTask: Task<Void, Never>?

    // Fallback macOS 14-15 SFSpeechRecognizer state
    private var sfRecognizer: SFSpeechRecognizer?
    private var sfRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfTask: SFSpeechRecognitionTask?

    // Live session & utterance state (protected by `lock`)
    private var listening = false
    private var warmedUp = false
    private var options = VoiceStartOptions()
    private var audioLevel: Double = 0.0
    private var speechActive = false
    private var confirmedText = ""
    private var volatileText = ""
    private var lastFinalText: String?
    private var activeIntent: VoiceIntent?
    private var lastReactionMessage: String?
    private var lastError: String?
    private var lastLatency = VoiceLatencyMetrics()
    private var eventSeq: UInt64 = 0
    private var utteranceId: UInt64 = 0
    private var events: [VoiceEvent] = []
    private var externalGoalRunning = false
    private var recentUtterances: [String] = []

    // VAD + ring buffer + speculative burst state (protected by `lock`)
    private var noiseFloor: Double = 0.0025
    private var preRollRing: [Int16] = []
    private let preRollMaxSamples = 1600  // 100 ms @ 16 kHz
    private var utterancePCM: [Int16] = []
    private var pendingPostFinalizeBuffers: [AVAudioPCMBuffer] = []
    private var utteranceSpeechOnsetWallMs: Double?
    private var utteranceFirstPartialWallMs: Double?
    private var utteranceAmbientMinRms: Double = 1.0
    private var utterancePrimaryEmitted = false
    // 0 = not fired, 1 = stage-1 fired (~240ms), 2 = stage-2 retry fired (~340ms)
    private var utteranceSpeculativeStage = 0
    private var utterancePartialReactionFired = false
    private var utteranceFinalizing = false
    private var utteranceSpeculativeWarmedAX = false
    private var trailingSilenceSamples: Int = 0
    private var speechSamplesInUtterance: Int = 0
    private var consecutiveSpeechFrames: Int = 0
    private var lastAudioLevelNotifyMs: Double = 0
    private var cachedLastSpeechEndWallMs: Double?
    private var audioTapFrameCount: UInt64 = 0

    // Direct zero-IPC callbacks for Freefall.app HUD
    public var onStatusUpdate: ((VoiceStatusSnapshot) -> Void)?
    public var onVoiceEvent: ((VoiceEvent) -> Void)?
    public var onStopGoalRequested: ((String) -> Void)?
    public var onAgentGoalDispatched: ((String, Bool) -> Void)?

    init(
        inputEngine: DesktopInputEngine,
        overlayManager: DrawingOverlayManager,
        axEngine: AccessibilityEngine,
        inputGuard: InputGuard
    ) {
        self.inputEngine = inputEngine
        self.overlayManager = overlayManager
        self.axEngine = axEngine
        self.inputGuard = inputGuard
        if #available(macOS 26, *) {
            self.standbyPoolBox = StandbyAnalyzerPool()
        } else {
            self.standbyPoolBox = nil
        }
    }

    public var backendDescription: String {
        if #available(macOS 26, *) {
            return "Apple Neural Engine (macOS 26 DictationTranscriber + Speculative FastBurst)"
        } else {
            return "Apple On-Device SFSpeechRecognizer"
        }
    }

    public func setGoalRunning(_ running: Bool) {
        lock.withLock {
            externalGoalRunning = running
        }
    }

    // MARK: - Warmup

    @discardableResult
    public func warmup(locale: String = "en_US") async throws -> [String: Any] {
        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            let ms = try await pool.warmup(localeId: locale)
            let state = await pool.warmedState()
            lock.withLock {
                warmedUp = state.warmed
                lastLatency.warmupMs = round3(ms)
                lastError = nil
            }
            notifyStatus()
            return [
                "ok": true,
                "warmedUp": true,
                "warmupMs": round3(ms),
                "backend": backendDescription,
                "locale": state.localeId
            ]
        } else {
            let t0 = voiceNowMs()
            let rec = SFSpeechRecognizer(locale: Locale(identifier: locale))
            let ok = rec?.isAvailable ?? false
            let ms = voiceNowMs() - t0
            lock.withLock {
                warmedUp = ok
                lastLatency.warmupMs = round3(ms)
            }
            notifyStatus()
            return [
                "ok": ok,
                "warmedUp": ok,
                "warmupMs": round3(ms),
                "backend": backendDescription,
                "locale": locale
            ]
        }
    }

    // MARK: - Start / Stop Live Microphone Listening

    public func start(options opts: VoiceStartOptions = VoiceStartOptions()) async throws -> VoiceStatusSnapshot {
        // Ensure microphone permission is granted
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            let granted = await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            }
            if !granted {
                let errMsg =
                    "Microphone permission denied. Grant Microphone access to Freefall in System Settings -> Privacy & Security -> Microphone."
                lock.withLock { lastError = errMsg }
                notifyStatus()
                throw NSError(domain: "FreefallVoice", code: 403, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }
        } else if micStatus != .authorized {
            let errMsg =
                "Microphone permission not granted. Enable Microphone for Freefall in System Settings -> Privacy & Security -> Microphone."
            lock.withLock { lastError = errMsg }
            notifyStatus()
            throw NSError(domain: "FreefallVoice", code: 403, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        // Cleanly stop any prior session first without dispatching half-spoken fragments
        if lock.withLock({ listening }) {
            _ = await stop(finalize: false)
        }

        let tStart = voiceNowMs()
        let newToken: UInt64 = lock.withLock {
            sessionToken &+= 1
            options = opts
            confirmedText = ""
            volatileText = ""
            lastFinalText = nil
            activeIntent = nil
            lastReactionMessage = nil
            lastError = nil
            lastLatency.speechOnsetToFirstPartialMs = nil
            lastLatency.speechEndToFinalMs = nil
            lastLatency.interpretMs = nil
            lastLatency.reactionDispatchMs = nil
            lastLatency.endToReactionMs = nil
            lastLatency.usedSpeculativeFirstPartial = false
            audioLevel = 0.0
            speechActive = false
            pendingPostFinalizeBuffers.removeAll(keepingCapacity: true)
            resetUtteranceBuffersLocked(bumpUtteranceId: true)
            return sessionToken
        }

        // Start recognition backend (macOS 26 pre-warmed SpeechAnalyzer primary, or SFSpeechRecognizer fallback)
        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            try await startMacOS26Stream(pool: pool, localeId: opts.locale, token: newToken)
        } else {
            try startLegacySFSpeech(localeId: opts.locale, token: newToken)
        }

        // Start low-latency AVAudioEngine live microphone tap (20ms hardware frames -> 16kHz Int16 mono)
        do {
            try startAudioCaptureTap(token: newToken)
        } catch {
            await teardownRecognitionBackend(finalize: false)
            lock.withLock {
                listening = false
                lastError = error.localizedDescription
            }
            notifyStatus()
            throw error
        }

        let startLatency = voiceNowMs() - tStart
        let snap: VoiceStatusSnapshot = lock.withLock {
            listening = true
            warmedUp = true
            lastLatency.startToListeningMs = round3(startLatency)
            return buildStatusLocked()
        }
        emitEvent(kind: .stateChanged, isFinal: false, reactionMessage: "Listening (\(opts.mode.rawValue))")
        notifyStatus(snap)
        return snap
    }

    /// Switches listening mode (`live_react` / `dictate` / `transcribe_only`) in-place without
    /// tearing down `AVAudioEngine` or `SpeechAnalyzer`, avoiding HUD flicker and dropped audio.
    @discardableResult
    public func setMode(_ mode: VoiceListenMode) -> VoiceStatusSnapshot {
        let (currentText, isListening): (String, Bool) = lock.withLock {
            options.mode = mode
            return (combinedTranscriptLocked().trimmingCharacters(in: .whitespacesAndNewlines), listening)
        }
        if isListening && !currentText.isEmpty {
            let (intent, interpretMs) = interpret(transcript: currentText, mode: mode, isFinal: false)
            lock.withLock {
                activeIntent = intent
                lastLatency.interpretMs = round3(interpretMs)
            }
        }
        let snap = status()
        if isListening {
            emitEvent(kind: .stateChanged, isFinal: false, reactionMessage: "Mode: \(mode.rawValue)")
        }
        notifyStatus(snap)
        return snap
    }

    @discardableResult
    public func stop(finalize: Bool = true) async -> VoiceStatusSnapshot {
        // Stop live mic tap FIRST so no new audio frames enter, while keeping `sessionToken`
        // valid during finalization so `reader` never drops the final flushed transcript!
        stopAudioCaptureTap()

        let (wasListening, activeUtt, hadSpeech, currentFullText): (Bool, UInt64, Bool, String) = lock.withLock {
            let was = listening
            listening = false
            let full = combinedTranscriptLocked()
            pendingPostFinalizeBuffers.removeAll(keepingCapacity: false)
            return (was, utteranceId, speechActive || !utterancePCM.isEmpty || !full.isEmpty, full)
        }

        // Only finalize & dispatch when `finalize == true` (e.g. Push-to-Talk release);
        // clicking Done / tapping hotkey to cancel passes `finalize: false` so partial noise never fires!
        let tEnd = voiceNowMs()
        if wasListening && finalize {
            if hadSpeech {
                appendTrailingSilenceToActiveStream(ms: 140)
            }
            await teardownRecognitionBackend(finalize: hadSpeech)
            let finalizeMs = voiceNowMs() - tEnd
            let finalPayload: (text: String, alreadyFired: Bool, mode: VoiceListenMode, intent: VoiceIntent?) =
                lock.withLock {
                    sessionToken &+= 1
                    if !volatileText.isEmpty {
                        confirmedText = combinedTranscriptLocked()
                        volatileText = ""
                    }
                    let txt = confirmedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let already = utterancePartialReactionFired
                    if !txt.isEmpty {
                        lastLatency.speechEndToFinalMs = round3(finalizeMs)
                        lastFinalText = txt
                    }
                    speechActive = false
                    audioLevel = 0.0
                    return (txt, already, options.mode, activeIntent)
                }

            if !finalPayload.text.isEmpty && activeUtt == lock.withLock({ utteranceId }) {
                let finalText = finalPayload.text
                if !finalPayload.alreadyFired {
                    dispatchFinalUtterance(text: finalText, speechEndWallMs: tEnd, mode: finalPayload.mode)
                }
            } else if !currentFullText.isEmpty && !finalPayload.alreadyFired {
                dispatchFinalUtterance(text: currentFullText, speechEndWallMs: tEnd, mode: finalPayload.mode)
            }
        } else {
            lock.withLock {
                sessionToken &+= 1
                confirmedText = ""
                volatileText = ""
                activeIntent = nil
                speechActive = false
                audioLevel = 0.0
                resetUtteranceBuffersLocked(bumpUtteranceId: false)
            }
            await teardownRecognitionBackend(finalize: false)
        }

        let snap = status()
        emitEvent(kind: .stateChanged, isFinal: true, reactionMessage: "Stopped listening")
        notifyStatus(snap)
        return snap
    }

    public func stopForShutdown() {
        stopAudioCaptureTap()
        speaker.stopImmediately()
        lock.withLock {
            listening = false
            sessionToken &+= 1
        }
        if let task = lock.withLock({ () -> Task<Void, Never>? in
            let t = activeReaderTask
            activeReaderTask = nil
            return t
        }) {
            task.cancel()
        }
        sfRequest?.endAudio()
        sfTask?.cancel()
        sfRequest = nil
        sfTask = nil
    }

    // MARK: - Status, Poll & Stateless Interpret

    public func status() -> VoiceStatusSnapshot {
        lock.withLock { buildStatusLocked() }
    }

    public func poll(sinceSeq: UInt64, limit: Int = 64) -> (
        events: [VoiceEvent], latestSeq: UInt64, status: VoiceStatusSnapshot
    ) {
        let clampedLimit = max(1, min(256, limit))
        return lock.withLock {
            let filtered = events.filter { $0.seq > sinceSeq }
            let sliced = filtered.count > clampedLimit ? Array(filtered.suffix(clampedLimit)) : filtered
            return (sliced, eventSeq, buildStatusLocked())
        }
    }

    public func interpret(
        transcript: String,
        mode: VoiceListenMode = .liveReact,
        isFinal: Bool = true
    ) -> (intent: VoiceIntent, interpretMs: Double) {
        let safety = inputEngine.safetyStatus()
        let goalRunning = lock.withLock { externalGoalRunning }
        let t0 = voiceNowMs()
        let intent = VoiceInterpreter.interpret(
            transcript: transcript,
            mode: mode,
            isFinal: isFinal,
            hasPendingConfirmation: safety.pendingConfirmationId != nil,
            isGoalRunning: goalRunning
        )
        let elapsed = voiceNowMs() - t0
        return (intent, elapsed)
    }

    // MARK: - macOS 26 SpeechAnalyzer Lifecycle

    @available(macOS 26, *)
    private func startMacOS26Stream(pool: StandbyAnalyzerPool, localeId: String, token: UInt64) async throws {
        let prepared = try await pool.takePrimary(localeId: localeId)
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        try await prepared.analyzer.start(inputSequence: stream)

        let reader = Task(priority: .userInitiated) { [weak self] in
            do {
                for try await result in prepared.transcriber.results {
                    guard let self else { break }
                    let stillActive = self.lock.withLock { self.sessionToken == token }
                    if !stillActive { break }
                    let txt = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !txt.isEmpty {
                        self.handlePrimaryTranscript(text: txt, isFinal: result.isFinal, token: token)
                    }
                }
            } catch {
                guard let self else { return }
                let stillActive = self.lock.withLock { self.sessionToken == token && self.listening }
                if stillActive {
                    self.lock.withLock { self.lastError = error.localizedDescription }
                    self.emitEvent(kind: .error, isFinal: false, reactionMessage: error.localizedDescription)
                    self.notifyStatus()
                }
            }
        }

        lock.withLock {
            activeAnalyzerBox = prepared.analyzer
            activeContinuationBox = cont
            activeReaderTask = reader
        }
    }

    private func appendTrailingSilenceToActiveStream(ms: Int) {
        let frames = max(160, (16_000 * ms) / 1000)
        guard let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        if let ptr = buf.int16ChannelData?[0] {
            memset(ptr, 0, frames * MemoryLayout<Int16>.size)
        }
        if #available(macOS 26, *) {
            let cont = lock.withLock { activeContinuationBox as? AsyncStream<AnalyzerInput>.Continuation }
            cont?.yield(AnalyzerInput(buffer: buf))
        } else {
            sfRequest?.append(buf)
        }
    }

    private func teardownRecognitionBackend(finalize: Bool) async {
        if #available(macOS 26, *) {
            let (analyzer, cont, reader):
                (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) = lock.withLock {
                    let a = activeAnalyzerBox as? SpeechAnalyzer
                    let c = activeContinuationBox as? AsyncStream<AnalyzerInput>.Continuation
                    let r = activeReaderTask
                    activeAnalyzerBox = nil
                    activeContinuationBox = nil
                    activeReaderTask = nil
                    return (a, c, r)
                }
            cont?.finish()
            if let a = analyzer {
                if finalize {
                    try? await a.finalizeAndFinishThroughEndOfInput()
                } else {
                    await a.cancelAndFinishNow()
                }
            }
            if finalize {
                await reader?.value
            } else {
                reader?.cancel()
            }
        } else {
            sfRequest?.endAudio()
            if !finalize {
                sfTask?.cancel()
            }
            sfRequest = nil
            sfTask = nil
        }
    }

    // MARK: - Legacy macOS 14-15 Fallback (SFSpeechRecognizer)

    private func startLegacySFSpeech(localeId: String, token: UInt64) throws {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeId)), rec.isAvailable else {
            throw NSError(
                domain: "FreefallVoice", code: 503,
                userInfo: [NSLocalizedDescriptionKey: "On-device SFSpeechRecognizer is unavailable."])
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        req.taskHint = .dictation
        sfRecognizer = rec
        sfRequest = req
        sfTask = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            let stillActive = self.lock.withLock { self.sessionToken == token }
            guard stillActive else { return }
            if let res = result {
                let txt = res.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                if !txt.isEmpty {
                    self.handlePrimaryTranscript(text: txt, isFinal: res.isFinal, token: token)
                }
            } else if let err = error {
                self.lock.withLock { self.lastError = err.localizedDescription }
                self.notifyStatus()
            }
        }
    }

    // MARK: - Low-Latency AVAudioEngine Capture (20ms Hop -> 16kHz Int16 Mono)

    private func startAudioCaptureTap(token: UInt64) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "No active audio input device detected."])
        }
        guard let converter = AVAudioConverter(from: hwFormat, to: pcmFormat) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize audio format converter."])
        }
        self.audioConverter = converter

        // Target ~20ms hop size for crisp waveform & sub-25ms VAD cadence
        let hopFrames = AVAudioFrameCount(max(256, min(2048, Int((hwFormat.sampleRate * 0.020).rounded()))))
        inputNode.installTap(onBus: 0, bufferSize: hopFrames, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.handleIncomingHardwareAudio(buffer: buffer, hwSampleRate: hwFormat.sampleRate, token: token)
        }

        engine.prepare()
        try engine.start()
        self.audioEngine = engine
    }

    private func stopAudioCaptureTap() {
        if let eng = audioEngine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        audioEngine = nil
        audioConverter = nil
    }

    private func handleIncomingHardwareAudio(buffer: AVAudioPCMBuffer, hwSampleRate: Double, token: UInt64) {
        guard let converter = audioConverter, buffer.frameLength > 0 else { return }
        let ratio = 16_000.0 / max(1.0, hwSampleRate)
        // Generous capacity (+256 frames) to absorb resampler lookahead across continuous callbacks.
        let outCap = AVAudioFrameCount(max(256, Int(ceil(Double(buffer.frameLength) * ratio)) + 256))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: outCap) else { return }

        var provided = false
        var convErr: NSError?
        // CRITICAL: Return `.noDataNow` (NEVER `.endOfStream`!) on a reusable AVAudioConverter,
        // otherwise the converter latches permanently into EOF after callback #1 and outputs 0 frames forever!
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, convErr == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0]
        else {
            return
        }

        let totalFrames = Int(outBuf.frameLength)
        // CoreAudio's AVAudioInputNode often delivers ~100 ms chunks (~1600 frames @ 16 kHz).
        // Slice into crisp 20 ms (320-sample) sub-frames so VAD timing, pre-roll, speculative bursts,
        // and HUD waveform cadence stay ultra-responsive regardless of hardware tap granularity!
        let subFrameSize = 320
        var offset = 0
        while offset < totalFrames {
            let chunkCount = min(subFrameSize, totalFrames - offset)
            if offset == 0 && chunkCount == totalFrames {
                _ = processPCM16Frame(
                    samples: UnsafeBufferPointer(start: int16Ptr, count: chunkCount),
                    buffer: outBuf,
                    token: token,
                    allowAutoEndpoint: true
                )
            } else if let subBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunkCount)),
                let dst = subBuf.int16ChannelData?[0]
            {
                subBuf.frameLength = AVAudioFrameCount(chunkCount)
                memcpy(dst, int16Ptr.advanced(by: offset), chunkCount * MemoryLayout<Int16>.size)
                _ = processPCM16Frame(
                    samples: UnsafeBufferPointer(start: dst, count: chunkCount),
                    buffer: subBuf,
                    token: token,
                    allowAutoEndpoint: true
                )
            }
            offset += chunkCount
        }
    }

    // MARK: - Unified Hot-Path Frame Processor (Shared by Live Mic AND Empirical Benchmarks!)

    /// Processes a single 16kHz Int16 mono PCM frame (~20ms):
    /// 1. Computes RMS energy & perceptual audio level (< 0.02 ms)
    /// 2. Updates adaptive VAD state + 100ms pre-roll ring buffer
    /// 3. Auto-cancels TTS playback on user speech onset (instant barge-in!)
    /// 4. Streams audio immediately into Path A (`DictationTranscriber`)
    /// 5. Fires Path B (`SpeechTranscriber(.fastResults)`) speculative burst at 240ms of speech if Path A hasn't emitted yet!
    /// 6. Triggers adaptive smart endpointing when trailing silence meets `recommendedEndpointMs`
    /// Returns the exact in-process dispatch duration in milliseconds (for V1 telemetry).
    @discardableResult
    private func processPCM16Frame(
        samples: UnsafeBufferPointer<Int16>,
        buffer: AVAudioPCMBuffer,
        token: UInt64,
        allowAutoEndpoint: Bool
    ) -> Double {
        let tFrame0 = voiceNowMs()
        let count = samples.count
        guard count > 0 else { return 0 }

        // 1. Fast RMS computation in Int16 normalized to [0, 1]
        var sumSq: Double = 0
        for i in 0..<count {
            let s = Double(samples[i]) / 32768.0
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Double(count))
        // Perceptual dB-like curve mapped to [0, 1] tuned for MacBook Pro / headset microphones
        let displayLevel = min(1.0, max(0.0, (log10(max(rms, 1e-4)) + 3.5) / 2.2))

        var shouldYieldToPrimary = false
        var primaryCont: Any? = nil
        var shouldEmitSpeechStart = false
        var shouldFireSpeculativeBurst: (uttId: UInt64, pcm: [Int16], locale: String)? = nil
        var shouldAutoEndpoint: (uttId: UInt64, speechEndWallMs: Double)? = nil
        var shouldPushLevelUpdate = false

        lock.withLock {
            guard sessionToken == token else { return }
            audioTapFrameCount &+= 1
            audioLevel = displayLevel

            // Adaptive noise floor with hysteresis tuned to prevent MacBook room hum from wedging `speechActive = true`
            let speechThreshold = max(noiseFloor * 2.6, 0.0075)
            let silenceThreshold = max(noiseFloor * 1.6, 0.0042)
            let isVoiceFrame = speechActive ? (rms >= silenceThreshold) : (rms >= speechThreshold)

            if !speechActive {
                if isVoiceFrame {
                    consecutiveSpeechFrames += 1
                    // Require 2 consecutive frames (~40ms) so single 20ms key clicks / desk bumps don't trigger speech!
                    if consecutiveSpeechFrames >= 2 {
                        speechActive = true
                        consecutiveSpeechFrames = 0
                        trailingSilenceSamples = 0
                        speechSamplesInUtterance = count * 2
                        utteranceSpeechOnsetWallMs = tFrame0
                        utteranceFirstPartialWallMs = nil
                        utteranceAmbientMinRms = rms
                        utterancePrimaryEmitted = false
                        utteranceSpeculativeStage = 0
                        utterancePartialReactionFired = false
                        utteranceFinalizing = false
                        utteranceSpeculativeWarmedAX = false
                        lastReactionMessage = nil
                        utterancePCM.removeAll(keepingCapacity: true)
                        utterancePCM.append(contentsOf: preRollRing)
                        utterancePCM.append(contentsOf: samples)
                        shouldEmitSpeechStart = true
                    } else {
                        preRollRing.append(contentsOf: samples)
                        if preRollRing.count > preRollMaxSamples {
                            preRollRing.removeFirst(preRollRing.count - preRollMaxSamples)
                        }
                    }
                } else {
                    consecutiveSpeechFrames = 0
                    noiseFloor = noiseFloor * 0.96 + rms * 0.04
                    // Maintain 100ms pre-roll ring
                    preRollRing.append(contentsOf: samples)
                    if preRollRing.count > preRollMaxSamples {
                        preRollRing.removeFirst(preRollRing.count - preRollMaxSamples)
                    }
                }
            } else {
                // Active speech utterance
                if utterancePCM.count < 16_000 * 15 {
                    utterancePCM.append(contentsOf: samples)
                }
                if rms < utteranceAmbientMinRms {
                    utteranceAmbientMinRms = rms
                }
                if isVoiceFrame {
                    trailingSilenceSamples = 0
                    speechSamplesInUtterance += count
                    cachedLastSpeechEndWallMs = tFrame0
                    // If ambient fan/room hum keeps `isVoiceFrame` true with ZERO transcript after 1.8s,
                    // adapt the noise floor upward and release the stuck `speechActive` latch!
                    if allowAutoEndpoint && !utterancePrimaryEmitted && utteranceFirstPartialWallMs == nil,
                        let onset = utteranceSpeechOnsetWallMs,
                        (tFrame0 - onset) >= 1800.0
                    {
                        noiseFloor = max(noiseFloor, min(0.05, utteranceAmbientMinRms * 1.25))
                        speechActive = false
                        resetUtteranceBuffersLocked(bumpUtteranceId: false)
                        shouldPushLevelUpdate = true
                    }
                } else {
                    trailingSilenceSamples += count
                }

                // Two-stage Path B speculative first-word accelerator:
                // - Stage 1 at >= 240ms speech (or >= 160ms + 60ms silence for ultra-crisp 1-word commands like "Stop!")
                // - Stage 2 automatic retry at >= 340ms speech if Stage 1 yielded no text (e.g. initial plosive / soft syllable like "Type..." or "Undo")
                if speechActive && options.speculativeFirstPartial && !utterancePrimaryEmitted
                    && utteranceFirstPartialWallMs == nil
                {
                    let speechMs = Double(speechSamplesInUtterance) / 16.0
                    let silMs = Double(trailingSilenceSamples) / 16.0
                    if utteranceSpeculativeStage == 0 && (speechMs >= 240.0 || (speechMs >= 160.0 && silMs >= 60.0)) {
                        utteranceSpeculativeStage = 1
                        shouldFireSpeculativeBurst = (utteranceId, utterancePCM, options.locale)
                    } else if utteranceSpeculativeStage == 1
                        && (speechMs >= 340.0 || (speechMs >= 220.0 && silMs >= 60.0))
                    {
                        utteranceSpeculativeStage = 2
                        shouldFireSpeculativeBurst = (utteranceId, utterancePCM, options.locale)
                    }
                }

                // Smart adaptive endpointing when trailing silence meets target cutoff:
                // Fast snap for safety reflexes ("stop"), comfortable natural-pause margin for commands & prompts.
                if speechActive && allowAutoEndpoint && !utteranceFinalizing {
                    let silMs = Double(trailingSilenceSamples) / 16.0
                    let speechMs = Double(speechSamplesInUtterance) / 16.0
                    let baseMs = Double(options.autoEndpointMs)
                    let targetSilenceMs: Double
                    if let intent = activeIntent, intent.kind != .none {
                        switch intent.tier {
                        case .safetyReflex:
                            targetSilenceMs = max(240.0, Double(intent.recommendedEndpointMs))
                        case .desktopReflex:
                            targetSilenceMs = max(baseMs, Double(intent.recommendedEndpointMs) + 250.0)
                        case .agentGoal:
                            targetSilenceMs = max(baseMs + 200.0, Double(intent.recommendedEndpointMs) + 350.0)
                        case .none:
                            targetSilenceMs = max(baseMs, 650.0)
                        }
                    } else {
                        targetSilenceMs = max(baseMs, 650.0)
                    }
                    if speechMs >= 140.0 && silMs >= targetSilenceMs {
                        utteranceFinalizing = true
                        shouldAutoEndpoint = (utteranceId, cachedLastSpeechEndWallMs ?? tFrame0)
                    }
                }
            }

            primaryCont = activeContinuationBox
            if primaryCont != nil {
                shouldYieldToPrimary = true
            } else if utteranceFinalizing && listening {
                // Preserve incoming audio while continuous finalize swaps to the next standby analyzer!
                if pendingPostFinalizeBuffers.count < 64 {
                    pendingPostFinalizeBuffers.append(buffer)
                }
            }
            if tFrame0 - lastAudioLevelNotifyMs >= 33.0 {
                lastAudioLevelNotifyMs = tFrame0
                shouldPushLevelUpdate = true
            }
        }

        // Instant TTS barge-in: stop speaking the millisecond user starts talking!
        if shouldEmitSpeechStart {
            speaker.stopImmediately()
            emitEvent(kind: .speechStart, isFinal: false)
            notifyStatus()
        } else if shouldPushLevelUpdate {
            notifyStatus()
        }

        // Stream directly to Path A
        if #available(macOS 26, *), shouldYieldToPrimary,
            let cont = primaryCont as? AsyncStream<AnalyzerInput>.Continuation
        {
            cont.yield(AnalyzerInput(buffer: buffer))
        } else {
            sfRequest?.append(buffer)
        }

        // Launch Path B speculative first-word burst concurrently (zero blocking of audio tap!)
        if #available(macOS 26, *), let spec = shouldFireSpeculativeBurst {
            Task(priority: .userInitiated) { [weak self] in
                await self?.runSpeculativeFirstBurst(
                    uttId: spec.uttId, pcm: spec.pcm, localeId: spec.locale, token: token)
            }
        }

        // Launch adaptive end-of-utterance finalization without blocking audio tap!
        if let endSpec = shouldAutoEndpoint {
            Task(priority: .userInitiated) { [weak self] in
                await self?.finalizeContinuousUtterance(
                    uttId: endSpec.uttId, speechEndWallMs: endSpec.speechEndWallMs, token: token)
            }
        }

        return voiceNowMs() - tFrame0
    }

    // MARK: - Path B: Speculative First-Word Accelerator

    @available(macOS 26, *)
    private func runSpeculativeFirstBurst(uttId: UInt64, pcm: [Int16], localeId: String, token: UInt64) async {
        guard let pool = standbyPoolBox as? StandbyAnalyzerPool else { return }
        // Bail immediately if Path A already emitted or utterance changed
        let shouldProceed = lock.withLock {
            sessionToken == token && utteranceId == uttId && !utterancePrimaryEmitted && !utteranceFinalizing
        }
        guard shouldProceed else { return }

        do {
            let prepared = try await pool.takeSpeculative(localeId: localeId)
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()

            // Build single contiguous buffer: 40ms leading silence cushion (preserves initial plosives like /t/, /p/, /k/)
            // + utterance PCM + 140ms trailing silence pad (prevents last-syllable clipping!)
            let leadPadFrames = 640  // 40ms @ 16kHz
            let trailPadFrames = 2240  // 140ms @ 16kHz
            let totalFrames = leadPadFrames + pcm.count + trailPadFrames
            guard let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(totalFrames)) else {
                return
            }
            buf.frameLength = AVAudioFrameCount(totalFrames)
            if let dst = buf.int16ChannelData?[0] {
                memset(dst, 0, leadPadFrames * MemoryLayout<Int16>.size)
                pcm.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        memcpy(dst.advanced(by: leadPadFrames), base, pcm.count * MemoryLayout<Int16>.size)
                    }
                }
                memset(dst.advanced(by: leadPadFrames + pcm.count), 0, trailPadFrames * MemoryLayout<Int16>.size)
            }

            var bestText = ""
            let reader = Task(priority: .userInitiated) {
                for try await r in prepared.transcriber.results {
                    let t = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { bestText = t }
                }
            }
            try await prepared.analyzer.start(inputSequence: stream)
            cont.yield(AnalyzerInput(buffer: buf))
            cont.finish()
            try await prepared.analyzer.finalizeAndFinishThroughEndOfInput()
            _ = try? await reader.value

            guard !bestText.isEmpty else { return }
            handleSpeculativePartial(text: bestText, uttId: uttId, token: token)
        } catch {
            // Speculative accelerator is best-effort; Path A remains authoritative.
        }
    }

    private func handleSpeculativePartial(text: String, uttId: UInt64, token: UInt64) {
        let now = voiceNowMs()
        let state: (accept: Bool, mode: VoiceListenMode, partialReact: Bool, onsetMs: Double?) = lock.withLock {
            // Never overwrite a real Path A partial or newer utterance
            guard sessionToken == token, utteranceId == uttId, !utterancePrimaryEmitted else {
                return (false, options.mode, false, nil)
            }
            volatileText = text
            if utteranceFirstPartialWallMs == nil {
                utteranceFirstPartialWallMs = now
                if let onset = utteranceSpeechOnsetWallMs {
                    lastLatency.speechOnsetToFirstPartialMs = round3(max(0, now - onset))
                }
                lastLatency.usedSpeculativeFirstPartial = true
            }
            return (true, options.mode, options.partialReact, utteranceSpeechOnsetWallMs)
        }
        guard state.accept else { return }
        evaluatePartialTranscript(
            text: text, mode: state.mode, partialReact: state.partialReact, onsetWallMs: state.onsetMs, token: token)
    }

    // MARK: - Path A Transcript Handling & Live Interpretation

    private func handlePrimaryTranscript(text: String, isFinal: Bool, token: UInt64) {
        let now = voiceNowMs()
        let state: (full: String, mode: VoiceListenMode, partialReact: Bool, onsetMs: Double?) = lock.withLock {
            guard sessionToken == token else { return ("", options.mode, false, nil) }
            utterancePrimaryEmitted = true
            // Neural-assisted VAD fallback: if Apple's Neural Engine heard soft speech below our energy
            // threshold, arm `speechActive` so smart trailing-silence endpointing still fires automatically!
            if !speechActive && !utteranceFinalizing {
                speechActive = true
                if utteranceSpeechOnsetWallMs == nil {
                    utteranceSpeechOnsetWallMs = now
                }
                speechSamplesInUtterance = max(speechSamplesInUtterance, 3200)
                trailingSilenceSamples = 0
                cachedLastSpeechEndWallMs = now
            } else if speechActive && !utteranceFinalizing {
                cachedLastSpeechEndWallMs = now
            }
            if utteranceFirstPartialWallMs == nil {
                utteranceFirstPartialWallMs = now
                if let onset = utteranceSpeechOnsetWallMs {
                    lastLatency.speechOnsetToFirstPartialMs = round3(max(0, now - onset))
                }
                lastLatency.usedSpeculativeFirstPartial = false
            }
            if isFinal {
                confirmedText = mergeTranscriptSegment(existing: confirmedText, incoming: text)
                volatileText = ""
            } else {
                volatileText = text
            }
            return (combinedTranscriptLocked(), options.mode, options.partialReact, utteranceSpeechOnsetWallMs)
        }
        guard !state.full.isEmpty else { return }
        evaluatePartialTranscript(
            text: state.full, mode: state.mode, partialReact: state.partialReact, onsetWallMs: state.onsetMs,
            token: token)
    }

    private func evaluatePartialTranscript(
        text: String,
        mode: VoiceListenMode,
        partialReact: Bool,
        onsetWallMs: Double?,
        token: UInt64
    ) {
        let (intent, interpretMs) = interpret(transcript: text, mode: mode, isFinal: false)
        var shouldFireBargeIn = false
        var shouldSpeculativelyWarmAX = false

        lock.withLock {
            guard sessionToken == token else { return }
            activeIntent = intent
            lastLatency.interpretMs = round3(interpretMs)
            if partialReact && intent.fireOnPartial && !utterancePartialReactionFired {
                utterancePartialReactionFired = true
                shouldFireBargeIn = true
            }
            if !utteranceSpeculativeWarmedAX && (intent.speculativeWarmup == .ax || intent.speculativeWarmup == .both) {
                utteranceSpeculativeWarmedAX = true
                shouldSpeculativelyWarmAX = true
            }
        }

        emitEvent(kind: .partialTranscript, isFinal: false, intent: intent)
        notifyStatus()

        // Speculative background AX warmup while user is still speaking ("click the export...")!
        if shouldSpeculativelyWarmAX {
            reactionQueue.async { [weak self] in
                guard let self else { return }
                if let (_, mapper, _) = try? ScreenCaptureEngine.resolveDisplayAndMapper(displayId: nil, maxWidth: 1440)
                {
                    _ = try? self.axEngine.snapshot(
                        scopeKey: "voice-live",
                        maxDepth: 12,
                        maxElements: 220,
                        diffOnly: false,
                        enableAccessibility: true,
                        mapper: mapper
                    )
                }
            }
        }

        // Instant barge-in safety reflex (fires BEFORE the user finishes speaking!)
        if shouldFireBargeIn {
            let tReact0 = voiceNowMs()
            executeReflexIntent(
                intent, rawTranscript: text, isPartialBargeIn: true, speechEndWallMs: onsetWallMs ?? tReact0)
        }
    }

    // MARK: - Adaptive Smart Utterance Endpointing

    private func finalizeContinuousUtterance(uttId: UInt64, speechEndWallMs: Double, token: UInt64) async {
        let stillThisUtt = lock.withLock { sessionToken == token && utteranceId == uttId }
        guard stillThisUtt else { return }

        let tFin0 = voiceNowMs()
        appendTrailingSilenceToActiveStream(ms: 120)

        // Detach the finishing analyzer and immediately swap in a pre-warmed standby (~0.04 ms!)
        // so continuous listening NEVER drops incoming mic audio or leaks words across utterances!
        let (isContinuous, localeId): (Bool, String) = lock.withLock { (options.continuous, options.locale) }

        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            let (oldAnalyzer, oldCont, oldReader):
                (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) = lock.withLock {
                    let a = activeAnalyzerBox as? SpeechAnalyzer
                    let c = activeContinuationBox as? AsyncStream<AnalyzerInput>.Continuation
                    let r = activeReaderTask
                    activeAnalyzerBox = nil
                    activeContinuationBox = nil
                    activeReaderTask = nil
                    return (a, c, r)
                }
            oldCont?.finish()
            if let a = oldAnalyzer {
                try? await a.finalizeAndFinishThroughEndOfInput()
            }
            await oldReader?.value

            let finalizeMs = voiceNowMs() - tFin0
            let snapshot: (text: String, mode: VoiceListenMode, alreadyFired: Bool) = lock.withLock {
                guard sessionToken == token && utteranceId == uttId else {
                    return ("", options.mode, true)
                }
                let full = combinedTranscriptLocked().trimmingCharacters(in: .whitespacesAndNewlines)
                confirmedText = full
                volatileText = ""
                speechActive = false
                if !full.isEmpty {
                    lastLatency.speechEndToFinalMs = round3(finalizeMs)
                    lastFinalText = full
                    recentUtterances.append(full)
                    if recentUtterances.count > 20 { recentUtterances.removeFirst() }
                }
                let already = utterancePartialReactionFired
                let m = options.mode
                return (full, m, already)
            }

            if !snapshot.text.isEmpty {
                if !snapshot.alreadyFired {
                    dispatchFinalUtterance(text: snapshot.text, speechEndWallMs: speechEndWallMs, mode: snapshot.mode)
                } else {
                    emitEvent(kind: .finalTranscript, isFinal: true, intent: lock.withLock { activeIntent })
                }
            }

            if isContinuous {
                let stillListening = lock.withLock { sessionToken == token && listening }
                if stillListening {
                    let buffered: [AVAudioPCMBuffer] = lock.withLock {
                        confirmedText = ""
                        volatileText = ""
                        activeIntent = nil
                        resetUtteranceBuffersLocked(bumpUtteranceId: true)
                        let b = pendingPostFinalizeBuffers
                        pendingPostFinalizeBuffers.removeAll(keepingCapacity: true)
                        return b
                    }
                    try? await startMacOS26Stream(pool: pool, localeId: localeId, token: token)
                    if !buffered.isEmpty,
                        let cont = lock.withLock({ activeContinuationBox as? AsyncStream<AnalyzerInput>.Continuation })
                    {
                        for b in buffered {
                            cont.yield(AnalyzerInput(buffer: b))
                        }
                    }
                    notifyStatus()
                }
            } else {
                _ = await stop(finalize: false)
            }
            return
        }

        // Legacy macOS 14-15 fallback
        let finalizeMs = voiceNowMs() - tFin0
        let snapshot: (text: String, mode: VoiceListenMode, alreadyFired: Bool) = lock.withLock {
            guard sessionToken == token && utteranceId == uttId else {
                return ("", options.mode, true)
            }
            let full = combinedTranscriptLocked().trimmingCharacters(in: .whitespacesAndNewlines)
            confirmedText = full
            volatileText = ""
            speechActive = false
            lastLatency.speechEndToFinalMs = round3(finalizeMs)
            return (full, options.mode, utterancePartialReactionFired)
        }
        if !snapshot.text.isEmpty && !snapshot.alreadyFired {
            dispatchFinalUtterance(text: snapshot.text, speechEndWallMs: speechEndWallMs, mode: snapshot.mode)
        }
        if isContinuous {
            lock.withLock {
                confirmedText = ""
                volatileText = ""
                resetUtteranceBuffersLocked(bumpUtteranceId: true)
            }
            notifyStatus()
        } else {
            _ = await stop()
        }
    }

    private func dispatchFinalUtterance(text: String, speechEndWallMs: Double, mode: VoiceListenMode) {
        let (intent, interpretMs) = interpret(transcript: text, mode: mode, isFinal: true)
        lock.withLock {
            activeIntent = intent
            lastLatency.interpretMs = round3(interpretMs)
        }
        emitEvent(kind: .finalTranscript, isFinal: true, intent: intent)

        guard mode != .transcribeOnly else {
            notifyStatus()
            return
        }

        let goalRunning = lock.withLock { externalGoalRunning }
        switch intent.tier {
        case .safetyReflex:
            executeReflexIntent(intent, rawTranscript: text, isPartialBargeIn: false, speechEndWallMs: speechEndWallMs)
        case .desktopReflex:
            // While an agent goal is actively running, never fire competing desktop clicks/scrolls/typing!
            if goalRunning {
                lock.withLock {
                    lastReactionMessage = "Ignored while agent running (say \"stop\" to interrupt)"
                }
                notifyStatus()
            } else {
                executeReflexIntent(
                    intent, rawTranscript: text, isPartialBargeIn: false, speechEndWallMs: speechEndWallMs)
            }
        case .agentGoal:
            let dispatchMs = voiceNowMs() - speechEndWallMs
            lock.withLock {
                lastLatency.endToReactionMs = round3(dispatchMs)
                lastReactionMessage = goalRunning ? "Drafted for next run" : "Dispatched to Freefall agent"
            }
            emitEvent(
                kind: .agentGoalReady, isFinal: true, intent: intent, reactionExecuted: true,
                reactionMessage: intent.summary)
            notifyStatus()
            let goalText = intent.text ?? text
            onAgentGoalDispatched?(goalText, intent.requiresConfirmation)
        case .none:
            notifyStatus()
        }
    }

    // MARK: - Tier-0 / Tier-1 Native Swift Reflex Execution (< 10 ms, Zero LLM Round-Trip!)

    @discardableResult
    private func executeReflexIntent(
        _ intent: VoiceIntent,
        rawTranscript: String,
        isPartialBargeIn: Bool,
        speechEndWallMs: Double,
        syncForBenchmark: Bool = false
    ) -> (executed: Bool, message: String, dispatchMs: Double, renderedGenDelta: UInt64) {
        let t0 = voiceNowMs()
        let spokenFeedback = lock.withLock { options.spokenFeedback }

        // Handle ultra-fast non-blocking reflexes directly inline!
        switch intent.kind {
        case .emergencyStop:
            inputGuard.triggerInterrupt(reason: "Voice barge-in: \"\(rawTranscript)\"")
            inputEngine.releaseAll()
            onStopGoalRequested?(rawTranscript)
            let dMs = voiceNowMs() - t0
            let msg = "Stopped (\(String(format: "%.1f", dMs))ms)"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            if spokenFeedback { speaker.speak("Stopped") }
            return (true, msg, dMs, 0)

        case .resume:
            try? inputGuard.clearInterrupt()
            let dMs = voiceNowMs() - t0
            let msg = "Resumed"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            if spokenFeedback { speaker.speak("Resumed") }
            return (true, msg, dMs, 0)

        case .confirmApprove, .confirmDeny:
            let approve = (intent.kind == .confirmApprove)
            let pendingId = inputEngine.safetyStatus().pendingConfirmationId
            var ok = false
            if let cid = pendingId, !cid.isEmpty {
                ok = inputGuard.respondConfirmation(id: cid, approve: approve)
            }
            let dMs = voiceNowMs() - t0
            let msg = ok ? (approve ? "Approved" : "Cancelled") : "No pending confirmation"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            if ok && spokenFeedback { speaker.speak(approve ? "Approved" : "Cancelled") }
            return (ok, msg, dMs, 0)

        case .releaseKeys:
            inputEngine.releaseAll()
            let dMs = voiceNowMs() - t0
            let msg = "Released all keys"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            return (true, msg, dMs, 0)

        case .stopListening:
            let dMs = voiceNowMs() - t0
            let msg = "Voice off"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            Task { [weak self] in _ = await self?.stop(finalize: false) }
            return (true, msg, dMs, 0)

        case .overlayClear:
            let beforeGen = overlayManager.renderedGeneration
            let afterGen = (try? overlayManager.clear(id: nil, syncRender: true)) ?? beforeGen
            let delta = afterGen >= beforeGen ? (afterGen - beforeGen) : 0
            let dMs = voiceNowMs() - t0
            let msg = "Cleared annotations"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            return (true, msg, dMs, delta)

        case .overlayHighlight:
            let beforeGen = overlayManager.renderedGeneration
            var afterGen = beforeGen
            if let (disp, mapper, _) = try? ScreenCaptureEngine.resolveDisplayAndMapper(displayId: nil, maxWidth: 1440)
            {
                let rawLoc = CGEvent(source: nil)?.location ?? CGPoint(x: disp.bounds.midX, y: disp.bounds.midY)
                let pic = mapper.globalToPicture(FFPoint(x: Double(rawLoc.x), y: Double(rawLoc.y)))
                let ring = OverlayAnnotation(
                    id: "ff-voice-highlight",
                    kind: .circle,
                    displayId: disp.displayId,
                    points: [pic],
                    radius: 36,
                    strokeColor: FFColor.parse("cyan"),
                    lineWidth: 3.5,
                    pictureWidth: mapper.pictureWidth,
                    pictureHeight: mapper.pictureHeight
                )
                afterGen = (try? overlayManager.upsert(annotation: ring, syncRender: true)) ?? beforeGen
            }
            let delta = afterGen >= beforeGen ? (afterGen - beforeGen) : 0
            let dMs = voiceNowMs() - t0
            let msg = "Highlighted cursor"
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            return (true, msg, dMs, delta)

        default:
            break
        }

        // Desktop input / AX / App activation reflexes run on `reactionQueue` (serialized through InputGuard!)
        let workBlock = { [weak self] () -> (Bool, String) in
            guard let self else { return (false, "Engine deallocated") }
            return self.executeDesktopReflexSync(intent, rawTranscript: rawTranscript)
        }

        if syncForBenchmark {
            let (ok, msg) = workBlock()
            let dMs = voiceNowMs() - t0
            recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
            return (ok, msg, dMs, 0)
        } else {
            reactionQueue.async { [weak self] in
                guard let self else { return }
                let (ok, msg) = workBlock()
                let dMs = voiceNowMs() - t0
                self.recordReactionResult(intent: intent, msg: msg, dispatchMs: dMs, speechEndWallMs: speechEndWallMs)
                if ok && spokenFeedback && !isPartialBargeIn {
                    self.speaker.speak(intent.summary)
                }
            }
            return (true, intent.summary, voiceNowMs() - t0, 0)
        }
    }

    private func executeDesktopReflexSync(_ intent: VoiceIntent, rawTranscript: String) -> (Bool, String) {
        let sessionId = "voice-reflex"
        do {
            switch intent.kind {
            case .scroll:
                let (_, _, dispGen) = try ScreenCaptureEngine.resolveDisplayAndMapper(displayId: nil, maxWidth: 1440)
                let delta = intent.scrollDelta ?? -480
                let (dx, dy): (Int, Int) = {
                    switch intent.scrollDirection ?? .down {
                    case .up, .down: return (0, delta)
                    case .left, .right: return (delta, 0)
                    }
                }()
                try runVoiceInputOp(sessionId: sessionId) { reg in
                    try self.inputEngine.scroll(dy: dy, dx: dx, displayConfigGen: dispGen, registration: reg)
                }
                return (true, intent.summary)

            case .clickPointer:
                let (_, mapper, dispGen) = try ScreenCaptureEngine.resolveDisplayAndMapper(
                    displayId: nil, maxWidth: 1440)
                let btn = intent.clickButton ?? .left
                let cnt = intent.clickCount ?? 1
                try runVoiceInputOp(sessionId: sessionId) { reg in
                    try self.inputEngine.click(
                        button: btn, count: cnt, x: nil, y: nil, mapper: mapper, displayConfigGen: dispGen,
                        registration: reg)
                }
                return (true, intent.summary)

            case .keyPress:
                guard let keyStr = intent.key, let chord = KeyMap.parseChord(keyStr) else {
                    return (false, "Unknown key chord")
                }
                try runVoiceInputOp(sessionId: sessionId) { reg in
                    try self.inputEngine.press(chord: chord, registration: reg)
                }
                return (true, intent.summary)

            case .hotkey:
                guard let name = intent.hotkeyName, let hk = SymbolicHotKeyName.parse(name) else {
                    return (false, "Unknown hotkey")
                }
                try runVoiceInputOp(sessionId: sessionId) { reg in
                    try self.inputEngine.triggerSymbolicHotKey(hk, registration: reg)
                }
                return (true, intent.summary)

            case .typeText:
                guard let text = intent.text, !text.isEmpty else { return (false, "Empty text") }
                try runVoiceInputOp(sessionId: sessionId) { reg in
                    try self.inputEngine.typeText(text, registration: reg)
                }
                return (true, intent.summary)

            case .appActivate:
                guard let appName = intent.target, !appName.isEmpty else { return (false, "Missing app name") }
                do {
                    let res = try axEngine.activateApp(nameOrBundleId: appName)
                    return (res.ok, "Opened \(res.appName)")
                } catch {
                    // Fallback: launch app via `open -a` if it is not running yet!
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    proc.arguments = ["-a", appName]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        return (true, "Launched \(appName)")
                    }
                    return (false, "Could not open \(appName)")
                }

            case .axAction:
                guard let targetLabel = intent.target, !targetLabel.isEmpty else { return (false, "Missing target") }
                let (disp, mapper, _) = try ScreenCaptureEngine.resolveDisplayAndMapper(displayId: nil, maxWidth: 1440)
                let snap = try axEngine.snapshot(
                    scopeKey: "voice-live",
                    maxDepth: 14,
                    maxElements: 350,
                    diffOnly: false,
                    enableAccessibility: true,
                    mapper: mapper
                )
                if let match = findBestAXElement(target: targetLabel, elements: snap.elements) {
                    // Briefly flash a cyan box on the matched AX element so the user sees instant visual confirmation!
                    if let bbox = match.frame, bbox.width > 2, bbox.height > 2 {
                        let box = OverlayAnnotation(
                            id: "ff-voice-ax-hit",
                            kind: .box,
                            displayId: disp.displayId,
                            points: [FFPoint(x: bbox.minX, y: bbox.minY), FFPoint(x: bbox.maxX, y: bbox.maxY)],
                            strokeColor: FFColor.parse("cyan"),
                            lineWidth: 3.0,
                            pictureWidth: mapper.pictureWidth,
                            pictureHeight: mapper.pictureHeight
                        )
                        _ = try? overlayManager.upsert(annotation: box, syncRender: false)
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.55) { [weak self] in
                            _ = try? self?.overlayManager.clear(id: "ff-voice-ax-hit", syncRender: false)
                        }
                    }
                    let act = try axEngine.performAction(
                        scopeKey: "voice-live",
                        elementID: match.elementID,
                        action: intent.axActionName ?? "press",
                        expectedRevision: snap.revision,
                        expectedPID: snap.pid
                    )
                    return (act.ok, "\(intent.summary) (#\(match.elementID))")
                } else {
                    // No confident direct AX match -> seamlessly escalate to Tier-2 agent!
                    onAgentGoalDispatched?(rawTranscript, false)
                    return (true, "Escalated to agent: \(rawTranscript)")
                }

            default:
                return (false, "Unsupported reflex")
            }
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func runVoiceInputOp(sessionId: String, work: @escaping (OperationRegistration) throws -> Void) throws {
        let reg = try inputGuard.registerOperation(
            opTokenKey: nil,
            requestIdKey: WireKey(prefix: "voice:", rawString: UUID().uuidString),
            sessionId: sessionId
        )
        let sem = DispatchSemaphore(value: 0)
        var capturedError: Error?
        inputEngine.runSerializedAsync(
            registration: reg,
            work: {
                try work(reg)
            },
            completion: { result in
                if case .failure(let err) = result {
                    capturedError = err
                }
                sem.signal()
            })
        sem.wait()
        if let err = capturedError {
            throw err
        }
    }

    private func findBestAXElement(target rawTarget: String, elements: [RenderedAXElement]) -> RenderedAXElement? {
        let needle = VoiceInterpreter.normalizeCommand(rawTarget)
        guard !needle.isEmpty else { return nil }
        var best: (el: RenderedAXElement, score: Int)? = nil
        for el in elements {
            let candidates = [el.text, el.value, el.identifier].compactMap { $0 }.map {
                VoiceInterpreter.normalizeCommand($0)
            }.filter { !$0.isEmpty }
            guard !candidates.isEmpty else { continue }
            var score = 0
            for c in candidates {
                if c == needle {
                    score = max(score, 100)
                } else if c.hasPrefix(needle) {
                    score = max(score, 85)
                } else if c.contains(needle) {
                    score = max(score, 70)
                } else if needle.contains(c) && c.count >= 3 {
                    score = max(score, 55)
                }
            }
            if score > 0 {
                // Boost clickable/interactive AX roles
                let roleLower = el.role.lowercased()
                if roleLower.contains("button") || roleLower.contains("link") || roleLower.contains("menuitem")
                    || roleLower.contains("tab") || roleLower.contains("checkbox")
                {
                    score += 10
                }
                if best == nil || score > best!.score {
                    best = (el, score)
                }
            }
        }
        return (best?.score ?? 0) >= 70 ? best?.el : nil
    }

    private func recordReactionResult(intent: VoiceIntent, msg: String, dispatchMs: Double, speechEndWallMs: Double) {
        let endToReact = max(0, voiceNowMs() - speechEndWallMs)
        lock.withLock {
            lastReactionMessage = msg
            lastLatency.reactionDispatchMs = round3(dispatchMs)
            lastLatency.endToReactionMs = round3(endToReact)
        }
        emitEvent(kind: .reactionExecuted, isFinal: true, intent: intent, reactionExecuted: true, reactionMessage: msg)
        notifyStatus()
    }

    /// Streams a real WAV file at 1x 20 ms hop cadence through the LIVE `listening = true` pipeline
    /// (updating the HUD via `notifyStatus()`, firing real auto-endpointing & mode reactions) without
    /// opening the physical microphone — enabling silent end-to-end visual + AX HUD verification!
    public func injectWav(
        wavPath: String,
        options opts: VoiceStartOptions = VoiceStartOptions(mode: .transcribeOnly, continuous: true),
        chunkMs: Double = 20.0,
        trailingSilenceMs: Int = 1100
    ) async throws -> VoiceStatusSnapshot {
        _ = try await warmup(locale: opts.locale)

        let url = URL(fileURLWithPath: wavPath)
        let file = try AVAudioFile(forReading: url)
        let totalFrames = AVAudioFrameCount(file.length)
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to allocate source PCM buffer."])
        }
        try file.read(into: srcBuf)
        guard let converter = AVAudioConverter(from: file.processingFormat, to: pcmFormat) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create WAV PCM converter."])
        }
        let ratio = 16_000.0 / file.processingFormat.sampleRate
        let dstCap = AVAudioFrameCount(ceil(Double(totalFrames) * ratio)) + 1024
        guard let dstBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: dstCap) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to allocate 16kHz PCM buffer."])
        }
        var provided = false
        var convErr: NSError?
        converter.convert(to: dstBuf, error: &convErr) { _, st in
            if provided {
                st.pointee = .endOfStream
                return nil
            }
            provided = true
            st.pointee = .haveData
            return srcBuf
        }
        if let convErr { throw convErr }
        guard let rawPtr = dstBuf.int16ChannelData?[0] else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Missing Int16 channel data."])
        }
        let n = Int(dstBuf.frameLength)
        let silenceFrames = max(0, (16_000 * trailingSilenceMs) / 1000)
        var allSamples = Array(UnsafeBufferPointer(start: rawPtr, count: n))
        if silenceFrames > 0 {
            allSamples.append(contentsOf: repeatElement(Int16(0), count: silenceFrames))
        }

        if lock.withLock({ listening }) {
            _ = await stop(finalize: false)
        }

        let tStart = voiceNowMs()
        let token: UInt64 = lock.withLock {
            sessionToken &+= 1
            options = opts
            confirmedText = ""
            volatileText = ""
            lastFinalText = nil
            activeIntent = nil
            lastReactionMessage = nil
            lastError = nil
            lastLatency.speechOnsetToFirstPartialMs = nil
            lastLatency.speechEndToFinalMs = nil
            lastLatency.interpretMs = nil
            lastLatency.reactionDispatchMs = nil
            lastLatency.endToReactionMs = nil
            lastLatency.usedSpeculativeFirstPartial = false
            speechActive = false
            audioLevel = 0.0
            noiseFloor = 0.0025
            pendingPostFinalizeBuffers.removeAll(keepingCapacity: true)
            resetUtteranceBuffersLocked(bumpUtteranceId: true)
            return sessionToken
        }

        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            try await startMacOS26Stream(pool: pool, localeId: opts.locale, token: token)
        } else {
            try startLegacySFSpeech(localeId: opts.locale, token: token)
        }

        let startLatency = voiceNowMs() - tStart
        let startSnap: VoiceStatusSnapshot = lock.withLock {
            listening = true
            warmedUp = true
            lastLatency.startToListeningMs = round3(startLatency)
            return buildStatusLocked()
        }
        emitEvent(kind: .stateChanged, isFinal: false, reactionMessage: "Listening (injected WAV)")
        notifyStatus(startSnap)

        let framesPerChunk = max(160, Int((16_000.0 * chunkMs / 1000.0).rounded()))
        let tFeed0 = voiceNowMs()
        var idx = 0
        var chunkIdx = 0
        while idx < allSamples.count {
            let stillActive = lock.withLock { sessionToken == token && listening }
            if !stillActive { break }
            let cnt = min(framesPerChunk, allSamples.count - idx)
            guard let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(cnt)),
                let dst = buf.int16ChannelData?[0]
            else { break }
            buf.frameLength = AVAudioFrameCount(cnt)
            allSamples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    memcpy(dst, base.advanced(by: idx), cnt * MemoryLayout<Int16>.size)
                }
            }
            _ = processPCM16Frame(
                samples: UnsafeBufferPointer(start: dst, count: cnt),
                buffer: buf,
                token: token,
                allowAutoEndpoint: true
            )
            idx += cnt
            chunkIdx += 1
            let targetWall = tFeed0 + Double(chunkIdx) * chunkMs
            let rem = targetWall - voiceNowMs()
            if rem > 1.0 {
                try? await Task.sleep(nanoseconds: UInt64(rem * 1_000_000))
            }
        }
        return status()
    }

    // MARK: - Deterministic Real-Audio Pipeline Benchmark (V1–V8 Production Path!)

    /// Benchmarks warm start-to-listening readiness (V2) across `iterations` real SpeechAnalyzer session starts.
    public func benchmarkWarmStart(iterations: Int = 5, localeId: String = "en_US") async throws -> [Double] {
        _ = try await warmup(locale: localeId)
        var samples: [Double] = []
        let count = max(1, min(20, iterations))
        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            for _ in 0..<count {
                // Allow brief background replenish settle between warm starts
                try? await Task.sleep(nanoseconds: 65_000_000)
                let t0 = voiceNowMs()
                let prepared = try await pool.takePrimary(localeId: localeId)
                let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
                try await prepared.analyzer.start(inputSequence: stream)
                let elapsed = voiceNowMs() - t0
                samples.append(round3(elapsed))
                cont.finish()
                await prepared.analyzer.cancelAndFinishNow()
            }
        } else {
            for _ in 0..<count {
                let t0 = voiceNowMs()
                _ = SFSpeechRecognizer(locale: Locale(identifier: localeId))
                samples.append(round3(voiceNowMs() - t0))
            }
        }
        return samples
    }

    /// Streams a real WAV audio file at real-time 1x 20ms hop cadence through the EXACT production
    /// VAD + Path A + Path B speculative accelerator + `VoiceInterpreter` + reflex reaction pipeline!
    public func benchmarkClip(
        wavPath: String,
        clipName: String,
        executeReflex: Bool = false,
        speculativeFirstPartial: Bool = true,
        chunkMs: Double = 20.0,
        localeId: String = "en_US"
    ) async throws -> VoiceBenchmarkClipResult {
        _ = try await warmup(locale: localeId)

        // Load & convert WAV to 16kHz Int16 mono
        let url = URL(fileURLWithPath: wavPath)
        let file = try AVAudioFile(forReading: url)
        let totalFrames = AVAudioFrameCount(file.length)
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to allocate source PCM buffer."])
        }
        try file.read(into: srcBuf)
        guard let converter = AVAudioConverter(from: file.processingFormat, to: pcmFormat) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create WAV PCM converter."])
        }
        let ratio = 16_000.0 / file.processingFormat.sampleRate
        let dstCap = AVAudioFrameCount(ceil(Double(totalFrames) * ratio)) + 1024
        guard let dstBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: dstCap) else {
            throw NSError(
                domain: "FreefallVoice", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Unable to allocate 16kHz PCM buffer."])
        }
        var provided = false
        var convErr: NSError?
        converter.convert(to: dstBuf, error: &convErr) { _, st in
            if provided { st.pointee = .endOfStream; return nil }
            provided = true
            st.pointee = .haveData
            return srcBuf
        }
        if let convErr { throw convErr }
        guard let rawPtr = dstBuf.int16ChannelData?[0] else {
            throw NSError(
                domain: "FreefallVoice", code: 500, userInfo: [NSLocalizedDescriptionKey: "Missing Int16 channel data."]
            )
        }
        let n = Int(dstBuf.frameLength)
        let allSamples = Array(UnsafeBufferPointer(start: rawPtr, count: n))

        // Detect true acoustic onset & offset (RMS > 0.015 in 10ms windows)
        let win = 160
        var onsetFrame = 0
        for i in stride(from: 0, to: max(0, n - win), by: win) {
            var sumSq: Double = 0
            for j in i..<(i + win) { let v = Double(allSamples[j]) / 32768.0; sumSq += v * v }
            if sqrt(sumSq / Double(win)) > 0.015 {
                onsetFrame = i
                break
            }
        }
        var offsetFrame = n
        for i in stride(from: max(0, n - win), through: 0, by: -win) {
            var sumSq: Double = 0
            for j in i..<min(n, i + win) { let v = Double(allSamples[j]) / 32768.0; sumSq += v * v }
            if sqrt(sumSq / Double(win)) > 0.015 {
                offsetFrame = min(n, i + win)
                break
            }
        }

        // Prepare clean isolated production run on this VoiceEngine
        let prevOptions = lock.withLock { options }
        if lock.withLock({ listening }) {
            _ = await stop(finalize: false)
        }
        defer {
            lock.withLock {
                options = prevOptions
                speechActive = false
                audioLevel = 0.0
                confirmedText = ""
                volatileText = ""
                activeIntent = nil
                resetUtteranceBuffersLocked(bumpUtteranceId: false)
            }
            notifyStatus()
        }
        // Let standby pool replenish briefly if needed
        try? await Task.sleep(nanoseconds: 50_000_000)

        let opts = VoiceStartOptions(
            mode: executeReflex ? .liveReact : .transcribeOnly,
            locale: localeId,
            autoEndpointMs: 260,
            partialReact: executeReflex,
            continuous: false,
            spokenFeedback: false,
            speculativeFirstPartial: speculativeFirstPartial
        )
        let token: UInt64 = lock.withLock {
            sessionToken &+= 1
            options = opts
            confirmedText = ""
            volatileText = ""
            activeIntent = nil
            lastError = nil
            lastReactionMessage = nil
            lastLatency = VoiceLatencyMetrics()
            speechActive = false
            noiseFloor = 0.004
            resetUtteranceBuffersLocked(bumpUtteranceId: true)
            return sessionToken
        }

        let tStart = voiceNowMs()
        if #available(macOS 26, *), let pool = standbyPoolBox as? StandbyAnalyzerPool {
            try await startMacOS26Stream(pool: pool, localeId: localeId, token: token)
        } else {
            try startLegacySFSpeech(localeId: localeId, token: token)
        }
        let startMs = voiceNowMs() - tStart

        // Track first partial & partial barge-in timing
        var firstPartialText = ""
        var partialInterruptWallMs: Double? = nil
        var partialToInterruptMs: Double? = nil
        var acousticOnsetWallMs: Double? = nil

        let prevEventCb = onVoiceEvent
        onVoiceEvent = { [weak self] ev in
            prevEventCb?(ev)
            guard let self else { return }
            self.lock.withLock {
                if ev.kind == .partialTranscript && firstPartialText.isEmpty && !ev.fullText.isEmpty {
                    firstPartialText = ev.fullText
                }
                if ev.kind == .reactionExecuted && ev.intent?.kind == .emergencyStop && partialInterruptWallMs == nil {
                    partialInterruptWallMs = ev.timestampMs
                    partialToInterruptMs = ev.latency?.reactionDispatchMs
                }
            }
        }
        defer { onVoiceEvent = prevEventCb }

        // Stream frames at exact real-time 1x cadence (20ms hops)
        let framesPerChunk = max(160, Int((16_000.0 * chunkMs / 1000.0).rounded()))
        var frameDispatchSamples: [Double] = []
        frameDispatchSamples.reserveCapacity(max(16, n / framesPerChunk + 4))

        let tFeed0 = voiceNowMs()
        var idx = 0
        var chunkIdx = 0
        while idx < n {
            let cnt = min(framesPerChunk, n - idx)
            guard let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(cnt)),
                let dst = buf.int16ChannelData?[0]
            else { break }
            buf.frameLength = AVAudioFrameCount(cnt)
            allSamples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    memcpy(dst, base.advanced(by: idx), cnt * MemoryLayout<Int16>.size)
                }
            }
            if acousticOnsetWallMs == nil && idx + cnt >= onsetFrame {
                acousticOnsetWallMs = voiceNowMs()
            }
            let dMs = processPCM16Frame(
                samples: UnsafeBufferPointer(start: dst, count: cnt),
                buffer: buf,
                token: token,
                allowAutoEndpoint: false
            )
            frameDispatchSamples.append(dMs)
            idx += cnt
            chunkIdx += 1
            let targetWall = tFeed0 + Double(chunkIdx) * chunkMs
            let rem = targetWall - voiceNowMs()
            if rem > 1.0 {
                try? await Task.sleep(nanoseconds: UInt64(rem * 1_000_000))
            }
        }

        // Append crisp 120ms trailing silence pad & finalize Path A
        let tAudioEnd = voiceNowMs()
        appendTrailingSilenceToActiveStream(ms: 120)
        await teardownRecognitionBackend(finalize: true)
        let tFinalDone = voiceNowMs()
        let speechEndToFinalMs = tFinalDone - tAudioEnd

        // Gather final text & metrics
        let (finalText, firstPartialWall, usedSpec, alreadyReacted): (String, Double?, Bool, Bool) = lock.withLock {
            let txt = combinedTranscriptLocked().trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                txt, utteranceFirstPartialWallMs, lastLatency.usedSpeculativeFirstPartial, utterancePartialReactionFired
            )
        }

        let (intent, interpretMs) = interpret(transcript: finalText, mode: .liveReact, isFinal: true)

        var reactionExecuted = alreadyReacted
        var reactionMessage: String? = lock.withLock { lastReactionMessage }
        var reactionDispatchMs: Double? = lock.withLock { lastLatency.reactionDispatchMs }
        var endToReactionMs: Double? = nil
        var renderedDelta: UInt64 = 0

        if executeReflex && !alreadyReacted && (intent.tier == .safetyReflex || intent.tier == .desktopReflex) {
            let res = executeReflexIntent(
                intent,
                rawTranscript: finalText,
                isPartialBargeIn: false,
                speechEndWallMs: tAudioEnd,
                syncForBenchmark: true
            )
            reactionExecuted = res.executed
            reactionMessage = res.message
            reactionDispatchMs = res.dispatchMs
            renderedDelta = res.renderedGenDelta
            endToReactionMs = voiceNowMs() - tAudioEnd
        } else if alreadyReacted {
            endToReactionMs = (partialInterruptWallMs ?? tFinalDone) - tAudioEnd
        }

        // Clear any interrupt latched during a barge-in benchmark clip so subsequent milestones stay clean!
        if intent.kind == .emergencyStop && executeReflex {
            try? inputGuard.clearInterrupt()
        }

        let onsetToFirstPartial: Double? = {
            guard let fp = firstPartialWall, let onset = acousticOnsetWallMs else { return nil }
            return round3(max(0, fp - onset))
        }()
        let onsetToInterrupt: Double? = {
            guard let pInt = partialInterruptWallMs, let onset = acousticOnsetWallMs else { return nil }
            return round3(max(0, pInt - onset))
        }()

        let sortedDisp = frameDispatchSamples.sorted()
        let dispP50 = sortedDisp.isEmpty ? 0 : sortedDisp[sortedDisp.count / 2]
        let dispP95 =
            sortedDisp.isEmpty ? 0 : sortedDisp[min(sortedDisp.count - 1, Int(Double(sortedDisp.count) * 0.95))]

        return VoiceBenchmarkClipResult(
            clipName: clipName,
            audioDurationMs: round3(Double(n) / 16.0),
            acousticOnsetMs: round3(Double(onsetFrame) / 16.0),
            acousticOffsetMs: round3(Double(offsetFrame) / 16.0),
            startToListeningMs: round3(startMs),
            frameDispatchP50Ms: round3(dispP50),
            frameDispatchP95Ms: round3(dispP95),
            speechOnsetToFirstPartialMs: onsetToFirstPartial,
            speechEndToFinalMs: round3(speechEndToFinalMs),
            interpretMs: round3(interpretMs),
            partialToInterruptMs: partialToInterruptMs.map(round3),
            onsetToInterruptMs: onsetToInterrupt,
            reactionDispatchMs: reactionDispatchMs.map(round3),
            endToReactionMs: endToReactionMs.map(round3),
            usedSpeculativeFirstPartial: usedSpec,
            firstPartialText: firstPartialText.isEmpty ? finalText : firstPartialText,
            finalText: finalText,
            intentKind: intent.kind.rawValue,
            intentTier: intent.tier.rawValue,
            reactionExecuted: reactionExecuted,
            reactionMessage: reactionMessage,
            renderedGenerationDelta: renderedDelta
        )
    }

    // MARK: - Internal State Helpers

    private func resetUtteranceBuffersLocked(bumpUtteranceId: Bool) {
        if bumpUtteranceId {
            utteranceId &+= 1
        }
        preRollRing.removeAll(keepingCapacity: true)
        utterancePCM.removeAll(keepingCapacity: true)
        utteranceSpeechOnsetWallMs = nil
        utteranceFirstPartialWallMs = nil
        utteranceAmbientMinRms = 1.0
        utterancePrimaryEmitted = false
        utteranceSpeculativeStage = 0
        utterancePartialReactionFired = false
        utteranceFinalizing = false
        utteranceSpeculativeWarmedAX = false
        trailingSilenceSamples = 0
        speechSamplesInUtterance = 0
        consecutiveSpeechFrames = 0
        cachedLastSpeechEndWallMs = nil
    }

    private func mergeTranscriptSegment(existing: String, incoming: String) -> String {
        let a = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let normA = VoiceInterpreter.normalizeCommand(a)
        let normB = VoiceInterpreter.normalizeCommand(b)
        if normA.isEmpty { return b }
        if normB.isEmpty { return a }
        if normB == normA || normB.hasPrefix(normA + " ") {
            return b
        }
        if normA == normB || normA.hasPrefix(normB + " ") {
            return a
        }
        // Detect word-level suffix/prefix overlap (e.g. "open Safari" + "Safari and check" -> "open Safari and check")
        let aNormWords = normA.split(separator: " ").map(String.init)
        let bNormWords = normB.split(separator: " ").map(String.init)
        let bRawWords = b.split(whereSeparator: \.isWhitespace).map(String.init)
        let maxOverlap = min(aNormWords.count, bNormWords.count)
        if maxOverlap > 0 && bRawWords.count == bNormWords.count {
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                if Array(aNormWords.suffix(k)) == Array(bNormWords.prefix(k)) {
                    let tail = bRawWords.dropFirst(k).joined(separator: " ")
                    return tail.isEmpty ? a : "\(a) \(tail)"
                }
            }
        }
        return "\(a) \(b)"
    }

    private func combinedTranscriptLocked() -> String {
        mergeTranscriptSegment(existing: confirmedText, incoming: volatileText)
    }

    private func buildStatusLocked() -> VoiceStatusSnapshot {
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speechOK: Bool = {
            if #available(macOS 26, *) {
                return SpeechTranscriber.isAvailable
            } else {
                return SFSpeechRecognizer.authorizationStatus() == .authorized
            }
        }()
        return VoiceStatusSnapshot(
            listening: listening,
            warmedUp: warmedUp,
            backend: backendDescription,
            mode: options.mode,
            locale: options.locale,
            audioLevel: round3(audioLevel),
            speechActive: speechActive,
            confirmedText: confirmedText,
            volatileText: volatileText,
            fullText: combinedTranscriptLocked(),
            lastFinalText: lastFinalText,
            activeIntent: activeIntent,
            lastReactionMessage: lastReactionMessage,
            lastLatency: lastLatency,
            latestSeq: eventSeq,
            utteranceId: utteranceId,
            microphoneGranted: micOK,
            speechGranted: speechOK,
            isSpeaking: speaker.isSpeaking,
            spokenFeedbackEnabled: options.spokenFeedback,
            error: lastError
        )
    }

    private func emitEvent(
        kind: VoiceEventKind,
        isFinal: Bool,
        intent: VoiceIntent? = nil,
        reactionExecuted: Bool = false,
        reactionMessage: String? = nil
    ) {
        let ev: VoiceEvent = lock.withLock {
            eventSeq &+= 1
            let e = VoiceEvent(
                seq: eventSeq,
                timestampMs: round3(voiceNowMs()),
                utteranceId: utteranceId,
                kind: kind,
                confirmedText: confirmedText,
                volatileText: volatileText,
                fullText: combinedTranscriptLocked(),
                isFinal: isFinal,
                intent: intent ?? activeIntent,
                reactionExecuted: reactionExecuted,
                reactionMessage: reactionMessage,
                latency: lastLatency
            )
            events.append(e)
            if events.count > 256 {
                events.removeFirst(events.count - 256)
            }
            return e
        }
        onVoiceEvent?(ev)
    }

    private func notifyStatus(_ prebuilt: VoiceStatusSnapshot? = nil) {
        guard let cb = onStatusUpdate else { return }
        let snap = prebuilt ?? status()
        cb(snap)
    }

    @inline(__always)
    private func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
