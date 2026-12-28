import Darwin
import Foundation
import FreefallCore

private struct RPCError: Error, LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { message }
}

private enum SocketProbeResult {
    case live
    case stale
    case error(Int32)
}

/// Independent strictly-asynchronous bounded writer per client connection (socket or stdio).
/// - NEVER executes `Darwin.write` inline on the reader thread OR on `execQueue` (#6)
/// - Supports bounded non-blocking `poll(POLLOUT)` write timeouts so unread stdio pipes or stalled
///   sockets NEVER block shutdown or other clients (#6)
/// - Drains cleanly via `drainGroup` before socket closure
private final class BoundedAsyncWriter {
    private let fd: Int32
    private let shutdownOnFailure: Bool
    private let useNonBlockingPoll: Bool
    private let writeTimeoutMs: Int32
    private let maxQueuedChunks: Int
    private let maxQueuedBytes: Int
    private let coalesceTargetBytes: Int = 64 * 1024
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let drainGroup = DispatchGroup()
    private let onFatalFailure: (() -> Void)?

    private var pending: [Data?] = []
    private var pendingHead = 0
    private var queuedBytes = 0
    private var inFlightBytes = 0
    private var draining = false
    private var closed = false
    private var fatalFired = false
    private var _hadFatalFailure = false
    private var drainWaiters: [DispatchSemaphore] = []

    var hadFatalFailure: Bool {
        lock.withLock { _hadFatalFailure }
    }

    init(
        fd: Int32,
        label: String,
        shutdownOnFailure: Bool,
        useNonBlockingPoll: Bool = false,
        writeTimeoutMs: Int32 = 2000,
        maxQueuedChunks: Int = 4096,
        maxQueuedBytes: Int = 64 * 1024 * 1024,
        onFatalFailure: (() -> Void)? = nil
    ) {
        self.fd = fd
        self.shutdownOnFailure = shutdownOnFailure
        self.useNonBlockingPoll = useNonBlockingPoll
        self.writeTimeoutMs = writeTimeoutMs
        self.maxQueuedChunks = maxQueuedChunks
        self.maxQueuedBytes = maxQueuedBytes
        self.onFatalFailure = onFatalFailure
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    private func fireFatalOnce() {
        let shouldFire: Bool = lock.withLock {
            if fatalFired { return false }
            fatalFired = true
            return true
        }
        if shouldFire {
            onFatalFailure?()
        }
    }

    func enqueue(_ text: String) {
        guard let data = (text + "\n").data(using: .utf8) else { return }
        var shouldStartAsyncDrain = false
        var overflowed = false

        lock.withLock {
            guard !closed else { return }
            let liveCount = pending.count - pendingHead
            if (queuedBytes + inFlightBytes + data.count) > maxQueuedBytes || liveCount >= maxQueuedChunks {
                closed = true
                _hadFatalFailure = true
                pending.removeAll()
                pendingHead = 0
                queuedBytes = 0
                overflowed = true
                let waiters = drainWaiters
                drainWaiters.removeAll()
                for w in waiters { w.signal() }
                return
            }
            // Coalesce small pipelined replies into <=64KB chunks so bursts (e.g. 300+ pings)
            // never hit an arbitrary message-count cliff while keeping total bytes strictly bounded.
            if liveCount > 0, let tailCount = pending[pending.count - 1]?.count,
                tailCount + data.count <= coalesceTargetBytes
            {
                pending[pending.count - 1]?.append(data)
            } else {
                pending.append(data)
            }
            queuedBytes += data.count
            if !draining {
                draining = true
                shouldStartAsyncDrain = true
            }
        }

        if overflowed {
            if shutdownOnFailure {
                Darwin.shutdown(fd, SHUT_RDWR)
            }
            fireFatalOnce()
            return
        }
        if shouldStartAsyncDrain {
            drainGroup.enter()
            queue.async { [weak self] in
                defer { self?.drainGroup.leave() }
                self?.drainLoop()
            }
        }
    }

    func closeAndDiscard() {
        lock.withLock {
            closed = true
            pending.removeAll()
            pendingHead = 0
            queuedBytes = 0
            let waiters = drainWaiters
            drainWaiters.removeAll()
            for w in waiters { w.signal() }
        }
    }

    func closeAndWaitForIdle(timeoutSeconds: Double = 2.0) {
        closeAndDiscard()
        if shutdownOnFailure {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        _ = drainGroup.wait(timeout: .now() + timeoutSeconds)
    }

    func waitForDrain(timeoutSeconds: Double) {
        let sem: DispatchSemaphore? = lock.withLock {
            if closed || (!draining && pendingHead >= pending.count) { return nil }
            let s = DispatchSemaphore(value: 0)
            drainWaiters.append(s)
            return s
        }
        if let s = sem {
            _ = s.wait(timeout: .now() + timeoutSeconds)
        }
    }

    /// Waits until all queued and active writes genuinely drain to idle OR fail via progress-based stall timeout (#2).
    /// Never imposes an arbitrary fixed cutoff that truncates healthy, continuously draining large responses.
    func waitForDrainUntilIdleOrFailure() {
        let sem: DispatchSemaphore? = lock.withLock {
            if closed || (!draining && pendingHead >= pending.count) { return nil }
            let s = DispatchSemaphore(value: 0)
            drainWaiters.append(s)
            return s
        }
        sem?.wait()
    }

    private func drainLoop() {
        while true {
            let nextData: Data? = lock.withLock {
                if closed || pendingHead >= pending.count {
                    draining = false
                    pending.removeAll(keepingCapacity: false)
                    pendingHead = 0
                    let waiters = drainWaiters
                    drainWaiters.removeAll()
                    for w in waiters { w.signal() }
                    return nil
                }
                guard let item = pending[pendingHead] else {
                    pendingHead += 1
                    return Data()
                }
                // Release backing Data reference immediately on dequeue so completed multi-MB
                // responses are never retained past write completion (#6).
                pending[pendingHead] = nil
                pendingHead += 1
                if pendingHead >= 64 && pendingHead * 2 >= pending.count {
                    pending.removeFirst(pendingHead)
                    pendingHead = 0
                }
                queuedBytes = max(0, queuedBytes - item.count)
                inFlightBytes += item.count
                return item
            }
            guard let chunk = nextData else { return }
            if chunk.isEmpty { continue }
            let ok =
                useNonBlockingPoll
                ? Self.writeAllNonBlocking(
                    fd: fd, data: chunk, timeoutMs: writeTimeoutMs, isClosed: { self.lock.withLock { self.closed } })
                : Self.writeAll(fd: fd, data: chunk)
            lock.withLock {
                inFlightBytes = max(0, inFlightBytes - chunk.count)
            }
            if !ok {
                lock.withLock {
                    closed = true
                    _hadFatalFailure = true
                    pending.removeAll()
                    pendingHead = 0
                    queuedBytes = 0
                    draining = false
                    let waiters = drainWaiters
                    drainWaiters.removeAll()
                    for w in waiters { w.signal() }
                }
                if shutdownOnFailure {
                    Darwin.shutdown(fd, SHUT_RDWR)
                }
                fireFatalOnce()
                return
            }
        }
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            let total = raw.count
            while written < total {
                let step = min(total - written, 4096)
                let n = Darwin.write(fd, base.advanced(by: written), step)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Bounded non-blocking pipe/socket writer using `poll(POLLOUT)` so unread stdout pipes NEVER block shutdown (#6).
    /// Resets the stall deadline on forward progress (`n > 0`) so large healthy responses drain reliably,
    /// while any stalled/unread pipe fails deterministically after `timeoutMs` without progress.
    static func writeAllNonBlocking(fd: Int32, data: Data, timeoutMs: Int32, isClosed: () -> Bool) -> Bool {
        let stallBudgetNs = UInt64(max(1, timeoutMs)) * 1_000_000
        var deadlineNs = DispatchTime.now().uptimeNanoseconds &+ stallBudgetNs
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            let total = raw.count
            while written < total {
                if isClosed() { return false }
                let step = min(total - written, 4096)
                let n = Darwin.write(fd, base.advanced(by: written), step)
                if n > 0 {
                    written += n
                    deadlineNs = DispatchTime.now().uptimeNanoseconds &+ stallBudgetNs
                    continue
                }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    if nowNs >= deadlineNs { return false }
                    let remMs = Int32(min(Int64(50), Int64((deadlineNs - nowNs) / 1_000_000) + 1))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pres = Darwin.poll(&pfd, 1, remMs)
                    if pres < 0 && errno != EINTR { return false }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
                    continue
                }
                return false
            }
            return true
        }
    }
}

private enum JSONNumericLexemeInspector {
    struct Result {
        let rootIdNumberLexeme: String?
        let paramNumberLexemes: [String: String]
    }

    static func isCanonicalSafeIntegerLexeme(_ s: String) -> Bool {
        guard !s.isEmpty, s != "-0" else { return false }
        let bytes = Array(s.utf8)
        var i = 0
        if bytes[i] == 0x2D {  // '-'
            i += 1
            if i >= bytes.count { return false }
        }
        if bytes[i] == 0x30 {  // '0'
            if i + 1 != bytes.count { return false }
        } else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
            i += 1
            while i < bytes.count {
                if bytes[i] < 0x30 || bytes[i] > 0x39 { return false }
                i += 1
            }
        } else {
            return false
        }
        guard let v = Int64(s) else { return false }
        return v >= -9_007_199_254_740_991 && v <= 9_007_199_254_740_991
    }

    /// Strict single-pass O(N) RFC-8259 scanner extracting exact raw numeric lexemes for top-level `"id"`
    /// and top-level keys inside `"params"`. Returns `nil` on ANY non-canonical JSON syntax (trailing commas,
    /// malformed numbers/strings/literals, unconsumed trailing bytes, excessive nesting) so Foundation can
    /// NEVER smuggle non-canonical JSON past lexeme verification (#5, #7, #19).
    static func extract(data: Data) -> Result? {
        var rootIdLex: String? = nil
        var paramLex: [String: String] = [:]
        var valid = false

        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = raw.count
            var i = 0

            func skipWS() {
                while i < n {
                    let b = base[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
                }
            }

            func isHexDigit(_ b: UInt8) -> Bool {
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
            }

            func readString() -> String? {
                guard i < n && base[i] == 0x22 else { return nil }
                let start = i
                i += 1
                var hasEscape = false
                while i < n {
                    let b = base[i]
                    if b < 0x20 { return nil }  // Unescaped control character invalid in RFC-8259
                    if b == 0x5C {  // '\'
                        hasEscape = true
                        i += 1
                        guard i < n else { return nil }
                        let esc = base[i]
                        switch esc {
                        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                            i += 1
                        case 0x75:  // \uXXXX
                            guard i + 4 < n else { return nil }
                            guard isHexDigit(base[i + 1]), isHexDigit(base[i + 2]),
                                isHexDigit(base[i + 3]), isHexDigit(base[i + 4])
                            else {
                                return nil
                            }
                            i += 5
                        default:
                            return nil
                        }
                        continue
                    }
                    if b == 0x22 {
                        let end = i
                        i += 1
                        if !hasEscape {
                            return String(
                                decoding: UnsafeBufferPointer(
                                    start: base.advanced(by: start + 1), count: end - start - 1), as: UTF8.self)
                        }
                        let slice = Data(bytes: base.advanced(by: start), count: end - start + 1)
                        return (try? JSONSerialization.jsonObject(with: slice, options: [.fragmentsAllowed])) as? String
                    }
                    i += 1
                }
                return nil
            }

            func readNumberLexeme() -> String? {
                let start = i
                if i < n && base[i] == 0x2D { i += 1 }
                guard i < n else { return nil }
                if base[i] == 0x30 {
                    i += 1
                    // Leading zero cannot be followed directly by another digit
                    if i < n && base[i] >= 0x30 && base[i] <= 0x39 { return nil }
                } else if base[i] >= 0x31 && base[i] <= 0x39 {
                    i += 1
                    while i < n && base[i] >= 0x30 && base[i] <= 0x39 { i += 1 }
                } else {
                    return nil
                }
                if i < n && base[i] == 0x2E {  // '.'
                    i += 1
                    let fracStart = i
                    while i < n && base[i] >= 0x30 && base[i] <= 0x39 { i += 1 }
                    guard i > fracStart else { return nil }
                }
                if i < n && (base[i] == 0x65 || base[i] == 0x45) {  // 'e' or 'E'
                    i += 1
                    if i < n && (base[i] == 0x2B || base[i] == 0x2D) { i += 1 }
                    let expStart = i
                    while i < n && base[i] >= 0x30 && base[i] <= 0x39 { i += 1 }
                    guard i > expStart else { return nil }
                }
                return String(
                    decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: i - start), as: UTF8.self)
            }

            func skipLiteral(_ expected: [UInt8]) -> Bool {
                guard i + expected.count <= n else { return false }
                for (offset, byte) in expected.enumerated() {
                    if base[i + offset] != byte { return false }
                }
                i += expected.count
                return true
            }

            func skipValue(depth: Int) -> Bool {
                guard depth <= 128 else { return false }
                skipWS()
                guard i < n else { return false }
                let b = base[i]
                if b == 0x22 {
                    return readString() != nil
                } else if b == 0x7B {  // '{'
                    i += 1
                    skipWS()
                    if i < n && base[i] == 0x7D { i += 1; return true }
                    var seenKeys = Set<[UInt8]>()
                    while true {
                        skipWS()
                        guard let k = readString() else { return false }
                        guard seenKeys.insert(Array(k.utf8)).inserted else { return false }
                        skipWS()
                        guard i < n && base[i] == 0x3A else { return false }
                        i += 1
                        guard skipValue(depth: depth + 1) else { return false }
                        skipWS()
                        if i < n && base[i] == 0x2C {
                            i += 1
                            continue
                        }
                        if i < n && base[i] == 0x7D {
                            i += 1
                            return true
                        }
                        return false
                    }
                } else if b == 0x5B {  // '['
                    i += 1
                    skipWS()
                    if i < n && base[i] == 0x5D { i += 1; return true }
                    while true {
                        guard skipValue(depth: depth + 1) else { return false }
                        skipWS()
                        if i < n && base[i] == 0x2C {
                            i += 1
                            continue
                        }
                        if i < n && base[i] == 0x5D {
                            i += 1
                            return true
                        }
                        return false
                    }
                } else if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                    return readNumberLexeme() != nil
                } else if b == 0x74 {  // true
                    return skipLiteral([0x74, 0x72, 0x75, 0x65])
                } else if b == 0x66 {  // false
                    return skipLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
                } else if b == 0x6E {  // null
                    return skipLiteral([0x6E, 0x75, 0x6C, 0x6C])
                } else {
                    return false
                }
            }

            func parseParamsObject() -> Bool {
                guard i < n && base[i] == 0x7B else { return skipValue(depth: 1) }
                i += 1
                skipWS()
                if i < n && base[i] == 0x7D { i += 1; return true }
                var seenParamKeys = Set<[UInt8]>()
                while true {
                    skipWS()
                    guard let key = readString() else { return false }
                    // Reject duplicate keys in `params` so Foundation's first-key-wins cannot disagree with scanner (#5)
                    guard seenParamKeys.insert(Array(key.utf8)).inserted else { return false }
                    skipWS()
                    guard i < n && base[i] == 0x3A else { return false }
                    i += 1
                    skipWS()
                    if i < n && (base[i] == 0x2D || (base[i] >= 0x30 && base[i] <= 0x39)) {
                        guard let lex = readNumberLexeme() else { return false }
                        paramLex[key] = lex
                    } else {
                        guard skipValue(depth: 2) else { return false }
                    }
                    skipWS()
                    if i < n && base[i] == 0x2C {
                        i += 1
                        continue
                    }
                    if i < n && base[i] == 0x7D {
                        i += 1
                        return true
                    }
                    return false
                }
            }

            skipWS()
            guard i < n && base[i] == 0x7B else { return }
            i += 1
            skipWS()
            if i < n && base[i] == 0x7D {
                i += 1
                skipWS()
                valid = (i == n)
                return
            }
            var seenRootKeys = Set<[UInt8]>()
            while true {
                skipWS()
                guard let key = readString() else { return }
                // Reject duplicate keys at root so `"id": 1.00000000000000000001, "id": 7` can never slip past (#5)
                guard seenRootKeys.insert(Array(key.utf8)).inserted else { return }
                skipWS()
                guard i < n && base[i] == 0x3A else { return }
                i += 1
                skipWS()
                if key == "id" {
                    if i < n && (base[i] == 0x2D || (base[i] >= 0x30 && base[i] <= 0x39)) {
                        guard let lex = readNumberLexeme() else { return }
                        rootIdLex = lex
                    } else {
                        rootIdLex = nil
                        guard skipValue(depth: 1) else { return }
                    }
                } else if key == "params" {
                    paramLex.removeAll(keepingCapacity: true)
                    guard parseParamsObject() else { return }
                } else {
                    guard skipValue(depth: 1) else { return }
                }
                skipWS()
                if i < n && base[i] == 0x2C {
                    i += 1
                    continue
                }
                if i < n && base[i] == 0x7D {
                    i += 1
                    skipWS()
                    valid = (i == n)
                    return
                }
                return
            }
        }

        guard valid else { return nil }
        return Result(rootIdNumberLexeme: rootIdLex, paramNumberLexemes: paramLex)
    }
}

