import AppKit
import Darwin
import Foundation

/// Public host wrapper that owns the native Freefall engine runtime (`InputGuard`,
/// `DrawingOverlayManager`, `DesktopInputEngine`, `AccessibilityEngine`, and `RPCServer`).
/// Used both by the standalone `freefall-engine` CLI binary and in-process by `Freefall.app`
/// so macOS TCC permissions granted to `Freefall.app` (`dev.freefall.app`) directly apply to
/// `ScreenCaptureKit`, `AXUIElement`, and `CGEventTap` without any responsible-process mismatch.
public final class FreefallEngineHost {
    private let inputGuard: InputGuard
    private let overlayManager: DrawingOverlayManager
    private let inputEngine: DesktopInputEngine
    private let axEngine: AccessibilityEngine
    public let voiceEngine: VoiceEngine
    private let server: RPCServer
    private let stateLock = NSLock()
    private var _isRunning = false

    public var isRunning: Bool {
        stateLock.withLock { _isRunning }
    }

    public init(onExternalShutdown: (() -> Void)? = nil) {
        ScreenCaptureEngine.installDisplayChangeObserver()

        let guardObj = InputGuard()
        let overlay = DrawingOverlayManager()
        let input = DesktopInputEngine(inputGuard: guardObj)
        input.overlayManager = overlay
        let ax = AccessibilityEngine()
        let voice = VoiceEngine(
            inputEngine: input,
            overlayManager: overlay,
            axEngine: ax,
            inputGuard: guardObj
        )

        ScreenCaptureEngine.onDisplayConfigChanged = { [weak guardObj] _ in
            guardObj?.cancelAllPendingConfirmations(
                reason: "Display configuration or geometry changed while confirmation was pending"
            )
        }
        overlay.onDisplayDisconnected = { [weak guardObj] displayId in
            guardObj?.cancelConfirmationForDisplay(displayId)
        }
        overlay.onConfirmationPresentationLost = { [weak guardObj] confirmId, reason in
            guardObj?.cancelConfirmationById(confirmId, reason: reason)
        }

        guardObj.setQueuedAbortHandler { [weak input] regId, err in
            input?.takeQueuedAbortLocked(regId: regId, error: err)
        }
        guardObj.start { [weak input] in
            input?.releaseAllLocked()
        }

        let rpc = RPCServer(
            inputEngine: input,
            overlayManager: overlay,
            axEngine: ax,
            voiceEngine: voice
        )
        self.inputGuard = guardObj
        self.overlayManager = overlay
        self.inputEngine = input
        self.axEngine = ax
        self.voiceEngine = voice
        self.server = rpc

        if let onExternalShutdown {
            rpc.onShutdown = { [weak self] in
                self?.stateLock.withLock { self?._isRunning = false }
                onExternalShutdown()
            }
        }
    }

    public func startStdioLoop() {
        stateLock.withLock { _isRunning = true }
        server.startStdioLoop()
    }

    public func startUnixSocket(path: String) throws {
        try server.startUnixSocket(path: path)
        stateLock.withLock { _isRunning = true }
    }

    public func stop() {
        let shouldStop = stateLock.withLock { () -> Bool in
            let was = _isRunning
            _isRunning = false
            return was
        }
        voiceEngine.stopForShutdown()
        server.stopUnixSocket()
        if shouldStop {
            inputEngine.quiesceAndReleaseAllForShutdown()
            inputEngine.releaseAll()
            _ = try? overlayManager.clear(id: nil)
        }
    }

    public func quiesceAndReleaseAllForShutdown() {
        stateLock.withLock { _isRunning = false }
        voiceEngine.stopForShutdown()
        server.stopUnixSocket()
        inputEngine.quiesceAndReleaseAllForShutdown()
    }
}
