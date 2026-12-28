import Foundation

/// Sub-millisecond deterministic voice intent interpreter for Freefall.
/// Runs on EVERY volatile partial and final transcript with zero regex backtracking or LLM overhead:
/// - Tier 0 (`safetyReflex`): Barge-in stop/pause/cancel, confirmation approve/deny, release keys, stop listening.
/// - Tier 1 (`desktopReflex`): Instant native scroll, app switch, click, AX target press/focus, hotkeys, typing, overlay clear/highlight.
/// - Tier 2 (`agentGoal`): Open-ended or multi-step spoken goals escalated to Freefall's tiered agent runner, with speculative AX/screen pre-warming.
public enum VoiceInterpreter {
    /// Common words that indicate a multi-clause instruction (must route to `agentGoal`, NOT a Tier-0 single reflex).
    private static let multiClauseConnectors: Set<String> = [
        "and", "then", "after", "before", "while", "until", "because", "if",
        "summarize", "summary", "email", "message", "reply", "draft", "explain",
        "compare", "analyze", "check", "read", "find", "search", "look", "tell",
        "create", "make", "build", "fix", "edit", "rename", "move", "upload", "download"
    ]

    /// Sensitive / destructive keywords that must NEVER auto-execute as Tier-0 reflexes.
    private static let destructiveKeywords: Set<String> = [
        "delete", "erase", "wipe", "format", "uninstall", "trash", "destroy",
        "purchase", "buy", "checkout", "pay", "payment", "transfer", "wire",
        "password", "passwords", "secret", "secrets", "credential", "credentials", "sudo"
    ]

    /// Exact standalone safety emergency-stop phrases (safe to fire immediately on volatile partial!).
    private static let emergencyStopPhrases: Set<String> = [
        "stop", "stop it", "stop now", "stop right now", "stop freefall", "freefall stop",
        "halt", "abort", "freeze", "pause", "pause it", "pause freefall",
        "hold on", "wait stop", "cancel", "cancel that", "cancel it", "never mind", "nevermind"
    ]

    private static let resumePhrases: Set<String> = [
        "resume", "continue", "keep going", "go ahead", "unpause"
    ]

    private static let approvePhrases: Set<String> = [
        "approve", "allow", "allow once", "confirm", "yes allow", "yes approve", "approve it", "allow it"
    ]

    private static let denyPhrases: Set<String> = [
        "deny", "reject", "decline", "don't allow", "do not allow", "no cancel", "deny it"
    ]

    private static let releaseKeysPhrases: Set<String> = [
        "release keys", "release all keys", "unstick keys", "clear keys"
    ]

    private static let stopListeningPhrases: Set<String> = [
        "stop listening", "mute mic", "mute microphone", "mic off", "microphone off",
        "turn off mic", "turn off microphone", "end voice", "close voice", "voice off"
    ]