/// Permanently revocable per-connection lifetime token captured by every asynchronous worker (#1, #12).
/// Unlike `_closedSessions` in `InputGuard`, a `SessionLifetime` is NEVER un-revoked or recycled once
/// its connection disconnects or reaches EOF.
private final class SessionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var _revoked = false

    var isRevoked: Bool {
        lock.withLock { _revoked }
    }

    func revoke() {
        lock.withLock { _revoked = true }
    }

    func checkActive() throws {
        if isRevoked {
            throw InputEngineError.operationCancelled("Owning client disconnected")
        }
    }
}

/// Cancellable token bound to one asynchronous or side-effecting request + its owning `SessionLifetime` (#1, #14).
private final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var _onCancel: (() -> Void)? = nil
    let session: SessionLifetime

    init(session: SessionLifetime) {
        self.session = session
    }

    var isExplicitlyCancelled: Bool {
        lock.withLock { _cancelled }
    }

    var isCancelled: Bool {
        session.isRevoked || lock.withLock { _cancelled }
    }

    func setCancelHandler(_ handler: @escaping () -> Void) {
        let alreadyCancelled: Bool = lock.withLock {
            if _cancelled { return true }
            _onCancel = handler
            return false
        }
        if alreadyCancelled {
            handler()
        }
    }

    func clearCancelHandler() {
        lock.withLock {
            _onCancel = nil
        }
    }

    func cancel() {
        let handler: (() -> Void)? = lock.withLock {
            if _cancelled { return nil }
            _cancelled = true
            let h = _onCancel
            _onCancel = nil
            return h
        }
        handler?()
    }

    func checkAuthorized() throws {
        try session.checkActive()
        if lock.withLock({ _cancelled }) {
            throw InputEngineError.operationCancelled("Operation was cancelled")
        }
    }
}

/// Continuation-based (zero-thread-blocking!) per-connection FIFO ticket gate (#3):
/// Establishes exact wire-arrival order for pipelined desktop mutations, settings reads/writes,
/// and overlay ops WITHOUT ever blocking GCD worker threads on semaphores, preventing thread-pool
/// starvation even under thousands of queued requests across 32 clients!
private final class OrderedTicketGate {
    private struct TurnWaiter {
        let queue: DispatchQueue
        let callback: (Bool) -> Void
    }

    private struct ExecIdleWaiter {
        let queue: DispatchQueue
        let token: CancellationToken
        let allowRevokedSession: Bool
        let callback: (Bool) -> Void
    }

    private let lock = NSLock()
    private var nextTicket: UInt64 = 1
    private var servingTicket: UInt64 = 1
    private var closed = false
    private var waiters: [UInt64: TurnWaiter] = [:]
    private var cancelledTickets = Set<UInt64>()
    private var skippedTickets = Set<UInt64>()
    private var regIdToTicket: [UInt64: UInt64] = [:]
    private var inFlightExecCount = 0
    private var execIdleWaiters: [UInt64: ExecIdleWaiter] = [:]
    private var nextExecWaiterId: UInt64 = 1

    var hasPendingOrderedWork: Bool {
        lock.withLock {
            !closed && (servingTicket < nextTicket || inFlightExecCount > 0)
        }
    }

    func enterInFlightExec() {
        lock.withLock {
            inFlightExecCount += 1
        }
    }

    func leaveInFlightExec() {
        let toWake: [ExecIdleWaiter] = lock.withLock {
            inFlightExecCount = max(0, inFlightExecCount - 1)
            guard inFlightExecCount == 0 else { return [] }
            let list = Array(execIdleWaiters.values)
            execIdleWaiters.removeAll()
            return list
        }
        for w in toWake {
            w.token.clearCancelHandler()
            let cancelled = w.allowRevokedSession ? w.token.isExplicitlyCancelled : w.token.isCancelled
            w.queue.async { w.callback(!cancelled) }
        }
    }

    /// Invokes `body(true)` on `queue` once all earlier desktop executions on THIS session finish,
    /// or `body(false)` in <1ms on cancellation/close — blocking ZERO threads (#3, #6, #10)!
    func whenSessionExecIdle(
        token: CancellationToken,
        allowRevokedSession: Bool = false,
        on queue: DispatchQueue,
        body: @escaping (Bool) -> Void
    ) {
        let setup: (immediate: Bool?, wid: UInt64) = lock.withLock {
            let cancelled = allowRevokedSession ? token.isExplicitlyCancelled : token.isCancelled
            if closed || cancelled { return (false, 0) }
            if inFlightExecCount == 0 { return (true, 0) }
            let wid = nextExecWaiterId
            nextExecWaiterId &+= 1
            execIdleWaiters[wid] = ExecIdleWaiter(
                queue: queue,
                token: token,
                allowRevokedSession: allowRevokedSession,
                callback: body
            )
            return (nil, wid)
        }
        if let ok = setup.immediate {
            queue.async { body(ok) }
            return
        }
        let wid = setup.wid
        token.setCancelHandler { [weak self] in
            guard let self = self else { return }
            let waiter: ExecIdleWaiter? = self.lock.withLock {
                self.execIdleWaiters.removeValue(forKey: wid)
            }
            if let w = waiter {
                w.queue.async { w.callback(false) }
            }
        }
    }

    func acquireTicket(registrationId: UInt64? = nil) -> UInt64 {
        lock.withLock {
            let t = nextTicket
            nextTicket &+= 1
            if let regId = registrationId {
                regIdToTicket[regId] = t
            }
            return t
        }
    }

    /// Invokes `body(true)` on `queue` when `ticket` reaches the head of the session queue,
    /// or `body(false)` immediately if cancelled or closed — blocking ZERO threads (#3)!
    func whenTurn(ticket: UInt64, on queue: DispatchQueue, body: @escaping (Bool) -> Void) {
        let (immediate, nextWaiter): (Bool?, TurnWaiter?) = lock.withLock {
            if closed || cancelledTickets.contains(ticket) {
                let nw = markSkippedLocked(ticket)
                return (false, nw)
            }
            if servingTicket == ticket {
                return (true, nil)
            }
            waiters[ticket] = TurnWaiter(queue: queue, callback: body)
            return (nil, nil)
        }
        if let nw = nextWaiter {
            nw.queue.async { nw.callback(true) }
        }
        if let ok = immediate {
            queue.async { body(ok) }
        }
    }

    func completeTurn(ticket: UInt64, registrationId: UInt64? = nil) {
        let nextWaiter: TurnWaiter? = lock.withLock {
            if let regId = registrationId {
                regIdToTicket.removeValue(forKey: regId)
            }
            cancelledTickets.remove(ticket)
            return markSkippedLocked(ticket)
        }
        if let nw = nextWaiter {
            nw.queue.async { nw.callback(true) }
        }
    }

    func cancel(ticket: UInt64) {
        let (cancelledWaiter, nextWaiter): (TurnWaiter?, TurnWaiter?) = lock.withLock {
            guard ticket >= servingTicket else { return (nil, nil) }
            cancelledTickets.insert(ticket)
            let w = waiters.removeValue(forKey: ticket)
            let nw = w != nil ? markSkippedLocked(ticket) : nil
            return (w, nw)
        }
        if let w = cancelledWaiter {
            w.queue.async { w.callback(false) }
        }
        if let nw = nextWaiter {
            nw.queue.async { nw.callback(true) }
        }
    }

    func cancel(registrationId: UInt64) {
        let (cancelledWaiter, nextWaiter): (TurnWaiter?, TurnWaiter?) = lock.withLock {
            guard let ticket = regIdToTicket[registrationId], ticket >= servingTicket else { return (nil, nil) }
            cancelledTickets.insert(ticket)
            let w = waiters.removeValue(forKey: ticket)
            let nw = w != nil ? markSkippedLocked(ticket) : nil
            return (w, nw)
        }
        if let w = cancelledWaiter {
            w.queue.async { w.callback(false) }
        }
        if let nw = nextWaiter {
            nw.queue.async { nw.callback(true) }
        }
    }

    func close() {
        let (turnList, execList): ([TurnWaiter], [ExecIdleWaiter]) = lock.withLock {
            closed = true
            let tl = Array(waiters.values)
            let el = Array(execIdleWaiters.values)
            waiters.removeAll()
            execIdleWaiters.removeAll()
            regIdToTicket.removeAll()
            cancelledTickets.removeAll()
            skippedTickets.removeAll()
            return (tl, el)
        }
        for w in turnList {
            w.queue.async { w.callback(false) }
        }
        for ew in execList {
            ew.token.clearCancelHandler()
            ew.queue.async { ew.callback(false) }
        }
    }

    private func markSkippedLocked(_ ticket: UInt64) -> TurnWaiter? {
        guard ticket >= servingTicket else { return nil }
        skippedTickets.insert(ticket)
        while skippedTickets.contains(servingTicket) {
            skippedTickets.remove(servingTicket)
            servingTicket &+= 1
        }
        if !closed, let nextW = waiters.removeValue(forKey: servingTicket) {
            return nextW
        }
        return nil
    }
}

/// Hardened multiplexed newline-delimited JSON-RPC 2.0 server over Unix domain socket or `--stdio`.
/// - OS-backed kernel `flock(LOCK_EX | LOCK_NB)` held for daemon lifetime
/// - Synchronous wire-order admission AND synchronous O(1) cancellation / emergency controls on the reader thread (#1, #5, #19)
/// - Independent per-session byte-exact typed live request-ID registry covering ALL methods (#8, #22)
/// - Strictly non-blocking bounded async writer (`execQueue` and reader NEVER call blocking `write`) (#6)
/// - Separate bounded control lane (`overlay.list`, `permissions.status`, `shutdown`) + work lane (#14)
/// - Parsed `.cancelConfirmation` script classification (handles tabs/spaces/comments cleanly) (#19)
/// - Ownership-aware admission-stage validation cleanup for mutating requests (#11, #3)
final class RPCServer {
    private let inputEngine: DesktopInputEngine
    private let overlayManager: DrawingOverlayManager
    private let axEngine: AccessibilityEngine
    private let voiceEngine: VoiceEngine
    private let encoder: JSONEncoder

    private let maxConnections = 32
    private let maxLineBytes = 4 * 1024 * 1024
    private let maxWorkPerConnection = 32
    private let maxGlobalWork = 128
    private let maxAsyncControlPerConnection = 16
    private let maxGlobalAsyncControl = 64

    private let connLock = NSLock()
    private var activeConnections = 0
    private var globalWorkInFlight = 0
    private var perConnWorkInFlight: [String: Int] = [:]
    private var globalAsyncControlInFlight = 0
    private var perConnAsyncControlInFlight: [String: Int] = [:]
    private struct RegisteredToken {
        let token: CancellationToken
        let cancelOnEOF: Bool
    }

    private var liveRequestIdsBySession: [String: Set<WireKey>] = [:]
    private var liveOpTokensBySession: [String: Set<WireKey>] = [:]
    private var orderedGatesBySession: [String: OrderedTicketGate] = [:]
    private var sideEffectTokensByKey: [WireKey: RegisteredToken] = [:]
    private var sideEffectKeysBySession: [String: Set<WireKey>] = [:]
    private var nextSessionNum: UInt64 = 0
    private var listenFD: Int32 = -1
    private var daemonLockFD: Int32 = -1
    private var boundSocketPath: String? = nil
    private var listenStopped = false
    var onShutdown: (() -> Void)? = nil

    private var isListenStopped: Bool {
        connLock.withLock { listenStopped }
    }

    private let controlQueue = DispatchQueue(
        label: "freefall.rpc.control", qos: .userInteractive, attributes: .concurrent)
    private let workQueue = DispatchQueue(label: "freefall.rpc.work", qos: .userInteractive, attributes: .concurrent)

    /// Lightweight O(1) controls executed synchronously on the reader thread (strict wire arrival order!).
    private static let syncControlMethods: Set<String> = [
        "ping",
        "safety.status",
        "safety.clear_interrupt",
        "safety.interrupt",
        "request.cancel",
        "confirm.respond",
        "input.release",
        "voice.status",
        "voice.poll",
        "voice.interpret",
        "voice.speak",
        "voice.stop_speaking"
    ]

    /// Potentially heavier / OS-calling controls routed onto a bounded async control lane (#14).
    private static let asyncControlMethods: Set<String> = [
        "shutdown",
        "permissions.status",
        "overlay.list"
    ]

    private static let mutatingMethods: Set<String> = [
        "input.move",
        "input.click",
        "input.drag",
        "input.scroll",
        "input.key",
        "input.type",
        "input.hotkey",
        "script.run",
        "ax.action",
        "app.activate",
        "app.open_url",
        "confirm.request"
    ]

    private static let inputSettingKeys: Set<String> = [
        "cursorSpeed",
        "pressMilliseconds",
        "textEventMilliseconds",
        "keepMouseBelowMenuBar",
        "avoidDock",
        "dockHeight"
    ]

    private func orderedGate(for sessionId: String) -> OrderedTicketGate {
        connLock.withLock {
            if let existing = orderedGatesBySession[sessionId] {
                return existing
            }
            let gate = OrderedTicketGate()
            orderedGatesBySession[sessionId] = gate
            return gate
        }
    }

    private func existingOrderedGate(for sessionId: String) -> OrderedTicketGate? {
        connLock.withLock { orderedGatesBySession[sessionId] }
    }

    private func closeAndRemoveOrderedGate(for sessionId: String) {
        let gate: OrderedTicketGate? = connLock.withLock {
            orderedGatesBySession.removeValue(forKey: sessionId)
        }
        gate?.close()
    }

    private func registerSideEffectToken(
        _ token: CancellationToken,
        sessionId: String,
        opKey: WireKey?,
        reqKey: WireKey?,
        cancelOnEOF: Bool = true
    ) -> [WireKey] {
        var keys: [WireKey] = []
        if let k = opKey { keys.append(k) }
        if let k = reqKey { keys.append(k) }
        guard !keys.isEmpty else { return [] }
        let entry = RegisteredToken(token: token, cancelOnEOF: cancelOnEOF)
        connLock.withLock {
            var sessSet = sideEffectKeysBySession[sessionId] ?? Set<WireKey>()
            for k in keys {
                sideEffectTokensByKey[k] = entry
                sessSet.insert(k)
            }
            sideEffectKeysBySession[sessionId] = sessSet
        }
        return keys
    }

    private func unregisterSideEffectToken(sessionId: String, keys: [WireKey], token: CancellationToken) {
        guard !keys.isEmpty else { return }
        connLock.withLock {
            var sessSet = sideEffectKeysBySession[sessionId]
            for k in keys {
                // Identity-conditional removal for BOTH map AND session set so a reused ID is never untracked (#12)
                if sideEffectTokensByKey[k]?.token === token {
                    sideEffectTokensByKey.removeValue(forKey: k)
                    sessSet?.remove(k)
                }
            }
            if let s = sessSet {
                if s.isEmpty {
                    sideEffectKeysBySession.removeValue(forKey: sessionId)
                } else {
                    sideEffectKeysBySession[sessionId] = s
                }
            }
        }
    }

    private func cancelSideEffectToken(key: WireKey) -> Bool {
        let token: CancellationToken? = connLock.withLock { sideEffectTokensByKey[key]?.token }
        guard let t = token else { return false }
        t.cancel()
        return true
    }

