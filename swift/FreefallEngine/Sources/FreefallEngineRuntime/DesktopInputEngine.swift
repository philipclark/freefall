import AppKit
import Carbon
import CoreGraphics
import Foundation
import FreefallCore

enum InputEngineError: Error, LocalizedError {
    case outOfBounds(String)
    case heldInputConflict(String)
    case interrupted(String)
    case operationCancelled(String)
    case invalidKey(String)
    case invalidParams(String)
    case displayChanged(String)
    case confirmationTimedOut
    case confirmationCancelled(String)
    case confirmationUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .outOfBounds(let m): return m
        case .heldInputConflict(let m): return m
        case .interrupted(let m):
            return "Action interrupted: \(m). All held keys, modifiers, and mouse buttons were released."
        case .operationCancelled(let m):
            return "Action cancelled: \(m) (only inputs owned by this operation were released)."
        case .invalidKey(let m): return m
        case .invalidParams(let m): return m
        case .displayChanged(let m): return m
        case .confirmationTimedOut:
            return "Interactive confirmation timed out without affirmative approval (fail-closed)."
        case .confirmationCancelled(let m): return "Interactive confirmation cancelled: \(m)."
        case .confirmationUnavailable(let m): return "Interactive confirmation failed closed: \(m)."
        }
    }
}

private enum SymbolicHotKeyLookup {
    case configured(KeyChord)
    case disabled
    case missing
}

private enum QueuedStartDecision {
    case alreadySettled
    case failed(Error)
    case started
}

private struct HoldOwner: Equatable {
    let sessionId: String
    let registrationId: UInt64
}

/// Reimplements Skydive's `DesktopControl.DesktopInput` with:
/// - Single serial execution queue (`execQueue`) dispatched asynchronously; completions never block `execQueue`
/// - Registration cleanup finishes BEFORE response delivery
/// - Strictly isolated cancellation vs execution-failure hold cleanup:
///   * Queued cancellation before entering execution releases ONLY its own resources (never predecessor's holds!)
///   * Concurrent validation errors never drop inherited session holds while another op on that session is executing
/// - Immediately cancellable press delays and sleeps via `inputGuard.cancellableSleep`
/// - Display configuration generation validation across sleeps and queued scripts
/// - Native screen-point clamped confirmation prompts verified before arming
final class DesktopInputEngine {
    private let execQueue = DispatchQueue(label: "freefall.input.serial", qos: .userInteractive)
    private var settings = InputSettings()

    // Protected by `inputGuard.controlLock`
    private var heldKeyOwners: [UInt16: HoldOwner] = [:]
    private var heldKeyModifiers: [UInt16: Set<ModifierKey>] = [:]
    private var heldButtonOwners: [MouseButtonKind: HoldOwner] = [:]
    private var transientDownKey: (keyCode: UInt16, owner: HoldOwner)? = nil
    private var transientDownButton: (button: MouseButtonKind, owner: HoldOwner)? = nil
    private var queuedAbortByRegId: [UInt64: (Error) -> (() -> Void)] = [:]
    private var pendingExecByRegId: [UInt64: () -> Void] = [:]

    private let eventSource: CGEventSource?
    /// Isolated `.privateState` source for Unicode typing so a human holding ⌘/⌥/⌃ can never
    /// bleed into synthetic typed characters and turn them into shortcuts like ⌘W/⌘Q (R18 #2).
    private let typingEventSource: CGEventSource?
    let inputGuard: InputGuard
    weak var overlayManager: DrawingOverlayManager?

    init(inputGuard: InputGuard) {
        self.inputGuard = inputGuard
        self.eventSource = CGEventSource(stateID: .hidSystemState)
        self.typingEventSource = CGEventSource(stateID: .privateState)
    }

    func currentSettings() -> InputSettings {
        inputGuard.controlLock.withLock { settings }
    }

    func updateSettings(_ next: InputSettings) {
        inputGuard.controlLock.withLock { settings = next }
    }

    /// Atomically applies a partial settings patch under `controlLock` after verifying authorization (#8, #14).
    func applyAuthorizedSettingsPatch(
        authorize: () throws -> Void,
        mutate: (inout InputSettings) -> Void
    ) throws -> InputSettings {
        try inputGuard.controlLock.withLock {
            try authorize()
            mutate(&settings)
            return settings
        }
    }

    /// Called by `InputGuard` WHILE `controlLock` IS HELD to immediately settle a queued operation
    /// that has not yet started executing on `execQueue`, freeing its payload, token & work slot in <1ms (#7, #8).
    func takeQueuedAbortLocked(regId: UInt64, error: Error) -> (() -> Void)? {
        pendingExecByRegId.removeValue(forKey: regId)
        guard let abortFn = queuedAbortByRegId.removeValue(forKey: regId) else {
            return nil
        }
        return abortFn(error)
    }

    private func runPendingRegistration(_ regId: UInt64) {
        let runner: (() -> Void)? = inputGuard.controlLock.withLock {
            pendingExecByRegId.removeValue(forKey: regId)
        }
        runner?()
    }

