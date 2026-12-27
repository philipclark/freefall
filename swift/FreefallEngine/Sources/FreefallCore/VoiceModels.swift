import Foundation

/// Operating mode for the live voice pipeline.
public enum VoiceListenMode: String, Codable, Equatable, Sendable, CaseIterable {
    /// Live interpretation + automatic Tier 0 reflexes + Tier 2 agent goal dispatch.
    case liveReact = "live_react"
    /// Fast speech-to-text typing directly into the focused macOS input field (safety reflexes still active).
    case dictate = "dictate"
    /// Stream transcript and live intent analysis without automatically executing desktop actions.
    case transcribeOnly = "transcribe_only"
}

/// Execution tier for a parsed voice intent.
public enum VoiceIntentTier: String, Codable, Equatable, Sendable {
    /// Sub-millisecond safety / control reflex (eligible for immediate firing on volatile partial transcripts).
    case safetyReflex = "safety_reflex"
    /// Direct native macOS desktop/AX/overlay reflex (executed in-process with zero LLM round-trip).
    case desktopReflex = "desktop_reflex"
    /// Open-ended or multi-step instruction dispatched to Freefall's tiered agent runner (`freefall run`).
    case agentGoal = "agent_goal"
    /// Incomplete or empty transcript.
    case none = "none"
}

/// Speculative background warmup hint emitted during partial speech so context is already hot at utterance end.
public enum SpeculativeWarmupHint: String, Codable, Equatable, Sendable {
    case none
    case ax
    case screen
    case both
}

/// Structured intent category recognized from spoken text.
public enum VoiceIntentKind: String, Codable, Equatable, Sendable {
    case none
    // Safety / Session reflexes (partial-eligible)
    case emergencyStop = "emergency_stop"
    case resume
    case confirmApprove = "confirm_approve"
    case confirmDeny = "confirm_deny"
    case releaseKeys = "release_keys"
    case stopListening = "stop_listening"
    // Direct Desktop / AX / Overlay reflexes (zero LLM round-trip)
    case scroll
    case appActivate = "app_activate"
    case clickPointer = "click_pointer"
    case axAction = "ax_action"
    case keyPress = "key_press"
    case hotkey
    case typeText = "type_text"
    case overlayClear = "overlay_clear"
    case overlayHighlight = "overlay_highlight"
    // Full Agent Goal
    case agentGoal = "agent_goal"
}

public enum VoiceScrollDirection: String, Codable, Equatable, Sendable {
    case up
    case down
    case left
    case right
}

/// Structured result produced by `VoiceInterpreter.interpret(...)` on every partial and final transcript.
public struct VoiceIntent: Codable, Equatable, Sendable {
    public let kind: VoiceIntentKind
    public let tier: VoiceIntentTier
    /// Plain-English HUD preview chip label (e.g. "Scroll down", "Open Safari", "Click Export").
    public let summary: String
    /// True if this intent is safe and unambiguous enough to fire IMMEDIATELY on a volatile partial transcript.
    public let fireOnPartial: Bool
    /// Confidence in [0, 1].
    public let confidence: Double
    /// True when the spoken utterance looks destructive/sensitive and must never bypass confirmation.
    public let requiresConfirmation: Bool
    /// Background subsystem to pre-warm while the user is still speaking.
    public let speculativeWarmup: SpeculativeWarmupHint
    /// Recommended trailing silence (ms) before auto-endpointing this utterance.
    public let recommendedEndpointMs: Int

    // Structured parameters for direct execution
    public let target: String?
    public let text: String?
    public let key: String?
    public let hotkeyName: String?
    public let scrollDirection: VoiceScrollDirection?
    public let scrollDelta: Int?
    public let clickButton: MouseButtonKind?
    public let clickCount: Int?
    public let axActionName: String?

