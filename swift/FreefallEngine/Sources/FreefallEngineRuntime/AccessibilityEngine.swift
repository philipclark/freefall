import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import FreefallCore

struct AXSnapshotResponse: Codable {
    let revision: Int
    let baseRevision: Int?
    let isBaseline: Bool
    let appName: String
    let bundleIdentifier: String?
    let pid: Int32
    let focusedElementID: Int?
    let elementCount: Int
    let truncated: Bool
    let textPresentation: String
    let elements: [RenderedAXElement]
    let diff: [AXDiffEntry]?
}

struct AXActionResult: Codable {
    let ok: Bool
    let outcomeUnknown: Bool
    let elementID: Int
    let revision: Int
    let pid: Int32
    let action: String
    let detail: String
}

private struct StoredAXSnapshot {
    let revision: Int
    let pid: Int32
    let tree: RenderedAXTree
    let liveElements: [Int: AXUIElement]
    let elementPairs: [(id: Int, ax: AXUIElement)]
}

/// Reimplements Skydive's `AccessibilitySupport` + `ComputerUseCore` runtime:
/// - Forces AX enablement on Electron/Chromium apps (`AXManualAccessibility` & `AXEnhancedUserInterface`)
/// - Matches retained live AXUIElements across revisions via `CFEqual` + `AXIdentifier` (never blind array indices)
/// - Scopes snapshots per session/sessionKey and revision/PID
/// - Type-safe `CFGetTypeID` unboxing and clamped `safeAXInt` formatting
final class AccessibilityEngine {
    static let connectionScopePrefix = "conn:"
    static let explicitScopePrefix = "custom:"
    private static let maxExplicitScopes = 32
    private static let explicitScopeTTLNs: UInt64 = 900_000_000_000  // 15 minutes (monotonic uptime ns)

    private let snapshotQueue = DispatchQueue(label: "freefall.ax.serial", qos: .userInteractive)
    private var revisionCounter = 0
    private var sessionsByID: [String: [Int: StoredAXSnapshot]] = [:]
    private var latestRevBySession: [String: Int] = [:]
    private var explicitScopeLastAccessNs: [String: UInt64] = [:]

    static func scopeKey(sessionId: String, explicitKey: String?) -> String {
        if let ek = explicitKey, !ek.isEmpty {
            return "\(explicitScopePrefix)\(ek)"
        }
        return "\(connectionScopePrefix)\(sessionId)"
    }

    private func pruneExplicitScopesLocked(nowNs: UInt64) {
        let expired = explicitScopeLastAccessNs.filter {
            nowNs >= $0.value && (nowNs - $0.value) > Self.explicitScopeTTLNs
        }.map(\.key)
        for key in expired {
            explicitScopeLastAccessNs.removeValue(forKey: key)
            sessionsByID.removeValue(forKey: key)
            latestRevBySession.removeValue(forKey: key)
        }
        if explicitScopeLastAccessNs.count > Self.maxExplicitScopes {
            let sorted = explicitScopeLastAccessNs.sorted { $0.value < $1.value }
            let excess = sorted.count - Self.maxExplicitScopes
            for (key, _) in sorted.prefix(excess) {
                explicitScopeLastAccessNs.removeValue(forKey: key)
                sessionsByID.removeValue(forKey: key)
                latestRevBySession.removeValue(forKey: key)
            }
        }
    }

    func releaseSession(_ sessionId: String) {
        let key = "\(Self.connectionScopePrefix)\(sessionId)"
        snapshotQueue.sync {
            sessionsByID.removeValue(forKey: key)
            latestRevBySession.removeValue(forKey: key)
        }
    }

    private static let axMessagingTimeoutSeconds: Float = 0.5
    private static let axActionMessagingTimeoutSeconds: Float = 2.0

