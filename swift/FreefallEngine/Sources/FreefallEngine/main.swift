import Foundation
import AppKit
import Darwin

// Ignore SIGPIPE process-wide so disconnected Unix socket readers never kill the daemon.
signal(SIGPIPE, SIG_IGN)

let args = Array(CommandLine.arguments.dropFirst())
let useStdio = args.contains("--stdio")
var socketPath = NSHomeDirectory() + "/.freefall/engine.sock"
if let idx = args.firstIndex(of: "--socket"), idx + 1 < args.count {
    socketPath = args[idx + 1]
}

// Run as an accessory macOS app: supports AppKit overlay windows without appearing in the Dock.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

ScreenCaptureEngine.installDisplayChangeObserver()

let inputGuard = InputGuard()
let overlayManager = DrawingOverlayManager()
let inputEngine = DesktopInputEngine(inputGuard: inputGuard)
inputEngine.overlayManager = overlayManager
let axEngine = AccessibilityEngine()

// Cancel any pending confirmation if its target display disconnects, geometry changes, or presentation is lost (#4)
ScreenCaptureEngine.onDisplayConfigChanged = { _ in
    inputGuard.cancelAllPendingConfirmations(reason: "Display configuration or geometry changed while confirmation was pending")
}
overlayManager.onDisplayDisconnected = { displayId in
    inputGuard.cancelConfirmationForDisplay(displayId)
}
overlayManager.onConfirmationPresentationLost = { confirmId, reason in
    inputGuard.cancelConfirmationById(confirmId, reason: reason)
}

// Atomic emergency release & immediate queued-cancellation settlement callbacks (invoked under `inputGuard.controlLock`)
inputGuard.setQueuedAbortHandler { regId, err in
    inputEngine.takeQueuedAbortLocked(regId: regId, error: err)
}
inputGuard.start {
    inputEngine.releaseAllLocked()
}

// Install clean termination signal handlers that permanently latch shutdown, quiesce execQueue, and release all holds.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInteractive))
sigIntSrc.setEventHandler {
    inputEngine.quiesceAndReleaseAllForShutdown()
    exit(0)
}
sigIntSrc.resume()
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInteractive))
sigTermSrc.setEventHandler {
    inputEngine.quiesceAndReleaseAllForShutdown()
    exit(0)
}
sigTermSrc.resume()

let server = RPCServer(
    inputEngine: inputEngine,
    overlayManager: overlayManager,
    axEngine: axEngine
)

if useStdio {
    server.startStdioLoop()
} else {
    do {
        try server.startUnixSocket(path: socketPath)
        let readyMsg = "{\"status\":\"ready\",\"socket\":\"\(socketPath)\",\"pid\":\(ProcessInfo.processInfo.processIdentifier)}\n"
        if let data = readyMsg.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    } catch {
        let errMsg = "freefall-engine failed to start: \(error.localizedDescription)\n"
        if let data = errMsg.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
        exit(1)
    }
}

app.run()