    /// Cancels ONLY tokens marked `cancelOnEOF == true` (mutations, AX enablement, file writes, etc.),
    /// leaving read-only stdio requests (`ax.snapshot(enableAccessibility:false)`, fieldless `input.settings`,
    /// `overlay.list`) un-cancelled so they finish cleanly during stdio EOF drain (#5, #6).
    private func cancelSideEffectsOnEOF(for sessionId: String) {
        let tokens: [CancellationToken] = connLock.withLock {
            guard var keys = sideEffectKeysBySession[sessionId] else { return [] }
            var list: [CancellationToken] = []
            var remaining = Set<WireKey>()
            for k in keys {
                if let entry = sideEffectTokensByKey[k] {
                    if entry.cancelOnEOF {
                        sideEffectTokensByKey.removeValue(forKey: k)
                        list.append(entry.token)
                    } else {
                        remaining.insert(k)
                    }
                }
            }
            keys = remaining
            if keys.isEmpty {
                sideEffectKeysBySession.removeValue(forKey: sessionId)
            } else {
                sideEffectKeysBySession[sessionId] = keys
            }
            return list
        }
        for t in tokens { t.cancel() }
    }

    private func cancelAllSideEffectTokens(for sessionId: String) {
        let tokens: [CancellationToken] = connLock.withLock {
            guard let keys = sideEffectKeysBySession.removeValue(forKey: sessionId) else { return [] }
            var list: [CancellationToken] = []
            for k in keys {
                if let entry = sideEffectTokensByKey.removeValue(forKey: k) {
                    list.append(entry.token)
                }
            }
            return list
        }
        for t in tokens { t.cancel() }
    }

    private func isSideEffectingRequest(
        method: String,
        params: [String: Any],
        isDryRunScript: Bool,
        isControlCancelScript: Bool
    ) -> Bool {
        if isControlCancelScript { return false }
        if Self.mutatingMethods.contains(method) && !isDryRunScript { return true }
        switch method {
        case "overlay.draw", "overlay.draw_dsl", "overlay.clear", "shutdown":
            return true
        case "input.settings":
            return !Self.inputSettingKeys.isDisjoint(with: params.keys)
        case "permissions.status":
            if let raw = params["prompt"] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID() {
                return raw.boolValue
            }
            return false
        case "screen.capture":
            if let out = params["outputPath"] as? String, !out.isEmpty {
                return true
            }
            return false
        case "ax.snapshot":
            // AX snapshot enables AXManualAccessibility / AXEnhancedUserInterface unless enableAccessibility == false (#11)
            if let raw = params["enableAccessibility"] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID() {
                return raw.boolValue
            }
            return true
        default:
            return false
        }
    }

    private func tryReserveLiveOpToken(sessionId: String, key: WireKey) -> Bool {
        connLock.withLock {
            var set = liveOpTokensBySession[sessionId] ?? Set<WireKey>()
            if set.contains(key) { return false }
            set.insert(key)
            liveOpTokensBySession[sessionId] = set
            return true
        }
    }

    private func releaseLiveOpToken(sessionId: String, key: WireKey) {
        connLock.withLock {
            if var set = liveOpTokensBySession[sessionId] {
                set.remove(key)
                if set.isEmpty {
                    liveOpTokensBySession.removeValue(forKey: sessionId)
                } else {
                    liveOpTokensBySession[sessionId] = set
                }
            }
        }
    }

    private func isOrderedSideEffectMethod(method: String) -> Bool {
        switch method {
        case "overlay.draw", "overlay.draw_dsl", "overlay.clear", "input.settings":
            // Sequence BOTH settings writes AND settings reads (including EOF reads) through the per-session gate
            // so a settings read never overtakes an earlier pipelined settings write or fails on stdio EOF (#6, #8, #9).
            return true
        default:
            return false
        }
    }