    /// Direct keyboard chord aliases (safe, non-destructive shortcuts only — intentionally excludes `cmd+q` / delete-all).
    private static let shortcutMap: [String: (key: String, label: String)] = [
        "undo": ("cmd+z", "Undo"),
        "undo that": ("cmd+z", "Undo"),
        "redo": ("cmd+shift+z", "Redo"),
        "redo that": ("cmd+shift+z", "Redo"),
        "copy": ("cmd+c", "Copy"),
        "copy that": ("cmd+c", "Copy"),
        "copy it": ("cmd+c", "Copy"),
        "paste": ("cmd+v", "Paste"),
        "paste that": ("cmd+v", "Paste"),
        "paste it": ("cmd+v", "Paste"),
        "cut": ("cmd+x", "Cut"),
        "cut that": ("cmd+x", "Cut"),
        "select all": ("cmd+a", "Select All"),
        "save": ("cmd+s", "Save"),
        "save file": ("cmd+s", "Save"),
        "save this": ("cmd+s", "Save"),
        "new tab": ("cmd+t", "New Tab"),
        "open new tab": ("cmd+t", "New Tab"),
        "close tab": ("cmd+w", "Close Tab"),
        "close this tab": ("cmd+w", "Close Tab"),
        "reopen tab": ("cmd+shift+t", "Reopen Tab"),
        "refresh": ("cmd+r", "Refresh"),
        "reload": ("cmd+r", "Reload"),
        "reload page": ("cmd+r", "Reload"),
        "go back": ("cmd+[", "Go Back"),
        "navigate back": ("cmd+[", "Go Back"),
        "back": ("cmd+[", "Go Back"),
        "go forward": ("cmd+]", "Go Forward"),
        "navigate forward": ("cmd+]", "Go Forward"),
        "forward": ("cmd+]", "Go Forward"),
        "find": ("cmd+f", "Find"),
        "zoom in": ("cmd+=", "Zoom In"),
        "zoom out": ("cmd+-", "Zoom Out"),
        "reset zoom": ("cmd+0", "Reset Zoom"),
        "next window": ("cmd+`", "Next Window"),
        "switch window": ("cmd+`", "Switch Window"),
        "minimize": ("cmd+m", "Minimize"),
        "minimize window": ("cmd+m", "Minimize Window"),
        "hide window": ("cmd+h", "Hide App"),
        "spotlight": ("cmd+space", "Spotlight"),
        "open spotlight": ("cmd+space", "Spotlight"),
        "press enter": ("return", "Press Enter"),
        "hit enter": ("return", "Press Enter"),
        "press return": ("return", "Press Return"),
        "hit return": ("return", "Press Return"),
        "enter": ("return", "Press Enter"),
        "press escape": ("escape", "Press Escape"),
        "hit escape": ("escape", "Press Escape"),
        "escape": ("escape", "Press Escape"),
        "press tab": ("tab", "Press Tab"),
        "hit tab": ("tab", "Press Tab"),
        "press space": ("space", "Press Space"),
        "hit space": ("space", "Press Space"),
        "press spacebar": ("space", "Press Space"),
        "backspace": ("backspace", "Backspace"),
        "press up": ("up", "Up Arrow"),
        "press down": ("down", "Down Arrow"),
        "press left": ("left", "Left Arrow"),
        "press right": ("right", "Right Arrow")
    ]

    /// Spoken key names that should map to `keyPress` instead of `axAction` when preceded by "press"/"hit".
    private static let directKeyWordMap: [String: String] = [
        "enter": "return",
        "return": "return",
        "escape": "escape",
        "esc": "escape",
        "tab": "tab",
        "space": "space",
        "spacebar": "space",
        "backspace": "backspace",
        "up": "up",
        "down": "down",
        "left": "left",
        "right": "right",
        "home": "home",
        "end": "end"
    ]

    /// Fast-lookup normalized app name canonicalization for common macOS apps.
    private static let appAliases: [String: String] = [
        "chrome": "Google Chrome",
        "google chrome": "Google Chrome",
        "safari": "Safari",
        "finder": "Finder",
        "terminal": "Terminal",
        "iterm": "iTerm",
        "iterm2": "iTerm",
        "notes": "Notes",
        "apple notes": "Notes",
        "mail": "Mail",
        "messages": "Messages",
        "slack": "Slack",
        "discord": "Discord",
        "spotify": "Spotify",
        "music": "Music",
        "calendar": "Calendar",
        "reminders": "Reminders",
        "settings": "System Settings",
        "system settings": "System Settings",
        "system preferences": "System Settings",
        "vs code": "Visual Studio Code",
        "vscode": "Visual Studio Code",
        "visual studio code": "Visual Studio Code",
        "cursor": "Cursor",
        "xcode": "Xcode",
        "arc": "Arc",
        "firefox": "Firefox",
        "notion": "Notion",
        "figma": "Figma",
        "preview": "Preview",
        "calculator": "Calculator",
        "activity monitor": "Activity Monitor",
        "zoom": "zoom.us"
    ]

    /// Core entry point: interprets a live partial or final transcript in < 0.1 ms.
    public static func interpret(
        transcript rawTranscript: String,
        mode: VoiceListenMode = .liveReact,
        isFinal: Bool = true,
        hasPendingConfirmation: Bool = false,
        isGoalRunning: Bool = false
    ) -> VoiceIntent {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VoiceIntent(kind: .none, tier: .none, summary: "Listening…", confidence: 0)
        }

        // Normalize for fast matching while keeping raw casing for payload extraction.
        let cleaned = stripLeadingWakeAndPoliteness(trimmed)
        let norm = normalizeCommand(cleaned)
        guard !norm.isEmpty else {
            return VoiceIntent(kind: .none, tier: .none, summary: "Listening…", confidence: 0)
        }
        let words = norm.split(separator: " ").map(String.init)