    func safetyStatus() -> SafetyStatus {
        inputGuard.controlLock.withLock {
            let k = heldKeyOwners.keys.map { KeyMap.canonicalKeyName(for: $0) }.sorted()
            var modSet = Set<String>()
            for mods in heldKeyModifiers.values {
                for m in mods {
                    modSet.insert(m.rawValue)
                }
            }
            let b = heldButtonOwners.keys.map(\.rawValue).sorted()
            let g = inputGuard.readLockedFields()
            return SafetyStatus(
                inputGuardActive: g.active,
                interrupted: g.interrupted,
                interruptionReason: g.reason,
                generation: g.generation,
                shuttingDown: g.shuttingDown,
                secureInputActive: IsSecureEventInputEnabled(),
                heldKeys: k,
                heldModifiers: modSet.sorted(),
                heldButtons: b,
                pendingConfirmationId: g.pendingConfirmId,
                pendingConfirmationMessage: g.pendingConfirmMessage
            )
        }
    }

    /// Runs ANY mutating desktop operation asynchronously on `execQueue`.
    /// - Supports immediate <1ms settlement of queued cancellations (freeing operation tokens & work slots!) (#7).
    /// - Distinguishes per-operation cancellation (releases ONLY `reg.id`'s holds, preserving predecessor holds!)
    ///   from client disconnect / global interrupt / genuine execution failure (#2).
    /// - Atomically runs final cancellation check, cleanup, and registration finish under `controlLock` BEFORE `completion` (#2, #6).
    func runSerializedAsync<T>(
        registration reg: OperationRegistration,
        releaseSessionOnError: Bool = true,
        work: @escaping () throws -> T,
        completion: @escaping (Result<T, Error>) -> Void
    ) {
        // Phase 0 (synchronous under `controlLock`): either fail immediately if already cancelled,
        // or install an exactly-once queued-cancellation handler BEFORE enqueuing onto `execQueue` (#7).
        let immediateFailure: Error? = inputGuard.controlLock.withLock {
            do {
                try self.inputGuard.checkActiveLocked(registration: reg)
            } catch {
                self.releaseOperationLocked(reg.id)
                self.inputGuard.finishOperationLocked(registration: reg, enteredExecution: false)
                return error
            }
            self.queuedAbortByRegId[reg.id] = { [weak self] abortError in
                // Called WHILE `controlLock` IS HELD before `execQueue` starts this operation.
                // Release ONLY `reg.id`'s own resources and finish registration immediately!
                self?.releaseOperationLocked(reg.id)
                self?.inputGuard.finishOperationLocked(registration: reg, enteredExecution: false)
                return {
                    completion(.failure(abortError))
                }
            }
            // Store heavyweight `work` + `completion` in removable `pendingExecByRegId` so cancelling
            // a queued operation immediately frees its payload while `execQueue` holds only a 16-byte ID (#8)!
            self.pendingExecByRegId[reg.id] = { [weak self] in
                guard let self = self else {
                    completion(.failure(InputEngineError.interrupted("Engine unavailable")))
                    return
                }
                let decision: QueuedStartDecision = self.inputGuard.controlLock.withLock {
                    guard self.queuedAbortByRegId.removeValue(forKey: reg.id) != nil else {
                        return .alreadySettled
                    }
                    do {
                        try self.inputGuard.enterExecutionLocked(registration: reg)
                        return .started
                    } catch {
                        self.releaseOperationLocked(reg.id)
                        self.inputGuard.finishOperationLocked(registration: reg, enteredExecution: false)
                        return .failed(error)
                    }
                }
                switch decision {
                case .alreadySettled:
                    return
                case .failed(let err):
                    completion(.failure(err))
                    return
                case .started:
                    break
                }

                // Phase 2: Execute serialized desktop mutation.
                var workResult: Result<T, Error>
                do {
                    try self.assertNoForeignHolds(for: reg.sessionId)
                    let value = try work()
                    workResult = .success(value)
                } catch {
                    workResult = .failure(error)
                }

                // Phase 3: Atomically verify cancellation/interrupt state, apply EXACT cleanup scope,
                // and finish registration under ONE `controlLock` critical section BEFORE delivering response (#2, #6).
                let finalOutcome: Result<T, Error> = self.inputGuard.controlLock.withLock {
                    let outcome: Result<T, Error>
                    switch workResult {
                    case .success(let value):
                        do {
                            try self.inputGuard.checkActiveLocked(registration: reg)
                            outcome = .success(value)
                        } catch {
                            if self.inputGuard.isOperationCancelledOnlyLocked(registration: reg) {
                                self.releaseOperationLocked(reg.id)
                            } else if releaseSessionOnError {
                                self.releaseSessionLocked(reg.sessionId)
                            }
                            outcome = .failure(error)
                        }
                    case .failure(let err):
                        if self.inputGuard.isOperationCancelledOnlyLocked(registration: reg) {
                            self.releaseOperationLocked(reg.id)
                            outcome = .failure(InputEngineError.operationCancelled("Operation was cancelled"))
                        } else {
                            if releaseSessionOnError {
                                self.releaseSessionLocked(reg.sessionId)
                            }
                            outcome = .failure(err)
                        }
                    }
                    self.inputGuard.finishOperationLocked(registration: reg, enteredExecution: true)
                    return outcome
                }

                completion(finalOutcome)
            }
            return nil
        }
        if let err = immediateFailure {
            completion(.failure(err))
            return
        }

        let regId = reg.id
        execQueue.async { [weak self] in
            self?.runPendingRegistration(regId)
        }
    }