    init(
        inputEngine: DesktopInputEngine,
        overlayManager: DrawingOverlayManager,
        axEngine: AccessibilityEngine,
        voiceEngine: VoiceEngine
    ) {
        self.inputEngine = inputEngine
        self.overlayManager = overlayManager
        self.axEngine = axEngine
        self.voiceEngine = voiceEngine
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.withoutEscapingSlashes]
    }

    private func tryAcquireWorkSlot(sessionId: String) -> Bool {
        connLock.withLock {
            let connCount = perConnWorkInFlight[sessionId] ?? 0
            if connCount >= maxWorkPerConnection || globalWorkInFlight >= maxGlobalWork {
                return false
            }
            perConnWorkInFlight[sessionId] = connCount + 1
            globalWorkInFlight += 1
            return true
        }
    }

    private func releaseWorkSlot(sessionId: String) {
        connLock.withLock {
            if let cur = perConnWorkInFlight[sessionId] {
                if cur <= 1 {
                    perConnWorkInFlight.removeValue(forKey: sessionId)
                } else {
                    perConnWorkInFlight[sessionId] = cur - 1
                }
            }
            globalWorkInFlight = max(0, globalWorkInFlight - 1)
        }
    }

    private func tryAcquireAsyncControlSlot(sessionId: String) -> Bool {
        connLock.withLock {
            let connCount = perConnAsyncControlInFlight[sessionId] ?? 0
            if connCount >= maxAsyncControlPerConnection || globalAsyncControlInFlight >= maxGlobalAsyncControl {
                return false
            }
            perConnAsyncControlInFlight[sessionId] = connCount + 1
            globalAsyncControlInFlight += 1
            return true
        }
    }

    private func releaseAsyncControlSlot(sessionId: String) {
        connLock.withLock {
            if let cur = perConnAsyncControlInFlight[sessionId] {
                if cur <= 1 {
                    perConnAsyncControlInFlight.removeValue(forKey: sessionId)
                } else {
                    perConnAsyncControlInFlight[sessionId] = cur - 1
                }
            }
            globalAsyncControlInFlight = max(0, globalAsyncControlInFlight - 1)
        }
    }

    private func tryReserveLiveRequestId(sessionId: String, key: WireKey) -> Bool {
        connLock.withLock {
            var set = liveRequestIdsBySession[sessionId] ?? Set<WireKey>()
            if set.contains(key) { return false }
            set.insert(key)
            liveRequestIdsBySession[sessionId] = set
            return true
        }
    }

    private func releaseLiveRequestId(sessionId: String, key: WireKey) {
        connLock.withLock {
            if var set = liveRequestIdsBySession[sessionId] {
                set.remove(key)
                if set.isEmpty {
                    liveRequestIdsBySession.removeValue(forKey: sessionId)
                } else {
                    liveRequestIdsBySession[sessionId] = set
                }
            }
        }
    }

    func startStdioLoop() {
        let sessionId = "stdio-1"
        let sessionLifetime = SessionLifetime()
        let outFD = FileHandle.standardOutput.fileDescriptor
        // Enable non-blocking mode on stdout so bounded poll-based writes NEVER hang shutdown (#6)
        let origFlags = fcntl(outFD, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(outFD, F_SETFL, origFlags | O_NONBLOCK)
        }
        let exitLock = NSLock()
        var exiting = false
        let terminateStdio: (Int32) -> Void = { code in
            let shouldExit = exitLock.withLock { () -> Bool in
                if exiting { return false }
                exiting = true
                return true
            }
            guard shouldExit else { return }
            self.inputEngine.quiesceAndReleaseAllForShutdown()
            exit(code)
        }

        let writer = BoundedAsyncWriter(
            fd: outFD,
            label: "freefall.rpc.writer.stdio",
            shutdownOnFailure: false,
            useNonBlockingPoll: true,
            writeTimeoutMs: 5000,
            onFatalFailure: { [weak self] in
                // Permanently lost stdout response channel: IMMEDIATELY close session, cancel work,
                // release all holds, and terminate stdio process with deterministic exit code 1 (#4, #7)!
                guard let self = self else { return }
                sessionLifetime.revoke()
                self.cancelAllSideEffectTokens(for: sessionId)
                self.inputEngine.inputGuard.closeSession(sessionId) { sid in
                    self.inputEngine.releaseSessionLocked(sid)
                }
                self.closeAndRemoveOrderedGate(for: sessionId)
                DispatchQueue.global(qos: .userInteractive).async {
                    terminateStdio(1)
                }
            }
        )
        let group = DispatchGroup()

        let stdioThread = Thread {
            var buffer = Data()
            var scanOffset = 0
            var chunk = [UInt8](repeating: 0, count: 65536)
            let inFD = FileHandle.standardInput.fileDescriptor

            while true {
                let n = Darwin.read(inFD, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buffer.append(chunk, count: n)

                // O(N) incremental newline scan resuming from `scanOffset` (#6), wrapped in
                // `autoreleasepool` per line so Foundation temporaries never leak across a long connection (P2-3)!
                while scanOffset < buffer.count, let nlIndex = buffer[scanOffset...].firstIndex(of: 0x0A) {
                    let frameLen = nlIndex
                    let lineData = buffer.subdata(in: 0..<nlIndex)
                    buffer.removeSubrange(0...nlIndex)
                    scanOffset = 0
                    autoreleasepool {
                        if frameLen > self.maxLineBytes {
                            writer.enqueue(
                                self.makeErrorJSON(
                                    id: nil, code: -32600,
                                    message: "Request frame exceeded \(self.maxLineBytes) byte limit."))
                            return
                        }
                        guard let decoded = String(data: lineData, encoding: .utf8) else {
                            writer.enqueue(
                                self.makeErrorJSON(id: nil, code: -32700, message: "Parse error: invalid UTF-8"))
                            return
                        }
                        let line = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !line.isEmpty else { return }
                        group.enter()
                        self.acceptAndDispatchLine(
                            line, sessionId: sessionId, sessionLifetime: sessionLifetime, isEOFLine: false
                        ) { reply in
                            defer { group.leave() }
                            if let reply = reply {
                                writer.enqueue(reply)
                            }
                        }
                    }
                }
                scanOffset = buffer.count
                if buffer.count > self.maxLineBytes {
                    writer.enqueue(
                        self.makeErrorJSON(
                            id: nil, code: -32600, message: "Request frame exceeded \(self.maxLineBytes) byte limit."))
                    break
                }
            }
            // Handle final newline-less line on EOF: strict UTF-8 + rejects side-effecting & authority-granting calls (#5, #11)
            if !buffer.isEmpty && buffer.count <= self.maxLineBytes {
                if let decoded = String(data: buffer, encoding: .utf8) {
                    let line = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !line.isEmpty {
                        group.enter()
                        self.acceptAndDispatchLine(
                            line, sessionId: sessionId, sessionLifetime: sessionLifetime, isEOFLine: true
                        ) { reply in
                            defer { group.leave() }
                            if let reply = reply {
                                writer.enqueue(reply)
                            }
                        }
                    }
                } else {
                    writer.enqueue(self.makeErrorJSON(id: nil, code: -32700, message: "Parse error: invalid UTF-8"))
                }
            }
            // Permanently revoke stdio session: cancel ONLY side-effecting & mutating work while allowing
            // accepted read-only queries (`input.settings`, `overlay.list`, `ax.snapshot(enableAccessibility:false)`,
            // base64 `screen.capture`) to drain cleanly in order before closing the session's ticket gate (#5, #6, #8).
            sessionLifetime.revoke()
            self.cancelSideEffectsOnEOF(for: sessionId)
            let cancelledRegIds = self.inputEngine.inputGuard.closeSession(sessionId) { sid in
                self.inputEngine.releaseSessionLocked(sid)
            }
            if !cancelledRegIds.isEmpty, let gate = self.existingOrderedGate(for: sessionId) {
                for regId in cancelledRegIds {
                    gate.cancel(registrationId: regId)
                }
            }
            self.inputEngine.inputGuard.markSessionReaderExited(sessionId)
            self.axEngine.releaseSession(sessionId)
            // Wait for all accepted read-only operations to settle before closing the gate and draining stdout (#6).
            group.wait()
            self.closeAndRemoveOrderedGate(for: sessionId)
            // Drain until genuine idle OR progress-based write stall failure (never truncate healthy slow readers!) (#2)
            writer.waitForDrainUntilIdleOrFailure()
            let failedBeforeClose = writer.hadFatalFailure
            writer.closeAndWaitForIdle(timeoutSeconds: 0.5)
            let finalCode: Int32 = (failedBeforeClose || writer.hadFatalFailure) ? 1 : 0
            terminateStdio(finalCode)
        }
        stdioThread.name = "freefall.rpc.stdio-reader"
        stdioThread.qualityOfService = .userInteractive
        stdioThread.start()
    }

    func startUnixSocket(path: String) throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw RPCError(code: -32000, message: "Socket path too long (\(pathBytes.count) > \(maxLen)): \(path)")
        }

        let dir = (path as NSString).deletingLastPathComponent
        let defaultDir = (NSHomeDirectory() as NSString).appendingPathComponent(".freefall")
        let dirExistedBefore = FileManager.default.fileExists(atPath: dir)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Only tighten directory permissions if Freefall just created it OR it is the default ~/.freefall dir (P2-2)
        if !dirExistedBefore || (dir as NSString).standardizingPath == (defaultDir as NSString).standardizingPath {
            chmod(dir, 0o700)
        }

        var st = stat()
        if lstat(path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            guard fileType == S_IFSOCK else {
                throw RPCError(code: -32000, message: "Refusing to overwrite non-socket file at \(path).")
            }
        }

        let lockPath = path + ".lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else {
            throw RPCError(
                code: -32000, message: "Failed to open daemon lock \(lockPath): \(String(cString: strerror(errno))).")
        }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(lockFD)
            if err == EWOULDBLOCK {
                throw RPCError(
                    code: -32000,
                    message: "Another freefall-engine instance is already starting or listening at \(path).")
            }
            throw RPCError(code: -32000, message: "Failed to lock \(lockPath): \(String(cString: strerror(err))).")
        }

        if lstat(path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            guard fileType == S_IFSOCK else {
                close(lockFD)
                throw RPCError(code: -32000, message: "Refusing to overwrite non-socket file at \(path).")
            }
            switch probeSocketState(path: path) {
            case .live:
                close(lockFD)
                throw RPCError(
                    code: -32000, message: "Another freefall-engine instance is already listening at \(path).")
            case .error(let code):
                close(lockFD)
                throw RPCError(
                    code: -32000,
                    message: "Cannot verify existing socket at \(path): \(String(cString: strerror(code))).")
            case .stale:
                guard unlink(path) == 0 else {
                    let err = errno
                    close(lockFD)
                    throw RPCError(
                        code: -32000,
                        message: "Failed to remove stale socket at \(path): \(String(cString: strerror(err)))")
                }
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            close(lockFD)
            throw RPCError(code: -32000, message: "Failed to create Unix socket.")
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            close(lockFD)
            throw RPCError(
                code: -32000, message: "Failed to bind Unix socket at \(path): \(String(cString: strerror(err)))")
        }
        chmod(path, 0o600)
        guard listen(fd, 32) == 0 else {
            close(fd)
            close(lockFD)
            throw RPCError(code: -32000, message: "Failed to listen on Unix socket.")
        }
        connLock.withLock {
            listenFD = fd
            daemonLockFD = lockFD
            boundSocketPath = path
            listenStopped = false
        }

        // Dedicated accept thread + dedicated per-connection reader threads (max 32) so emergency controls
        // from brand-new connections NEVER wait behind GCD thread-pool pressure (#3)!
        let acceptThread = Thread {
            while !self.inputEngine.inputGuard.isShuttingDown && !self.isListenStopped {
                let clientFD = accept(fd, nil, nil)
                if clientFD < 0 {
                    if self.inputEngine.inputGuard.isShuttingDown || self.isListenStopped { break }
                    if errno == EINTR { continue }
                    if errno == EBADF || errno == EINVAL { break }
                    usleep(50_000)
                    continue
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var sndTimeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

                let sessionId: String? = self.connLock.withLock {
                    guard self.activeConnections < self.maxConnections else { return nil }
                    self.activeConnections += 1
                    self.nextSessionNum &+= 1
                    return "conn-\(self.nextSessionNum)"
                }
                guard let sid = sessionId else {
                    let busy =
                        self.makeErrorJSON(
                            id: nil, code: -32000, message: "Server connection limit (\(self.maxConnections)) reached.")
                        + "\n"
                    if let d = busy.data(using: .utf8) { _ = BoundedAsyncWriter.writeAll(fd: clientFD, data: d) }
                    close(clientFD)
                    continue
                }

                let readerThread = Thread {
                    self.serveClient(fd: clientFD, sessionId: sid)
                }
                readerThread.name = "freefall.rpc.reader.\(sid)"
                readerThread.qualityOfService = .userInteractive
                readerThread.start()
            }
        }
        acceptThread.name = "freefall.rpc.accept"
        acceptThread.qualityOfService = .userInteractive
        acceptThread.start()
    }

    func stopUnixSocket() {
        let (fdToClose, lockToClose, pathToUnlink): (Int32, Int32, String?) = connLock.withLock {
            listenStopped = true
            let f = listenFD
            let l = daemonLockFD
            let p = boundSocketPath
            listenFD = -1
            daemonLockFD = -1
            boundSocketPath = nil
            return (f, l, p)
        }
        if fdToClose >= 0 {
            Darwin.shutdown(fdToClose, SHUT_RDWR)
            close(fdToClose)
        }
        if let p = pathToUnlink {
            unlink(p)
        }
        if lockToClose >= 0 {
            close(lockToClose)
        }
    }

    private func probeSocketState(path: String) -> SocketProbeResult {
        let probeFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { return .error(errno) }
        defer { close(probeFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return .error(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<bytes.count { buf[i] = UInt8(bitPattern: bytes[i]) }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(probeFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res == 0 { return .live }
        let err = errno
        if err == ECONNREFUSED || err == ENOENT {
            return .stale
        }
        return .error(err)
    }

    private func serveClient(fd: Int32, sessionId: String) {
        let sessionLifetime = SessionLifetime()
        let writer = BoundedAsyncWriter(fd: fd, label: "freefall.rpc.writer.\(sessionId)", shutdownOnFailure: true)
        let inFlightGroup = DispatchGroup()

        defer {
            sessionLifetime.revoke()
            cancelAllSideEffectTokens(for: sessionId)
            inputEngine.inputGuard.closeSession(sessionId) { sid in
                inputEngine.releaseSessionLocked(sid)
            }
            closeAndRemoveOrderedGate(for: sessionId)
            inputEngine.inputGuard.markSessionReaderExited(sessionId)
            writer.closeAndWaitForIdle(timeoutSeconds: 2.0)
            _ = inFlightGroup.wait(timeout: .now() + .seconds(2))
            close(fd)
            axEngine.releaseSession(sessionId)
            connLock.withLock {
                activeConnections = max(0, activeConnections - 1)
                perConnWorkInFlight.removeValue(forKey: sessionId)
                perConnAsyncControlInFlight.removeValue(forKey: sessionId)
                liveRequestIdsBySession.removeValue(forKey: sessionId)
                liveOpTokensBySession.removeValue(forKey: sessionId)
            }
        }

        var buffer = Data()
        var scanOffset = 0
        var chunk = [UInt8](repeating: 0, count: 65536)

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buffer.append(chunk, count: n)

            var exceededCap = false
            // O(N) incremental newline scan resuming from `scanOffset` (#6), wrapped in
            // `autoreleasepool` per line so Foundation temporaries never leak across a long connection (P2-3)!
            while scanOffset < buffer.count, let nlIndex = buffer[scanOffset...].firstIndex(of: 0x0A) {
                let frameLen = nlIndex
                let lineData = buffer.subdata(in: 0..<nlIndex)
                buffer.removeSubrange(0...nlIndex)
                scanOffset = 0
                var hitCap = false
                autoreleasepool {
                    if frameLen > maxLineBytes {
                        writer.enqueue(
                            makeErrorJSON(
                                id: nil, code: -32600, message: "Request frame exceeded \(maxLineBytes) byte limit."))
                        hitCap = true
                        return
                    }
                    guard let decoded = String(data: lineData, encoding: .utf8) else {
                        writer.enqueue(makeErrorJSON(id: nil, code: -32700, message: "Parse error: invalid UTF-8"))
                        return
                    }
                    let line = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty else { return }
                    inFlightGroup.enter()
                    acceptAndDispatchLine(
                        line, sessionId: sessionId, sessionLifetime: sessionLifetime, isEOFLine: false
                    ) { reply in
                        defer { inFlightGroup.leave() }
                        if let reply = reply {
                            writer.enqueue(reply)
                        }
                    }
                }
                if hitCap {
                    exceededCap = true
                    break
                }
            }
            scanOffset = buffer.count
            if exceededCap || buffer.count > maxLineBytes {
                if !exceededCap {
                    writer.enqueue(
                        makeErrorJSON(
                            id: nil, code: -32600, message: "Request frame exceeded \(maxLineBytes) byte limit."))
                }
                break
            }
        }
    }

    private func isValidJSONRPCId(_ value: Any) -> Bool {
        if value is String || value is NSNull { return true }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.doubleValue.isFinite
        }
        return false
    }

    /// Byte-exact type-preserving WireKey for JSON-RPC `id` (`s:` + raw UTF-8 vs `n:` + numeric string).
    private func typedIdWireKey(_ value: Any) -> WireKey? {
        if let s = value as? String {
            return WireKey(prefix: "s:", rawString: s)
        }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return WireKey(prefix: "n:", rawString: num.stringValue)
        }
        return nil
    }

    private func formatErrorResponse(id: Any?, hasId: Bool, error: Error) -> String? {
        guard hasId else { return nil }
        if let rpcErr = error as? RPCError {
            return makeErrorJSON(id: id, code: rpcErr.code, message: rpcErr.message)
        }
        if let parseErr = error as? DSLParseError {
            return makeErrorJSON(id: id, code: -32602, message: parseErr.description)
        }
        if let valErr = error as? AnnotationValidationError {
            return makeErrorJSON(id: id, code: -32602, message: valErr.message)
        }
        if let inpErr = error as? InputEngineError {
            switch inpErr {
            case .invalidParams:
                return makeErrorJSON(id: id, code: -32602, message: inpErr.localizedDescription)
            case .displayChanged:
                return makeErrorJSON(
                    id: id,
                    code: -32009,
                    message: inpErr.localizedDescription,
                    data: ["domain": "FreefallInput", "statusCode": 409, "retryable": true]
                )
            case .interrupted:
                return makeErrorJSON(
                    id: id,
                    code: -32010,
                    message: inpErr.localizedDescription,
                    data: ["domain": "FreefallInput", "interrupted": true]
                )
            case .confirmationCancelled(let reason) where reason.hasPrefix("Action interrupted:"):
                return makeErrorJSON(
                    id: id,
                    code: -32010,
                    message: inpErr.localizedDescription,
                    data: ["domain": "FreefallInput", "interrupted": true]
                )
            default:
                return makeErrorJSON(id: id, code: -32000, message: inpErr.localizedDescription)
            }
        }
        let nsErr = error as NSError
        if (nsErr.domain == "FreefallCapture" || nsErr.domain == "FreefallOverlay") && nsErr.code == 409 {
            return makeErrorJSON(
                id: id,
                code: -32009,
                message: nsErr.localizedDescription,
                data: ["domain": nsErr.domain, "statusCode": 409, "retryable": true]
            )
        }
        if nsErr.domain == "FreefallCapture" && nsErr.code == 400 {
            return makeErrorJSON(id: id, code: -32602, message: nsErr.localizedDescription)
        }
        return makeErrorJSON(id: id, code: -32000, message: error.localizedDescription)
    }

    /// Synchronous acceptance boundary on the reader thread:
    /// 1. Strict JSON-RPC 2.0 envelope validation
    /// 2. Per-session live request-ID uniqueness reservation across ALL methods (#8, #22)
    /// 3. Parsed `.cancelConfirmation` script classification (#19)
    /// 4. Synchronous execution of O(1) controls (`request.cancel`, `safety.*`, `confirm.respond`, `input.release`, `ping`, `confirm cancel`)
    ///    so wire arrival order is strictly preserved (#1, #5)
    /// 5. Bounded async control lane (`overlay.list`, `permissions.status`, `shutdown`) (#14)
    /// 6. Synchronous `registerOperation` for mutating work + ownership-aware admission validation cleanup (#11, #3)
    private func acceptAndDispatchLine(
        _ line: String,
        sessionId: String,
        sessionLifetime: SessionLifetime,
        isEOFLine: Bool,
        completion: @escaping (String?) -> Void
    ) {
        guard let data = line.data(using: .utf8) else {
            completion(makeErrorJSON(id: nil, code: -32700, message: "Invalid UTF-8 payload."))
            return
        }
        let parsedAny: Any
        do {
            parsedAny = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            completion(makeErrorJSON(id: nil, code: -32700, message: "Parse error: invalid JSON."))
            return
        }
        guard let obj = parsedAny as? [String: Any] else {
            completion(
                makeErrorJSON(id: nil, code: -32600, message: "Invalid Request: JSON-RPC payload must be an object."))
            return
        }
        guard let lexemes = JSONNumericLexemeInspector.extract(data: data) else {
            completion(makeErrorJSON(id: nil, code: -32700, message: "Parse error: non-canonical or invalid JSON."))
            return
        }
        let hasId = obj.keys.contains("id")
        let id = obj["id"]
        if hasId, let rawId = id {
            if !isValidJSONRPCId(rawId) {
                completion(
                    makeErrorJSON(
                        id: nil, code: -32600,
                        message: "Invalid Request: 'id' must be a string, canonical safe integer, or null."))
                return
            }
            if let num = rawId as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                guard let idLex = lexemes.rootIdNumberLexeme,
                    JSONNumericLexemeInspector.isCanonicalSafeIntegerLexeme(idLex)
                else {
                    completion(
                        makeErrorJSON(
                            id: nil, code: -32600,
                            message: "Invalid Request: numeric 'id' must be an exact canonical safe integer."))
                    return
                }
            }
        }
        let paramLexemes = lexemes.paramNumberLexemes
        guard let version = obj["jsonrpc"] as? String, version == "2.0" else {
            completion(
                makeErrorJSON(id: hasId ? id : nil, code: -32600, message: "Invalid Request: 'jsonrpc' must be '2.0'."))
            return
        }
        guard let method = obj["method"] as? String, !method.isEmpty else {
            completion(
                makeErrorJSON(id: hasId ? id : nil, code: -32600, message: "Invalid Request: missing string 'method'."))
            return
        }

        // Strictly distinguish omitted `params` from explicit `params: null` (or non-object):
        // reject explicit `params: null` with -32602 AND run idle-session cleanup for mutating methods (#9)!
        let params: [String: Any]
        if obj.keys.contains("params") {
            guard let dict = obj["params"] as? [String: Any] else {
                if Self.mutatingMethods.contains(method) {
                    inputEngine.releaseIdleSessionHolds(sessionId: sessionId)
                }
                completion(
                    hasId ? makeErrorJSON(id: id, code: -32602, message: "Invalid params: expected JSON object.") : nil)
                return
            }
            params = dict
        } else {
            params = [:]
        }

        // Reserve per-session live JSON-RPC request ID for ALL non-null IDs (#8, #22)
        let reqIdWireKey: WireKey? = (hasId && id != nil) ? typedIdWireKey(id!) : nil
        if let rk = reqIdWireKey {
            guard tryReserveLiveRequestId(sessionId: sessionId, key: rk) else {
                completion(makeErrorJSON(id: id, code: -32600, message: "Invalid Request: duplicate live request id."))
                return
            }
        }
        let finishWithIdRelease: (String?) -> Void = { [weak self] reply in
            if let rk = reqIdWireKey {
                self?.releaseLiveRequestId(sessionId: sessionId, key: rk)
            }
            completion(reply)
        }

        // Validate optional explicit `operationId` upfront (and clean idle session holds if mutating!) (#11)
        var explicitOpKey: WireKey? = nil
        if let rawOp = params["operationId"] {
            guard let explicitOp = rawOp as? String, !explicitOp.isEmpty else {
                if Self.mutatingMethods.contains(method) {
                    inputEngine.releaseIdleSessionHolds(sessionId: sessionId)
                }
                finishWithIdRelease(
                    hasId
                        ? makeErrorJSON(
                            id: id, code: -32602, message: "Parameter 'operationId' must be a non-empty string.") : nil)
                return
            }
            explicitOpKey = WireKey(prefix: "\(sessionId):op:", rawString: explicitOp)
        }
        let sessionReqKey: WireKey? = reqIdWireKey.map { rk in
            var b = Array("\(sessionId):id:".utf8)
            b.append(contentsOf: rk.bytes)
            return WireKey(bytes: b)
        }

        // Classify `script.run`: dryRun vs standalone `.cancelConfirmation` (parsed using real DSL rules!) (#19)
        var isDryRunScript = false
        var isControlCancelScript = false
        if method == "script.run", let scriptStr = params["script"] as? String {
            if let rawDry = params["dryRun"] {
                if let num = rawDry as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
                    isDryRunScript = num.boolValue
                }
            }
            // Only classify as standalone cancelConfirmation when dryRun is omitted or strictly false
            let dryRunExplicitlyInvalid: Bool = {
                guard let rawDry = params["dryRun"] else { return false }
                guard let num = rawDry as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return true }
                return false
            }()
            // Classify standalone `.cancelConfirmation` using exact DSL parser rules with NO arbitrary length cutoff (#6)
            if !isDryRunScript && !dryRunExplicitlyInvalid {
                isControlCancelScript = SkydiveCommandParser.isStandaloneCancelConfirmation(scriptStr)
            }
        }

        // 1. Synchronous O(1) control methods (strict wire order: cancel/interrupt/confirm/release NEVER race next frame!) (#1, #5, #19)
        if Self.syncControlMethods.contains(method) || isControlCancelScript {
            do {
                let resultAny = try dispatchSyncControl(
                    method: method,
                    params: params,
                    paramLexemes: paramLexemes,
                    sessionId: sessionId,
                    isControlCancelScript: isControlCancelScript,
                    isEOFLine: isEOFLine
                )
                finishWithIdRelease(hasId ? makeResultJSON(id: id, result: resultAny) : nil)
            } catch {
                finishWithIdRelease(formatErrorResponse(id: id, hasId: hasId, error: error))
            }
            return
        }

        // Reject ALL side-effecting operations discovered in final newline-less EOF line (#5)
        let sideEffecting = isSideEffectingRequest(
            method: method,
            params: params,
            isDryRunScript: isDryRunScript,
            isControlCancelScript: isControlCancelScript
        )
        if isEOFLine && sideEffecting {
            finishWithIdRelease(
                hasId
                    ? makeErrorJSON(id: id, code: -32000, message: "Action cancelled: Owning client disconnected.")
                    : nil)
            return
        }

        // Unified connection-scoped live operation-token reservation across EVERY cancellable request
        // category so desktop ops and async side effects can NEVER collide or cancel each other (#4)!
        if let opKey = explicitOpKey {
            guard tryReserveLiveOpToken(sessionId: sessionId, key: opKey) else {
                if Self.mutatingMethods.contains(method) && !isDryRunScript {
                    inputEngine.releaseIdleSessionHolds(sessionId: sessionId)
                }
                finishWithIdRelease(
                    hasId
                        ? makeErrorJSON(
                            id: id, code: -32602, message: "Duplicate live operation token is already in flight.") : nil
                )
                return
            }
        }
        let finishAllReservations: (String?) -> Void = { [weak self] reply in
            if let opKey = explicitOpKey {
                self?.releaseLiveOpToken(sessionId: sessionId, key: opKey)
            }
            finishWithIdRelease(reply)
        }

        // 2. Bounded async control lane (`overlay.list`, `permissions.status`, `shutdown`) (#10, #14)
        if Self.asyncControlMethods.contains(method) {
            guard tryAcquireAsyncControlSlot(sessionId: sessionId) else {
                finishAllReservations(
                    hasId
                        ? makeErrorJSON(
                            id: id, code: -32008, message: "Server busy: too many in-flight control requests.") : nil)
                return
            }
            let token = CancellationToken(session: sessionLifetime)
            // Sequence `overlay.list` behind any earlier same-session ordered work (`overlay.*`, `script.run`, etc.)
            // while retaining the fast independent control lane for unrelated sessions & idle sessions (#10)!
            var overlayListOrder: (gate: OrderedTicketGate, ticket: UInt64)? = nil
            if method == "overlay.list" {
                if let gate = existingOrderedGate(for: sessionId), gate.hasPendingOrderedWork {
                    let ticket = gate.acquireTicket(registrationId: nil)
                    token.setCancelHandler {
                        gate.cancel(ticket: ticket)
                    }
                    overlayListOrder = (gate: gate, ticket: ticket)
                }
            }
            let shouldRegisterToken = sideEffecting || overlayListOrder != nil
            let tokenKeys =
                shouldRegisterToken
                ? registerSideEffectToken(
                    token,
                    sessionId: sessionId,
                    opKey: explicitOpKey,
                    reqKey: sessionReqKey,
                    cancelOnEOF: sideEffecting
                )
                : []
            let wrappedControlCompletion: (String?) -> Void = { [weak self] reply in
                self?.unregisterSideEffectToken(sessionId: sessionId, keys: tokenKeys, token: token)
                self?.releaseAsyncControlSlot(sessionId: sessionId)
                finishAllReservations(reply)
            }
            let runControlBody: () -> Void = {
                autoreleasepool {
                    do {
                        let resultAny = try self.dispatchNonMutating(
                            method: method, params: params, paramLexemes: paramLexemes, sessionId: sessionId,
                            token: token)
                        wrappedControlCompletion(hasId ? self.makeResultJSON(id: id, result: resultAny) : nil)
                    } catch {
                        wrappedControlCompletion(self.formatErrorResponse(id: id, hasId: hasId, error: error))
                    }
                }
            }
            if let order = overlayListOrder {
                order.gate.whenTurn(ticket: order.ticket, on: controlQueue) { turnOK in
                    guard turnOK else {
                        token.clearCancelHandler()
                        order.gate.completeTurn(ticket: order.ticket, registrationId: nil)
                        wrappedControlCompletion(
                            self.formatErrorResponse(
                                id: id, hasId: hasId,
                                error: InputEngineError.operationCancelled("Operation was cancelled")))
                        return
                    }
                    token.clearCancelHandler()
                    order.gate.whenSessionExecIdle(token: token, allowRevokedSession: true, on: self.controlQueue) {
                        idleOK in
                        defer {
                            token.clearCancelHandler()
                            order.gate.completeTurn(ticket: order.ticket, registrationId: nil)
                        }
                        guard idleOK, !token.isExplicitlyCancelled else {
                            wrappedControlCompletion(
                                self.formatErrorResponse(
                                    id: id, hasId: hasId,
                                    error: InputEngineError.operationCancelled("Operation was cancelled")))
                            return
                        }
                        runControlBody()
                    }
                }
            } else {
                controlQueue.async {
                    runControlBody()
                }
            }
            return
        }

        // 3. Work methods (bounded per-connection and global limits)
        let isMutating = Self.mutatingMethods.contains(method) && !isDryRunScript

        guard tryAcquireWorkSlot(sessionId: sessionId) else {
            finishAllReservations(
                hasId ? makeErrorJSON(id: id, code: -32008, message: "Server busy: too many in-flight requests.") : nil)
            return
        }
        let wrappedWorkCompletion: (String?) -> Void = { [weak self] reply in
            self?.releaseWorkSlot(sessionId: sessionId)
            finishAllReservations(reply)
        }

        if method == "screen.capture" {
            let token = CancellationToken(session: sessionLifetime)
            // Only cancel on stdio EOF when writing a file (`sideEffecting`); allow read-only base64 capture to finish (#8)
            let tokenKeys = registerSideEffectToken(
                token,
                sessionId: sessionId,
                opKey: explicitOpKey,
                reqKey: sessionReqKey,
                cancelOnEOF: sideEffecting
            )
            let finishCapture: (String?) -> Void = { [weak self] reply in
                // Unregister BEFORE completing so a reused request ID is never untracked (#12)
                self?.unregisterSideEffectToken(sessionId: sessionId, keys: tokenKeys, token: token)
                wrappedWorkCompletion(reply)
            }
            let capTask = Task {
                do {
                    let resultAny = try await self.dispatchAsyncCapture(
                        params: params, paramLexemes: paramLexemes, token: token)
                    finishCapture(hasId ? self.makeResultJSON(id: id, result: resultAny) : nil)
                } catch {
                    finishCapture(self.formatErrorResponse(id: id, hasId: hasId, error: error))
                }
            }
            token.setCancelHandler {
                capTask.cancel()
            }
            return
        }

        if isMutating {
            let reg: OperationRegistration
            do {
                reg = try inputEngine.inputGuard.registerOperation(
                    opTokenKey: explicitOpKey,
                    requestIdKey: sessionReqKey,
                    sessionId: sessionId
                )
            } catch {
                wrappedWorkCompletion(formatErrorResponse(id: id, hasId: hasId, error: error))
                return
            }
            // Continuation-based wire-order ticket: holds ZERO threads while waiting (#3)
            let gate = orderedGate(for: sessionId)
            let ticket = gate.acquireTicket(registrationId: reg.id)
            gate.whenTurn(ticket: ticket, on: workQueue) { turnOK in
                self.dispatchMutating(
                    method: method,
                    params: params,
                    paramLexemes: paramLexemes,
                    sessionId: sessionId,
                    registration: reg,
                    orderedGate: gate,
                    orderedTicket: ticket,
                    turnOK: turnOK,
                    id: id,
                    hasId: hasId,
                    completion: wrappedWorkCompletion
                )
            }
            return
        }

        // `input.settings` (reads & writes) and `overlay.*` mutations use continuation-based ticket + exec-idle
        // gating so queued requests block ZERO threads while preserving exact wire order (#3, #6, #7, #8, #9, #10)!
        if isOrderedSideEffectMethod(method: method) {
            let isReadOnlyOrdered = !sideEffecting
            let token = CancellationToken(session: sessionLifetime)
            let tokenKeys = registerSideEffectToken(
                token,
                sessionId: sessionId,
                opKey: explicitOpKey,
                reqKey: sessionReqKey,
                cancelOnEOF: !isReadOnlyOrdered
            )
            let gate = orderedGate(for: sessionId)
            let ticket = gate.acquireTicket(registrationId: nil)
            token.setCancelHandler {
                gate.cancel(ticket: ticket)
            }
            let finishOrdered: (String?) -> Void = { [weak self] reply in
                self?.unregisterSideEffectToken(sessionId: sessionId, keys: tokenKeys, token: token)
                wrappedWorkCompletion(reply)
            }
            gate.whenTurn(ticket: ticket, on: workQueue) { turnOK in
                guard turnOK else {
                    token.clearCancelHandler()
                    gate.completeTurn(ticket: ticket, registrationId: nil)
                    finishOrdered(
                        self.formatErrorResponse(
                            id: id, hasId: hasId, error: InputEngineError.operationCancelled("Operation was cancelled"))
                    )
                    return
                }
                token.clearCancelHandler()
                gate.whenSessionExecIdle(token: token, allowRevokedSession: isReadOnlyOrdered, on: self.workQueue) {
                    idleOK in
                    self.dispatchOrderedSideEffect(
                        method: method,
                        params: params,
                        paramLexemes: paramLexemes,
                        sessionId: sessionId,
                        token: token,
                        isReadOnly: isReadOnlyOrdered,
                        idleOK: idleOK,
                        orderedGate: gate,
                        orderedTicket: ticket,
                        id: id,
                        hasId: hasId,
                        completion: finishOrdered
                    )
                }
            }
            return
        }

        let token = CancellationToken(session: sessionLifetime)
        // Register EVERY `ax.snapshot` (including `enableAccessibility: false`) as individually cancellable,
        // but mark read-only `enableAccessibility: false` with `cancelOnEOF: false` so stdio EOF lets it finish (#5, #11).
        let cancellable = sideEffecting || method == "ax.snapshot"
        let tokenKeys =
            cancellable
            ? registerSideEffectToken(
                token,
                sessionId: sessionId,
                opKey: explicitOpKey,
                reqKey: sessionReqKey,
                cancelOnEOF: sideEffecting
            )
            : []
        let finishNonMutating: (String?) -> Void = { [weak self] reply in
            // Unregister BEFORE completing so a reused request ID is never untracked (#12)
            self?.unregisterSideEffectToken(sessionId: sessionId, keys: tokenKeys, token: token)
            wrappedWorkCompletion(reply)
        }
        workQueue.async {
            autoreleasepool {
                do {
                    let resultAny = try self.dispatchNonMutating(
                        method: method, params: params, paramLexemes: paramLexemes, sessionId: sessionId, token: token)
                    finishNonMutating(hasId ? self.makeResultJSON(id: id, result: resultAny) : nil)
                } catch {
                    finishNonMutating(self.formatErrorResponse(id: id, hasId: hasId, error: error))
                }
            }
        }
    }

    /// Executes lightweight O(1) control methods synchronously on the reader thread in exact wire order.
    private func dispatchSyncControl(
        method: String,
        params: [String: Any],
        paramLexemes: [String: String],
        sessionId: String,
        isControlCancelScript: Bool,
        isEOFLine: Bool
    ) throws -> Any {
        if isControlCancelScript {
            if let activeId = inputEngine.inputGuard.pendingConfirmationId {
                _ = inputEngine.inputGuard.respondConfirmation(id: activeId, approve: false, sessionId: sessionId)
                overlayManager.dismissConfirmation(confirmId: activeId, syncRender: false)
            }
            return ["ok": true, "executed": 1]
        }

        switch method {
        case "ping":
            return [
                "ok": true, "engine": "freefall-engine", "version": "0.1.0",
                "pid": ProcessInfo.processInfo.processIdentifier
            ]

        case "safety.status":
            return try toJSONObj(inputEngine.safetyStatus())

        case "safety.clear_interrupt":
            if isEOFLine {
                throw InputEngineError.interrupted("Owning client disconnected")
            }
            try inputEngine.inputGuard.clearInterrupt(sessionId: sessionId)
            return try toJSONObj(inputEngine.safetyStatus())

        case "safety.interrupt":
            let reason = try optionalString(params, "reason") ?? "Interrupted by client"
            inputEngine.inputGuard.triggerInterrupt(reason: reason)
            return try toJSONObj(inputEngine.safetyStatus())

        case "request.cancel":
            // Strictly synchronous wire-order lookup using byte-exact UTF-8 keys (#1, #8, #22)
            let lookupKey: WireKey
            let byExplicitOp: Bool
            let displayLabel: String
            if let opId = try optionalString(params, "operationId"), !opId.isEmpty {
                lookupKey = WireKey(prefix: "\(sessionId):op:", rawString: opId)
                byExplicitOp = true
                displayLabel = "\(sessionId):op:\(opId)"
            } else if let reqId = params["requestId"] {
                if let num = reqId as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                    guard let reqLex = paramLexemes["requestId"],
                        JSONNumericLexemeInspector.isCanonicalSafeIntegerLexeme(reqLex)
                    else {
                        throw RPCError(
                            code: -32602,
                            message: "request.cancel numeric 'requestId' must be an exact canonical safe integer.")
                    }
                }
                guard let rk = typedIdWireKey(reqId) else {
                    throw RPCError(
                        code: -32602, message: "request.cancel 'requestId' must be a string or canonical safe integer.")
                }
                var b = Array("\(sessionId):id:".utf8)
                b.append(contentsOf: rk.bytes)
                lookupKey = WireKey(bytes: b)
                byExplicitOp = false
                displayLabel = "\(sessionId):id:\(reqId)"
            } else {
                throw RPCError(code: -32602, message: "request.cancel requires 'operationId' or 'requestId'.")
            }
            let cancelledRegId = inputEngine.inputGuard.cancelOperation(key: lookupKey, byExplicitOpId: byExplicitOp) {
                regId in
                inputEngine.releaseOperationLocked(regId)
            }
            if let regId = cancelledRegId {
                // Immediately wake any queued waiter in this session's wire-order gate (#3)
                let gate: OrderedTicketGate? = connLock.withLock { orderedGatesBySession[sessionId] }
                gate?.cancel(registrationId: regId)
            }
            let cancelledSideEffect = cancelSideEffectToken(key: lookupKey)
            return ["ok": cancelledRegId != nil || cancelledSideEffect, "cancelled": displayLabel]

        case "confirm.respond":
            guard let approve = try requiredBool(params, "approve") else {
                throw RPCError(code: -32602, message: "confirm.respond requires boolean 'approve'.")
            }
            guard let cid = try optionalString(params, "id"),
                !cid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw RPCError(code: -32602, message: "confirm.respond requires exact non-empty confirmation 'id'.")
            }
            // Reject affirmative approvals arriving on EOF (#5)
            if isEOFLine && approve {
                throw InputEngineError.interrupted("Cannot approve confirmation after client EOF.")
            }
            let matched = inputEngine.inputGuard.respondConfirmation(id: cid, approve: approve, sessionId: sessionId)
            return ["ok": matched, "id": cid, "approved": approve]

        case "input.release":
            // Emergency release cancellation fence (#3): release ALL holds AND cancel every earlier admitted
            // (executing or queued) desktop operation so no queued hold or active drag can act after release,
            // while keeping subsequent post-release operations admissible!
            let cancelledRegIds = inputEngine.inputGuard.cancelAllActiveOperationsForEmergencyRelease {
                inputEngine.releaseAllLocked()
            }
            if !cancelledRegIds.isEmpty {
                let gates: [OrderedTicketGate] = connLock.withLock { Array(orderedGatesBySession.values) }
                for gate in gates {
                    for regId in cancelledRegIds {
                        gate.cancel(registrationId: regId)
                    }
                }
            }
            return ["ok": true]

        case "voice.status":
            return try toJSONObj(voiceEngine.status())

        case "voice.poll":
            let sinceRaw = try optionalInt(params, "sinceSeq", lexemes: paramLexemes) ?? 0
            let sinceSeq = UInt64(max(0, sinceRaw))
            let limit = try optionalInt(params, "limit", lexemes: paramLexemes) ?? 64
            let polled = voiceEngine.poll(sinceSeq: sinceSeq, limit: limit)
            return [
                "events": try toJSONObj(polled.events),
                "latestSeq": polled.latestSeq,
                "status": try toJSONObj(polled.status)
            ]

        case "voice.interpret":
            guard let transcript = try optionalString(params, "transcript") else {
                throw RPCError(code: -32602, message: "voice.interpret requires string 'transcript'.")
            }
            let modeRaw = try optionalString(params, "mode") ?? VoiceListenMode.liveReact.rawValue
            guard let mode = VoiceListenMode(rawValue: modeRaw) else {
                throw RPCError(
                    code: -32602,
                    message: "Invalid voice mode '\(modeRaw)'. Expected live_react, dictate, or transcribe_only.")
            }
            let isFinal = try optionalBool(params, "isFinal") ?? true
            let res = voiceEngine.interpret(transcript: transcript, mode: mode, isFinal: isFinal)
            return [
                "intent": try toJSONObj(res.intent),
                "interpretMs": (res.interpretMs * 1000.0).rounded() / 1000.0
            ]

        case "voice.speak":
            guard let text = try optionalString(params, "text"),
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw RPCError(code: -32602, message: "voice.speak requires non-empty string 'text'.")
            }
            let rate = try optionalDouble(params, "rate")
            voiceEngine.speaker.speak(text, rate: rate.map { Float($0) })
            return ["ok": true]

        case "voice.stop_speaking":
            voiceEngine.speaker.stopImmediately()
            return ["ok": true]

        default:
            throw RPCError(code: -32601, message: "Method not found: '\(method)'.")
        }
    }

    private func dispatchMutating(
        method: String,
        params: [String: Any],
        paramLexemes: [String: String],
        sessionId: String,
        registration reg: OperationRegistration,
        orderedGate: OrderedTicketGate,
        orderedTicket: UInt64,
        turnOK: Bool,
        id: Any?,
        hasId: Bool,
        completion: @escaping (String?) -> Void
    ) {
        // Ensure wire-order turn is ALWAYS released once this operation either enqueues onto
        // `DesktopInputEngine.execQueue` or fails pre-execution (#3).
        defer {
            orderedGate.completeTurn(ticket: orderedTicket, registrationId: reg.id)
        }

        func failBeforeExec(_ error: Error) {
            // Atomically check cancellation state, apply exact cleanup scope, and finish registration under controlLock (#4)
            let finalError = inputEngine.failRegistrationBeforeExecution(registration: reg, error: error)
            completion(formatErrorResponse(id: id, hasId: hasId, error: finalError))
        }

        guard turnOK else {
            failBeforeExec(InputEngineError.operationCancelled("Operation was cancelled"))
            return
        }

        func enqueueExec<T>(
            releaseSessionOnError: Bool = true,
            work: @escaping () throws -> T,
            onResult: @escaping (Result<T, Error>) -> Void
        ) {
            orderedGate.enterInFlightExec()
            inputEngine.runSerializedAsync(registration: reg, releaseSessionOnError: releaseSessionOnError, work: work)
            { res in
                // Enqueue reply BEFORE releasing exec-idle waiters so pipelined responses preserve exact order!
                onResult(res)
                orderedGate.leaveInFlightExec()
            }
        }

        func resolveMapper() throws -> (UInt32, CoordinateMapper, UInt64) {
            let displayId = try optionalUInt32(params, "displayId", lexemes: paramLexemes)
            let maxWidth = try optionalInt(params, "maxWidth", lexemes: paramLexemes) ?? 1440
            let (disp, mapper, dispGen) = try ScreenCaptureEngine.resolveDisplayAndMapper(
                displayId: displayId, maxWidth: maxWidth)
            return (disp.displayId, mapper, dispGen)
        }

        do {
            try inputEngine.inputGuard.checkActive(registration: reg)

            switch method {
            case "input.move":
                let (_, mapper, dispGen) = try resolveMapper()
                guard let x = try optionalDouble(params, "x"),
                    let y = try optionalDouble(params, "y")
                else {
                    throw RPCError(code: -32602, message: "input.move requires finite numeric x and y.")
                }
                let relative = try optionalBool(params, "relative") ?? false
                var speed: CursorSpeed? = nil
                if let s = try optionalString(params, "speed") {
                    guard let cs = CursorSpeed(rawValue: s) else {
                        throw RPCError(code: -32602, message: "Invalid speed '\(s)'.")
                    }
                    speed = cs
                }
                enqueueExec(work: {
                    try self.inputEngine.move(
                        x: x, y: y, relative: relative, speed: speed, mapper: mapper, displayConfigGen: dispGen,
                        registration: reg)
                }) { res in
                    switch res {
                    case .success(let moved):
                        completion(
                            hasId
                                ? self.makeResultJSON(
                                    id: id,
                                    result: ["ok": true, "position": ["x": moved.picture.x, "y": moved.picture.y]])
                                : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.click":
                let (_, mapper, dispGen) = try resolveMapper()
                let btn: MouseButtonKind
                if let bs = try optionalString(params, "button") {
                    guard let b = MouseButtonKind(rawValue: bs) else {
                        throw RPCError(
                            code: -32602, message: "Invalid button '\(bs)'. Expected left, right, or middle.")
                    }
                    btn = b
                } else {
                    btn = .left
                }
                let count = try optionalInt(params, "count", lexemes: paramLexemes) ?? 1
                let hasXKey = params.keys.contains("x")
                let hasYKey = params.keys.contains("y")
                guard hasXKey == hasYKey else {
                    throw RPCError(code: -32602, message: "input.click requires either both x and y or neither.")
                }
                let x: Double?
                let y: Double?
                if hasXKey {
                    guard let xv = try optionalDouble(params, "x", allowNull: false),
                        let yv = try optionalDouble(params, "y", allowNull: false)
                    else {
                        throw RPCError(
                            code: -32602, message: "input.click x and y must be finite numbers when provided.")
                    }
                    x = xv; y = yv
                } else {
                    x = nil; y = nil
                }
                guard count >= 1 && count <= 3 else {
                    throw RPCError(code: -32602, message: "input.click count must be 1, 2, or 3.")
                }
                enqueueExec(work: {
                    try self.inputEngine.click(
                        button: btn, count: count, x: x, y: y, mapper: mapper, displayConfigGen: dispGen,
                        registration: reg)
                }) { res in
                    switch res {
                    case .success:
                        completion(hasId ? self.makeResultJSON(id: id, result: ["ok": true]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.drag":
                let (_, mapper, dispGen) = try resolveMapper()
                guard let x1 = try optionalDouble(params, "fromX", allowNull: false),
                    let y1 = try optionalDouble(params, "fromY", allowNull: false),
                    let x2 = try optionalDouble(params, "toX", allowNull: false),
                    let y2 = try optionalDouble(params, "toY", allowNull: false)
                else {
                    throw RPCError(code: -32602, message: "input.drag requires numeric fromX, fromY, toX, toY.")
                }
                let btn: MouseButtonKind
                if let bs = try optionalString(params, "button") {
                    guard let b = MouseButtonKind(rawValue: bs) else {
                        throw RPCError(code: -32602, message: "Invalid button '\(bs)'.")
                    }
                    btn = b
                } else {
                    btn = .left
                }
                var wps: [FFPoint] = []
                if let rawWps = params["waypoints"] {
                    guard let arr = rawWps as? [[String: Any]] else {
                        throw RPCError(code: -32602, message: "waypoints must be an array of {x, y} objects.")
                    }
                    for wp in arr {
                        guard let wx = try optionalDouble(wp, "x", allowNull: false),
                            let wy = try optionalDouble(wp, "y", allowNull: false)
                        else {
                            throw RPCError(code: -32602, message: "Each waypoint must have finite numeric x and y.")
                        }
                        wps.append(FFPoint(x: wx, y: wy))
                    }
                }
                enqueueExec(work: {
                    try self.inputEngine.drag(
                        from: FFPoint(x: x1, y: y1), to: FFPoint(x: x2, y: y2), waypoints: wps, button: btn,
                        mapper: mapper, displayConfigGen: dispGen, registration: reg)
                }) { res in
                    switch res {
                    case .success:
                        completion(hasId ? self.makeResultJSON(id: id, result: ["ok": true]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.scroll":
                let (_, _, dispGen) = try resolveMapper()
                guard let dy = try optionalInt(params, "dy", allowNull: false, lexemes: paramLexemes) else {
                    throw RPCError(code: -32602, message: "input.scroll requires integer dy.")
                }
                let dx = try optionalInt(params, "dx", lexemes: paramLexemes) ?? 0
                enqueueExec(work: {
                    try self.inputEngine.scroll(dy: dy, dx: dx, displayConfigGen: dispGen, registration: reg)
                }) { res in
                    switch res {
                    case .success:
                        completion(hasId ? self.makeResultJSON(id: id, result: ["ok": true]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.key":
                guard let key = try optionalString(params, "key"), let chord = KeyMap.parseChord(key) else {
                    throw RPCError(code: -32602, message: "Invalid key or chord.")
                }
                let mode = try optionalString(params, "mode") ?? "press"
                guard mode == "press" || mode == "hold" else {
                    throw RPCError(code: -32602, message: "mode must be 'press' or 'hold'.")
                }
                enqueueExec(work: {
                    if mode == "hold" {
                        try self.inputEngine.holdKey(chord: chord, registration: reg)
                    } else {
                        try self.inputEngine.press(chord: chord, registration: reg)
                    }
                }) { res in
                    switch res {
                    case .success:
                        completion(hasId ? self.makeResultJSON(id: id, result: ["ok": true]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.type":
                guard let text = try optionalString(params, "text") else {
                    throw RPCError(code: -32602, message: "input.type requires string 'text'.")
                }
                let requireEditableFocus = try optionalBool(params, "requireEditableFocus") ?? false
                let allowUnfocused = try optionalBool(params, "allowUnfocused") ?? false
                let focusCheck: (() throws -> Void)? =
                    (requireEditableFocus && !allowUnfocused)
                    ? { try self.axEngine.assertFocusedElementEditable() }
                    : nil
                enqueueExec(work: {
                    try self.inputEngine.typeText(text, registration: reg, beforeTypeCheck: focusCheck)
                }) { res in
                    switch res {
                    case .success:
                        completion(
                            hasId ? self.makeResultJSON(id: id, result: ["ok": true, "length": text.count]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "input.hotkey":
                guard let name = try optionalString(params, "name"), let hk = SymbolicHotKeyName.parse(name) else {
                    throw RPCError(
                        code: -32602,
                        message:
                            "Unknown symbolic hotkey. Valid values: \(SymbolicHotKeyName.allCases.map(\.rawValue).joined(separator: ", "))"
                    )
                }
                enqueueExec(work: {
                    try self.inputEngine.triggerSymbolicHotKey(hk, registration: reg)
                }) { res in
                    switch res {
                    case .success:
                        completion(
                            hasId ? self.makeResultJSON(id: id, result: ["ok": true, "hotkey": hk.rawValue]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "script.run":
                guard let script = try optionalString(params, "script") else {
                    throw RPCError(code: -32602, message: "script.run requires string 'script'.")
                }
                _ = try optionalBool(params, "dryRun")
                let commands = try SkydiveCommandParser.parseScript(script)
                let explicitDisplayId = try optionalUInt32(params, "displayId", lexemes: paramLexemes)
                let requestedMaxWidth = try optionalInt(params, "maxWidth", lexemes: paramLexemes) ?? 1440
                guard requestedMaxWidth >= 64 && requestedMaxWidth <= 8192 else {
                    throw RPCError(code: -32602, message: "maxWidth must be between 64 and 8192.")
                }
                let needsDisplay = explicitDisplayId != nil || commands.contains(where: \.requiresActiveDisplay)
                let (resolvedDisplayId, mapper, dispGen): (UInt32, CoordinateMapper, UInt64)
                if needsDisplay {
                    (resolvedDisplayId, mapper, dispGen) = try resolveMapper()
                } else {
                    // Only fall back to headless mapper when zero displays are active; NEVER swallow parameter or 409 errors (#18)!
                    let (displays, gen) = try ScreenCaptureEngine.listDisplaysWithGeneration()
                    if displays.isEmpty {
                        resolvedDisplayId = 0
                        mapper = CoordinateMapper(
                            displayBounds: FFRect(x: 0, y: 0, width: 1, height: 1),
                            pictureWidth: 1,
                            pictureHeight: 1
                        )
                        dispGen = gen
                    } else {
                        (resolvedDisplayId, mapper, dispGen) = try resolveMapper()
                    }
                }
                let requireEditableFocus = try optionalBool(params, "requireEditableFocus") ?? false
                let allowUnfocused = try optionalBool(params, "allowUnfocused") ?? false
                let focusCheck: (() throws -> Void)? =
                    (requireEditableFocus && !allowUnfocused)
                    ? { try self.axEngine.assertFocusedElementEditable() }
                    : nil
                enqueueExec(work: {
                    try self.inputEngine.executeParsedCommands(
                        commands, mapper: mapper, displayId: resolvedDisplayId, displayConfigGen: dispGen,
                        registration: reg, beforeTypeCheck: focusCheck)
                }) { res in
                    switch res {
                    case .success(let executed):
                        completion(
                            hasId ? self.makeResultJSON(id: id, result: ["ok": true, "executed": executed]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "ax.action":
                guard let elementID = try optionalInt(params, "elementID", allowNull: false, lexemes: paramLexemes),
                    let action = try optionalString(params, "action")
                else {
                    throw RPCError(code: -32602, message: "ax.action requires integer elementID and string action.")
                }
                let value = try optionalString(params, "value")
                let revision = try optionalInt(params, "revision", lexemes: paramLexemes)
                let pid = try optionalPID(params, "pid", lexemes: paramLexemes)
                let scopeKey = AccessibilityEngine.scopeKey(
                    sessionId: sessionId, explicitKey: try optionalString(params, "sessionKey"))
                enqueueExec(work: {
                    try self.axEngine.performAction(
                        scopeKey: scopeKey,
                        elementID: elementID,
                        action: action,
                        value: value,
                        expectedRevision: revision,
                        expectedPID: pid,
                        preMutationAuthorize: {
                            try self.inputEngine.inputGuard.checkActive(registration: reg)
                        }
                    )
                }) { res in
                    switch res {
                    case .success(let axRes):
                        do {
                            let obj = try self.toJSONObj(axRes)
                            completion(hasId ? self.makeResultJSON(id: id, result: obj) : nil)
                        } catch {
                            completion(self.formatErrorResponse(id: id, hasId: hasId, error: error))
                        }
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "app.activate":
                guard let target = try optionalString(params, "app") else {
                    throw RPCError(
                        code: -32602, message: "app.activate requires string 'app' (name or bundle identifier).")
                }
                enqueueExec(work: {
                    try self.axEngine.activateApp(
                        nameOrBundleId: target,
                        preMutationAuthorize: {
                            try self.inputEngine.inputGuard.checkActive(registration: reg)
                        })
                }) { res in
                    switch res {
                    case .success(let act):
                        completion(
                            hasId
                                ? self.makeResultJSON(
                                    id: id, result: ["ok": act.ok, "appName": act.appName, "pid": act.pid]) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "app.open_url":
                guard let urlStr = try optionalString(params, "url") else {
                    throw RPCError(code: -32602, message: "app.open_url requires string 'url' (http:// or https://).")
                }
                let appTarget = try optionalString(params, "app")
                enqueueExec(work: {
                    try self.axEngine.openURL(
                        urlString: urlStr,
                        appName: appTarget,
                        preMutationAuthorize: {
                            try self.inputEngine.inputGuard.checkActive(registration: reg)
                        })
                }) { res in
                    switch res {
                    case .success(let opened):
                        var payload: [String: Any] = ["ok": opened.ok, "url": opened.url]
                        if let appName = opened.appName {
                            payload["appName"] = appName
                        }
                        completion(hasId ? self.makeResultJSON(id: id, result: payload) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            case "confirm.request":
                guard let rawMsg = try optionalString(params, "message") else {
                    throw RPCError(code: -32602, message: "confirm.request requires string 'message'.")
                }
                let trimmedMsg = rawMsg.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedMsg.isEmpty else {
                    throw RPCError(code: -32602, message: "confirm.request 'message' cannot be empty.")
                }
                let safeMsg = String(trimmedMsg.prefix(280))
                let timeoutMs = min(
                    120_000, max(1_000, try optionalInt(params, "timeoutMs", lexemes: paramLexemes) ?? 60_000))
                let cid = "confirm-\(UUID().uuidString.prefix(12))"
                enqueueExec(work: { () -> [String: Any] in
                    let outcome = self.inputEngine.inputGuard.awaitConfirmation(
                        id: cid,
                        registration: reg,
                        displayId: 0,
                        timeoutMs: timeoutMs,
                        message: safeMsg
                    )
                    switch outcome {
                    case .approved:
                        return ["approved": true, "id": cid]
                    case .cancelled(let reason):
                        return ["approved": false, "id": cid, "reason": reason]
                    case .timedOut:
                        return ["approved": false, "id": cid, "timedOut": true, "reason": "Approval timed out"]
                    }
                }) { res in
                    switch res {
                    case .success(let payload):
                        completion(hasId ? self.makeResultJSON(id: id, result: payload) : nil)
                    case .failure(let err):
                        completion(self.formatErrorResponse(id: id, hasId: hasId, error: err))
                    }
                }

            default:
                throw RPCError(code: -32601, message: "Method not found: '\(method)'.")
            }
        } catch {
            failBeforeExec(error)
        }
    }

    private func dispatchOrderedSideEffect(
        method: String,
        params: [String: Any],
        paramLexemes: [String: String],
        sessionId: String,
        token: CancellationToken,
        isReadOnly: Bool,
        idleOK: Bool,
        orderedGate: OrderedTicketGate,
        orderedTicket: UInt64,
        id: Any?,
        hasId: Bool,
        completion: @escaping (String?) -> Void
    ) {
        defer {
            token.clearCancelHandler()
            orderedGate.completeTurn(ticket: orderedTicket, registrationId: nil)
        }
        guard idleOK else {
            completion(
                formatErrorResponse(
                    id: id, hasId: hasId, error: InputEngineError.operationCancelled("Operation was cancelled")))
            return
        }

        do {
            if isReadOnly {
                if token.isExplicitlyCancelled {
                    throw InputEngineError.operationCancelled("Operation was cancelled")
                }
            } else {
                try token.checkAuthorized()
            }
            if method == "input.settings" {
                var newCursorSpeed: CursorSpeed? = nil
                if let s = try optionalString(params, "cursorSpeed") {
                    guard let cs = CursorSpeed(rawValue: s) else {
                        throw RPCError(code: -32602, message: "Invalid cursorSpeed '\(s)'.")
                    }
                    newCursorSpeed = cs
                }
                var newPressMs: Int? = nil
                if let v = try optionalInt(params, "pressMilliseconds", lexemes: paramLexemes) {
                    guard InputSettings.pressMsRange.contains(v) else {
                        throw RPCError(
                            code: -32602, message: "pressMilliseconds must be in \(InputSettings.pressMsRange).")
                    }
                    newPressMs = v
                }
                var newTextMs: Int? = nil
                if let v = try optionalInt(params, "textEventMilliseconds", lexemes: paramLexemes) {
                    guard InputSettings.textEventMsRange.contains(v) else {
                        throw RPCError(
                            code: -32602, message: "textEventMilliseconds must be in \(InputSettings.textEventMsRange)."
                        )
                    }
                    newTextMs = v
                }
                let newKeepBelowMenu = try optionalBool(params, "keepMouseBelowMenuBar")
                let newAvoidDock = try optionalBool(params, "avoidDock")
                var newDockHeight: Double? = nil
                if let v = try optionalDouble(params, "dockHeight") {
                    guard v.isFinite && v >= 0 && v <= 500 else {
                        throw RPCError(code: -32602, message: "dockHeight must be in 0...500.")
                    }
                    newDockHeight = v
                }
                let hasMutation =
                    newCursorSpeed != nil || newPressMs != nil || newTextMs != nil || newKeepBelowMenu != nil
                    || newAvoidDock != nil || newDockHeight != nil
                if !hasMutation {
                    let obj = try toJSONObj(inputEngine.currentSettings())
                    completion(hasId ? makeResultJSON(id: id, result: obj) : nil)
                    return
                }
                let updated = try inputEngine.applyAuthorizedSettingsPatch(
                    authorize: { try token.checkAuthorized() },
                    mutate: { cur in
                        if let cs = newCursorSpeed { cur.cursorSpeed = cs }
                        if let v = newPressMs { cur.pressMilliseconds = v }
                        if let v = newTextMs { cur.textEventMilliseconds = v }
                        if let v = newKeepBelowMenu { cur.keepMouseBelowMenuBar = v }
                        if let v = newAvoidDock { cur.avoidDock = v }
                        if let v = newDockHeight { cur.dockHeight = v }
                    }
                )
                let obj = try toJSONObj(updated)
                completion(hasId ? makeResultJSON(id: id, result: obj) : nil)
                return
            }

            // Ordered overlay mutations (`overlay.draw`, `overlay.draw_dsl`, `overlay.clear`) (#8, #10)
            let resultAny = try dispatchNonMutating(
                method: method, params: params, paramLexemes: paramLexemes, sessionId: sessionId, token: token)
            completion(hasId ? makeResultJSON(id: id, result: resultAny) : nil)
        } catch {
            completion(formatErrorResponse(id: id, hasId: hasId, error: error))
        }
    }

    private func dispatchAsyncCapture(params: [String: Any], paramLexemes: [String: String], token: CancellationToken)
        async throws -> Any
    {
        let displayId = try optionalUInt32(params, "displayId", lexemes: paramLexemes)
        let maxWidth = try optionalInt(params, "maxWidth", lexemes: paramLexemes) ?? 1440
        let format = try optionalString(params, "format") ?? "jpeg"
        let quality = try optionalDouble(params, "quality") ?? 0.82
        let excludeOverlay = try optionalBool(params, "excludeOverlay") ?? true
        let requireFresh = try optionalBool(params, "requireFresh") ?? false
        let rawMinSeq = try optionalInt(params, "minFrameSequence", lexemes: paramLexemes) ?? 0
        guard rawMinSeq >= 0 else {
            throw RPCError(code: -32602, message: "minFrameSequence must be nonnegative.")
        }
        let minFrameSeq = UInt64(rawMinSeq)
        let maxAllowedSeq = ScreenCaptureEngine.currentFrameSequence() &+ 1
        guard minFrameSeq <= 9_007_199_254_740_991 && minFrameSeq <= maxAllowedSeq else {
            throw RPCError(
                code: -32602,
                message: "minFrameSequence (\(minFrameSeq)) exceeds current frame sequence horizon (\(maxAllowedSeq)).")
        }
        let maxFrameAgeMs = try optionalDouble(params, "maxFrameAgeMs") ?? 250.0
        let outputPath = try optionalString(params, "outputPath")

        var region: FFRect? = nil
        if let rawRegion = params["region"] {
            guard let r = rawRegion as? [String: Any],
                let rx = try optionalDouble(r, "x"),
                let ry = try optionalDouble(r, "y"),
                let rw = try optionalDouble(r, "width"),
                let rh = try optionalDouble(r, "height")
            else {
                throw RPCError(
                    code: -32602, message: "region must be an object with finite numeric x, y, width, height.")
            }
            region = FFRect(x: rx, y: ry, width: rw, height: rh)
        }

        let isFileWrite = (outputPath != nil && !(outputPath?.isEmpty ?? true))
        let overlayMgr = self.overlayManager
        let res = try await ScreenCaptureEngine.capture(
            displayId: displayId,
            maxWidth: maxWidth,
            format: format,
            quality: quality,
            excludeOverlay: excludeOverlay,
            isOverlayPresent: { overlayMgr.hasActiveOverlayWindows },
            requireFresh: requireFresh,
            minFrameSequence: minFrameSeq,
            maxFrameAgeMs: maxFrameAgeMs,
            outputPath: outputPath,
            region: region,
            preFileWriteAuthorize: {
                if isFileWrite {
                    try token.checkAuthorized()
                } else if token.isExplicitlyCancelled {
                    throw InputEngineError.operationCancelled("Operation was cancelled")
                }
            }
        )
        return try toJSONObj(res)
    }

    private func dispatchNonMutating(
        method: String,
        params: [String: Any],
        paramLexemes: [String: String],
        sessionId: String,
        token: CancellationToken
    ) throws -> Any {
        func resolveMapper() throws -> (UInt32, CoordinateMapper) {
            let displayId = try optionalUInt32(params, "displayId", lexemes: paramLexemes)
            let maxWidth = try optionalInt(params, "maxWidth", lexemes: paramLexemes) ?? 1440
            let (disp, mapper, _) = try ScreenCaptureEngine.resolveDisplayAndMapper(
                displayId: displayId, maxWidth: maxWidth)
            return (disp.displayId, mapper)
        }

        switch method {
        case "shutdown":
            try token.checkAuthorized()
            stopUnixSocket()
            inputEngine.quiesceAndReleaseAllForShutdown()
            let shutdownCallback = self.onShutdown
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.inputEngine.releaseAll()
                if let shutdownCallback {
                    shutdownCallback()
                } else {
                    exit(0)
                }
            }
            return ["ok": true]

        case "permissions.status":
            let prompt = try optionalBool(params, "prompt") ?? false
            let report = try PermissionsChecker.status(
                prompt: prompt,
                prePromptAuthorize: prompt ? { try token.checkAuthorized() } : nil
            )
            return try toJSONObj(report)

        case "screen.list_displays":
            return try toJSONObj(try ScreenCaptureEngine.listDisplays())

        case "screen.list_windows":
            let onScreenOnly = try optionalBool(params, "onScreenOnly") ?? true
            return try toJSONObj(ScreenCaptureEngine.listWindows(onScreenOnly: onScreenOnly))

        case "input.settings":
            // EOF fieldless query is strictly read-only (non-EOF reads & writes run via `dispatchOrderedSideEffect`) (#8, #9)
            return try toJSONObj(inputEngine.currentSettings())

        case "script.run":
            guard let script = try optionalString(params, "script") else {
                throw RPCError(code: -32602, message: "script.run requires string 'script'.")
            }
            let parsed = try SkydiveCommandParser.parseScript(script)
            return ["ok": true, "dryRun": true, "commandCount": parsed.count]

        case "overlay.draw_dsl":
            guard let script = try optionalString(params, "script") else {
                throw RPCError(code: -32602, message: "overlay.draw_dsl requires string 'script'.")
            }
            let commands = try SkydiveCommandParser.parseScript(script)
            for cmd in commands {
                guard cmd.isDrawingOnly else {
                    throw RPCError(
                        code: -32602, message: "overlay.draw_dsl only accepts drawing or clear_annotations commands.")
                }
                if case .draw(let ann) = cmd, ann.id.hasPrefix(DrawingOverlayManager.reservedConfirmationPrefix) {
                    throw RPCError(
                        code: -32602,
                        message:
                            "Annotation ID prefix '\(DrawingOverlayManager.reservedConfirmationPrefix)' is reserved for confirmation prompts."
                    )
                }
            }
            let (resolvedDisplayId, mapper) = try resolveMapper()
            let syncRender = try optionalBool(params, "syncRender") ?? false
            try token.checkAuthorized()
            var batchOps: [OverlayBatchOp] = []
            for cmd in commands {
                switch cmd {
                case .draw(var ann):
                    ann.displayId = resolvedDisplayId
                    ann.pictureWidth = mapper.pictureWidth
                    ann.pictureHeight = mapper.pictureHeight
                    try ann.validate()
                    batchOps.append(.upsert(ann))
                case .clearAnnotations(let id):
                    batchOps.append(.clear(id))
                default:
                    break
                }
            }
            try token.checkAuthorized()
            let batchResult = try overlayManager.applyBatch(batchOps, syncRender: syncRender)
            return ["ok": true, "ids": batchResult.ids, "renderedGeneration": batchResult.renderedGeneration]

        case "overlay.draw":
            let (resolvedDisplayId, mapper) = try resolveMapper()
            let ann = try parseAnnotationParams(params, displayId: resolvedDisplayId, mapper: mapper)
            if ann.id.hasPrefix(DrawingOverlayManager.reservedConfirmationPrefix) {
                throw RPCError(
                    code: -32602,
                    message:
                        "Annotation ID prefix '\(DrawingOverlayManager.reservedConfirmationPrefix)' is reserved for confirmation prompts."
                )
            }
            try ann.validate()
            let syncRender = try optionalBool(params, "syncRender") ?? false
            try token.checkAuthorized()
            let gen = try overlayManager.upsert(annotation: ann, syncRender: syncRender)
            return ["ok": true, "id": ann.id, "kind": ann.kind.rawValue, "renderedGeneration": gen]

        case "overlay.clear":
            let id = try optionalString(params, "id")
            if let s = id, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw RPCError(code: -32602, message: "overlay.clear 'id' cannot be empty (omit 'id' to clear all).")
            }
            let syncRender = try optionalBool(params, "syncRender") ?? false
            try token.checkAuthorized()
            let gen = try overlayManager.clear(id: id, syncRender: syncRender)
            return ["ok": true, "cleared": id ?? "all", "renderedGeneration": gen]

        case "overlay.list":
            return try toJSONObj(overlayManager.listAnnotations())

        case "ax.snapshot":
            let (_, mapper) = try resolveMapper()
            let appName = try optionalString(params, "appName")
            let pid = try optionalPID(params, "pid", lexemes: paramLexemes)
            let maxDepth = min(32, max(1, try optionalInt(params, "maxDepth", lexemes: paramLexemes) ?? 14))
            let maxElements = min(2000, max(1, try optionalInt(params, "maxElements", lexemes: paramLexemes) ?? 350))
            let diffOnly = try optionalBool(params, "diffOnly") ?? false
            let enableAX = try optionalBool(params, "enableAccessibility") ?? true
            let scopeKey = AccessibilityEngine.scopeKey(
                sessionId: sessionId, explicitKey: try optionalString(params, "sessionKey"))
            let snap = try axEngine.snapshot(
                scopeKey: scopeKey,
                appName: appName,
                pid: pid,
                maxDepth: maxDepth,
                maxElements: maxElements,
                diffOnly: diffOnly,
                enableAccessibility: enableAX,
                mapper: mapper,
                preMutationAuthorize: { try token.checkAuthorized() },
                isRequestCancelled: { token.isExplicitlyCancelled },
                isSessionRevoked: { token.session.isRevoked }
            )
            return try toJSONObj(snap)

        case "bench.ax_pipeline":
            let nodeCount = min(10_000, max(50, try optionalInt(params, "nodeCount", lexemes: paramLexemes) ?? 2000))
            let iterations = min(200, max(1, try optionalInt(params, "iterations", lexemes: paramLexemes) ?? 50))
            return try runAXBenchmark(targetRawNodes: nodeCount, iterations: iterations)

        case "voice.warmup":
            let locale = try optionalString(params, "locale") ?? "en_US"
            return try awaitBlocking {
                try await self.voiceEngine.warmup(locale: locale)
            }

        case "voice.start":
            let modeRaw = try optionalString(params, "mode") ?? VoiceListenMode.liveReact.rawValue
            guard let mode = VoiceListenMode(rawValue: modeRaw) else {
                throw RPCError(
                    code: -32602,
                    message: "Invalid voice mode '\(modeRaw)'. Expected live_react, dictate, or transcribe_only.")
            }
            let locale = try optionalString(params, "locale") ?? "en_US"
            let autoEndpointMs = try optionalInt(params, "autoEndpointMs", lexemes: paramLexemes) ?? 700
            let partialReact = try optionalBool(params, "partialReact") ?? true
            let continuous = try optionalBool(params, "continuous") ?? true
            let spokenFeedback = try optionalBool(params, "spokenFeedback") ?? false
            let speculative = try optionalBool(params, "speculativeFirstPartial") ?? true
            let opts = VoiceStartOptions(
                mode: mode,
                locale: locale,
                autoEndpointMs: autoEndpointMs,
                partialReact: partialReact,
                continuous: continuous,
                spokenFeedback: spokenFeedback,
                speculativeFirstPartial: speculative
            )
            let snap: VoiceStatusSnapshot = try awaitBlocking {
                try await self.voiceEngine.start(options: opts)
            }
            return try toJSONObj(snap)

        case "voice.set_mode":
            guard let modeRaw = try optionalString(params, "mode"), let mode = VoiceListenMode(rawValue: modeRaw) else {
                throw RPCError(
                    code: -32602,
                    message: "voice.set_mode requires 'mode' in live_react, dictate, or transcribe_only.")
            }
            return try toJSONObj(voiceEngine.setMode(mode))

        case "voice.stop":
            let finalize = try optionalBool(params, "finalize") ?? true
            let snap: VoiceStatusSnapshot = try awaitBlocking {
                await self.voiceEngine.stop(finalize: finalize)
            }
            return try toJSONObj(snap)

        case "voice.inject_wav":
            guard let wavPath = try optionalString(params, "wavPath"), !wavPath.isEmpty else {
                throw RPCError(code: -32602, message: "voice.inject_wav requires string 'wavPath'.")
            }
            let modeRaw = try optionalString(params, "mode") ?? VoiceListenMode.transcribeOnly.rawValue
            guard let mode = VoiceListenMode(rawValue: modeRaw) else {
                throw RPCError(
                    code: -32602,
                    message: "Invalid voice mode '\(modeRaw)'. Expected live_react, dictate, or transcribe_only.")
            }
            let locale = try optionalString(params, "locale") ?? "en_US"
            let autoEndpointMs = try optionalInt(params, "autoEndpointMs", lexemes: paramLexemes) ?? 700
            let partialReact = try optionalBool(params, "partialReact") ?? true
            let continuous = try optionalBool(params, "continuous") ?? true
            let spokenFeedback = try optionalBool(params, "spokenFeedback") ?? false
            let speculative = try optionalBool(params, "speculativeFirstPartial") ?? true
            let chunkMs = try optionalDouble(params, "chunkMs") ?? 20.0
            let trailingSilenceMs = try optionalInt(params, "trailingSilenceMs", lexemes: paramLexemes) ?? 1100
            let opts = VoiceStartOptions(
                mode: mode,
                locale: locale,
                autoEndpointMs: autoEndpointMs,
                partialReact: partialReact,
                continuous: continuous,
                spokenFeedback: spokenFeedback,
                speculativeFirstPartial: speculative
            )
            let snap: VoiceStatusSnapshot = try awaitBlocking {
                try await self.voiceEngine.injectWav(
                    wavPath: wavPath,
                    options: opts,
                    chunkMs: chunkMs,
                    trailingSilenceMs: trailingSilenceMs
                )
            }
            return try toJSONObj(snap)

        case "bench.voice_warm_start":
            let iterations = min(20, max(1, try optionalInt(params, "iterations", lexemes: paramLexemes) ?? 5))
            let locale = try optionalString(params, "locale") ?? "en_US"
            let samples: [Double] = try awaitBlocking {
                try await self.voiceEngine.benchmarkWarmStart(iterations: iterations, localeId: locale)
            }
            return ["ok": true, "samplesMs": samples]

        case "bench.voice_clip":
            guard let wavPath = try optionalString(params, "wavPath"), !wavPath.isEmpty else {
                throw RPCError(code: -32602, message: "bench.voice_clip requires string 'wavPath'.")
            }
            let clipName = try optionalString(params, "clipName") ?? URL(fileURLWithPath: wavPath).lastPathComponent
            let executeReflex = try optionalBool(params, "executeReflex") ?? false
            let speculative = try optionalBool(params, "speculativeFirstPartial") ?? true
            let chunkMs = try optionalDouble(params, "chunkMs") ?? 20.0
            let locale = try optionalString(params, "locale") ?? "en_US"
            let res: VoiceBenchmarkClipResult = try awaitBlocking {
                try await self.voiceEngine.benchmarkClip(
                    wavPath: wavPath,
                    clipName: clipName,
                    executeReflex: executeReflex,
                    speculativeFirstPartial: speculative,
                    chunkMs: chunkMs,
                    localeId: locale
                )
            }
            return try toJSONObj(res)

        case "bench.voice_interpret":
            let iterations = min(5000, max(10, try optionalInt(params, "iterations", lexemes: paramLexemes) ?? 500))
            return runVoiceInterpretBenchmark(iterations: iterations)

        default:
            throw RPCError(code: -32601, message: "Method not found: '\(method)'.")
        }
    }

    private func awaitBlocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = NSLock()
        var out: Result<T, Error>?
        Task.detached(priority: .userInitiated) {
            do {
                let val = try await body()
                box.withLock { out = .success(val) }
            } catch {
                box.withLock { out = .failure(error) }
            }
            sem.signal()
        }
        sem.wait()
        let finalRes = box.withLock { out! }
        return try finalRes.get()
    }

    private func runVoiceInterpretBenchmark(iterations: Int) -> [String: Any] {
        let corpus: [(String, VoiceListenMode, Bool)] = [
            ("Stop!", .liveReact, false),
            ("Scroll down a lot", .liveReact, true),
            ("Open Safari", .liveReact, true),
            ("Click the Export button", .liveReact, true),
            ("Clear annotations", .liveReact, true),
            ("Type hello world", .liveReact, true),
            ("Undo", .liveReact, true),
            ("Highlight here", .liveReact, true),
            ("Open Notes and summarize today's checklist", .liveReact, true),
            ("Delete all files on my desktop", .liveReact, true)
        ]
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for i in 0..<iterations {
            let item = corpus[i % corpus.count]
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = VoiceInterpreter.interpret(
                transcript: item.0, mode: item.1, isFinal: item.2, hasPendingConfirmation: false, isGoalRunning: true)
            let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            samples.append(dt)
        }
        samples.sort()
        let p50 = samples[samples.count / 2]
        let p95 = samples[min(samples.count - 1, Int(Double(samples.count) * 0.95))]
        let maxV = samples.last ?? 0
        return [
            "ok": true,
            "iterations": iterations,
            "p50Ms": (p50 * 1000.0).rounded() / 1000.0,
            "p95Ms": (p95 * 1000.0).rounded() / 1000.0,
            "maxMs": (maxV * 1000.0).rounded() / 1000.0
        ]
    }

    private func runAXBenchmark(targetRawNodes: Int, iterations: Int) throws -> [String: Any] {
        var children: [RawAXNode] = []
        var totalRaw = 1
        var groupIdx = 0
        while totalRaw < targetRawNodes {
            let gPath = [groupIdx]
            let subChildren: [RawAXNode] = [
                RawAXNode(role: "AXGroup", enabled: false, sourcePath: gPath + [0]),
                RawAXNode(
                    role: "AXGroup",
                    children: [
                        RawAXNode(
                            role: "AXGroup",
                            children: [
                                RawAXNode(
                                    role: "AXButton",
                                    title: "Action \(groupIdx)",
                                    identifier: "btn-\(groupIdx)",
                                    actions: ["AXPress"],
                                    frame: FFRect(
                                        x: Double((groupIdx % 10) * 120), y: Double((groupIdx / 10) * 40), width: 100,
                                        height: 30),
                                    sourcePath: gPath + [1, 0, 0]
                                )
                            ], sourcePath: gPath + [1, 0])
                    ], sourcePath: gPath + [1]),
                RawAXNode(
                    role: "AXStaticText", title: "Label", frame: FFRect(x: 10, y: 10, width: 40, height: 14),
                    sourcePath: gPath + [2]),
                RawAXNode(
                    role: "AXStaticText", title: "#\(groupIdx)", frame: FFRect(x: 52, y: 10, width: 30, height: 14),
                    sourcePath: gPath + [3]),
                RawAXNode(
                    role: "AXGroup",
                    children: [
                        RawAXNode(role: "AXGeneric", sourcePath: gPath + [4, 0])
                    ], sourcePath: gPath + [4])
            ]
            children.append(RawAXNode(role: "AXGroup", children: subChildren, sourcePath: gPath))
            totalRaw += 9
            groupIdx += 1
        }
        let rawTree1 = RawAXNode(
            role: "AXWindow", title: "Benchmark Electron App", identifier: "win-root", children: children,
            sourcePath: [])
        var rawTree2 = rawTree1
        if !rawTree2.children.isEmpty {
            rawTree2.children[0].children[1].children[0].children[0].title = "Updated Action 0"
            rawTree2.children.append(
                RawAXNode(role: "AXCheckBox", title: "New Toggle", identifier: "chk-new", sourcePath: [groupIdx]))
        }
        let actualRawCount = rawTree2.totalNodeCount

        var transformMs: [Double] = []
        var diffMs: [Double] = []
        var renderedCount = 0
        var lastDiffs: [AXDiffEntry] = []

        let baseline = AXTreeTransform.render(rawTree1, revision: 1, maxElements: nil)
        for i in 0..<iterations {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let rendered = AXTreeTransform.render(rawTree2, revision: i + 2, maxElements: nil, previous: baseline)
            let t1 = DispatchTime.now().uptimeNanoseconds
            let diffs = AXTreeTransform.diff(previous: baseline, current: rendered)
            let t2 = DispatchTime.now().uptimeNanoseconds
            transformMs.append(Double(t1 - t0) / 1_000_000.0)
            diffMs.append(Double(t2 - t1) / 1_000_000.0)
            renderedCount = rendered.elements.count
            lastDiffs = diffs
        }
        transformMs.sort()
        diffMs.sort()
        let p50Idx = transformMs.count / 2
        let p95Idx = min(transformMs.count - 1, Int(Double(transformMs.count) * 0.95))
        let reductionPct = (1.0 - Double(renderedCount) / Double(max(1, actualRawCount))) * 100.0

        return [
            "rawNodeCount": actualRawCount,
            "renderedNodeCount": renderedCount,
            "nodeReductionPct": (reductionPct * 100).rounded() / 100,
            "diffCount": lastDiffs.count,
            "diffs": try toJSONObj(lastDiffs),
            "iterations": iterations,
            "transformP50Ms": (transformMs[p50Idx] * 1000).rounded() / 1000,
            "transformP95Ms": (transformMs[p95Idx] * 1000).rounded() / 1000,
            "diffP50Ms": (diffMs[p50Idx] * 1000).rounded() / 1000,
            "diffP95Ms": (diffMs[p95Idx] * 1000).rounded() / 1000
        ]
    }

    private func parseAnnotationParams(_ params: [String: Any], displayId: UInt32, mapper: CoordinateMapper) throws
        -> OverlayAnnotation
    {
        guard let kindStr = try optionalString(params, "kind"),
            let kind = DrawingKind(rawValue: kindStr.lowercased())
        else {
            throw RPCError(code: -32602, message: "Invalid or missing annotation 'kind'.")
        }
        let id = try optionalString(params, "id") ?? "ann-\(UUID().uuidString.prefix(8))"
        var pts: [FFPoint] = []
        if let rawPts = params["points"] {
            guard let arr = rawPts as? [[String: Any]] else {
                throw RPCError(code: -32602, message: "'points' must be an array of {x, y} objects.")
            }
            for p in arr {
                guard let x = try optionalDouble(p, "x", allowNull: false),
                    let y = try optionalDouble(p, "y", allowNull: false)
                else {
                    throw RPCError(code: -32602, message: "Each point in 'points' requires finite numeric x and y.")
                }
                pts.append(FFPoint(x: x, y: y))
            }
        } else if params.keys.contains("x1") || params.keys.contains("y1") || params.keys.contains("x2")
            || params.keys.contains("y2")
        {
            guard let x1 = try optionalDouble(params, "x1", allowNull: false),
                let y1 = try optionalDouble(params, "y1", allowNull: false),
                let x2 = try optionalDouble(params, "x2", allowNull: false),
                let y2 = try optionalDouble(params, "y2", allowNull: false)
            else {
                throw RPCError(code: -32602, message: "Box/line annotations require finite numeric x1, y1, x2, y2.")
            }
            pts = [FFPoint(x: x1, y: y1), FFPoint(x: x2, y: y2)]
        } else if params.keys.contains("x") || params.keys.contains("y") {
            guard let x = try optionalDouble(params, "x", allowNull: false),
                let y = try optionalDouble(params, "y", allowNull: false)
            else {
                throw RPCError(code: -32602, message: "Point annotation requires finite numeric x and y.")
            }
            pts = [FFPoint(x: x, y: y)]
        }

        let color = try parseOptionalColor(params, "color")
        let explicitStroke = try parseOptionalColor(params, "stroke")
        let explicitFill = try parseOptionalColor(params, "fill") ?? parseOptionalColor(params, "tint")
        let width = try optionalDouble(params, "width") ?? 3.5
        let radius = try optionalDouble(params, "radius")
        let startAngle = try optionalDouble(params, "startAngle")
        let endAngle = try optionalDouble(params, "endAngle")
        let text = try optionalString(params, "text")
        var style: LabelTextStyle? = nil
        if let s = try optionalString(params, "style") {
            guard let parsed = LabelTextStyle.allCases.first(where: { $0.rawValue.lowercased() == s.lowercased() })
            else {
                throw RPCError(code: -32602, message: "Invalid label text style '\(s)'.")
            }
            style = parsed
        }
        let fontSize = try optionalDouble(params, "fontSize")
        let fontName = try optionalString(params, "fontName")
        let emphasized = try optionalBool(params, "emphasized") ?? false
        let cornerRadius = try optionalDouble(params, "cornerRadius")
        let inkTool = try optionalString(params, "tool")

        let finalStroke: FFColor?
        let finalFill: FFColor?
        switch kind {
        case .fill:
            finalStroke = explicitStroke
            finalFill = explicitFill ?? color ?? FFColor(r: 0.16, g: 0.56, b: 1.0, a: 0.25)
        case .platter:
            finalStroke = explicitStroke
            finalFill = explicitFill ?? color ?? FFColor(r: 0.12, g: 0.14, b: 0.18, a: 0.72)
        case .label:
            finalStroke = explicitStroke ?? color ?? .white
            finalFill = explicitFill ?? FFColor(r: 0.1, g: 0.1, b: 0.14, a: 0.86)
        default:
            finalStroke = explicitStroke ?? color ?? .accentRed
            finalFill = explicitFill
        }

        return OverlayAnnotation(
            id: id,
            kind: kind,
            displayId: displayId,
            points: pts,
            radius: radius,
            startAngle: startAngle,
            endAngle: endAngle,
            strokeColor: finalStroke,
            fillColor: finalFill,
            lineWidth: width,
            text: text,
            textStyle: style,
            fontSize: fontSize,
            fontName: fontName,
            emphasized: emphasized,
            cornerRadius: cornerRadius,
            inkTool: inkTool,
            pictureWidth: mapper.pictureWidth,
            pictureHeight: mapper.pictureHeight
        )
    }

    // MARK: - Strict Type-Checked Parameter Extractors

    private func parseOptionalColor(_ params: [String: Any], _ key: String) throws -> FFColor? {
        guard let str = try optionalString(params, key) else { return nil }
        guard let parsed = FFColor.parse(str) else {
            throw RPCError(code: -32602, message: "Invalid color value for '\(key)'.")
        }
        return parsed
    }

    private func optionalString(_ params: [String: Any], _ key: String) throws -> String? {
        guard let raw = params[key] else { return nil }
        if raw is NSNull {
            throw RPCError(code: -32602, message: "Parameter '\(key)' cannot be null (omit if unused).")
        }
        guard let s = raw as? String else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be a string.")
        }
        return s
    }

    private func optionalBool(_ params: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = params[key] else { return nil }
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be a boolean.")
        }
        return num.boolValue
    }

    private func requiredBool(_ params: [String: Any], _ key: String) throws -> Bool? {
        guard params.keys.contains(key) else { return nil }
        return try optionalBool(params, key)
    }

    private func optionalInt(
        _ params: [String: Any],
        _ key: String,
        allowNull: Bool = false,
        lexemes: [String: String]? = nil
    ) throws -> Int? {
        guard let raw = params[key] else { return nil }
        if raw is NSNull {
            if allowNull { return nil }
            throw RPCError(code: -32602, message: "Parameter '\(key)' cannot be null.")
        }
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be an integer.")
        }
        if let lexMap = lexemes {
            guard let lex = lexMap[key] else {
                throw RPCError(
                    code: -32602,
                    message: "Parameter '\(key)' numeric lexeme could not be verified as an exact canonical integer.")
            }
            guard JSONNumericLexemeInspector.isCanonicalSafeIntegerLexeme(lex) else {
                throw RPCError(code: -32602, message: "Parameter '\(key)' must be an exact canonical integer.")
            }
            guard let exact = Int(lex) else {
                throw RPCError(code: -32602, message: "Parameter '\(key)' must be an exact representable integer.")
            }
            return exact
        }
        let d = num.doubleValue
        guard d.isFinite, let exact = Int(exactly: d) else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be an exact representable integer.")
        }
        return exact
    }

    private func optionalPID(_ params: [String: Any], _ key: String, lexemes: [String: String]? = nil) throws -> Int32?
    {
        guard let v = try optionalInt(params, key, lexemes: lexemes) else { return nil }
        guard v >= 1 && v <= Int(Int32.max) else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be a valid positive PID (1...\(Int32.max)).")
        }
        return Int32(v)
    }

    private func optionalUInt32(_ params: [String: Any], _ key: String, lexemes: [String: String]? = nil) throws
        -> UInt32?
    {
        guard let v = try optionalInt(params, key, lexemes: lexemes) else { return nil }
        guard v >= 0 && v <= Int(UInt32.max) else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be a valid UInt32.")
        }
        return UInt32(v)
    }

    private func optionalDouble(_ params: [String: Any], _ key: String, allowNull: Bool = false) throws -> Double? {
        guard let raw = params[key] else { return nil }
        if raw is NSNull {
            if allowNull { return nil }
            throw RPCError(code: -32602, message: "Parameter '\(key)' cannot be null.")
        }
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be a number.")
        }
        let d = num.doubleValue
        guard d.isFinite else {
            throw RPCError(code: -32602, message: "Parameter '\(key)' must be finite.")
        }
        return d
    }

    private func toJSONObj<T: Encodable>(_ value: T) throws -> Any {
        let data = try encoder.encode(value)
        return try JSONSerialization.jsonObject(with: data)
    }

    private func makeResultJSON(id: Any?, result: Any) -> String {
        let dict: [String: Any] = ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
            let s = String(data: data, encoding: .utf8)
        else {
            return "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Serialization error\"}}"
        }
        return s
    }

    private func makeErrorJSON(id: Any?, code: Int, message: String, data: [String: Any]? = nil) -> String {
        var errObj: [String: Any] = ["code": code, "message": message]
        if let extra = data {
            errObj["data"] = extra
        }
        let dict: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": errObj
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
            let s = String(data: data, encoding: .utf8)
        else {
            return
                "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Error serialization failed\"}}"
        }
        return s
    }
}
