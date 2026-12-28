import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import FreefallCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct DisplayInfo: Codable {
    let displayId: UInt32
    let isMain: Bool
    let bounds: FFRect
    let visibleBounds: FFRect
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double
}

struct WindowInfo: Codable {
    let id: UInt32
    let ownerPID: Int32
    let ownerName: String
    let name: String
    let bounds: FFRect
    let level: Int32
    let isOnscreen: Bool
}

struct CaptureResult: Codable {
    let displayId: UInt32
    let displayBounds: FFRect
    let fullPictureWidth: Int
    let fullPictureHeight: Int
    let pictureWidth: Int
    let pictureHeight: Int
    let cropRect: FFRect?
    let scaleFactor: Double
    let format: String
    let cursorPicturePosition: FFPoint
    let requestedExcludeOverlay: Bool
    let excludedOwnOverlay: Bool
    let frameSequence: UInt64
    let frameAgeMs: Double
    let usedLiveStream: Bool
    let base64Data: String?
    let outputPath: String?
}

private struct StreamKey: Equatable {
    let displayId: UInt32
    let bounds: FFRect
    let scaleFactor: Double
    let targetWidth: Int
    let targetHeight: Int
    let excludeOverlay: Bool
}

private struct FrameSnapshot {
    let buffer: CVPixelBuffer
    let sequence: UInt64
    /// Verified frame capture timestamp in `CMClockGetHostTimeClock()` seconds, or `nil` if PTS was
    /// invalid, nonnumeric, stale, or unreasonably in the future.
    let captureHostSeconds: Double?
}

private struct FrameWaiter {
    let id: UInt64
    let minSeq: UInt64
    let minCaptureHostSeconds: Double
    let maxAgeSeconds: Double
    let cont: CheckedContinuation<FrameSnapshot?, Never>
}

/// Unified monotonic frame sequence source shared across all live streams, restarts, and fallbacks.
/// Strictly increments by +1 without caller-controlled jumps so no client can push the counter outside
/// JavaScript's exact integer range (#14).
private final class GlobalFrameSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var seq: UInt64 = 0

    func next() -> UInt64 {
        lock.withLock {
            seq &+= 1
            return seq
        }
    }

    func current() -> UInt64 {
        lock.withLock { seq }
    }
}

/// Individually cancellable shared startup box (#13):
/// Multiple coalesced callers can await one shared SCStream startup while each caller's Task cancellation
/// immediately unblocks ONLY that caller without cancelling startup for remaining callers.
private final class SharedStartupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Result<LiveStreamSession, Error>? = nil
    private var waiters: [UInt64: CheckedContinuation<LiveStreamSession, Error>] = [:]
    private var nextWaiterId: UInt64 = 0

    func complete(_ result: Result<LiveStreamSession, Error>) {
        let pending: [CheckedContinuation<LiveStreamSession, Error>] = lock.withLock {
            guard completed == nil else { return [] }
            completed = result
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for cont in pending {
            cont.resume(with: result)
        }
    }

    func awaitResult() async throws -> LiveStreamSession {
        if Task.isCancelled {
            throw InputEngineError.operationCancelled("Operation was cancelled")
        }
        let fast: Result<LiveStreamSession, Error>? = lock.withLock { completed }
        if let res = fast {
            return try res.get()
        }
        let waiterId: UInt64 = lock.withLock {
            nextWaiterId &+= 1
            return nextWaiterId
        }
        let cancelSelf: @Sendable () -> Void = { [weak self] in
            guard let self = self else { return }
            let cont: CheckedContinuation<LiveStreamSession, Error>? = self.lock.withLock {
                self.waiters.removeValue(forKey: waiterId)
            }
            cont?.resume(throwing: InputEngineError.operationCancelled("Operation was cancelled"))
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let resolved: Result<LiveStreamSession, Error>? = lock.withLock {
                    if let res = completed { return res }
                    if Task.isCancelled {
                        return .failure(InputEngineError.operationCancelled("Operation was cancelled"))
                    }
                    waiters[waiterId] = cont
                    return nil
                }
                if let res = resolved {
                    cont.resume(with: res)
                }
            }
        } onCancel: {
            cancelSelf()
        }
    }
}

private func currentHostSeconds() -> Double {
    CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
}