        // 1. Always evaluate safety / session reflexes FIRST (even in dictate or transcribeOnly modes).
        if stopListeningPhrases.contains(norm) {
            return VoiceIntent(
                kind: .stopListening,
                tier: .safetyReflex,
                summary: "Stop listening",
                fireOnPartial: true,
                confidence: 0.99,
                recommendedEndpointMs: 180
            )
        }
        if releaseKeysPhrases.contains(norm) {
            return VoiceIntent(
                kind: .releaseKeys,
                tier: .safetyReflex,
                summary: "Release keys",
                fireOnPartial: true,
                confidence: 0.99,
                recommendedEndpointMs: 180
            )
        }
        if hasPendingConfirmation {
            if approvePhrases.contains(norm) || norm == "yes" {
                return VoiceIntent(
                    kind: .confirmApprove,
                    tier: .safetyReflex,
                    summary: "Approve action",
                    fireOnPartial: norm != "yes" || isFinal,
                    confidence: 0.98,
                    recommendedEndpointMs: 180
                )
            }
            if denyPhrases.contains(norm) || norm == "no" {
                return VoiceIntent(
                    kind: .confirmDeny,
                    tier: .safetyReflex,
                    summary: "Cancel action",
                    fireOnPartial: norm != "no" || isFinal,
                    confidence: 0.98,
                    recommendedEndpointMs: 180
                )
            }
        }
        if emergencyStopPhrases.contains(norm) {
            // Fire immediately on partial! (If a goal is running or interrupt is desired, zero wait.)
            return VoiceIntent(
                kind: .emergencyStop,
                tier: .safetyReflex,
                summary: isGoalRunning ? "Stop Freefall" : "Stop / Pause",
                fireOnPartial: true,
                confidence: 0.99,
                recommendedEndpointMs: 180
            )
        }
        if resumePhrases.contains(norm) {
            return VoiceIntent(
                kind: .resume,
                tier: .safetyReflex,
                summary: "Resume",
                fireOnPartial: false,
                confidence: 0.95,
                recommendedEndpointMs: 220
            )
        }

        // 2. Dictation mode: everything other than safety reflexes becomes direct typing.
        if mode == .dictate {
            let preview = trimmed.count > 44 ? String(trimmed.prefix(44)) + "…" : trimmed
            return VoiceIntent(
                kind: .typeText,
                tier: .desktopReflex,
                summary: "Dictate \"\(preview)\"",
                fireOnPartial: false,
                confidence: 0.96,
                recommendedEndpointMs: 420,
                text: trimmed
            )
        }

        // Check destructive guard up front: destructive utterances ALWAYS route to agentGoal with confirmation.
        let hasDestructive = words.contains { destructiveKeywords.contains($0) }
        if hasDestructive {
            let preview = cleaned.count > 52 ? String(cleaned.prefix(52)) + "…" : cleaned
            return VoiceIntent(
                kind: .agentGoal,
                tier: .agentGoal,
                summary: "Agent (confirm): \(preview)",
                fireOnPartial: false,
                confidence: 0.9,
                requiresConfirmation: true,
                speculativeWarmup: .both,
                recommendedEndpointMs: 550,
                text: cleaned
            )
        }

        // 3. Direct Typing / Dictation prefix (`type ...`, `dictate ...`, `write ...`)
        if let typedPayload = extractRawPayload(from: cleaned, prefixes: ["type ", "dictate ", "write ", "enter text "])
        {
            let cleanPayload = stripTrailingSentenceDotIfSingleCommand(typedPayload)
            let preview = cleanPayload.count > 40 ? String(cleanPayload.prefix(40)) + "…" : cleanPayload
            return VoiceIntent(
                kind: .typeText,
                tier: .desktopReflex,
                summary: "Type \"\(preview)\"",
                fireOnPartial: false,
                confidence: 0.96,
                recommendedEndpointMs: 360,
                text: cleanPayload
            )
        }

        // 4. Overlay Commands (`clear annotations`, `clear screen`, `highlight here`)
        if norm == "clear annotations" || norm == "clear screen" || norm == "clear overlay" || norm == "clear drawings"
            || norm == "clear highlights" || norm == "hide annotations" || norm == "clear annotation"
        {
            return VoiceIntent(
                kind: .overlayClear,
                tier: .desktopReflex,
                summary: "Clear annotations",
                fireOnPartial: false,
                confidence: 0.98,
                recommendedEndpointMs: 220
            )
        }
        if norm == "highlight here" || norm == "mark here" || norm == "circle here" || norm == "annotate here"
            || norm == "point here" || norm == "highlight cursor"
        {
            return VoiceIntent(
                kind: .overlayHighlight,
                tier: .desktopReflex,
                summary: "Highlight cursor",
                fireOnPartial: false,
                confidence: 0.96,
                recommendedEndpointMs: 220
            )
        }