    /// Waits for any in-flight serialized operation to quiesce during shutdown, then releases all inputs.
    func quiesceAndReleaseAllForShutdown() {
        inputGuard.beginShutdown()
        execQueue.sync {
            releaseAll()
        }
        releaseAll()
    }

    // MARK: - Ownership & Atomic Event Posting Helpers (called under `inputGuard.controlLock`)

    private func assertNoForeignHoldsLocked(for sessionId: String) throws {
        if let foreignKey = heldKeyOwners.first(where: { $0.value.sessionId != sessionId }) {
            throw InputEngineError.heldInputConflict(
                "Another session currently holds key '\(KeyMap.canonicalKeyName(for: foreignKey.key))'. Wait for release or call input_release."
            )
        }
        if let foreignBtn = heldButtonOwners.first(where: { $0.value.sessionId != sessionId }) {
            throw InputEngineError.heldInputConflict(
                "Another session currently holds mouse button '\(foreignBtn.key.rawValue)'. Wait for release or call input_release."
            )
        }
    }

    private func assertNoForeignHolds(for sessionId: String) throws {
        try inputGuard.controlLock.withLock {
            try assertNoForeignHoldsLocked(for: sessionId)
        }
    }

    private func assertDisplayConfigUnchanged(_ expectedGen: UInt64) throws {
        let current = ScreenCaptureEngine.currentDisplayConfigGeneration()
        guard current == expectedGen else {
            throw InputEngineError.displayChanged(
                "Display geometry changed while operation was queued or executing (expected gen \(expectedGen), current \(current)). Re-observe the screen before issuing coordinate actions."
            )
        }
    }

    private func updateHoldFlagLocked() {
        let hasAny =
            !heldKeyOwners.isEmpty || !heldButtonOwners.isEmpty || transientDownKey != nil || transientDownButton != nil
        inputGuard.setHasOutstandingHoldsLocked(hasAny)
    }

