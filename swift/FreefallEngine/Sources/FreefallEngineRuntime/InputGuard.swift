import CoreGraphics
import Foundation

/// Magic eventSourceUserData value tagged onto every CGEvent posted by Freefall so the
/// human-in-the-loop EventTap cleanly distinguishes synthetic agent input from real user input.
let kFreefallSyntheticEventTag: Int64 = 0x4652_4545_4641_4C4C  // "FREEFALL"

/// Byte-exact UTF-8 key so opaque wire identifiers (`operationId`, JSON-RPC `id`, confirmation `id`)
/// NEVER collapse distinct Unicode representations (e.g. `"\u{00e9}"` vs `"e\u{0301}"`).
struct WireKey: Hashable, Sendable {
    let bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    init(_ string: String) {
        self.bytes = Array(string.utf8)
    }

    init(prefix: String, rawString: String) {
        var b = Array(prefix.utf8)
        b.append(contentsOf: rawString.utf8)
        self.bytes = b
    }
}

struct SafetyStatus: Codable {
    let inputGuardActive: Bool
    let interrupted: Bool
    let interruptionReason: String?
    let generation: UInt64
    let shuttingDown: Bool
    let secureInputActive: Bool
    let heldKeys: [String]
    let heldModifiers: [String]
    let heldButtons: [String]
    let pendingConfirmationId: String?
    let pendingConfirmationMessage: String?
}

enum ConfirmationOutcome: Equatable {
    case approved
    case cancelled(String)
    case timedOut
}

/// Immutable operation admission token created synchronously at RPC acceptance time.
/// Binds optional explicit `opTokenKey` and optional JSON-RPC `requestIdKey` to one unique
/// monotonic `id` and acceptance-time `admittedGeneration`.
struct OperationRegistration: Equatable, Sendable {
    let id: UInt64
    let opTokenKey: WireKey?
    let requestIdKey: WireKey?
    let sessionId: String
    let admittedGeneration: UInt64
}

private struct PendingConfirmation {
    let id: String
    let idKey: WireKey
    let registrationId: UInt64
    let displayId: UInt32
    let deadlineUptimeNs: UInt64
    let sem: DispatchSemaphore
    let message: String?
    let verifyPresentation: (() -> Bool)?
    var outcome: ConfirmationOutcome?
}

/// Reimplements Skydive's `DesktopInput.InputGuard` + `AccessibilitySupport.EventTap`.
/// - Single shared `controlLock` for admission, event posting, held-input tracking, and emergency stop
/// - Synchronous admission & synchronous cancellation at the reader boundary (strict wire-order semantics)
/// - Byte-exact UTF-8 identity matching for operation tokens, request IDs, and confirmation IDs
/// - Session execution tracking (`_executingSessionId`) so concurrent validation errors never disturb
///   inherited session holds underneath an actively executing script
/// - Idempotent `clearInterrupt` (never bumps generation or invalidates live work when already clear)
/// - Rejects authority-changing controls (`confirm.respond(approve:true)`, `safety.clear_interrupt`) from closed sessions
final class InputGuard {
    let controlLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var monitorThread: Thread?

    private var _activeBatchCount = 0
    private var _executingRegistrationId: UInt64? = nil
    private var _executingSessionId: String? = nil
    private var _hasOutstandingHolds = false
    private var _interrupted = false
    private var _shuttingDown = false
    private var _reason: String? = nil
    private var _generation: UInt64 = 0

    private var _lastEscapeTime: CFAbsoluteTime = 0
    private var _lastPointerPos: CGPoint? = nil
    private var _moveSamples: [(time: CFAbsoluteTime, dist: Double)] = []

    private var _onEmergencyStopLocked: (() -> Void)?
    private var _onQueuedAbortLocked: ((UInt64, Error) -> (() -> Void)?)?

    func setQueuedAbortHandler(_ handler: @escaping (UInt64, Error) -> (() -> Void)?) {
        controlLock.withLock {
            _onQueuedAbortLocked = handler
        }
    }