        // 5. Scroll Reflexes (`scroll down`, `scroll up a lot`, `page down`, `page up`, etc.)
        if let scrollIntent = parseScroll(norm: norm, words: words) {
            return scrollIntent
        }

        // 6. Symbolic macOS Hotkeys
        if norm == "mission control" || norm == "show mission control" || norm == "show all windows" {
            return VoiceIntent(
                kind: .hotkey,
                tier: .desktopReflex,
                summary: "Mission Control",
                fireOnPartial: false,
                confidence: 0.97,
                recommendedEndpointMs: 220,
                hotkeyName: "mission_control"
            )
        }
        if norm == "show desktop" || norm == "hide all windows" {
            return VoiceIntent(
                kind: .hotkey,
                tier: .desktopReflex,
                summary: "Show Desktop",
                fireOnPartial: false,
                confidence: 0.97,
                recommendedEndpointMs: 220,
                hotkeyName: "show_desktop"
            )
        }
        if norm == "screenshot" || norm == "take a screenshot" || norm == "take screenshot" {
            return VoiceIntent(
                kind: .hotkey,
                tier: .desktopReflex,
                summary: "Screenshot",
                fireOnPartial: false,
                confidence: 0.95,
                recommendedEndpointMs: 240,
                hotkeyName: "screenshot_file"
            )
        }

        // 7. Exact Keyboard Shortcuts
        if let shortcut = shortcutMap[norm] {
            return VoiceIntent(
                kind: .keyPress,
                tier: .desktopReflex,
                summary: shortcut.label,
                fireOnPartial: false,
                confidence: 0.97,
                recommendedEndpointMs: 220,
                key: shortcut.key
            )
        }

        // 8. Pointer Clicks (`click`, `double click`, `right click`, `triple click`, `middle click`)
        if let clickIntent = parsePointerClick(norm: norm) {
            return clickIntent
        }

        // 9. App Activation (`open Safari`, `switch to Terminal`, `focus Slack`, `show Finder`)
        if let appIntent = parseAppActivate(cleaned: cleaned, norm: norm) {
            return appIntent
        }

        // 10. Direct Accessibility Element Action (`click Export`, `press Save`, `focus Search`)
        if let axIntent = parseAXAction(cleaned: cleaned, norm: norm) {
            return axIntent
        }