    private static func makeAXUnresponsiveError(_ context: String) -> NSError {
        NSError(
            domain: "FreefallAX", code: 504,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Accessibility IPC timed out or target application became unresponsive (\(context), AXError.cannotComplete)."
            ])
    }

    func enableAccessibilityForApp(pid: Int32, preMutationAuthorize: (() throws -> Void)? = nil) throws {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Self.axMessagingTimeoutSeconds)
        try preMutationAuthorize?()
        let e1 = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        if e1 == .cannotComplete {
            throw Self.makeAXUnresponsiveError("AXEnhancedUserInterface")
        }
        try preMutationAuthorize?()
        let e2 = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if e2 == .cannotComplete {
            throw Self.makeAXUnresponsiveError("AXManualAccessibility")
        }
    }

    private static let terminalAppNames: Set<String> = [
        "terminal", "iterm2", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm", "hyper", "rio"
    ]

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable",
        "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm"
    ]

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    private static let editableSubroles: Set<String> = [
        "AXSearchField", "AXSecureTextField"
    ]

    /// Verifies that the currently focused macOS UI element accepts text input (preventing accidental
    /// single-key app shortcuts like muting a Gmail thread when an address bar/input didn't take focus).
    func assertFocusedElementEditable() throws {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return
        }
        let appName = front.localizedName ?? "Unknown App"
        let lowerName = appName.lowercased()
        let lowerBundle = front.bundleIdentifier?.lowercased() ?? ""
        if Self.terminalAppNames.contains(lowerName) || Self.terminalBundleIDs.contains(lowerBundle) {
            return
        }

        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.35)
        var focusedRef: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        if err != .success || focusedRef == nil {
            let axApp = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.35)
            err = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        }
        guard err == .success, let rawEl = focusedRef, CFGetTypeID(rawEl) == AXUIElementGetTypeID() else {
            throw NSError(
                domain: "FreefallFocusGuard", code: 409,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Typing blocked: no editable text element is focused in '\(appName)'. Click/focus the target input field first, use open_url to navigate to web URLs, or pass allowUnfocused: true if intentionally typing into a canvas/custom control."
                ])
        }
        let focusedEl = unsafeBitCast(rawEl, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focusedEl, 0.35)

        let role = (try? copyStringAttr(focusedEl, kAXRoleAttribute)) ?? "AXUnknown"
        let subrole = (try? copyStringAttr(focusedEl, kAXSubroleAttribute)) ?? ""
        if Self.editableRoles.contains(role) || Self.editableSubroles.contains(subrole) {
            return
        }
        if (try? copyBoolAttr(focusedEl, "AXEditable")) == true {
            return
        }
        var valueSettable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(focusedEl, kAXValueAttribute as CFString, &valueSettable) == .success,
            valueSettable.boolValue,
            role != "AXWebArea" && role != "AXWindow" && role != "AXScrollArea" && role != "AXGroup"
        {
            return
        }

        throw NSError(
            domain: "FreefallFocusGuard", code: 409,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Typing blocked: focused element in '\(appName)' is [\(role)] (not an editable text field). Click/focus the input field first, use open_url to open URLs directly, or pass allowUnfocused: true for terminals/canvas apps."
            ])
    }

    func resolveApp(nameOrBundleId: String) throws -> NSRunningApplication {
        let query = nameOrBundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            throw NSError(
                domain: "FreefallAX", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Application name or bundle identifier cannot be empty."])
        }
        let apps = NSWorkspace.shared.runningApplications
        // Prefer regular foreground GUI apps over background helpers/agents when multiple processes match
        let preferRegular: ([NSRunningApplication]) -> [NSRunningApplication] = { candidates in
            let regular = candidates.filter { $0.activationPolicy == .regular }
            return regular.isEmpty ? candidates : regular
        }
        let exactBundles = preferRegular(apps.filter { $0.bundleIdentifier?.lowercased() == query })
        if let first = exactBundles.first {
            return first
        }
        let exactNames = preferRegular(apps.filter { $0.localizedName?.lowercased() == query })
        if let first = exactNames.first {
            return first
        }
        let partials = preferRegular(apps.filter { $0.localizedName?.lowercased().contains(query) == true })
        if partials.count == 1 {
            return partials[0]
        }
        if partials.count > 1 {
            let names = partials.compactMap(\.localizedName).joined(separator: ", ")
            throw NSError(
                domain: "FreefallAX", code: 409,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Ambiguous application query '\(nameOrBundleId)' matched multiple apps: [\(names)]. Specify exact name or bundle ID."
                ])
        }
        throw NSError(
            domain: "FreefallAX", code: 404,
            userInfo: [
                NSLocalizedDescriptionKey: "No running application matches '\(nameOrBundleId)'."
            ])
    }

    func activateApp(nameOrBundleId: String, preMutationAuthorize: (() throws -> Void)? = nil) throws -> (
        ok: Bool, appName: String, pid: Int32
    ) {
        let match = try resolveApp(nameOrBundleId: nameOrBundleId)
        let targetPID = match.processIdentifier
        try preMutationAuthorize?()

        // 1. Cooperative activation (macOS 14+ yields activation if Freefall itself is active; async avoids main-queue deadlock in headless engine!)
        if #available(macOS 14.0, *) {
            if Thread.isMainThread {
                NSApp?.yieldActivation(to: match)
            } else {
                DispatchQueue.main.async {
                    NSApp?.yieldActivation(to: match)
                }
            }
        }
        _ = match.activate(options: [.activateAllWindows])

        let isFrontmost: () -> Bool = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
        }

        // 2. Fallback if macOS 14+ cooperative activation refused a background process:
        //    set AXFrontmost=true and launch/activate via NSWorkspace.openApplication(activates: true).
        if !isFrontmost() {
            let axApp = AXUIElementCreateApplication(targetPID)
            AXUIElementSetMessagingTimeout(axApp, 0.35)
            _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

            if !isFrontmost(), let bundleURL = match.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                let sem = DispatchSemaphore(value: 0)
                NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg) { _, _ in
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 0.35)
            }
        }

        // 3. Poll actual frontmost PID up to 400 ms so `ok` reflects ground truth
        let deadline = DispatchTime.now().uptimeNanoseconds + 400_000_000
        while !isFrontmost() && DispatchTime.now().uptimeNanoseconds < deadline {
            try preMutationAuthorize?()
            Thread.sleep(forTimeInterval: 0.02)
        }
        let ok = isFrontmost()
        try preMutationAuthorize?()
        // Treat post-activation AX enablement timeouts as non-fatal so an already-activated app
        // does not fail the RPC or release the session's held keys (P3-4); still propagate cancellations!
        do {
            try enableAccessibilityForApp(pid: targetPID, preMutationAuthorize: preMutationAuthorize)
        } catch let cancelErr as InputEngineError {
            throw cancelErr
        } catch {
            // Best-effort post-activation enablement failed/timed out; activation itself succeeded.
        }
        return (ok, match.localizedName ?? nameOrBundleId, targetPID)
    }

    func openURL(
        urlString: String,
        appName: String? = nil,
        preMutationAuthorize: (() throws -> Void)? = nil
    ) throws -> (ok: Bool, url: String, appName: String?) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
            let scheme = comps.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = comps.host, !host.isEmpty,
            let url = comps.url
        else {
            throw NSError(
                domain: "FreefallURL", code: 400,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "open_url only allows valid http:// or https:// URLs with a non-empty host."
                ])
        }
        try preMutationAuthorize?()

        var targetAppURL: URL? = nil
        var resolvedAppName: String? = nil
        if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            if let running = try? resolveApp(nameOrBundleId: app), let bURL = running.bundleURL {
                targetAppURL = bURL
                resolvedAppName = running.localizedName ?? app
            } else if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
                targetAppURL = byBundle
                resolvedAppName = app
            } else {
                let candidate = URL(fileURLWithPath: "/Applications/\(app).app")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    targetAppURL = candidate
                    resolvedAppName = app
                } else {
                    throw NSError(
                        domain: "FreefallURL", code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "Could not locate application '\(app)' to open URL."])
                }
            }
        }

        if let appURL = targetAppURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            let sem = DispatchSemaphore(value: 0)
            var openErr: Error?
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, err in
                openErr = err
                sem.signal()
            }
            let waitRes = sem.wait(timeout: .now() + 3.0)
            if let err = openErr {
                throw err
            }
            return (waitRes == .success, url.absoluteString, resolvedAppName)
        }

        let ok = NSWorkspace.shared.open(url)
        return (ok, url.absoluteString, resolvedAppName)
    }

    func snapshot(
        scopeKey: String,
        appName: String? = nil,
        pid explicitPID: Int32? = nil,
        maxDepth: Int = 14,
        maxElements: Int = 350,
        diffOnly: Bool = false,
        enableAccessibility: Bool = true,
        mapper: CoordinateMapper,
        preMutationAuthorize: (() throws -> Void)? = nil,
        isRequestCancelled: (() -> Bool)? = nil,
        isSessionRevoked: (() -> Bool)? = nil
    ) throws -> AXSnapshotResponse {
        guard maxDepth >= 1 && maxDepth <= 32 else {
            throw NSError(
                domain: "FreefallAX", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "maxDepth must be between 1 and 32."])
        }
        guard maxElements >= 1 && maxElements <= 2000 else {
            throw NSError(
                domain: "FreefallAX", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "maxElements must be between 1 and 2000."])
        }

        let targetApp: NSRunningApplication
        if let pid = explicitPID {
            guard let found = NSRunningApplication(processIdentifier: pid) else {
                throw NSError(
                    domain: "FreefallAX", code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "No running application found with PID \(pid)."])
            }
            targetApp = found
        } else if let name = appName, !name.isEmpty {
            targetApp = try resolveApp(nameOrBundleId: name)
        } else if let front = NSWorkspace.shared.frontmostApplication {
            targetApp = front
        } else {
            throw NSError(
                domain: "FreefallAX", code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No frontmost application found."])
        }

        let pid = targetApp.processIdentifier
        if enableAccessibility {
            try enableAccessibilityForApp(pid: pid, preMutationAuthorize: preMutationAuthorize)
        }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Self.axMessagingTimeoutSeconds)

        let checkTraversalCancelled: () throws -> Void = {
            if isRequestCancelled?() == true {
                throw InputEngineError.operationCancelled("Operation was cancelled")
            }
            if enableAccessibility && (isSessionRevoked?() == true) {
                throw InputEngineError.operationCancelled("Owning client disconnected")
            }
        }
        try checkTraversalCancelled()

        var pathMap: [[Int]: AXUIElement] = [:]
        var visitedCount = 0
        var traversalTruncated = false
        let maxRawNodes = min(8000, maxElements * 4)
        let rawRoot = try readAXNode(
            element: axApp,
            path: [],
            depth: 0,
            maxDepth: maxDepth,
            maxRawNodes: maxRawNodes,
            visitedCount: &visitedCount,
            truncated: &traversalTruncated,
            mapper: mapper,
            pathMap: &pathMap,
            checkCancelled: checkTraversalCancelled
        )

        return try snapshotQueue.sync {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            // Prune expired explicit scopes BEFORE baseline lookup or timestamp renewal (#13)
            pruneExplicitScopesLocked(nowNs: nowNs)

            // Reject individual request cancellation before revision allocation or baseline mutation (#11)
            if isRequestCancelled?() == true {
                throw InputEngineError.operationCancelled("Operation was cancelled")
            }

            let isExplicitScope = scopeKey.hasPrefix(Self.explicitScopePrefix)
            let revoked = isSessionRevoked?() ?? false
            // If accessibility enablement (side effect) was enabled and session revoked, fail closed.
            // If read-only (`enableAccessibility == false`) and private scope was revoked on EOF,
            // still render and return the snapshot WITHOUT resurrecting the released private scope (#12)!
            if revoked && enableAccessibility {
                throw InputEngineError.operationCancelled("Owning client disconnected")
            }

            let provisionalRev = revisionCounter + 1

            let prevStored: StoredAXSnapshot?
            if let lastRev = latestRevBySession[scopeKey],
                let candidate = sessionsByID[scopeKey]?[lastRev],
                candidate.pid == pid
            {
                prevStored = candidate
            } else {
                prevStored = nil
            }

            // Pass 1 live identity resolver using CoreFoundation `CFEqual` on live AXUIElements.
            // AXTreeTransform.render runs this across ALL kept nodes first, and only then matches
            // remaining unmatched nodes by unique AXIdentifier across both unmatched populations.
            let idResolver: ((RawAXNode) -> Int?)? = prevStored.map { prev in
                return { node in
                    if let curAX = pathMap[node.sourcePath] {
                        for pair in prev.elementPairs {
                            if CFEqual(pair.ax, curAX) {
                                return pair.id
                            }
                        }
                    }
                    return nil
                }
            }

            let rendered = AXTreeTransform.render(
                rawRoot,
                revision: provisionalRev,
                maxElements: maxElements,
                previous: prevStored?.tree,
                idResolver: idResolver
            )
            let diffEntries: [AXDiffEntry]? = prevStored.map {
                AXTreeTransform.diff(previous: $0.tree, current: rendered)
            }

            var newLiveMap: [Int: AXUIElement] = [:]
            var newPairs: [(id: Int, ax: AXUIElement)] = []
            newLiveMap.reserveCapacity(rendered.elements.count)
            newPairs.reserveCapacity(rendered.elements.count)
            for el in rendered.elements {
                if let ax = pathMap[el.sourcePath] {
                    newLiveMap[el.elementID] = ax
                    newPairs.append((id: el.elementID, ax: ax))
                }
            }

            // Commit boundary (#11): recheck explicit cancellation & session revocation AFTER rendering/diffing
            // and IMMEDIATELY BEFORE committing revisionCounter, history, latestRev, or explicit-scope timestamp!
            if isRequestCancelled?() == true {
                throw InputEngineError.operationCancelled("Operation was cancelled")
            }
            let revokedAtCommit = isSessionRevoked?() ?? false
            if revokedAtCommit && enableAccessibility {
                throw InputEngineError.operationCancelled("Owning client disconnected")
            }
            let shouldPublish = isExplicitScope || !revokedAtCommit
            revisionCounter = provisionalRev
            let rev = provisionalRev

            if shouldPublish {
                let stored = StoredAXSnapshot(
                    revision: rev, pid: pid, tree: rendered, liveElements: newLiveMap, elementPairs: newPairs)
                if isExplicitScope {
                    explicitScopeLastAccessNs[scopeKey] = nowNs
                }
                var hist = sessionsByID[scopeKey] ?? [:]
                hist[rev] = stored
                if hist.count > 8 {
                    let oldest = hist.keys.sorted().dropLast(8)
                    for k in oldest { hist.removeValue(forKey: k) }
                }
                sessionsByID[scopeKey] = hist
                latestRevBySession[scopeKey] = rev
                pruneExplicitScopesLocked(nowNs: nowNs)
            }

            let hasBaseline = diffEntries != nil
            let returnDiffOnly = diffOnly && hasBaseline

            let presentation: String
            if returnDiffOnly, let diffs = diffEntries {
                if diffs.isEmpty {
                    presentation = "(no accessibility tree changes since revision \(prevStored!.revision))"
                } else {
                    let sanitizeDiffLine: (String) -> String = { raw in
                        var out = ""
                        out.reserveCapacity(raw.count)
                        for scalar in raw.unicodeScalars {
                            switch scalar.value {
                            case 0x0a, 0x0d, 0x0b, 0x0c, 0x85, 0x2028, 0x2029:
                                out.append(" ")
                            default:
                                out.unicodeScalars.append(scalar)
                            }
                        }
                        return out
                    }
                    presentation = diffs.map { d in
                        let f = d.frame.map { " @(\(safeAXInt($0.midX)),\(safeAXInt($0.midY)))" } ?? ""
                        let v = d.value.map { " val=\"\(sanitizeDiffLine(String($0.prefix(60))))\"" } ?? ""
                        return
                            "[\(d.kind.rawValue.uppercased())] #\(d.elementID) [\(d.role)] \"\(sanitizeDiffLine(d.text))\"\(v)\(f)"
                    }.joined(separator: "\n")
                }
            } else {
                presentation = rendered.textPresentation
            }

            return AXSnapshotResponse(
                revision: rev,
                baseRevision: prevStored?.revision,
                isBaseline: !returnDiffOnly,
                appName: targetApp.localizedName ?? "Unknown",
                bundleIdentifier: targetApp.bundleIdentifier,
                pid: pid,
                focusedElementID: rendered.focusedElementID,
                elementCount: rendered.elements.count,
                truncated: traversalTruncated || rendered.truncated,
                textPresentation: presentation,
                elements: returnDiffOnly ? [] : rendered.elements,
                diff: diffEntries
            )
        }
    }

    func performAction(
        scopeKey: String,
        elementID: Int,
        action: String,
        value: String? = nil,
        expectedRevision: Int? = nil,
        expectedPID: Int32? = nil,
        preMutationAuthorize: (() throws -> Void)? = nil
    ) throws -> AXActionResult {
        let lookup: (ax: AXUIElement, rev: Int, pid: Int32) = try snapshotQueue.sync {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            pruneExplicitScopesLocked(nowNs: nowNs)
            if scopeKey.hasPrefix(Self.explicitScopePrefix), sessionsByID[scopeKey] != nil {
                explicitScopeLastAccessNs[scopeKey] = nowNs
            }
            guard let hist = sessionsByID[scopeKey], let latestRev = latestRevBySession[scopeKey] else {
                throw NSError(
                    domain: "FreefallAX", code: 404,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No AX snapshot exists for this session. Call ax_snapshot first."
                    ])
            }
            let targetRev = expectedRevision ?? latestRev
            guard let snap = hist[targetRev] else {
                throw NSError(
                    domain: "FreefallAX", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Requested AX revision \(targetRev) is stale or unknown (latest is \(latestRev)). Run ax_snapshot again."
                    ])
            }
            if let pid = expectedPID, snap.pid != pid {
                throw NSError(
                    domain: "FreefallAX", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "AX revision \(targetRev) belongs to PID \(snap.pid), not requested PID \(pid)."
                    ])
            }
            guard let el = snap.liveElements[elementID] else {
                throw NSError(
                    domain: "FreefallAX", code: 404,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Element #\(elementID) not found in AX revision \(targetRev)."
                    ])
            }
            return (el, snap.revision, snap.pid)
        }

        let ax = lookup.ax
        // Use a longer messaging timeout for actions (modal dialogs/sheets can delay the reply)
        // and explicitly report `kAXErrorCannotComplete` as `outcomeUnknown: true` instead of a
        // plain failure that invites duplicate presses (P3-4).
        AXUIElementSetMessagingTimeout(ax, Self.axActionMessagingTimeoutSeconds)
        func makeActionResult(err: AXError, actionName: String) -> AXActionResult {
            let unknown = (err == .cannotComplete)
            let detail =
                unknown
                ? "AXError=\(err.rawValue) (outcome unknown: action may have completed while target app was busy or opened modal UI; re-observe before retrying)"
                : "AXError=\(err.rawValue)"
            return AXActionResult(
                ok: err == .success,
                outcomeUnknown: unknown,
                elementID: elementID,
                revision: lookup.rev,
                pid: lookup.pid,
                action: actionName,
                detail: detail
            )
        }
        let normalized = action.lowercased()
        switch normalized {
        case "focus":
            try preMutationAuthorize?()
            let err = AXUIElementSetAttributeValue(ax, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return makeActionResult(err: err, actionName: "focus")
        case "setvalue", "set_value":
            guard let v = value else {
                throw NSError(
                    domain: "FreefallAX", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "setValue requires a 'value' parameter."])
            }
            try preMutationAuthorize?()
            let err = AXUIElementSetAttributeValue(ax, kAXValueAttribute as CFString, v as CFTypeRef)
            return makeActionResult(err: err, actionName: "setValue")
        default:
            let axAction: String
            switch normalized {
            case "press", "click": axAction = kAXPressAction as String
            case "showmenu", "show_menu": axAction = kAXShowMenuAction as String
            case "confirm": axAction = kAXConfirmAction as String
            case "scrolltovisible", "scroll_to_visible": axAction = "AXScrollToVisible"
            case "raise": axAction = kAXRaiseAction as String
            default: axAction = action.hasPrefix("AX") ? action : "AX\(action)"
            }
            try preMutationAuthorize?()
            let err = AXUIElementPerformAction(ax, axAction as CFString)
            return makeActionResult(err: err, actionName: axAction)
        }
    }

    // MARK: - Low-level AX attribute reading

    private func readAXNode(
        element: AXUIElement,
        path: [Int],
        depth: Int,
        maxDepth: Int,
        maxRawNodes: Int,
        visitedCount: inout Int,
        truncated: inout Bool,
        mapper: CoordinateMapper,
        pathMap: inout [[Int]: AXUIElement],
        checkCancelled: () throws -> Void
    ) throws -> RawAXNode {
        try checkCancelled()
        // Per Apple's AXUIElementSetMessagingTimeout contract, timeouts do NOT propagate from the
        // application element to child elements; set explicitly on every traversed element (#4).
        AXUIElementSetMessagingTimeout(element, Self.axMessagingTimeoutSeconds)
        visitedCount += 1
        pathMap[path] = element

        let role = try copyStringAttr(element, kAXRoleAttribute) ?? "AXUnknown"
        try checkCancelled()
        let subrole = try copyStringAttr(element, kAXSubroleAttribute)
        try checkCancelled()
        let title = try copyStringAttr(element, kAXTitleAttribute)
        try checkCancelled()
        let desc = try copyStringAttr(element, kAXDescriptionAttribute)
        try checkCancelled()
        let value = try copyValueString(element)
        try checkCancelled()
        let roleDesc = try copyStringAttr(element, kAXRoleDescriptionAttribute)
        try checkCancelled()
        let identifier = try copyStringAttr(element, kAXIdentifierAttribute)
        try checkCancelled()

        let enabled = try copyBoolAttr(element, kAXEnabledAttribute) ?? true
        try checkCancelled()
        let focused = try copyBoolAttr(element, kAXFocusedAttribute) ?? false
        try checkCancelled()
        let selected = try copyBoolAttr(element, kAXSelectedAttribute) ?? false
        try checkCancelled()
        let actions = try copyActions(element)
        try checkCancelled()
        let frame = try copyFrame(element).map { mapper.globalRectToPicture($0) }
        try checkCancelled()

        var childrenNodes: [RawAXNode] = []
        let childElements = try copyChildren(element)
        try checkCancelled()
        if !childElements.isEmpty {
            if depth >= maxDepth || visitedCount >= maxRawNodes {
                truncated = true
            } else {
                for (idx, child) in childElements.enumerated() {
                    try checkCancelled()
                    if visitedCount >= maxRawNodes {
                        truncated = true
                        break
                    }
                    let childNode = try readAXNode(
                        element: child,
                        path: path + [idx],
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        maxRawNodes: maxRawNodes,
                        visitedCount: &visitedCount,
                        truncated: &truncated,
                        mapper: mapper,
                        pathMap: &pathMap,
                        checkCancelled: checkCancelled
                    )
                    childrenNodes.append(childNode)
                }
            }
        }

        return RawAXNode(
            role: role,
            subrole: subrole,
            title: title,
            label: desc,
            value: value,
            roleDescription: roleDesc,
            identifier: identifier,
            enabled: enabled,
            focused: focused,
            selected: selected,
            actions: actions,
            frame: frame,
            children: childrenNodes,
            sourcePath: path
        )
    }

    private func copyStringAttr(_ el: AXUIElement, _ attr: String) throws -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        if err == .cannotComplete {
            throw Self.makeAXUnresponsiveError(attr)
        }
        guard err == .success, let s = ref as? String, !s.isEmpty else {
            return nil
        }
        return s
    }

    private func copyValueString(_ el: AXUIElement) throws -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref)
        if err == .cannotComplete {
            throw Self.makeAXUnresponsiveError(kAXValueAttribute)
        }
        guard err == .success, let val = ref else {
            return nil
        }
        if let s = val as? String { return s.isEmpty ? nil : s }
        if let n = val as? NSNumber { return n.stringValue }
        return nil
    }

    private func copyBoolAttr(_ el: AXUIElement, _ attr: String) throws -> Bool? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        if err == .cannotComplete {
            throw Self.makeAXUnresponsiveError(attr)
        }
        guard err == .success, let b = ref as? Bool else {
            return nil
        }
        return b
    }

    private func copyActions(_ el: AXUIElement) throws -> [String] {
        var namesRef: CFArray?
        let err = AXUIElementCopyActionNames(el, &namesRef)
        if err == .cannotComplete {
            throw Self.makeAXUnresponsiveError("AXActionNames")
        }
        guard err == .success, let list = namesRef as? [String] else {
            return []
        }
        return list
    }

    private func copyChildren(_ el: AXUIElement) throws -> [AXUIElement] {
        var ref: CFTypeRef?
        let childErr = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref)
        if childErr == .cannotComplete {
            throw Self.makeAXUnresponsiveError(kAXChildrenAttribute)
        }
        if childErr == .success, let arr = ref as? [AXUIElement], !arr.isEmpty {
            return arr
        }
        let winErr = AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &ref)
        if winErr == .cannotComplete {
            throw Self.makeAXUnresponsiveError(kAXWindowsAttribute)
        }
        if winErr == .success, let arr = ref as? [AXUIElement] {
            return arr
        }
        return []
    }

    private func copyFrame(_ el: AXUIElement) throws -> FFRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef)
        if posErr == .cannotComplete {
            throw Self.makeAXUnresponsiveError(kAXPositionAttribute)
        }
        guard posErr == .success else { return nil }
        let sizeErr = AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
        if sizeErr == .cannotComplete {
            throw Self.makeAXUnresponsiveError(kAXSizeAttribute)
        }
        guard sizeErr == .success,
            let posVal = posRef, let sizeVal = sizeRef,
            CFGetTypeID(posVal) == AXValueGetTypeID(),
            CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }
        let posAX = unsafeBitCast(posVal, to: AXValue.self)
        let sizeAX = unsafeBitCast(sizeVal, to: AXValue.self)
        guard AXValueGetType(posAX) == .cgPoint, AXValueGetType(sizeAX) == .cgSize else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &pt),
            AXValueGetValue(sizeAX, .cgSize, &sz),
            pt.x.isFinite, pt.y.isFinite, sz.width.isFinite, sz.height.isFinite,
            sz.width > 0, sz.height > 0,
            (pt.x + sz.width / 2.0).isFinite, (pt.y + sz.height / 2.0).isFinite
        else {
            return nil
        }
        return FFRect(x: pt.x, y: pt.y, width: sz.width, height: sz.height)
    }
}