    // Persistent closed-session tracking + dual byte-exact lookup maps for live operations
    private var _nextRegistrationId: UInt64 = 0
    private var _closedSessions = Set<String>()
    private var _drainedClosedSessions = Set<String>()
    private var _sessionPendingCount: [String: Int] = [:]
    private var _activeByOpToken: [WireKey: UInt64] = [:]
    private var _activeByRequestKey: [WireKey: UInt64] = [:]
    private var _activeById: [UInt64: OperationRegistration] = [:]
    private var _cancelledRegistrationIds = Set<UInt64>()
    private var _sleepWaiters: [UInt64: DispatchSemaphore] = [:]

    // Single-transition fail-closed confirmation state
    private var _pendingConfirm: PendingConfirmation? = nil

    var isActive: Bool {
        controlLock.withLock { eventTap != nil }
    }

    var isInterrupted: Bool {
        controlLock.withLock { _interrupted }
    }

    var isShuttingDown: Bool {
        controlLock.withLock { _shuttingDown }
    }

    var interruptionReason: String? {
        controlLock.withLock { _reason }
    }

    var generation: UInt64 {
        controlLock.withLock { _generation }
    }

    var pendingConfirmationId: String? {
        controlLock.withLock { _pendingConfirm?.id }
    }

    /// Reads guard fields assuming `controlLock` is ALREADY HELD by caller.
    func readLockedFields() -> (
        active: Bool, interrupted: Bool, reason: String?, generation: UInt64, shuttingDown: Bool,
        pendingConfirmId: String?, pendingConfirmMessage: String?
    ) {
        return (
            eventTap != nil, _interrupted, _reason, _generation, _shuttingDown,
            _pendingConfirm?.id, _pendingConfirm?.message
        )
    }

    /// Must be called WHILE `controlLock` is ALREADY HELD.
    func isSessionExecutingLocked(_ sessionId: String, excluding registrationId: UInt64? = nil) -> Bool {
        guard _executingSessionId == sessionId else { return false }
        if let excl = registrationId, _executingRegistrationId == excl {
            return false
        }
        return true
    }

    func isSessionClosed(_ sessionId: String) -> Bool {
        controlLock.withLock { _closedSessions.contains(sessionId) }
    }