/// Persistent warm `SCStream` frame receiver with:
/// - Unified global monotonic frame sequence + minimum usable sequence floor after fallbacks
/// - Strict PTS validation: rejects invalid, stale (>60s past), AND future (>50ms ahead) PTS (#17)
/// - Prevents older out-of-order capture timestamps from replacing newer cached frames (#17)
/// - Independent per-waiter IDs so one waiter's timeout never expires another waiter
private final class LiveStreamSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let key: StreamKey
    let excludedOwnProcess: Bool
    private let sequenceSource: GlobalFrameSequence
    private let onStopped: @Sendable (LiveStreamSession) -> Void

    private let lock = NSLock()
    private var stream: SCStream?
    private var latest: FrameSnapshot?
    private var minUsableSequence: UInt64 = 0
    private var minUsableCaptureHostSeconds: Double = 0
    private var lastAccessTime: Double = currentHostSeconds()
    private var nextWaiterId: UInt64 = 0
    private var waiters: [FrameWaiter] = []
    private let sampleQueue = DispatchQueue(label: "freefall.scstream.samples", qos: .userInteractive)
    private var isStopped = false

    private static let maxFutureSkewSeconds: Double = 0.05
    private static let maxPastWindowSeconds: Double = 60.0

    init(
        key: StreamKey,
        excludedOwnProcess: Bool,
        minUsableSequence: UInt64,
        minUsableCaptureHostSeconds: Double,
        sequenceSource: GlobalFrameSequence,
        onStopped: @escaping @Sendable (LiveStreamSession) -> Void
    ) {
        self.key = key
        self.excludedOwnProcess = excludedOwnProcess
        self.minUsableSequence = minUsableSequence
        self.minUsableCaptureHostSeconds = minUsableCaptureHostSeconds
        self.sequenceSource = sequenceSource
        self.onStopped = onStopped
        super.init()
    }

    var stopped: Bool {
        lock.withLock { isStopped }
    }

    func advanceMinUsableBoundary(sequence floorSeq: UInt64, captureHostSeconds floorTime: Double) {
        lock.withLock {
            if floorSeq > minUsableSequence {
                minUsableSequence = floorSeq
            }
            if floorTime > minUsableCaptureHostSeconds {
                minUsableCaptureHostSeconds = floorTime
            }
            if let l = latest {
                if l.sequence < minUsableSequence
                    || (l.captureHostSeconds ?? -Double.infinity) < minUsableCaptureHostSeconds
                {
                    latest = nil
                }
            }
        }
    }

    func start(filter: SCContentFilter) async throws {
        let config = SCStreamConfiguration()
        config.width = key.targetWidth
        config.height = key.targetHeight
        config.showsCursor = true
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await scStream.startCapture()
        let alreadyStopped: Bool = lock.withLock {
            if isStopped { return true }
            self.stream = scStream
            self.lastAccessTime = currentHostSeconds()
            return false
        }
        if alreadyStopped {
            try? await scStream.stopCapture()
        }
    }

    func stop() {
        let (s, pending, didStop): (SCStream?, [FrameWaiter], Bool) = lock.withLock {
            if isStopped { return (nil, [], false) }
            isStopped = true
            let s = stream
            stream = nil
            latest = nil
            let w = waiters
            waiters.removeAll()
            return (s, w, true)
        }
        guard didStop else { return }
        for item in pending { item.cont.resume(returning: nil) }
        onStopped(self)
        if let s = s {
            Task { try? await s.stopCapture() }
        }
    }

    private func isSnapshotUsableLocked(
        _ snap: FrameSnapshot,
        minSequence: UInt64,
        minCaptureHostSeconds: Double,
        maxAgeSeconds: Double,
        now: Double
    ) -> Bool {
        let effectiveMinSeq = max(minSequence, minUsableSequence)
        let effectiveMinTime = max(minCaptureHostSeconds, minUsableCaptureHostSeconds)
        guard snap.sequence >= effectiveMinSeq else { return false }
        guard let ts = snap.captureHostSeconds else { return false }
        guard ts >= effectiveMinTime else { return false }
        guard (now - ts) <= maxAgeSeconds else { return false }
        return true
    }

    func acquireFrame(
        minSequence: UInt64,
        minCaptureHostSeconds: Double,
        maxAgeSeconds: Double,
        waitTimeoutSeconds: Double = 0.25
    ) async -> FrameSnapshot? {
        let now = currentHostSeconds()
        let immediate: (done: Bool, snap: FrameSnapshot?) = lock.withLock {
            lastAccessTime = now
            if isStopped { return (true, nil) }
            if let snap = latest,
                isSnapshotUsableLocked(
                    snap, minSequence: minSequence, minCaptureHostSeconds: minCaptureHostSeconds,
                    maxAgeSeconds: maxAgeSeconds, now: now)
            {
                return (true, snap)
            }
            return (false, nil)
        }
        if immediate.done {
            return immediate.snap
        }
        if Task.isCancelled {
            return nil
        }

        // Pre-allocate waiter ID before suspension so `withTaskCancellationHandler` can cancel ONLY
        // this individual waiter without disturbing the shared warm stream or other callers (#13).
        let waiterId: UInt64 = lock.withLock {
            nextWaiterId &+= 1
            return nextWaiterId
        }
        let cancelWaiter: @Sendable () -> Void = { [weak self] in
            guard let self = self else { return }
            let cancelledCont: CheckedContinuation<FrameSnapshot?, Never>? = self.lock.withLock {
                guard let idx = self.waiters.firstIndex(where: { $0.id == waiterId }) else {
                    return nil
                }
                return self.waiters.remove(at: idx).cont
            }
            cancelledCont?.resume(returning: nil)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let registration: (resolved: Bool, snap: FrameSnapshot?) = lock.withLock {
                    let checkNow = currentHostSeconds()
                    if isStopped || Task.isCancelled { return (true, nil) }
                    if let snap = latest,
                        isSnapshotUsableLocked(
                            snap, minSequence: minSequence, minCaptureHostSeconds: minCaptureHostSeconds,
                            maxAgeSeconds: maxAgeSeconds, now: checkNow)
                    {
                        return (true, snap)
                    }
                    waiters.append(
                        FrameWaiter(
                            id: waiterId,
                            minSeq: minSequence,
                            minCaptureHostSeconds: minCaptureHostSeconds,
                            maxAgeSeconds: maxAgeSeconds,
                            cont: cont
                        ))
                    return (false, nil)
                }
                if registration.resolved {
                    cont.resume(returning: registration.snap)
                    return
                }

                DispatchQueue.global().asyncAfter(deadline: .now() + waitTimeoutSeconds) {
                    cancelWaiter()
                }
            }
        } onCancel: {
            cancelWaiter()
        }
    }

    func isIdle(timeoutSeconds: Double) -> Bool {
        lock.withLock { (currentHostSeconds() - lastAccessTime) > timeoutSeconds }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let first = attachments.first,
            let statusRaw = first[.status] as? Int,
            let status = SCFrameStatus(rawValue: statusRaw),
            status == .complete
        else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let nowHost = currentHostSeconds()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let verifiedCaptureTime: Double?
        if pts.isValid && pts.isNumeric {
            let ptsSec = CMTimeGetSeconds(pts)
            // Strict PTS bounds: reject stale (>60s old) AND future (>50ms ahead) timestamps (#17)
            if ptsSec.isFinite && ptsSec > 0 && ptsSec <= nowHost + Self.maxFutureSkewSeconds
                && (nowHost - ptsSec) <= Self.maxPastWindowSeconds
            {
                verifiedCaptureTime = min(nowHost, ptsSec)
            } else {
                verifiedCaptureTime = nil
            }
        } else {
            verifiedCaptureTime = nil
        }

        let seq = sequenceSource.next()
        let snap = FrameSnapshot(buffer: pixelBuffer, sequence: seq, captureHostSeconds: verifiedCaptureTime)

        let satisfied: [CheckedContinuation<FrameSnapshot?, Never>] = lock.withLock {
            // Never overwrite a valid cached frame with an unverified timestamp, a pre-fallback
            // timestamp, OR an older capture time (#15, #17)!
            if let ts = verifiedCaptureTime,
                seq >= minUsableSequence,
                ts >= minUsableCaptureHostSeconds
            {
                let prevTs = latest?.captureHostSeconds ?? -Double.infinity
                if ts >= prevTs {
                    latest = snap
                }
            }
            var ready: [CheckedContinuation<FrameSnapshot?, Never>] = []
            var remaining: [FrameWaiter] = []
            for w in waiters {
                if isSnapshotUsableLocked(
                    snap, minSequence: w.minSeq, minCaptureHostSeconds: w.minCaptureHostSeconds,
                    maxAgeSeconds: w.maxAgeSeconds, now: nowHost)
                {
                    ready.append(w.cont)
                } else {
                    remaining.append(w)
                }
            }
            waiters = remaining
            return ready
        }
        for cont in satisfied {
            cont.resume(returning: snap)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stop()
    }
}