    private func currentCGFlagsLocked(extra: Set<ModifierKey> = []) -> CGEventFlags {
        var combined = extra
        for mods in heldKeyModifiers.values {
            combined.formUnion(mods)
        }
        var flags: CGEventFlags = []
        if combined.contains(.command) { flags.insert(.maskCommand) }
        if combined.contains(.shift) { flags.insert(.maskShift) }
        if combined.contains(.option) { flags.insert(.maskAlternate) }
        if combined.contains(.control) { flags.insert(.maskControl) }
        if combined.contains(.fn) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    private func postRaw(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: kFreefallSyntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private func currentGlobalMouseLocation() -> FFPoint {
        let loc = CGEvent(source: nil)?.location ?? .zero
        return FFPoint(x: loc.x, y: loc.y)
    }

    // MARK: - Pointer & Mouse (called inside `runSerializedAsync`)

    func move(
        x: Double,
        y: Double,
        relative: Bool,
        speed: CursorSpeed?,
        mapper: CoordinateMapper,
        displayConfigGen: UInt64,
        registration reg: OperationRegistration
    ) throws -> (picture: FFPoint, global: FFPoint) {
        guard x.isFinite && y.isFinite else {
            throw InputEngineError.invalidParams("Mouse coordinates must be finite numbers.")
        }
        try assertDisplayConfigUnchanged(displayConfigGen)
        try inputGuard.checkActive(registration: reg)
        let curSettings = currentSettings()
        let start = currentGlobalMouseLocation()
        let targetRaw: FFPoint
        if relative {
            let scaleX = mapper.displayBounds.width / mapper.pictureWidth
            let scaleY = mapper.displayBounds.height / mapper.pictureHeight
            targetRaw = FFPoint(x: start.x + x * scaleX, y: start.y + y * scaleY)
        } else {
            let pt = FFPoint(x: x, y: y)
            guard mapper.isInsidePicture(pt) else {
                throw InputEngineError.outOfBounds(
                    "Absolute mouse coordinates (\(x),\(y)) must be within [0, \(Int(mapper.pictureWidth))) x [0, \(Int(mapper.pictureHeight)))."
                )
            }
            targetRaw = mapper.pictureToGlobal(pt)
        }

        let target = mapper.clampGlobal(targetRaw, settings: curSettings)
        let chosenSpeed = speed ?? curSettings.cursorSpeed
        let steps = max(1, chosenSpeed.stepsPerMove)
        let stepDelayNs = UInt64((chosenSpeed.durationSeconds / Double(steps)) * 1_000_000_000)

        for i in 1...steps {
            try assertDisplayConfigUnchanged(displayConfigGen)
            let t = Double(i) / Double(steps)
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            let px = start.x + (target.x - start.x) * eased
            let py = start.y + (target.y - start.y) * eased

            try inputGuard.controlLock.withLock {
                try inputGuard.checkActiveLocked(registration: reg)
                try assertNoForeignHoldsLocked(for: reg.sessionId)
                let (evType, mouseBtn): (CGEventType, CGMouseButton)
                if heldButtonOwners[.left]?.sessionId == reg.sessionId {
                    evType = .leftMouseDragged; mouseBtn = .left
                } else if heldButtonOwners[.right]?.sessionId == reg.sessionId {
                    evType = .rightMouseDragged; mouseBtn = .right
                } else if heldButtonOwners[.middle]?.sessionId == reg.sessionId {
                    evType = .otherMouseDragged; mouseBtn = .center
                } else {
                    evType = .mouseMoved; mouseBtn = .left
                }
                if let ev = CGEvent(
                    mouseEventSource: eventSource, mouseType: evType, mouseCursorPosition: CGPoint(x: px, y: py),
                    mouseButton: mouseBtn)
                {
                    ev.flags = currentCGFlagsLocked()
                    postRaw(ev)
                }
            }
            if stepDelayNs > 0 && i < steps {
                try inputGuard.cancellableSleep(nanoseconds: stepDelayNs, registration: reg)
            }
        }
        try inputGuard.checkActive(registration: reg)
        return (picture: mapper.globalToPicture(target), global: target)
    }

    func click(
        button: MouseButtonKind,
        count: Int,
        x: Double?,
        y: Double?,
        mapper: CoordinateMapper,
        displayConfigGen: UInt64,
        registration reg: OperationRegistration
    ) throws {
        guard (x == nil && y == nil) || (x != nil && y != nil) else {
            throw InputEngineError.invalidParams("input.click requires either both x and y or neither.")
        }
        guard count >= 1 && count <= 3 else {
            throw InputEngineError.invalidParams("Click count must be 1, 2, or 3.")
        }
        try assertDisplayConfigUnchanged(displayConfigGen)
        try inputGuard.controlLock.withLock {
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            if heldButtonOwners[button] != nil {
                throw InputEngineError.heldInputConflict(
                    "Mouse button '\(button.rawValue)' is already held. Use release before clicking it.")
            }
        }

        let clickGlobal: FFPoint
        if let x = x, let y = y {
            let moved = try move(
                x: x, y: y, relative: false, speed: nil, mapper: mapper, displayConfigGen: displayConfigGen,
                registration: reg)
            clickGlobal = moved.global
        } else {
            clickGlobal = currentGlobalMouseLocation()
        }
        let cgLoc = CGPoint(x: clickGlobal.x, y: clickGlobal.y)
        let (downType, upType, cgBtn) = mouseTypes(for: button)
        let pressMs = currentSettings().pressMilliseconds
        let owner = HoldOwner(sessionId: reg.sessionId, registrationId: reg.id)

        for clickNum in 1...count {
            try assertDisplayConfigUnchanged(displayConfigGen)
            try inputGuard.controlLock.withLock {
                try inputGuard.checkActiveLocked(registration: reg)
                if let down = CGEvent(
                    mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: cgLoc, mouseButton: cgBtn)
                {
                    down.setIntegerValueField(.mouseEventClickState, value: Int64(clickNum))
                    down.flags = currentCGFlagsLocked()
                    postRaw(down)
                    transientDownButton = (button: button, owner: owner)
                    updateHoldFlagLocked()
                }
            }
            var sleepError: Error? = nil
            do {
                try inputGuard.cancellableSleep(milliseconds: pressMs, registration: reg)
            } catch {
                sleepError = error
            }
            inputGuard.controlLock.withLock {
                if let cur = transientDownButton, cur.button == button && cur.owner == owner {
                    if let up = CGEvent(
                        mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: cgLoc, mouseButton: cgBtn
                    ) {
                        up.setIntegerValueField(.mouseEventClickState, value: Int64(clickNum))
                        up.flags = currentCGFlagsLocked()
                        postRaw(up)
                    }
                    transientDownButton = nil
                    updateHoldFlagLocked()
                }
            }
            if let err = sleepError { throw err }
            try inputGuard.checkActive(registration: reg)
            if clickNum < count {
                try inputGuard.cancellableSleep(milliseconds: 35, registration: reg)
            }
        }
    }

    func holdMouse(
        button: MouseButtonKind,
        atGlobal explicitGlobal: FFPoint? = nil,
        displayConfigGen: UInt64,
        registration reg: OperationRegistration
    ) throws {
        try assertDisplayConfigUnchanged(displayConfigGen)
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            if heldButtonOwners[button] != nil {
                throw InputEngineError.heldInputConflict(
                    "Mouse button '\(button.rawValue)' is already held. Use release first.")
            }
            let loc = explicitGlobal ?? currentGlobalMouseLocation()
            let (downType, _, cgBtn) = mouseTypes(for: button)
            if let down = CGEvent(
                mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: CGPoint(x: loc.x, y: loc.y),
                mouseButton: cgBtn)
            {
                down.flags = currentCGFlagsLocked()
                postRaw(down)
                heldButtonOwners[button] = HoldOwner(sessionId: reg.sessionId, registrationId: reg.id)
                updateHoldFlagLocked()
            }
        }
    }

    func drag(
        from: FFPoint,
        to: FFPoint,
        waypoints: [FFPoint],
        button: MouseButtonKind,
        mapper: CoordinateMapper,
        displayConfigGen: UInt64,
        registration reg: OperationRegistration
    ) throws {
        try assertDisplayConfigUnchanged(displayConfigGen)
        let allPoints = [from] + waypoints + [to]
        for pt in allPoints {
            guard mapper.isInsidePicture(pt) else {
                throw InputEngineError.outOfBounds(
                    "Drag coordinate (\(pt.x),\(pt.y)) is outside picture bounds [0, \(Int(mapper.pictureWidth))) x [0, \(Int(mapper.pictureHeight)))."
                )
            }
        }
        try inputGuard.controlLock.withLock {
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            // Reject starting any drag while ANY mouse button is already held so move() never
            // emits drag events for the wrong higher-priority held button (#6).
            if !heldButtonOwners.isEmpty {
                let held = heldButtonOwners.keys.map(\.rawValue).sorted().joined(separator: ", ")
                throw InputEngineError.heldInputConflict(
                    "Cannot start '\(button.rawValue)' drag while mouse button(s) [\(held)] are already held. Call release before dragging."
                )
            }
        }
        let startMoved = try move(
            x: from.x, y: from.y, relative: false, speed: .fast, mapper: mapper, displayConfigGen: displayConfigGen,
            registration: reg)
        try holdMouse(
            button: button, atGlobal: startMoved.global, displayConfigGen: displayConfigGen, registration: reg)
        defer { releaseMouse(button: button) }
        try inputGuard.cancellableSleep(milliseconds: 40, registration: reg)
        for wp in waypoints {
            _ = try move(
                x: wp.x, y: wp.y, relative: false, speed: .balanced, mapper: mapper, displayConfigGen: displayConfigGen,
                registration: reg)
        }
        _ = try move(
            x: to.x, y: to.y, relative: false, speed: .balanced, mapper: mapper, displayConfigGen: displayConfigGen,
            registration: reg)
        try inputGuard.cancellableSleep(milliseconds: 30, registration: reg)
        try inputGuard.checkActive(registration: reg)
    }

    func scroll(dy: Int, dx: Int, displayConfigGen: UInt64, registration reg: OperationRegistration) throws {
        let limit = SkydiveCommandParser.maxScrollPixels
        let range = -limit...limit
        guard range.contains(dy) && range.contains(dx) else {
            throw InputEngineError.invalidParams("Scroll deltas must be within -\(limit)...\(limit) pixels.")
        }
        try assertDisplayConfigUnchanged(displayConfigGen)
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            if let ev = CGEvent(
                scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2, wheel1: Int32(dy),
                wheel2: Int32(dx), wheel3: 0)
            {
                ev.flags = currentCGFlagsLocked()
                postRaw(ev)
            }
        }
    }