        // 11. Partial-only speculative warmup hints while user is still speaking a longer goal
        let warmup = inferSpeculativeWarmup(words: words)
        let preview = cleaned.count > 52 ? String(cleaned.prefix(52)) + "…" : cleaned
        return VoiceIntent(
            kind: .agentGoal,
            tier: .agentGoal,
            summary: "Agent: \(preview)",
            fireOnPartial: false,
            confidence: words.count >= 2 ? 0.88 : 0.65,
            requiresConfirmation: false,
            speculativeWarmup: warmup,
            recommendedEndpointMs: words.count <= 2 ? 480 : 540,
            text: cleaned
        )
    }

    // MARK: - Sub-parsers

    private static func parseScroll(norm: String, words: [String]) -> VoiceIntent? {
        if norm == "page down" {
            return VoiceIntent(
                kind: .scroll, tier: .desktopReflex, summary: "Page down",
                confidence: 0.98, recommendedEndpointMs: 220,
                scrollDirection: .down, scrollDelta: -1050
            )
        }
        if norm == "page up" {
            return VoiceIntent(
                kind: .scroll, tier: .desktopReflex, summary: "Page up",
                confidence: 0.98, recommendedEndpointMs: 220,
                scrollDirection: .up, scrollDelta: 1050
            )
        }
        guard words.first == "scroll", words.count >= 2, words.count <= 5 else { return nil }
        // Ensure it doesn't contain a multi-clause connector like "scroll down and open Safari"
        if words.dropFirst(1).contains(where: { multiClauseConnectors.contains($0) }) {
            return nil
        }

        let dirWord = words[1]
        let direction: VoiceScrollDirection
        let sign: Int
        switch dirWord {
        case "down": direction = .down; sign = -1
        case "up": direction = .up; sign = 1
        case "left": direction = .left; sign = 1
        case "right": direction = .right; sign = -1
        default: return nil
        }

        var magnitude = 480
        var qualifier = ""
        let rest = words.dropFirst(2).joined(separator: " ")
        switch rest {
        case "", "now", "please":
            magnitude = 480
        case "a little", "a bit", "slightly", "small", "tiny bit":
            magnitude = 200
            qualifier = " slightly"
        case "more", "further", "again":
            magnitude = 640
            qualifier = " more"
        case "a lot", "far", "fast", "way", "big", "all the way":
            magnitude = 1050
            qualifier = " fast"
        default:
            return nil
        }

        return VoiceIntent(
            kind: .scroll,
            tier: .desktopReflex,
            summary: "Scroll \(direction.rawValue)\(qualifier)",
            fireOnPartial: false,
            confidence: 0.98,
            recommendedEndpointMs: 220,
            scrollDirection: direction,
            scrollDelta: sign * magnitude
        )
    }

    private static func parsePointerClick(norm: String) -> VoiceIntent? {
        switch norm {
        case "click", "click here", "left click", "left click here", "single click":
            return VoiceIntent(
                kind: .clickPointer, tier: .desktopReflex, summary: "Click",
                confidence: 0.96, recommendedEndpointMs: 240,
                clickButton: .left, clickCount: 1
            )
        case "double click", "double click here":
            return VoiceIntent(
                kind: .clickPointer, tier: .desktopReflex, summary: "Double-click",
                confidence: 0.98, recommendedEndpointMs: 220,
                clickButton: .left, clickCount: 2
            )
        case "triple click", "triple click here":
            return VoiceIntent(
                kind: .clickPointer, tier: .desktopReflex, summary: "Triple-click",
                confidence: 0.98, recommendedEndpointMs: 220,
                clickButton: .left, clickCount: 3
            )
        case "right click", "right click here", "secondary click", "context click":
            return VoiceIntent(
                kind: .clickPointer, tier: .desktopReflex, summary: "Right-click",
                confidence: 0.98, recommendedEndpointMs: 220,
                clickButton: .right, clickCount: 1
            )
        case "middle click", "middle click here":
            return VoiceIntent(
                kind: .clickPointer, tier: .desktopReflex, summary: "Middle-click",
                confidence: 0.97, recommendedEndpointMs: 220,
                clickButton: .middle, clickCount: 1
            )
        default:
            return nil
        }
    }

    private static func parseAppActivate(cleaned: String, norm: String) -> VoiceIntent? {
        let prefixes = ["open ", "switch to ", "go to ", "show ", "bring up ", "launch ", "activate "]
        guard let rawTarget = extractRawPayload(from: cleaned, prefixes: prefixes) else { return nil }
        let targetNorm = normalizeCommand(rawTarget)
        guard !targetNorm.isEmpty else { return nil }
        let targetWords = targetNorm.split(separator: " ").map(String.init)
        guard targetWords.count >= 1 && targetWords.count <= 3 else { return nil }
        if targetWords.contains(where: { multiClauseConnectors.contains($0) }) { return nil }
        // Exclude generic non-app nouns like "open the link", "open this file", "open a new window"
        let nonAppStarts: Set<String> = [
            "the", "this", "that", "a", "an", "my", "it", "link", "file", "tab", "window", "menu", "document", "folder",
            "page"
        ]
        if let first = targetWords.first, nonAppStarts.contains(first), appAliases[targetNorm] == nil {
            return nil
        }

        let canonical =
            appAliases[targetNorm]
            ?? rawTarget.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        guard !canonical.isEmpty else { return nil }
        return VoiceIntent(
            kind: .appActivate,
            tier: .desktopReflex,
            summary: "Open \(canonical)",
            fireOnPartial: false,
            confidence: appAliases[targetNorm] != nil ? 0.98 : 0.90,
            speculativeWarmup: .none,
            recommendedEndpointMs: 260,
            target: canonical
        )
    }

    private static func parseAXAction(cleaned: String, norm: String) -> VoiceIntent? {
        let actionPrefixes: [(prefix: String, axAction: String, verbLabel: String)] = [
            ("click on the ", "press", "Click"),
            ("click the ", "press", "Click"),
            ("click on ", "press", "Click"),
            ("click ", "press", "Click"),
            ("press the ", "press", "Press"),
            ("press ", "press", "Press"),
            ("tap the ", "press", "Tap"),
            ("tap ", "press", "Tap"),
            ("hit the ", "press", "Press"),
            ("hit ", "press", "Press"),
            ("focus on the ", "focus", "Focus"),
            ("focus the ", "focus", "Focus"),
            ("focus ", "focus", "Focus")
        ]

        for spec in actionPrefixes {
            guard let rawTarget = extractRawPayload(from: cleaned, prefixes: [spec.prefix]) else { continue }
            var targetClean = rawTarget.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
            // Strip trailing filler words like "button" / "link" / "icon" so "click the export button" matches AX title "Export"!
            let targetLower = targetClean.lowercased()
            let lowerWords = targetLower.split(separator: " ").map(String.init)
            guard !lowerWords.isEmpty, lowerWords.count <= 4 else { return nil }
            if lowerWords.contains(where: { multiClauseConnectors.contains($0) }) { return nil }

            // If user said "press enter" / "hit escape", route to keyPress instead of AX!
            if lowerWords.count == 1, let keyName = directKeyWordMap[lowerWords[0]] {
                return VoiceIntent(
                    kind: .keyPress,
                    tier: .desktopReflex,
                    summary: "Press \(lowerWords[0].capitalized)",
                    fireOnPartial: false,
                    confidence: 0.97,
                    recommendedEndpointMs: 220,
                    key: keyName
                )
            }

            // Strip optional trailing UI role nouns ("button", "tab", "link", "field", "icon", "menu")
            let roleSuffixes: Set<String> = ["button", "link", "tab", "icon", "item"]
            if lowerWords.count >= 2, let last = lowerWords.last, roleSuffixes.contains(last) {
                let rawParts = targetClean.split(separator: " ")
                if rawParts.count == lowerWords.count {
                    targetClean = rawParts.dropLast().joined(separator: " ")
                }
            }

            // Avoid matching "focus <known app>" as AX action — route known apps to appActivate!
            if spec.axAction == "focus", let canonicalApp = appAliases[targetClean.lowercased()] {
                return VoiceIntent(
                    kind: .appActivate,
                    tier: .desktopReflex,
                    summary: "Focus \(canonicalApp)",
                    fireOnPartial: false,
                    confidence: 0.96,
                    recommendedEndpointMs: 240,
                    target: canonicalApp
                )
            }

            guard !targetClean.isEmpty else { return nil }
            return VoiceIntent(
                kind: .axAction,
                tier: .desktopReflex,
                summary: "\(spec.verbLabel) \"\(targetClean)\"",
                fireOnPartial: false,
                confidence: 0.92,
                speculativeWarmup: .ax,
                recommendedEndpointMs: 280,
                target: targetClean,
                axActionName: spec.axAction
            )
        }
        return nil
    }

    private static func inferSpeculativeWarmup(words: [String]) -> SpeculativeWarmupHint {
        guard let first = words.first else { return .none }
        switch first {
        case "click", "press", "tap", "select", "focus", "toggle", "check", "uncheck":
            return .ax
        case "what", "whats", "describe", "read", "summarize", "explain", "where", "look", "see", "find", "show":
            return .both
        default:
            return words.count >= 3 ? .both : .none
        }
    }

    // MARK: - Fast String Normalization Helpers

    private static func stripLeadingWakeAndPoliteness(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "hey freefall,", "hey freefall ", "ok freefall,", "ok freefall ",
            "okay freefall,", "okay freefall ", "freefall,", "freefall ",
            "please ", "can you ", "could you ", "would you "
        ]
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for p in prefixes {
                if lower.hasPrefix(p) {
                    s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return s
    }

    /// Strips punctuation and collapses whitespace into single ASCII spaces (lowercased).
    public static func normalizeCommand(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var lastWasSpace = true
        for ch in raw.lowercased() {
            if ch.isLetter || ch.isNumber || ch == "'" {
                out.append(ch)
                lastWasSpace = false
            } else {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            }
        }
        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    private static func extractRawPayload(from raw: String, prefixes: [String]) -> String? {
        let lower = raw.lowercased()
        for p in prefixes {
            if lower.hasPrefix(p) {
                let rest = String(raw.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty {
                    return rest
                }
            }
        }
        return nil
    }

    private static func stripTrailingSentenceDotIfSingleCommand(_ s: String) -> String {
        if s.hasSuffix("."), !s.dropLast().contains(".") {
            return String(s.dropLast())
        }
        return s
    }
}
