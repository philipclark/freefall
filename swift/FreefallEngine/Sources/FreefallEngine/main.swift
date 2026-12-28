import AppKit
import Darwin
import Foundation
import FreefallEngineRuntime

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

let host = FreefallEngineHost()

// Install clean termination signal handlers that permanently latch shutdown, quiesce execQueue, and release all holds.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInteractive))
sigIntSrc.setEventHandler {
    host.quiesceAndReleaseAllForShutdown()
    exit(0)
}
sigIntSrc.resume()
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInteractive))
sigTermSrc.setEventHandler {
    host.quiesceAndReleaseAllForShutdown()
    exit(0)
}
sigTermSrc.resume()

if useStdio {
    host.startStdioLoop()
} else {
    do {
        try host.startUnixSocket(path: socketPath)
        let readyMsg =
            "{\"status\":\"ready\",\"socket\":\"\(socketPath)\",\"pid\":\(ProcessInfo.processInfo.processIdentifier)}\n"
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