/// Non-reentrant actor coordinating SCStream creation:
/// - Centralizes startup validation AND publication inside one actor-isolated `finalizeStartup`
///   call BEFORE `inFlight.task` finishes, so coalesced joiners NEVER stop an unpublished startup (#15)
/// - Revalidates live overlay presence & exclusion capability after every suspension point (#16)
/// - Tracks per-display fallback sequence floors so cached live frames never regress backwards
private actor StreamCoordinator {
    private static let startupTimeoutSeconds: Double = 10.0

    private var active: LiveStreamSession? = nil
    private var inFlight: (key: StreamKey, gen: UInt64, task: Task<Void, Never>, box: SharedStartupBox)? = nil
    private var generation: UInt64 = 0
    private var minUsableSequenceByDisplay: [UInt32: UInt64] = [:]
    private var minUsableCaptureTimeByDisplay: [UInt32: Double] = [:]
    private var reaperRunning = false
    let sequenceSource = GlobalFrameSequence()

    func invalidateAll() {
        generation &+= 1
        let old = active
        active = nil
        if let cur = inFlight {
            cur.task.cancel()
            cur.box.complete(
                .failure(
                    NSError(
                        domain: "FreefallCapture", code: 409,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "ScreenCaptureKit stream configuration changed during startup; retry capture."
                        ])))
        }
        inFlight = nil
        old?.stop()
    }

    func clearIfMatching(_ session: LiveStreamSession) {
        if active === session {
            active = nil
        }
    }

    func recordFallbackBoundary(
        sequence fallbackSeq: UInt64, captureHostSeconds fallbackHost: Double, for displayId: UInt32
    ) {
        let floorSeq = fallbackSeq &+ 1
        if floorSeq > (minUsableSequenceByDisplay[displayId] ?? 0) {
            minUsableSequenceByDisplay[displayId] = floorSeq
        }
        if fallbackHost > (minUsableCaptureTimeByDisplay[displayId] ?? 0) {
            minUsableCaptureTimeByDisplay[displayId] = fallbackHost
        }
        if let cur = active, cur.key.displayId == displayId {
            cur.advanceMinUsableBoundary(
                sequence: minUsableSequenceByDisplay[displayId] ?? floorSeq,
                captureHostSeconds: minUsableCaptureTimeByDisplay[displayId] ?? fallbackHost
            )
        }
    }

    private func isCompatible(_ session: LiveStreamSession, key: StreamKey, overlayPresent: Bool) -> Bool {
        guard !session.stopped, session.key == key else { return false }
        if key.excludeOverlay && overlayPresent && !session.excludedOwnProcess {
            return false
        }
        return true
    }

    /// Single actor-isolated finalization point invoked by the startup Task BEFORE resolving its
    /// `SharedStartupBox` for ALL waiters (both initiator and coalesced joiners).
    private func finalizeStartup(gen: UInt64, session: LiveStreamSession) throws -> LiveStreamSession {
        if inFlight?.gen == gen {
            inFlight = nil
        }
        guard gen == generation, !session.stopped else {
            session.stop()
            throw NSError(
                domain: "FreefallCapture", code: 409,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "ScreenCaptureKit stream configuration changed during startup; retry capture."
                ])
        }
        let floorSeq = minUsableSequenceByDisplay[session.key.displayId] ?? 0
        let floorTime = minUsableCaptureTimeByDisplay[session.key.displayId] ?? 0
        if floorSeq > 0 || floorTime > 0 {
            session.advanceMinUsableBoundary(sequence: floorSeq, captureHostSeconds: floorTime)
        }
        active = session
        ensureReaperRunning()
        return session
    }

    private func clearFailedInFlight(gen: UInt64) {
        if inFlight?.gen == gen {
            inFlight = nil
        }
    }

    private func timeoutInFlight(gen: UInt64, box: SharedStartupBox) {
        guard let cur = inFlight, cur.gen == gen else { return }
        inFlight = nil
        cur.task.cancel()
        box.complete(
            .failure(
                NSError(
                    domain: "FreefallCapture", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "ScreenCaptureKit stream startup timed out after \(Int(Self.startupTimeoutSeconds))s; retry capture."
                    ])))
    }

    func getOrStart(key: StreamKey, isOverlayPresent: @escaping @Sendable () -> Bool) async throws -> LiveStreamSession
    {
        for _ in 0..<4 {
            if Task.isCancelled {
                throw InputEngineError.operationCancelled("Operation was cancelled")
            }
            let liveOverlayNow = isOverlayPresent()
            // 1. Fast path: healthy matching active session
            if let existing = active, isCompatible(existing, key: key, overlayPresent: liveOverlayNow) {
                let floorSeq = minUsableSequenceByDisplay[key.displayId] ?? 0
                let floorTime = minUsableCaptureTimeByDisplay[key.displayId] ?? 0
                if floorSeq > 0 || floorTime > 0 {
                    existing.advanceMinUsableBoundary(sequence: floorSeq, captureHostSeconds: floorTime)
                }
                return existing
            }

            // 2. Coalesce with an already in-flight compatible startup using individually cancellable waiter (#13, #15)
            if let cur = inFlight, cur.key == key, cur.gen == generation {
                let joinedGen = cur.gen
                do {
                    let session = try await cur.box.awaitResult()
                    let overlayAfter = isOverlayPresent()
                    if generation == joinedGen,
                        active === session,
                        isCompatible(session, key: key, overlayPresent: overlayAfter)
                    {
                        return session
                    }
                    continue
                } catch {
                    if Task.isCancelled {
                        throw InputEngineError.operationCancelled("Operation was cancelled")
                    }
                    if generation != joinedGen {
                        continue
                    }
                    throw error
                }
            }

            // 3. Initiator path: start a single new startup task bound to a fresh coordinator generation
            generation &+= 1
            let myGen = generation
            let oldActive = active
            active = nil
            if let prevInFlight = inFlight {
                prevInFlight.task.cancel()
                prevInFlight.box.complete(
                    .failure(
                        NSError(
                            domain: "FreefallCapture", code: 409,
                            userInfo: [
                                NSLocalizedDescriptionKey: "ScreenCaptureKit stream startup superseded; retry capture."
                            ])))
            }
            inFlight = nil
            oldActive?.stop()

            let seqSource = self.sequenceSource
            let initialFloorSeq = minUsableSequenceByDisplay[key.displayId] ?? 0
            let initialFloorTime = minUsableCaptureTimeByDisplay[key.displayId] ?? 0
            let box = SharedStartupBox()
            let task = Task<Void, Never> { [weak self] in
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    try Task.checkCancellation()
                    guard let scDisplay = content.displays.first(where: { $0.displayID == key.displayId }) else {
                        throw NSError(
                            domain: "FreefallCapture", code: 404,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Display \(key.displayId) was not found in ScreenCaptureKit shareable content."
                            ])
                    }
                    let myPID = ProcessInfo.processInfo.processIdentifier
                    let excludedApps: [SCRunningApplication] =
                        key.excludeOverlay
                        ? content.applications.filter { $0.processID == myPID }
                        : []
                    // Fail closed if exclusion was requested while overlays are active and our process cannot be excluded (#16)
                    if key.excludeOverlay && isOverlayPresent() && excludedApps.isEmpty {
                        throw NSError(
                            domain: "FreefallCapture", code: 409,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Cannot guarantee overlay exclusion because Freefall process was not present in ScreenCaptureKit application list while overlays are active."
                            ])
                    }
                    let filter = SCContentFilter(
                        display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

                    let session = LiveStreamSession(
                        key: key,
                        excludedOwnProcess: !excludedApps.isEmpty,
                        minUsableSequence: initialFloorSeq,
                        minUsableCaptureHostSeconds: initialFloorTime,
                        sequenceSource: seqSource,
                        onStopped: { [weak self] stoppedSession in
                            Task { await self?.clearIfMatching(stoppedSession) }
                        }
                    )
                    try await session.start(filter: filter)
                    guard let coord = self else {
                        session.stop()
                        throw NSError(
                            domain: "FreefallCapture", code: 409,
                            userInfo: [NSLocalizedDescriptionKey: "StreamCoordinator deallocated"])
                    }
                    let finalized = try await coord.finalizeStartup(gen: myGen, session: session)
                    box.complete(.success(finalized))
                } catch {
                    await self?.clearFailedInFlight(gen: myGen)
                    box.complete(.failure(error))
                }
            }

            inFlight = (key: key, gen: myGen, task: task, box: box)
            // Bounded startup deadline so a hung SCShareableContent / startCapture cannot wedge callers indefinitely (#13)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.startupTimeoutSeconds) {
                [weak self] in
                Task { await self?.timeoutInFlight(gen: myGen, box: box) }
            }

            let session = try await box.awaitResult()
            let overlayAfter = isOverlayPresent()
            if generation == myGen,
                active === session,
                isCompatible(session, key: key, overlayPresent: overlayAfter)
            {
                return session
            }
            // If overlay appeared mid-startup while `excludedOwnProcess == false`, loop and rebuild filter
            continue
        }
        throw NSError(
            domain: "FreefallCapture", code: 409,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "ScreenCaptureKit stream configuration kept changing or could not guarantee requested overlay exclusion."
            ])
    }

    private func ensureReaperRunning() {
        guard !reaperRunning else { return }
        reaperRunning = true
        Task.detached(priority: .utility) { [weak self] in
            await self?.reaperLoop()
        }
    }

    private func reaperLoop() async {
        while true {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if let s = active {
                if s.stopped {
                    active = nil
                } else if s.isIdle(timeoutSeconds: 30.0) {
                    active = nil
                    s.stop()
                }
            } else {
                reaperRunning = false
                return
            }
        }
    }
}