    // MARK: - Keyboard & Text

    func press(chord: KeyChord, registration reg: OperationRegistration) throws {
        let owner = HoldOwner(sessionId: reg.sessionId, registrationId: reg.id)
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            if heldKeyOwners[chord.keyCode] != nil {
                throw InputEngineError.heldInputConflict(
                    "Key '\(KeyMap.canonicalKeyName(for: chord.keyCode))' is already held. Use release before pressing it."
                )
            }
            let flags = currentCGFlagsLocked(extra: chord.modifiers)
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: chord.keyCode, keyDown: true) {
                down.flags = flags
                postRaw(down)
                transientDownKey = (keyCode: chord.keyCode, owner: owner)
                updateHoldFlagLocked()
            }
        }
        let pressMs = currentSettings().pressMilliseconds
        var sleepError: Error? = nil
        do {
            try inputGuard.cancellableSleep(milliseconds: pressMs, registration: reg)
        } catch {
            sleepError = error
        }
        inputGuard.controlLock.withLock {
            if let cur = transientDownKey, cur.keyCode == chord.keyCode && cur.owner == owner {
                if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: chord.keyCode, keyDown: false) {
                    up.flags = currentCGFlagsLocked()
                    postRaw(up)
                }
                transientDownKey = nil
                updateHoldFlagLocked()
            }
        }
        if let err = sleepError { throw err }
        try inputGuard.checkActive(registration: reg)
    }

    func holdKey(chord: KeyChord, registration reg: OperationRegistration) throws {
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            try assertNoForeignHoldsLocked(for: reg.sessionId)
            if heldKeyOwners[chord.keyCode] != nil {
                throw InputEngineError.heldInputConflict(
                    "Key '\(KeyMap.canonicalKeyName(for: chord.keyCode))' is already held. Use release before tapping it."
                )
            }
            var mods = chord.modifiers
            if let m = ModifierKey.parse(chord.keyName) { mods.insert(m) }
            heldKeyOwners[chord.keyCode] = HoldOwner(sessionId: reg.sessionId, registrationId: reg.id)
            heldKeyModifiers[chord.keyCode] = mods
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: chord.keyCode, keyDown: true) {
                down.flags = currentCGFlagsLocked()
                postRaw(down)
            }
            updateHoldFlagLocked()
        }
    }

    func typeText(
        _ text: String,
        registration reg: OperationRegistration,
        beforeTypeCheck: (() throws -> Void)? = nil
    ) throws {
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            if !heldKeyOwners.isEmpty {
                throw InputEngineError.heldInputConflict("Use release before text when any keys or modifiers are held.")
            }
        }
        try beforeTypeCheck?()

        let delayMs = currentSettings().textEventMilliseconds
        let scalars = Array(text.unicodeScalars)
        var idx = 0
        while idx < scalars.count {
            let scalar = scalars[idx]
            if scalar == "\r" {
                // Treat Windows CRLF ("\r\n") as a single Return press rather than submitting twice (R19 #6)
                if idx + 1 < scalars.count && scalars[idx + 1] == "\n" {
                    idx += 1
                }
                try press(chord: KeyChord(keyCode: 0x24, modifiers: [], keyName: "return"), registration: reg)
            } else if scalar == "\n" {
                try press(chord: KeyChord(keyCode: 0x24, modifiers: [], keyName: "return"), registration: reg)
            } else if scalar == "\t" {
                try press(chord: KeyChord(keyCode: 0x30, modifiers: [], keyName: "tab"), registration: reg)
            } else {
                var units = Array(scalar.utf16)
                let src = typingEventSource ?? eventSource
                try inputGuard.controlLock.withLock {
                    try inputGuard.checkActiveLocked(registration: reg)
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                        // Explicitly clear modifier flags BEFORE setting Unicode string on an isolated private source (R18 #2)
                        down.flags = []
                        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                        postRaw(down)
                    }
                    if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                        up.flags = []
                        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                        postRaw(up)
                    }
                }
            }
            idx += 1
            if delayMs > 0 {
                try inputGuard.cancellableSleep(milliseconds: delayMs, registration: reg)
            }
            try inputGuard.checkActive(registration: reg)
        }
    }

    func triggerSymbolicHotKey(_ name: SymbolicHotKeyName, registration reg: OperationRegistration) throws {
        try inputGuard.controlLock.withLock {
            try inputGuard.checkActiveLocked(registration: reg)
            if !heldKeyOwners.isEmpty || !heldButtonOwners.isEmpty {
                throw InputEngineError.heldInputConflict(
                    "Use release before a symbolic hotkey when keys or mouse buttons are held.")
            }
        }

        switch readUserSymbolicHotKey(id: name.appleSymbolicID) {
        case .configured(let chord):
            try press(chord: chord, registration: reg)
        case .disabled:
            throw InputEngineError.invalidKey(
                "Symbolic hotkey '\(name.rawValue)' is explicitly disabled in macOS System Settings.")
        case .missing:
            if let def = name.defaultChord {
                try press(chord: def, registration: reg)
            } else {
                throw InputEngineError.invalidKey("Symbolic hotkey '\(name.rawValue)' is not configured on this Mac.")
            }
        }
    }

    private func readUserSymbolicHotKey(id: Int) -> SymbolicHotKeyLookup {
        guard let defaults = UserDefaults(suiteName: "com.apple.symbolichotkeys"),
            let dict = defaults.dictionary(forKey: "AppleSymbolicHotKeys"),
            let entry = dict[String(id)] as? [String: Any]
        else {
            return .missing
        }
        if let enabled = entry["enabled"] as? Bool, !enabled {
            return .disabled
        }
        guard let value = entry["value"] as? [String: Any],
            let params = value["parameters"] as? [Int],
            params.count >= 3,
            params[1] >= 0 && params[1] <= Int(UInt16.max)
        else {
            return .missing
        }
        let keyCode = UInt16(params[1])
        let modMask = params[2]
        var mods: Set<ModifierKey> = []
        if (modMask & 0x100000) != 0 { mods.insert(.command) }
        if (modMask & 0x020000) != 0 { mods.insert(.shift) }
        if (modMask & 0x080000) != 0 { mods.insert(.option) }
        if (modMask & 0x040000) != 0 { mods.insert(.control) }
        if (modMask & 0x800000) != 0 { mods.insert(.fn) }
        return .configured(KeyChord(keyCode: keyCode, modifiers: mods, keyName: "symbolic-\(id)"))
    }

    // MARK: - Targeted & Safe Releases (all atomic under `inputGuard.controlLock`)

    func releaseMouse(button: MouseButtonKind) {
        inputGuard.controlLock.withLock {
            guard heldButtonOwners.removeValue(forKey: button) != nil else { return }
            let loc = currentGlobalMouseLocation()
            let (_, upType, cgBtn) = mouseTypes(for: button)
            if let up = CGEvent(
                mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: CGPoint(x: loc.x, y: loc.y),
                mouseButton: cgBtn)
            {
                postRaw(up)
            }
            updateHoldFlagLocked()
        }
    }

    /// Releases ONLY persistent holds AND transient downs owned by `registrationId`.
    func releaseOperationLocked(_ registrationId: UInt64) {
        let loc = currentGlobalMouseLocation()
        var buttonsToRelease: [MouseButtonKind] = []
        for (btn, owner) in heldButtonOwners where owner.registrationId == registrationId {
            buttonsToRelease.append(btn)
        }
        for btn in buttonsToRelease {
            heldButtonOwners.removeValue(forKey: btn)
        }
        if let tb = transientDownButton, tb.owner.registrationId == registrationId {
            if !buttonsToRelease.contains(tb.button) {
                buttonsToRelease.append(tb.button)
            }
            transientDownButton = nil
        }

        var keysToRelease: [UInt16] = []
        for (code, owner) in heldKeyOwners where owner.registrationId == registrationId {
            keysToRelease.append(code)
        }
        for code in keysToRelease {
            heldKeyOwners.removeValue(forKey: code)
            heldKeyModifiers.removeValue(forKey: code)
        }
        if let tk = transientDownKey, tk.owner.registrationId == registrationId {
            if !keysToRelease.contains(tk.keyCode) {
                keysToRelease.append(tk.keyCode)
            }
            transientDownKey = nil
        }

        postUpEventsLocked(buttons: buttonsToRelease, keys: keysToRelease, loc: loc)
        updateHoldFlagLocked()
    }

    func releaseOperation(_ registrationId: UInt64) {
        inputGuard.controlLock.withLock {
            releaseOperationLocked(registrationId)
        }
    }

    /// Atomically determines pre-execution failure cleanup scope and finishes registration under `controlLock` (#4).
    /// If `reg` was ALREADY cancelled/interrupted/disconnected/shutting down (even if concurrent DSL parsing
    /// threw a validation error), cancellation strictly wins: releases ONLY `reg.id`'s own resources and
    /// returns the interruption error — NEVER releasing a predecessor's persistent holds!
    func failRegistrationBeforeExecution(registration reg: OperationRegistration, error: Error) -> Error {
        return inputGuard.controlLock.withLock {
            let invalidatedError: Error?
            do {
                try inputGuard.checkActiveLocked(registration: reg)
                invalidatedError = nil
            } catch {
                invalidatedError = error
            }

            let finalError: Error
            if let cancelErr = invalidatedError {
                releaseOperationLocked(reg.id)
                finalError = cancelErr
            } else if case InputEngineError.interrupted = error {
                releaseOperationLocked(reg.id)
                finalError = error
            } else {
                releaseOperationLocked(reg.id)
                if !inputGuard.isSessionExecutingLocked(reg.sessionId, excluding: reg.id) {
                    releaseSessionLocked(reg.sessionId)
                }
                finalError = error
            }
            inputGuard.finishOperationLocked(registration: reg, enteredExecution: false)
            return finalError
        }
    }

    /// Releases holds belonging to `sessionId` ONLY when NO operation on `sessionId` is currently executing (#3, #11).
    /// Protects inherited session modifiers/buttons underneath actively executing scripts!
    func releaseIdleSessionHolds(sessionId: String, failedRegistrationId: UInt64? = nil) {
        inputGuard.controlLock.withLock {
            if let fid = failedRegistrationId {
                releaseOperationLocked(fid)
            }
            // If another operation on this session is currently executing, NEVER strip inherited holds from underneath it!
            guard !inputGuard.isSessionExecutingLocked(sessionId, excluding: failedRegistrationId) else {
                return
            }
            releaseSessionLocked(sessionId)
        }
    }

    func releaseSessionLocked(_ sessionId: String) {
        let loc = currentGlobalMouseLocation()
        var buttonsToRelease = heldButtonOwners.filter { $0.value.sessionId == sessionId }.map(\.key)
        for btn in buttonsToRelease {
            heldButtonOwners.removeValue(forKey: btn)
        }
        if let tb = transientDownButton, tb.owner.sessionId == sessionId {
            if !buttonsToRelease.contains(tb.button) {
                buttonsToRelease.append(tb.button)
            }
            transientDownButton = nil
        }

        var keysToRelease = heldKeyOwners.filter { $0.value.sessionId == sessionId }.map(\.key)
        for code in keysToRelease {
            heldKeyOwners.removeValue(forKey: code)
            heldKeyModifiers.removeValue(forKey: code)
        }
        if let tk = transientDownKey, tk.owner.sessionId == sessionId {
            if !keysToRelease.contains(tk.keyCode) {
                keysToRelease.append(tk.keyCode)
            }
            transientDownKey = nil
        }

        postUpEventsLocked(buttons: buttonsToRelease, keys: keysToRelease, loc: loc)
        updateHoldFlagLocked()
    }

    func releaseSession(_ sessionId: String) {
        inputGuard.controlLock.withLock {
            releaseSessionLocked(sessionId)
        }
    }

    func releaseAllLocked() {
        let loc = currentGlobalMouseLocation()
        var buttons = Array(Set(heldButtonOwners.keys))
        if let tb = transientDownButton, !buttons.contains(tb.button) {
            buttons.append(tb.button)
        }
        heldButtonOwners.removeAll()
        transientDownButton = nil

        var keys = Array(Set(heldKeyOwners.keys))
        if let tk = transientDownKey, !keys.contains(tk.keyCode) {
            keys.append(tk.keyCode)
        }
        heldKeyOwners.removeAll()
        heldKeyModifiers.removeAll()
        transientDownKey = nil

        postUpEventsLocked(buttons: buttons, keys: keys, loc: loc)
        updateHoldFlagLocked()
    }

    func releaseAll() {
        inputGuard.controlLock.withLock {
            releaseAllLocked()
        }
    }

    private func postUpEventsLocked(buttons: [MouseButtonKind], keys: [UInt16], loc: FFPoint) {
        for btn in buttons {
            let (_, upType, cgBtn) = mouseTypes(for: btn)
            if let up = CGEvent(
                mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: CGPoint(x: loc.x, y: loc.y),
                mouseButton: cgBtn)
            {
                postRaw(up)
            }
        }
        for code in keys {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                postRaw(up)
            }
        }
    }

    // MARK: - Batch DSL Execution (Called inside `runSerializedAsync`)

    func executeParsedCommands(
        _ commands: [SkydiveDSLCommand],
        mapper: CoordinateMapper,
        displayId: UInt32,
        displayConfigGen: UInt64,
        registration reg: OperationRegistration,
        beforeTypeCheck: (() throws -> Void)? = nil
    ) throws -> Int {
        var executed = 0
        for cmd in commands {
            try inputGuard.checkActive(registration: reg)
            switch cmd {
            case .move(let x, let y, let rel, let speed):
                _ = try move(
                    x: x, y: y, relative: rel, speed: speed, mapper: mapper, displayConfigGen: displayConfigGen,
                    registration: reg)
            case .click(let button, let count, let x, let y):
                try click(
                    button: button, count: count, x: x, y: y, mapper: mapper, displayConfigGen: displayConfigGen,
                    registration: reg)
            case .drag(let from, let to, let waypoints, let button):
                try drag(
                    from: from, to: to, waypoints: waypoints, button: button, mapper: mapper,
                    displayConfigGen: displayConfigGen, registration: reg)
            case .scroll(let dy, let dx):
                try scroll(dy: dy, dx: dx, displayConfigGen: displayConfigGen, registration: reg)
            case .press(let chord):
                try press(chord: chord, registration: reg)
            case .holdKey(let chord):
                try holdKey(chord: chord, registration: reg)
            case .holdMouse(let button):
                try holdMouse(button: button, displayConfigGen: displayConfigGen, registration: reg)
            case .release:
                releaseSession(reg.sessionId)
            case .text(let str):
                try typeText(str, registration: reg, beforeTypeCheck: beforeTypeCheck)
            case .hotkey(let hk):
                try triggerSymbolicHotKey(hk, registration: reg)
            case .sleep(let ms):
                if ms > 0 {
                    try inputGuard.cancellableSleep(milliseconds: ms, registration: reg)
                }
            case .confirm(let ms, let x, let y):
                try assertDisplayConfigUnchanged(displayConfigGen)
                try inputGuard.controlLock.withLock {
                    if !heldKeyOwners.isEmpty || !heldButtonOwners.isEmpty {
                        throw InputEngineError.heldInputConflict(
                            "Cannot start interactive confirmation while synthetic keys or mouse buttons are held. Call release before confirm."
                        )
                    }
                }
                let pt = FFPoint(x: x, y: y)
                guard mapper.isInsidePicture(pt) else {
                    throw InputEngineError.outOfBounds("Confirm coordinate (\(x),\(y)) must be within picture bounds.")
                }
                guard let overlay = overlayManager else {
                    throw InputEngineError.confirmationUnavailable(
                        "Overlay manager unavailable to present confirmation prompt.")
                }
                let confirmId = "\(DrawingOverlayManager.reservedConfirmationPrefix)\(UUID().uuidString.prefix(8))"
                let promptText = "Confirm [\(confirmId)]: approve via confirm_respond or press Esc"
                // Synchronously render clamped native-point confirmation UI AND verify unclamped CGContext draw receipt (#18)
                guard
                    overlay.presentConfirmation(
                        confirmId: confirmId,
                        displayId: displayId,
                        targetPoint: pt,
                        pictureWidth: mapper.pictureWidth,
                        pictureHeight: mapper.pictureHeight,
                        text: promptText
                    )
                else {
                    throw InputEngineError.confirmationUnavailable(
                        "Confirmation overlay failed verified rendering on display \(displayId).")
                }
                defer {
                    overlay.dismissConfirmation(confirmId: confirmId, syncRender: true)
                }
                let outcome = inputGuard.awaitConfirmation(
                    id: confirmId,
                    registration: reg,
                    displayId: displayId,
                    timeoutMs: ms,
                    verifyPresentation: {
                        overlay.isConfirmationPresented(confirmId: confirmId, displayId: displayId)
                            && ScreenCaptureEngine.currentDisplayConfigGeneration() == displayConfigGen
                    }
                )
                switch outcome {
                case .approved:
                    break
                case .timedOut:
                    throw InputEngineError.confirmationTimedOut
                case .cancelled(let reason):
                    throw InputEngineError.confirmationCancelled(reason)
                }
            case .cancelConfirmation:
                if let activeId = inputGuard.pendingConfirmationId {
                    _ = inputGuard.respondConfirmation(id: activeId, approve: false)
                    overlayManager?.dismissConfirmation(confirmId: activeId, syncRender: false)
                }
            case .draw(var annotation):
                if annotation.id.hasPrefix(DrawingOverlayManager.reservedConfirmationPrefix) {
                    throw InputEngineError.invalidParams(
                        "Annotation ID prefix '\(DrawingOverlayManager.reservedConfirmationPrefix)' is reserved for confirmation prompts."
                    )
                }
                annotation.displayId = displayId
                annotation.pictureWidth = mapper.pictureWidth
                annotation.pictureHeight = mapper.pictureHeight
                try annotation.validate()
                try overlayManager?.upsert(annotation: annotation)
            case .clearAnnotations(let id):
                try overlayManager?.clear(id: id)
            }
            executed += 1
        }
        return executed
    }

    private func mouseTypes(for button: MouseButtonKind) -> (CGEventType, CGEventType, CGMouseButton) {
        switch button {
        case .left: return (.leftMouseDown, .leftMouseUp, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .center)
        }
    }
}