    /// `onEmergencyStopLocked` is invoked WHILE `controlLock` is ALREADY HELD so release of
    /// held/transient inputs is completely atomic with the interruption transition.
    func start(onEmergencyStopLocked: @escaping () -> Void) {
        let shouldStart: Bool = controlLock.withLock {
            _onEmergencyStopLocked = onEmergencyStopLocked
            return eventTap == nil
        }
        guard shouldStart else { return }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue) | (1 << CGEventType.otherMouseDragged.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue) | (1 << CGEventType.scrollWheel.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                    let guardObj = Unmanaged<InputGuard>.fromOpaque(refcon).takeUnretainedValue()
                    guardObj.handleEvent(type: type, event: event)
                    return Unmanaged.passUnretained(event)
                },
                userInfo: selfPtr
            )
        else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        controlLock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
        }

        let thread = Thread {
            let rl = CFRunLoopGetCurrent()
            if let source = source {
                CFRunLoopAddSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "freefall.input-guard"
        thread.qualityOfService = .userInteractive
        thread.start()
        controlLock.withLock {
            self.monitorThread = thread
        }
    }

    func setHasOutstandingHoldsLocked(_ hasHolds: Bool) {
        _hasOutstandingHolds = hasHolds
        if hasHolds && _lastPointerPos == nil {
            _lastPointerPos = CGEvent(source: nil)?.location
        }
    }

    /// Synchronously registers an operation at the RPC acceptance boundary (BEFORE dispatching to work/exec queues).
    /// Binds BOTH optional explicit `opTokenKey` AND optional wire `requestIdKey` to one immutable registration.
    func registerOperation(
        opTokenKey: WireKey?,
        requestIdKey: WireKey?,
        sessionId: String,
        allowWhileInterrupted: Bool = false
    ) throws -> OperationRegistration {
        return try controlLock.withLock {
            if _shuttingDown {
                throw InputEngineError.interrupted("Daemon is shutting down")
            }
            if _closedSessions.contains(sessionId) {
                throw InputEngineError.interrupted("Owning client disconnected")
            }
            if let opK = opTokenKey, _activeByOpToken[opK] != nil {
                throw InputEngineError.invalidParams("Duplicate live operation token is already in flight.")
            }
            if let reqK = requestIdKey, _activeByRequestKey[reqK] != nil {
                throw InputEngineError.invalidParams("Duplicate live request id is already in flight.")
            }
            if !allowWhileInterrupted && _interrupted {
                let reason = _reason ?? "Emergency stop latched; call safety_status with clearInterrupt=true to resume."
                throw InputEngineError.interrupted(reason)
            }
            _nextRegistrationId &+= 1
            let reg = OperationRegistration(
                id: _nextRegistrationId,
                opTokenKey: opTokenKey,
                requestIdKey: requestIdKey,
                sessionId: sessionId,
                admittedGeneration: _generation
            )
            if let opK = opTokenKey {
                _activeByOpToken[opK] = reg.id
            }
            if let reqK = requestIdKey {
                _activeByRequestKey[reqK] = reg.id
            }
            _activeById[reg.id] = reg
            _sessionPendingCount[sessionId, default: 0] += 1
            return reg
        }
    }

    /// Must be called WHILE `controlLock` IS ALREADY HELD (#7).
    func enterExecutionLocked(registration reg: OperationRegistration) throws {
        try checkActiveLocked(registration: reg)
        _activeBatchCount += 1
        _executingRegistrationId = reg.id
        _executingSessionId = reg.sessionId
        _lastPointerPos = CGEvent(source: nil)?.location
        _moveSamples.removeAll(keepingCapacity: true)
    }

    /// Enters active execution after acquiring `execQueue`. Verifies that NO disconnect, cancellation,
    /// or interrupt+clear occurred between RPC acceptance and execution start.
    func enterExecution(registration reg: OperationRegistration) throws {
        try controlLock.withLock {
            try enterExecutionLocked(registration: reg)
        }
    }

    /// Must be called WHILE `controlLock` IS ALREADY HELD (#4).
    func finishOperationLocked(registration reg: OperationRegistration, enteredExecution: Bool) {
        if enteredExecution {
            _activeBatchCount = max(0, _activeBatchCount - 1)
            if _executingRegistrationId == reg.id {
                _executingRegistrationId = nil
                _executingSessionId = nil
            }
            if _activeBatchCount == 0 && !_hasOutstandingHolds {
                _lastPointerPos = nil
                _moveSamples.removeAll(keepingCapacity: true)
            }
        }
        if let opK = reg.opTokenKey, _activeByOpToken[opK] == reg.id {
            _activeByOpToken.removeValue(forKey: opK)
        }
        if let reqK = reg.requestIdKey, _activeByRequestKey[reqK] == reg.id {
            _activeByRequestKey.removeValue(forKey: reqK)
        }
        _activeById.removeValue(forKey: reg.id)
        _cancelledRegistrationIds.remove(reg.id)
        _sleepWaiters.removeValue(forKey: reg.id)

        if let count = _sessionPendingCount[reg.sessionId] {
            if count <= 1 {
                _sessionPendingCount.removeValue(forKey: reg.sessionId)
                if _drainedClosedSessions.contains(reg.sessionId) {
                    _drainedClosedSessions.remove(reg.sessionId)
                    _closedSessions.remove(reg.sessionId)
                }
            } else {
                _sessionPendingCount[reg.sessionId] = count - 1
            }
        }
    }

    func finishOperation(registration reg: OperationRegistration, enteredExecution: Bool) {
        controlLock.withLock {
            finishOperationLocked(registration: reg, enteredExecution: enteredExecution)
        }
    }

    func isSessionClosedLocked(_ sessionId: String) -> Bool {
        _closedSessions.contains(sessionId)
    }

    /// Returns `true` iff `reg` was cancelled via per-operation cancellation (NOT global interrupt,
    /// shutdown, or client disconnect) so cleanup releases ONLY `reg`'s own holds (#2).
    func isOperationCancelledOnlyLocked(registration reg: OperationRegistration) -> Bool {
        !_shuttingDown && !_interrupted && _generation == reg.admittedGeneration
            && !_closedSessions.contains(reg.sessionId) && _cancelledRegistrationIds.contains(reg.id)
    }

    /// Must be called WHILE `controlLock` IS HELD.
    func checkActiveLocked(registration reg: OperationRegistration) throws {
        if _shuttingDown {
            throw InputEngineError.interrupted("Daemon is shutting down")
        }
        if _closedSessions.contains(reg.sessionId) {
            throw InputEngineError.operationCancelled("Owning client disconnected")
        }
        if _cancelledRegistrationIds.contains(reg.id) {
            throw InputEngineError.operationCancelled("Operation was cancelled")
        }
        if _interrupted || _generation != reg.admittedGeneration {
            let reason = _reason ?? "Interrupted while queued"
            throw InputEngineError.interrupted(reason)
        }
    }

    func checkActive(registration reg: OperationRegistration) throws {
        try controlLock.withLock {
            try checkActiveLocked(registration: reg)
        }
    }

    /// Monotonic, immediately-interruptible sleep for script delays and press hold intervals.
    func cancellableSleep(nanoseconds: UInt64, registration reg: OperationRegistration) throws {
        guard nanoseconds > 0 else {
            try checkActive(registration: reg)
            return
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ nanoseconds
        let sem = DispatchSemaphore(value: 0)
        try controlLock.withLock {
            try checkActiveLocked(registration: reg)
            _sleepWaiters[reg.id] = sem
        }
        _ = sem.wait(timeout: DispatchTime(uptimeNanoseconds: deadlineNs))
        try controlLock.withLock {
            _sleepWaiters.removeValue(forKey: reg.id)
            try checkActiveLocked(registration: reg)
        }
    }

    func cancellableSleep(milliseconds: Int, registration reg: OperationRegistration) throws {
        guard milliseconds > 0 else {
            try checkActive(registration: reg)
            return
        }
        try cancellableSleep(nanoseconds: UInt64(milliseconds) * 1_000_000, registration: reg)
    }

    /// Synchronously resolves and cancels a live operation by byte-exact `opTokenKey` or `requestIdKey`.
    /// Must be called synchronously on the reader thread BEFORE reading the next frame so an earlier
    /// cancellation can NEVER cancel a future operation reusing the same token (#1).
    /// Releases ONLY holds/transients owned by that exact `registrationId`.
    /// Returns the cancelled `registrationId` if a live operation matched, or `nil`.
    @discardableResult
    func cancelOperation(key: WireKey, byExplicitOpId: Bool, releaseOperationLocked: (UInt64) -> Void) -> UInt64? {
        let (matchedId, queuedThunk): (UInt64?, (() -> Void)?) = controlLock.withLock {
            let regIdOpt = byExplicitOpId ? _activeByOpToken[key] : _activeByRequestKey[key]
            guard let regId = regIdOpt else {
                return (nil, nil)
            }
            _cancelledRegistrationIds.insert(regId)
            _sleepWaiters[regId]?.signal()
            if var confirm = _pendingConfirm, confirm.registrationId == regId, confirm.outcome == nil {
                confirm.outcome = .cancelled("Operation cancelled")
                _pendingConfirm = confirm
                confirm.sem.signal()
            }
            releaseOperationLocked(regId)
            // If `regId` is still queued behind another command on `execQueue`, immediately settle it
            // and free its operation token & work slot in <1ms without waiting for its predecessor (#7)!
            let thunk = _onQueuedAbortLocked?(regId, InputEngineError.operationCancelled("Operation was cancelled"))
            return (regId, thunk)
        }
        if let thunk = queuedThunk {
            DispatchQueue.global(qos: .userInteractive).async { thunk() }
        }
        return matchedId
    }

    /// Emergency `input.release` cancellation fence (#3):
    /// Atomically releases ALL held/transient inputs AND cancels every currently admitted (queued or
    /// executing) desktop operation so no earlier queued hold or active drag can fire after release returns,
    /// WITHOUT latching `_interrupted = true` so subsequent operations admitted after release proceed cleanly.
    @discardableResult
    func cancelAllActiveOperationsForEmergencyRelease(
        reason: String = "Emergency input release",
        releaseAllLocked: () -> Void
    ) -> [UInt64] {
        let (cancelledIds, queuedThunks): ([UInt64], [() -> Void]) = controlLock.withLock {
            releaseAllLocked()
            let activeIds = Array(_activeById.keys)
            var thunks: [() -> Void] = []
            let cancelErr = InputEngineError.operationCancelled(reason)
            for regId in activeIds {
                _cancelledRegistrationIds.insert(regId)
                _sleepWaiters[regId]?.signal()
                if var confirm = _pendingConfirm, confirm.registrationId == regId, confirm.outcome == nil {
                    confirm.outcome = .cancelled(reason)
                    _pendingConfirm = confirm
                    confirm.sem.signal()
                }
                if let thunk = _onQueuedAbortLocked?(regId, cancelErr) {
                    thunks.append(thunk)
                }
            }
            return (activeIds, thunks)
        }
        if !queuedThunks.isEmpty {
            DispatchQueue.global(qos: .userInteractive).async {
                for thunk in queuedThunks { thunk() }
            }
        }
        return cancelledIds
    }

    /// Permanently closes `sessionId` (called synchronously on EOF/disconnect) so no late worker
    /// can ever admit or execute work for it, cancels every registered operation, wakes sleepers,
    /// immediately settles queued operations, and releases all holds/transients belonging to that session.
    /// Returns the cancelled registration IDs so callers can also wake per-session ticket gates.
    @discardableResult
    func closeSession(_ sessionId: String, releaseSessionLocked: (String) -> Void) -> [UInt64] {
        let (matchingIds, queuedThunks): ([UInt64], [() -> Void]) = controlLock.withLock {
            _closedSessions.insert(sessionId)
            var thunks: [() -> Void] = []
            let matchingIds = _activeById.values.filter { $0.sessionId == sessionId }.map(\.id)
            for regId in matchingIds {
                _cancelledRegistrationIds.insert(regId)
                _sleepWaiters[regId]?.signal()
                if var confirm = _pendingConfirm, confirm.registrationId == regId, confirm.outcome == nil {
                    confirm.outcome = .cancelled("Owning client disconnected")
                    _pendingConfirm = confirm
                    confirm.sem.signal()
                }
                if let thunk = _onQueuedAbortLocked?(
                    regId, InputEngineError.operationCancelled("Owning client disconnected"))
                {
                    thunks.append(thunk)
                }
            }
            releaseSessionLocked(sessionId)
            return (matchingIds, thunks)
        }
        if !queuedThunks.isEmpty {
            DispatchQueue.global(qos: .userInteractive).async {
                for thunk in queuedThunks { thunk() }
            }
        }
        return matchingIds
    }

    func markSessionReaderExited(_ sessionId: String) {
        controlLock.withLock {
            if (_sessionPendingCount[sessionId] ?? 0) == 0 {
                _closedSessions.remove(sessionId)
                _drainedClosedSessions.remove(sessionId)
            } else {
                _drainedClosedSessions.insert(sessionId)
            }
        }
    }

    /// Idempotent interrupt clear:
    /// - Rejects authority-changing clear from a closed session (#5)
    /// - When `_interrupted` is ALREADY `false`, performs a pure no-op without bumping `_generation`
    ///   or invalidating live running work (#9)!
    func clearInterrupt(sessionId: String? = nil) throws {
        try controlLock.withLock {
            if _shuttingDown { return }
            if let sid = sessionId, _closedSessions.contains(sid) {
                throw InputEngineError.interrupted("Owning client disconnected")
            }
            guard _interrupted else { return }
            _interrupted = false
            _reason = nil
            _generation &+= 1
            _moveSamples.removeAll(keepingCapacity: true)
        }
    }

    func triggerInterrupt(reason: String) {
        controlLock.withLock {
            triggerInterruptLocked(reason: reason)
        }
    }

    func beginShutdown() {
        controlLock.withLock {
            _shuttingDown = true
            triggerInterruptLocked(reason: "Daemon shutting down")
        }
    }

    private func triggerInterruptLocked(reason: String) {
        _interrupted = true
        _reason = reason
        _generation &+= 1
        for sem in _sleepWaiters.values {
            sem.signal()
        }
        if var confirm = _pendingConfirm, confirm.outcome == nil {
            confirm.outcome = .cancelled(InputEngineError.interrupted(reason).localizedDescription)
            _pendingConfirm = confirm
            confirm.sem.signal()
        }
        _onEmergencyStopLocked?()
        if let handler = _onQueuedAbortLocked {
            let err = InputEngineError.interrupted(reason)
            let activeIds = Array(_activeById.keys)
            var thunks: [() -> Void] = []
            for regId in activeIds {
                if let thunk = handler(regId, err) {
                    thunks.append(thunk)
                }
            }
            if !thunks.isEmpty {
                DispatchQueue.global(qos: .userInteractive).async {
                    for thunk in thunks { thunk() }
                }
            }
        }
    }

    // MARK: - Fail-Closed Single-Transition Confirmation (Monotonic Deadline + Byte-Exact ID)

    func awaitConfirmation(
        id: String,
        registration reg: OperationRegistration,
        displayId: UInt32,
        timeoutMs: Int,
        message: String? = nil,
        verifyPresentation: (() -> Bool)? = nil
    ) -> ConfirmationOutcome {
        let sem = DispatchSemaphore(value: 0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(1, timeoutMs)) * 1_000_000

        let immediateFail: ConfirmationOutcome? = controlLock.withLock {
            do {
                try checkActiveLocked(registration: reg)
            } catch let e as InputEngineError {
                return .cancelled(e.localizedDescription)
            } catch {
                return .cancelled(error.localizedDescription)
            }
            _pendingConfirm = PendingConfirmation(
                id: id,
                idKey: WireKey(id),
                registrationId: reg.id,
                displayId: displayId,
                deadlineUptimeNs: deadlineNs,
                sem: sem,
                message: message,
                verifyPresentation: verifyPresentation,
                outcome: nil
            )
            return nil
        }
        if let f = immediateFail { return f }

        if let verify = verifyPresentation, !verify() {
            controlLock.withLock {
                if _pendingConfirm?.id == id {
                    _pendingConfirm = nil
                }
            }
            return .cancelled("Confirmation presentation lost before wait")
        }

        _ = sem.wait(timeout: DispatchTime(uptimeNanoseconds: deadlineNs))

        let lockedOutcome: ConfirmationOutcome = controlLock.withLock {
            defer {
                if _pendingConfirm?.id == id {
                    _pendingConfirm = nil
                }
            }
            if _shuttingDown || _interrupted || _generation != reg.admittedGeneration {
                return .cancelled(InputEngineError.interrupted(_reason ?? "interrupted").localizedDescription)
            }
            if _closedSessions.contains(reg.sessionId) {
                return .cancelled("Owning client disconnected")
            }
            if _cancelledRegistrationIds.contains(reg.id) {
                return .cancelled("Operation cancelled")
            }
            guard let cur = _pendingConfirm, cur.id == id else {
                return .cancelled("Confirmation cleared")
            }
            if let decided = cur.outcome {
                return decided
            }
            return .timedOut
        }
        // Revalidate verified presentation & display generation before accepting an approval (#4)
        if lockedOutcome == .approved, let verify = verifyPresentation, !verify() {
            return .cancelled("Confirmation presentation became stale or invalid before acceptance")
        }
        return lockedOutcome
    }

    /// Programmatic confirmation response:
    /// - Rejects affirmative approval from closed sessions (#5)
    /// - Byte-exact UTF-8 comparison (no trimming, no Unicode canonical folding!) (#22, #26)
    /// - Revalidates live presentation & display generation before committing `.approved` (#4)
    /// - Samples monotonic `DispatchTime` INSIDE `controlLock` before committing the single terminal transition
    func respondConfirmation(id: String, approve: Bool, sessionId: String? = nil) -> Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let suppliedKey = WireKey(id)

        // When approving, verify outside `controlLock` (avoiding lock-order inversion with overlayManager.stateLock)
        // that the confirmation's verified presentation & display generation are still valid (#4).
        if approve {
            let verifier: (() -> Bool)? = controlLock.withLock {
                guard let cur = _pendingConfirm, cur.idKey == suppliedKey, cur.outcome == nil else { return nil }
                return cur.verifyPresentation
            }
            if let verify = verifier, !verify() {
                controlLock.withLock {
                    if var cur = _pendingConfirm, cur.idKey == suppliedKey, cur.outcome == nil {
                        cur.outcome = .cancelled("Confirmation presentation became stale or invalid before approval")
                        _pendingConfirm = cur
                        cur.sem.signal()
                    }
                }
                return false
            }
        }

        return controlLock.withLock {
            if approve, let sid = sessionId, _closedSessions.contains(sid) {
                return false
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard var cur = _pendingConfirm, cur.idKey == suppliedKey else { return false }
            guard cur.outcome == nil else { return false }
            if nowNs >= cur.deadlineUptimeNs {
                cur.outcome = .timedOut
                _pendingConfirm = cur
                cur.sem.signal()
                return false
            }
            if _interrupted || _shuttingDown {
                cur.outcome = .cancelled(InputEngineError.interrupted(_reason ?? "interrupted").localizedDescription)
                _pendingConfirm = cur
                cur.sem.signal()
                return false
            }
            cur.outcome = approve ? .approved : .cancelled("User cancelled confirmation")
            _pendingConfirm = cur
            cur.sem.signal()
            return true
        }
    }

    func cancelAllPendingConfirmations(reason: String) {
        controlLock.withLock {
            if var cur = _pendingConfirm, cur.outcome == nil {
                cur.outcome = .cancelled(reason)
                _pendingConfirm = cur
                cur.sem.signal()
            }
        }
    }

    func cancelConfirmationById(_ confirmId: String, reason: String) {
        let key = WireKey(confirmId)
        controlLock.withLock {
            if var cur = _pendingConfirm, cur.idKey == key, cur.outcome == nil {
                cur.outcome = .cancelled(reason)
                _pendingConfirm = cur
                cur.sem.signal()
            }
        }
    }

    func cancelConfirmationForDisplay(_ displayId: UInt32) {
        controlLock.withLock {
            if var cur = _pendingConfirm, cur.displayId == displayId, cur.outcome == nil {
                cur.outcome = .cancelled("Target display \(displayId) disconnected")
                _pendingConfirm = cur
                cur.sem.signal()
            }
        }
    }

    // MARK: - CGEventTap Callback

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = controlLock.withLock { eventTap }
            if let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        if event.getIntegerValueField(.eventSourceUserData) == kFreefallSyntheticEventTag {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            if keyCode == 0x35 && !isRepeat {
                let shouldStop: Bool = controlLock.withLock {
                    let delta = now - _lastEscapeTime
                    _lastEscapeTime = now
                    if delta > 0 && delta < 0.55 {
                        triggerInterruptLocked(reason: "Escape pressed twice")
                        return true
                    }
                    if var cur = _pendingConfirm, cur.outcome == nil {
                        cur.outcome = .cancelled("Escape pressed during confirmation")
                        _pendingConfirm = cur
                        cur.sem.signal()
                    }
                    return false
                }
                if shouldStop { return }
            }
        }

        controlLock.withLock {
            let shouldMonitorConflict = _hasOutstandingHolds || (_activeBatchCount > 0 && _pendingConfirm == nil)
            guard shouldMonitorConflict else {
                return
            }

            switch type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                triggerInterruptLocked(reason: "Human mouse click detected during agent action")
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                triggerInterruptLocked(reason: "Human mouse drag detected during agent action")
            case .scrollWheel:
                triggerInterruptLocked(reason: "Human scroll detected during agent action")
            case .keyDown:
                triggerInterruptLocked(reason: "Human key press detected during agent action")
            case .flagsChanged:
                // Interrupt immediately when a human presses any modifier key (⌘/⌥/⌃/⇧/Fn) during agent work (R18 #2)
                let modifierPressMask: CGEventFlags = [
                    .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn
                ]
                if !event.flags.intersection(modifierPressMask).isEmpty {
                    triggerInterruptLocked(reason: "Human modifier key press detected during agent action")
                }
            case .mouseMoved:
                let loc = event.location
                let prev = _lastPointerPos ?? loc
                let step = hypot(loc.x - prev.x, loc.y - prev.y)
                let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
                let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
                let rawStep = max(step, hypot(dx, dy))
                _lastPointerPos = loc
                if rawStep > 0 {
                    _moveSamples.append((time: now, dist: rawStep))
                }
                let cutoff = now - 0.25
                _moveSamples.removeAll { $0.time < cutoff }
                let totalDist = _moveSamples.reduce(0.0) { $0 + $1.dist }
                if totalDist > 36.0 {
                    triggerInterruptLocked(reason: "Human pointer movement conflict detected")
                }
            default:
                break
            }
        }
    }
}