final class ScreenCaptureEngine {
    private static let cacheLock = NSLock()
    private static var cachedDisplays: [DisplayInfo] = []
    private static var cachedDisplaysGen: UInt64 = 0
    private static var cachedDisplaysAt: CFAbsoluteTime = 0
    private static var _displayConfigGeneration: UInt64 = 1
    private static var observerInstalled = false
    static var onDisplayConfigChanged: ((UInt64) -> Void)?

    private static let coordinator = StreamCoordinator()
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func currentDisplayConfigGeneration() -> UInt64 {
        cacheLock.withLock { _displayConfigGeneration }
    }

    static func currentFrameSequence() -> UInt64 {
        coordinator.sequenceSource.current()
    }

    static func installDisplayChangeObserver() {
        let shouldInstall = cacheLock.withLock {
            if observerInstalled { return false }
            observerInstalled = true
            return true
        }
        guard shouldInstall else { return }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            let newGen: UInt64 = cacheLock.withLock {
                cachedDisplays = []
                cachedDisplaysGen = 0
                cachedDisplaysAt = 0
                _displayConfigGeneration &+= 1
                return _displayConfigGeneration
            }
            onDisplayConfigChanged?(newGen)
            Task { await coordinator.invalidateAll() }
        }
    }

    /// Atomically returns a display list and the EXACT configuration generation under which it was enumerated (#7, #14).
    /// Validates EVERY attempt (including the final attempt) and throws a retryable 409 error if display topology
    /// keeps changing instead of returning an inconsistent `(displays, generation)` snapshot!
    static func listDisplaysWithGeneration(forceRefresh: Bool = false) throws -> (
        displays: [DisplayInfo], generation: UInt64
    ) {
        for _ in 0..<5 {
            let now = CFAbsoluteTimeGetCurrent()
            let snapshot: (cached: [DisplayInfo]?, gen: UInt64) = cacheLock.withLock {
                let gen = _displayConfigGeneration
                if !forceRefresh,
                    !cachedDisplays.isEmpty,
                    cachedDisplaysGen == gen,
                    (now - cachedDisplaysAt) < 2.0
                {
                    return (cachedDisplays, gen)
                }
                return (nil, gen)
            }
            if let cached = snapshot.cached {
                return (cached, snapshot.gen)
            }

            let startGen = snapshot.gen
            let enumerated = enumerateActiveDisplays()

            let published: Bool = cacheLock.withLock {
                guard _displayConfigGeneration == startGen else {
                    return false
                }
                cachedDisplays = enumerated
                cachedDisplaysGen = startGen
                cachedDisplaysAt = CFAbsoluteTimeGetCurrent()
                return true
            }
            if published {
                return (enumerated, startGen)
            }
        }
        throw NSError(
            domain: "FreefallCapture", code: 409,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Display configuration changed continuously during enumeration; retry request."
            ])
    }

    static func listDisplays(forceRefresh: Bool = false) throws -> [DisplayInfo] {
        try listDisplaysWithGeneration(forceRefresh: forceRefresh).displays
    }

    private static func enumerateActiveDisplays() -> [DisplayInfo] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &ids, &displayCount)
        let mainID = CGMainDisplayID()
        let mainHeight = CGDisplayBounds(mainID).height

        var visibleByID: [UInt32: FFRect] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let vf = screen.visibleFrame
                let topY = mainHeight - (vf.origin.y + vf.size.height)
                visibleByID[num.uint32Value] = FFRect(
                    x: vf.origin.x, y: topY, width: vf.size.width, height: vf.size.height)
            }
        }

        return ids.prefix(Int(displayCount)).map { id -> DisplayInfo in
            let b = CGDisplayBounds(id)
            let ffBounds = FFRect(x: b.origin.x, y: b.origin.y, width: b.size.width, height: b.size.height)
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int(b.width)
            let ph = mode?.pixelHeight ?? Int(b.height)
            let scale = b.width > 0 ? Double(pw) / Double(b.width) : 1.0
            let vis = visibleByID[id] ?? ffBounds
            return DisplayInfo(
                displayId: id,
                isMain: id == mainID,
                bounds: ffBounds,
                visibleBounds: vis,
                pixelWidth: pw,
                pixelHeight: ph,
                scaleFactor: scale
            )
        }
    }

    static func listWindows(onScreenOnly: Bool = true) -> [WindowInfo] {
        let options: CGWindowListOption =
            onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { dict -> WindowInfo? in
            guard let id = dict[kCGWindowNumber as String] as? UInt32,
                let pid = dict[kCGWindowOwnerPID as String] as? Int32
            else { return nil }
            let owner = dict[kCGWindowOwnerName as String] as? String ?? ""
            let name = dict[kCGWindowName as String] as? String ?? ""
            let layer = dict[kCGWindowLayer as String] as? Int32 ?? 0
            let onscreen = (dict[kCGWindowIsOnscreen as String] as? Bool) ?? true
            var rect = CGRect.zero
            if let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary {
                CGRectMakeWithDictionaryRepresentation(boundsDict, &rect)
            }
            return WindowInfo(
                id: id,
                ownerPID: pid,
                ownerName: owner,
                name: name,
                bounds: FFRect(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height),
                level: layer,
                isOnscreen: onscreen
            )
        }
    }

    static func resolveDisplayAndMapper(displayId: UInt32?, maxWidth: Int?) throws -> (
        DisplayInfo, CoordinateMapper, UInt64
    ) {
        let (displays, configGen) = try listDisplaysWithGeneration()
        let chosen: DisplayInfo
        if let explicit = displayId {
            guard let match = displays.first(where: { $0.displayId == explicit }) else {
                let available = displays.map { String($0.displayId) }.joined(separator: ", ")
                throw NSError(
                    domain: "FreefallCapture", code: 404,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Display \(explicit) not found. Active displays: [\(available)]."
                    ])
            }
            chosen = match
        } else if let main = displays.first(where: { $0.isMain }) ?? displays.first {
            chosen = main
        } else {
            throw NSError(
                domain: "FreefallCapture", code: 404,
                userInfo: [
                    NSLocalizedDescriptionKey: "No active displays available."
                ])
        }

        if let maxW = maxWidth, maxW < 64 || maxW > 8192 {
            throw NSError(
                domain: "FreefallCapture", code: 400,
                userInfo: [
                    NSLocalizedDescriptionKey: "maxWidth must be between 64 and 8192."
                ])
        }

        var picW = chosen.bounds.width
        var picH = chosen.bounds.height
        if let maxW = maxWidth, Double(maxW) < picW {
            let ratio = Double(maxW) / picW
            picW = Double(maxW)
            picH = max(1, (picH * ratio).rounded())
        }
        let mapper = CoordinateMapper(
            displayBounds: chosen.bounds,
            pictureWidth: picW,
            pictureHeight: picH,
            visibleBounds: chosen.visibleBounds
        )
        return (chosen, mapper, configGen)
    }

    static func capture(
        displayId: UInt32? = nil,
        maxWidth: Int? = 1440,
        format: String = "jpeg",
        quality: Double = 0.82,
        excludeOverlay: Bool = true,
        isOverlayPresent: @escaping @Sendable () -> Bool = { false },
        requireFresh: Bool = false,
        minFrameSequence: UInt64 = 0,
        maxFrameAgeMs: Double = 250.0,
        outputPath: String? = nil,
        region: FFRect? = nil,
        preFileWriteAuthorize: (() throws -> Void)? = nil
    ) async throws -> CaptureResult {
        guard quality.isFinite && quality >= 0.1 && quality <= 1.0 else {
            throw NSError(
                domain: "FreefallCapture", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "quality must be between 0.1 and 1.0."])
        }
        let fmt = format.lowercased()
        guard fmt == "jpeg" || fmt == "png" else {
            throw NSError(
                domain: "FreefallCapture", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "format must be 'jpeg' or 'png'."])
        }
        let curSeq = coordinator.sequenceSource.current()
        if minFrameSequence > 9_007_199_254_740_991 || minFrameSequence > curSeq &+ 1 {
            throw NSError(
                domain: "FreefallCapture", code: 400,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "minFrameSequence (\(minFrameSequence)) exceeds current frame sequence horizon (\(curSeq + 1))."
                ])
        }

        let requestStartHost = currentHostSeconds()
        let (display, mapper, displayConfigGen) = try resolveDisplayAndMapper(displayId: displayId, maxWidth: maxWidth)
        let fullW = Int(mapper.pictureWidth)
        let fullH = Int(mapper.pictureHeight)

        let effectiveCrop: FFRect?
        if let r = region {
            guard r.isFinite && r.width > 0 && r.height > 0 else {
                throw NSError(
                    domain: "FreefallCapture", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Region requires finite positive width and height."])
            }
            let fullRect = FFRect(x: 0, y: 0, width: Double(fullW), height: Double(fullH))
            guard let clipped = r.intersected(with: fullRect) else {
                throw NSError(
                    domain: "FreefallCapture", code: 400,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Region does not intersect the \(fullW)x\(fullH) display picture."
                    ])
            }
            let ix = floor(clipped.x)
            let iy = floor(clipped.y)
            let iw = floor(clipped.maxX) - ix
            let ih = floor(clipped.maxY) - iy
            guard iw >= 1 && ih >= 1 else {
                throw NSError(
                    domain: "FreefallCapture", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Region is empty after pixel alignment."])
            }
            effectiveCrop = FFRect(x: ix, y: iy, width: iw, height: ih)
        } else {
            effectiveCrop = nil
        }

        let key = StreamKey(
            displayId: display.displayId,
            bounds: display.bounds,
            scaleFactor: display.scaleFactor,
            targetWidth: fullW,
            targetHeight: fullH,
            excludeOverlay: excludeOverlay
        )

        func checkNotCancelled() throws {
            if Task.isCancelled {
                throw InputEngineError.operationCancelled("Operation was cancelled")
            }
            try preFileWriteAuthorize?()
        }

        try checkNotCancelled()
        let session = try await coordinator.getOrStart(key: key, isOverlayPresent: isOverlayPresent)
        try checkNotCancelled()
        let neededSeq =
            requireFresh
            ? max(minFrameSequence, coordinator.sequenceSource.current() + 1)
            : minFrameSequence
        let minCaptureHost = requireFresh ? requestStartHost : 0.0
        let maxAgeSec = max(0.01, maxFrameAgeMs / 1000.0)

        let encodedData: Data
        let outW: Int
        let outH: Int
        let usedLive: Bool
        let frameSeq: UInt64
        let frameAgeMs: Double
        let actuallyExcluded: Bool

        // Acquire live frame AND revalidate overlay exclusion after async wait (#13, #16)
        let acquiredSnap = await session.acquireFrame(
            minSequence: neededSeq,
            minCaptureHostSeconds: minCaptureHost,
            maxAgeSeconds: maxAgeSec
        )
        try checkNotCancelled()
        let overlayContaminatedLive = excludeOverlay && isOverlayPresent() && !session.excludedOwnProcess

        if !overlayContaminatedLive, let snap = acquiredSnap, let ts = snap.captureHostSeconds {
            usedLive = true
            frameSeq = snap.sequence
            frameAgeMs = max(0, (currentHostSeconds() - ts) * 1000.0)
            actuallyExcluded = excludeOverlay && session.excludedOwnProcess

            var ciImage = CIImage(cvPixelBuffer: snap.buffer)
            if let crop = effectiveCrop {
                let flippedY = Double(fullH) - (crop.y + crop.height)
                let rect = CGRect(x: crop.x, y: flippedY, width: crop.width, height: crop.height)
                ciImage = ciImage.cropped(to: rect)
                outW = Int(crop.width)
                outH = Int(crop.height)
            } else {
                outW = fullW
                outH = fullH
            }
            try checkNotCancelled()
            encodedData = try encodeCIImage(ciImage, format: fmt, quality: quality)
        } else {
            // Fresh single-shot SCScreenshotManager fallback with strict overlay exclusion verification (#13, #16)
            try checkNotCancelled()
            let tStart = currentHostSeconds()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try checkNotCancelled()
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayId }) else {
                throw NSError(
                    domain: "FreefallCapture", code: 404,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Display \(display.displayId) unavailable in ScreenCaptureKit."
                    ])
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps: [SCRunningApplication] =
                excludeOverlay
                ? content.applications.filter { $0.processID == myPID }
                : []
            if excludeOverlay && isOverlayPresent() && excludedApps.isEmpty {
                throw NSError(
                    domain: "FreefallCapture", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Cannot guarantee overlay exclusion on fallback capture while overlay windows are active."
                    ])
            }
            actuallyExcluded = excludeOverlay && !excludedApps.isEmpty
            let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = fullW
            config.height = fullH
            config.showsCursor = true
            config.capturesAudio = false

            var cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let fallbackCompletedHost = currentHostSeconds()
            try checkNotCancelled()
            // Post-capture check: if overlay appeared during fallback without our process excluded, fail closed!
            if excludeOverlay && isOverlayPresent() && excludedApps.isEmpty {
                throw NSError(
                    domain: "FreefallCapture", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Overlay became active during fallback capture without process exclusion; retry capture."
                    ])
            }
            if let crop = effectiveCrop {
                let cgRect = CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
                guard let cropped = cgImage.cropping(to: cgRect) else {
                    throw NSError(
                        domain: "FreefallCapture", code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to crop captured image to requested region."])
                }
                cgImage = cropped
            }
            outW = cgImage.width
            outH = cgImage.height
            try checkNotCancelled()
            encodedData = try encodeCGImage(cgImage, format: fmt, quality: quality)
            usedLive = false
            // Strictly monotonic global sequence (never jumped by caller input!) + per-display capture timestamp boundary (#14, #15)
            frameSeq = coordinator.sequenceSource.next()
            await coordinator.recordFallbackBoundary(
                sequence: frameSeq, captureHostSeconds: fallbackCompletedHost, for: display.displayId)
            frameAgeMs = max(0, (currentHostSeconds() - tStart) * 1000.0)
        }

        try checkNotCancelled()
        // Verify display topology did not change mid-capture (#14)
        guard currentDisplayConfigGeneration() == displayConfigGen else {
            throw NSError(
                domain: "FreefallCapture", code: 409,
                userInfo: [
                    NSLocalizedDescriptionKey: "Display configuration changed during capture; retry capture."
                ])
        }

        let globalMouse = CGEvent(source: nil)?.location ?? .zero
        let fullCursor = mapper.globalToPicture(FFPoint(x: globalMouse.x, y: globalMouse.y))
        let cursorPos: FFPoint
        if let crop = effectiveCrop {
            cursorPos = FFPoint(x: fullCursor.x - crop.x, y: fullCursor.y - crop.y)
        } else {
            cursorPos = fullCursor
        }

        var savedPath: String? = nil
        var base64: String? = nil
        if let outPath = outputPath, !outPath.isEmpty {
            try checkNotCancelled()
            let url = URL(fileURLWithPath: outPath)
            let parentDir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            // Create owner-only (0600) sibling temp file via O_CREAT|O_EXCL|O_NOFOLLOW so screenshots
            // are NEVER world/group-readable under umask 022 and replacing an existing 0600 file never
            // broadens its permissions (#4). Reauthorize immediately before atomic rename!
            let tempURL = parentDir.appendingPathComponent(".freefall-tmp-\(UUID().uuidString)")
            var fd: Int32 = -1
            do {
                try checkNotCancelled()
                fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
                guard fd >= 0 else {
                    let err = errno
                    throw NSError(
                        domain: NSPOSIXErrorDomain, code: Int(err),
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Failed to create private temporary screenshot file: \(String(cString: strerror(err)))"
                        ])
                }
                _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
                try encodedData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            let err = errno
                            throw NSError(
                                domain: NSPOSIXErrorDomain, code: Int(err),
                                userInfo: [
                                    NSLocalizedDescriptionKey:
                                        "Failed to write screenshot data: \(String(cString: strerror(err)))"
                                ])
                        }
                        if n == 0 {
                            throw NSError(
                                domain: NSPOSIXErrorDomain, code: Int(EIO),
                                userInfo: [
                                    NSLocalizedDescriptionKey: "Short write while saving screenshot."
                                ])
                        }
                        written += n
                    }
                }
                if Darwin.close(fd) != 0 {
                    let err = errno
                    fd = -1
                    throw NSError(
                        domain: NSPOSIXErrorDomain, code: Int(err),
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Failed to close temporary screenshot file: \(String(cString: strerror(err)))"
                        ])
                }
                fd = -1
                try checkNotCancelled()
                if Darwin.rename(tempURL.path, url.path) != 0 {
                    let err = errno
                    throw NSError(
                        domain: NSPOSIXErrorDomain, code: Int(err),
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Failed to publish captured image to \(url.path): \(String(cString: strerror(err)))"
                        ])
                }
                savedPath = url.path
            } catch {
                if fd >= 0 {
                    _ = Darwin.close(fd)
                }
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
        } else {
            try checkNotCancelled()
            base64 = encodedData.base64EncodedString()
        }

        return CaptureResult(
            displayId: display.displayId,
            displayBounds: display.bounds,
            fullPictureWidth: fullW,
            fullPictureHeight: fullH,
            pictureWidth: outW,
            pictureHeight: outH,
            cropRect: effectiveCrop,
            scaleFactor: display.scaleFactor,
            format: fmt,
            cursorPicturePosition: cursorPos,
            requestedExcludeOverlay: excludeOverlay,
            excludedOwnOverlay: actuallyExcluded,
            frameSequence: frameSeq,
            frameAgeMs: (frameAgeMs * 100).rounded() / 100,
            usedLiveStream: usedLive,
            base64Data: base64,
            outputPath: savedPath
        )
    }

    private static func encodeCIImage(_ ciImage: CIImage, format: String, quality: Double) throws -> Data {
        if format == "png" {
            guard let d = ciContext.pngRepresentation(of: ciImage, format: .RGBA8, colorSpace: srgbSpace) else {
                throw NSError(
                    domain: "FreefallCapture", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG frame."])
            }
            return d
        } else {
            let opts: [CIImageRepresentationOption: Any] = [
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality
            ]
            guard let d = ciContext.jpegRepresentation(of: ciImage, colorSpace: srgbSpace, options: opts) else {
                throw NSError(
                    domain: "FreefallCapture", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to encode JPEG frame."])
            }
            return d
        }
    }

    private static func encodeCGImage(_ cgImage: CGImage, format: String, quality: Double) throws -> Data {
        let uti = format == "png" ? UTType.png.identifier as CFString : UTType.jpeg.identifier as CFString
        let mut = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mut, uti, 1, nil) else {
            throw NSError(
                domain: "FreefallCapture", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize image encoder."])
        }
        let props: CFDictionary =
            format == "jpeg"
            ? ([kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            : ([:] as CFDictionary)
        CGImageDestinationAddImage(dest, cgImage, props)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(
                domain: "FreefallCapture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize image."])
        }
        return mut as Data
    }
}
