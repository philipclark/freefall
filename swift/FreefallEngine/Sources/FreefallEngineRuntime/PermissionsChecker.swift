import AVFoundation
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import Speech

public struct PermissionReport: Codable, Sendable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let inputMonitoring: Bool
    public let microphone: Bool
    public let speechRecognition: Bool
    public let secureInputActive: Bool
    public let processPath: String
    public let hints: [String]
}

public enum PermissionsChecker {
    public static func status(
        prompt: Bool = false,
        prePromptAuthorize: (() throws -> Void)? = nil
    ) throws -> PermissionReport {
        let screenOK: Bool
        if prompt {
            try prePromptAuthorize?()
            screenOK = CGRequestScreenCaptureAccess()
        } else {
            screenOK = CGPreflightScreenCaptureAccess()
        }

        if prompt {
            try prePromptAuthorize?()
        }
        let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let axOK = AXIsProcessTrustedWithOptions(axOptions)

        let listenOK: Bool
        if prompt && !CGPreflightListenEventAccess() {
            try prePromptAuthorize?()
            listenOK = CGRequestListenEventAccess()
        } else {
            listenOK = CGPreflightListenEventAccess()
        }
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micOK = (micStatus == .authorized)
        if prompt && micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        let speechOK: Bool
        if #available(macOS 26, *) {
            // macOS 26 SpeechAnalyzer / DictationTranscriber runs on-device without SFSpeechRecognizer TCC gating.
            speechOK = SpeechTranscriber.isAvailable
        } else {
            speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized
        }

        let secureInput = IsSecureEventInputEnabled()
        let procPath = ProcessInfo.processInfo.arguments.first ?? "freefall-engine"
        let isAppBundle = Bundle.main.bundleIdentifier == "dev.freefall.app"

        var hints: [String] = []
        if !screenOK {
            if isAppBundle {
                hints.append(
                    "Grant Screen & System Audio Recording to Freefall in System Settings -> Privacy & Security -> Screen & System Audio Recording, then relaunch Freefall."
                )
            } else {
                hints.append(
                    "Grant Screen & System Audio Recording to Freefall (or your terminal/agent host) in System Settings -> Privacy & Security -> Screen & System Audio Recording."
                )
            }
        }
        if !axOK {
            hints.append(
                "Grant Accessibility in System Settings -> Privacy & Security -> Accessibility so Freefall can read AX trees and synthesize input."
            )
        }
        if !micOK {
            hints.append(
                "Grant Microphone access in System Settings -> Privacy & Security -> Microphone to enable live Voice-to-Text."
            )
        }
        if !listenOK {
            hints.append(
                "Optional: Grant Input Monitoring in System Settings -> Privacy & Security -> Input Monitoring to enable Double-Escape & human-conflict InputGuard."
            )
        }
        if secureInput {
            hints.append(
                "macOS Secure Input is currently active (e.g. password field focused); synthetic keyboard events may be blocked until focus leaves the secure field."
            )
        }

        return PermissionReport(
            screenRecording: screenOK,
            accessibility: axOK,
            inputMonitoring: listenOK,
            microphone: micOK,
            speechRecognition: speechOK,
            secureInputActive: secureInput,
            processPath: procPath,
            hints: hints
        )
    }
}