    public init(
        kind: VoiceIntentKind,
        tier: VoiceIntentTier,
        summary: String,
        fireOnPartial: Bool = false,
        confidence: Double = 1.0,
        requiresConfirmation: Bool = false,
        speculativeWarmup: SpeculativeWarmupHint = .none,
        recommendedEndpointMs: Int = 420,
        target: String? = nil,
        text: String? = nil,
        key: String? = nil,
        hotkeyName: String? = nil,
        scrollDirection: VoiceScrollDirection? = nil,
        scrollDelta: Int? = nil,
        clickButton: MouseButtonKind? = nil,
        clickCount: Int? = nil,
        axActionName: String? = nil
    ) {
        self.kind = kind
        self.tier = tier
        self.summary = summary
        self.fireOnPartial = fireOnPartial
        self.confidence = confidence
        self.requiresConfirmation = requiresConfirmation
        self.speculativeWarmup = speculativeWarmup
        self.recommendedEndpointMs = recommendedEndpointMs
        self.target = target
        self.text = text
        self.key = key
        self.hotkeyName = hotkeyName
        self.scrollDirection = scrollDirection
        self.scrollDelta = scrollDelta
        self.clickButton = clickButton
        self.clickCount = clickCount
        self.axActionName = axActionName
    }
}

/// Live latency telemetry recorded for each voice utterance / event.
public struct VoiceLatencyMetrics: Codable, Equatable, Sendable {
    public var warmupMs: Double?
    public var startToListeningMs: Double?
    public var speechOnsetToFirstPartialMs: Double?
    public var speechEndToFinalMs: Double?
    public var interpretMs: Double?
    public var reactionDispatchMs: Double?
    public var endToReactionMs: Double?
    public var usedSpeculativeFirstPartial: Bool

    public init(
        warmupMs: Double? = nil,
        startToListeningMs: Double? = nil,
        speechOnsetToFirstPartialMs: Double? = nil,
        speechEndToFinalMs: Double? = nil,
        interpretMs: Double? = nil,
        reactionDispatchMs: Double? = nil,
        endToReactionMs: Double? = nil,
        usedSpeculativeFirstPartial: Bool = false
    ) {
        self.warmupMs = warmupMs
        self.startToListeningMs = startToListeningMs
        self.speechOnsetToFirstPartialMs = speechOnsetToFirstPartialMs
        self.speechEndToFinalMs = speechEndToFinalMs
        self.interpretMs = interpretMs
        self.reactionDispatchMs = reactionDispatchMs
        self.endToReactionMs = endToReactionMs
        self.usedSpeculativeFirstPartial = usedSpeculativeFirstPartial
    }
}

public enum VoiceEventKind: String, Codable, Equatable, Sendable {
    case stateChanged = "state_changed"
    case speechStart = "speech_start"
    case partialTranscript = "partial_transcript"
    case finalTranscript = "final_transcript"
    case reactionExecuted = "reaction_executed"
    case agentGoalReady = "agent_goal_ready"
    case error
}

public struct VoiceEvent: Codable, Equatable, Sendable {
    public let seq: UInt64
    public let timestampMs: Double
    public let utteranceId: UInt64
    public let kind: VoiceEventKind
    public let confirmedText: String
    public let volatileText: String
    public let fullText: String
    public let isFinal: Bool
    public let intent: VoiceIntent?
    public let reactionExecuted: Bool
    public let reactionMessage: String?
    public let latency: VoiceLatencyMetrics?

    public init(
        seq: UInt64,
        timestampMs: Double,
        utteranceId: UInt64,
        kind: VoiceEventKind,
        confirmedText: String = "",
        volatileText: String = "",
        fullText: String = "",
        isFinal: Bool = false,
        intent: VoiceIntent? = nil,
        reactionExecuted: Bool = false,
        reactionMessage: String? = nil,
        latency: VoiceLatencyMetrics? = nil
    ) {
        self.seq = seq
        self.timestampMs = timestampMs
        self.utteranceId = utteranceId
        self.kind = kind
        self.confirmedText = confirmedText
        self.volatileText = volatileText
        self.fullText = fullText
        self.isFinal = isFinal
        self.intent = intent
        self.reactionExecuted = reactionExecuted
        self.reactionMessage = reactionMessage
        self.latency = latency
    }
}
