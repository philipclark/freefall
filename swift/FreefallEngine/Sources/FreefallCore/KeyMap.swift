import Foundation

public struct KeyChord: Equatable, Sendable {
    public let keyCode: UInt16
    public let modifiers: Set<ModifierKey>
    public let keyName: String

    public init(keyCode: UInt16, modifiers: Set<ModifierKey>, keyName: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyName = keyName
    }
}

public enum ModifierKey: String, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case fn

    public static func parse(_ token: String) -> ModifierKey? {
        switch token.lowercased() {
        case "cmd", "command", "rightcmd", "rightcommand", "rcmd", "rcommand", "meta", "super", "⌘": return .command
        case "shift", "rightshift", "rshift", "⇧": return .shift
        case "opt", "option", "alt", "rightoption", "roption", "rightalt", "ralt", "⌥": return .option
        case "ctrl", "control", "rightcontrol", "rcontrol", "rightctrl", "rctrl", "⌃": return .control
        case "fn", "function": return .fn
        default: return nil
        }
    }
}

/// Mirrors Skydive's `DesktopControl.SymbolicHotKey` enum (34 macOS symbolic hotkeys).
public enum SymbolicHotKeyName: String, Codable, CaseIterable, Sendable {
    case focusMenuBar
    case focusDock
    case focusNextWindow
    case focusToolbar
    case focusFloatingWindow
    case toggleFullKeyboardAccess
    case focusNextControl
    case toggleZoom
    case zoomIn
    case zoomOut
    case invertScreen
    case toggleZoomSmoothing
    case increaseContrast
    case decreaseContrast
    case focusApplicationWindow
    case screenshot
    case screenshotToClipboard
    case screenshotRegion
    case screenshotRegionToClipboard
    case missionControl
    case applicationWindows
    case showDesktop
    case characterViewer
    case toggleDockAutohide
    case focusStatusItems
    case toggleVoiceOver
    case previousInputSource
    case nextInputSource
    case spotlight
    case spotlightWindow
    case lookUpWord
    case spaceLeft
    case spaceRight
    case help

    /// macOS `com.apple.symbolichotkeys` numeric IDs.
    public var appleSymbolicID: Int {
        switch self {
        case .focusMenuBar: return 7
        case .focusDock: return 8
        case .focusNextWindow: return 9
        case .focusToolbar: return 10
        case .focusFloatingWindow: return 11
        case .toggleFullKeyboardAccess: return 12
        case .focusNextControl: return 13
        case .toggleZoom: return 15
        case .zoomIn: return 17
        case .zoomOut: return 19
        case .invertScreen: return 21
        case .toggleZoomSmoothing: return 23
        case .increaseContrast: return 25
        case .decreaseContrast: return 26
        case .focusApplicationWindow: return 27
        case .screenshot: return 28
        case .screenshotToClipboard: return 29
        case .screenshotRegion: return 30
        case .screenshotRegionToClipboard: return 31
        case .missionControl: return 32
        case .applicationWindows: return 33
        case .showDesktop: return 36
        case .characterViewer: return 51
        case .toggleDockAutohide: return 52
        case .focusStatusItems: return 57
        case .toggleVoiceOver: return 59
        case .previousInputSource: return 60
        case .nextInputSource: return 61
        case .spotlight: return 64
        case .spotlightWindow: return 65
        case .lookUpWord: return 70
        case .spaceLeft: return 79
        case .spaceRight: return 81
        case .help: return 98
        }
    }

    /// Standard macOS default shortcut fallback if user hasn't customized it.
    public var defaultChord: KeyChord? {
        switch self {
        case .spotlight: return KeyMap.parseChord("cmd+space")
        case .spotlightWindow: return KeyMap.parseChord("cmd+opt+space")
        case .missionControl: return KeyMap.parseChord("ctrl+up")
        case .applicationWindows: return KeyMap.parseChord("ctrl+down")
        case .showDesktop: return KeyMap.parseChord("f11")
        case .spaceLeft: return KeyMap.parseChord("ctrl+left")
        case .spaceRight: return KeyMap.parseChord("ctrl+right")
        case .focusMenuBar: return KeyMap.parseChord("ctrl+f2")
        case .focusDock: return KeyMap.parseChord("ctrl+f3")
        case .focusNextWindow: return KeyMap.parseChord("cmd+`")
        case .toggleDockAutohide: return KeyMap.parseChord("cmd+opt+d")
        case .screenshot: return KeyMap.parseChord("cmd+shift+3")
        case .screenshotToClipboard: return KeyMap.parseChord("cmd+ctrl+shift+3")
        case .screenshotRegion: return KeyMap.parseChord("cmd+shift+4")
        case .screenshotRegionToClipboard: return KeyMap.parseChord("cmd+ctrl+shift+4")
        case .characterViewer: return KeyMap.parseChord("cmd+ctrl+space")
        case .help: return KeyMap.parseChord("cmd+shift+/")
        default: return nil
        }
    }

    public static func parse(_ raw: String) -> SymbolicHotKeyName? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        return allCases.first { $0.rawValue.lowercased() == normalized }
    }
}

public enum KeyMap {
    public static let keyCodes: [String: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
        "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
        "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15,
        "6": 0x16, "5": 0x17, "=": 0x18, "equal": 0x18, "9": 0x19, "7": 0x1A,
        "-": 0x1B, "minus": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F,
        "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "return": 0x24, "enter": 0x24,
        "l": 0x25, "j": 0x26, "'": 0x27, "quote": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "comma": 0x2B, "/": 0x2C, "slash": 0x2C, "n": 0x2D,
        "m": 0x2E, ".": 0x2F, "period": 0x2F, "tab": 0x30, "space": 0x31, " ": 0x31,
        "`": 0x32, "grave": 0x32, "backspace": 0x33, "delete": 0x33, "escape": 0x35,
        "esc": 0x35, "rightcommand": 0x36, "rightcmd": 0x36, "rcmd": 0x36, "rcommand": 0x36,
        "cmd": 0x37, "command": 0x37, "shift": 0x38, "capslock": 0x39,
        "option": 0x3A, "opt": 0x3A, "alt": 0x3A, "control": 0x3B, "ctrl": 0x3B,
        "rightshift": 0x3C, "rshift": 0x3C,
        "rightoption": 0x3D, "roption": 0x3D, "rightalt": 0x3D, "ralt": 0x3D,
        "rightcontrol": 0x3E, "rcontrol": 0x3E, "rightctrl": 0x3E, "rctrl": 0x3E,
        "fn": 0x3F,
        "f17": 0x40, "f18": 0x4F, "f19": 0x50, "f20": 0x5A,
        "f5": 0x60, "f6": 0x61, "f7": 0x62, "f3": 0x63, "f8": 0x64, "f9": 0x65,
        "f11": 0x67, "f13": 0x69, "f16": 0x6A, "f14": 0x6B, "f10": 0x6D,
        "f12": 0x6F, "f15": 0x71, "help": 0x72, "home": 0x73, "pageup": 0x74,
        "forwarddelete": 0x75, "f4": 0x76, "end": 0x77, "f2": 0x78, "pagedown": 0x79,
        "f1": 0x7A, "left": 0x7B, "arrowleft": 0x7B, "right": 0x7C, "arrowright": 0x7C,
        "down": 0x7D, "arrowdown": 0x7D, "up": 0x7E, "arrowup": 0x7E
    ]

    public static func canonicalKeyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0x24: return "return"
        case 0x30: return "tab"
        case 0x31: return "space"
        case 0x33: return "backspace"
        case 0x35: return "escape"
        case 0x36: return "rightcommand"
        case 0x37: return "command"
        case 0x38: return "shift"
        case 0x3A: return "option"
        case 0x3B: return "control"
        case 0x3C: return "rightshift"
        case 0x3D: return "rightoption"
        case 0x3E: return "rightcontrol"
        case 0x3F: return "fn"
        case 0x7B: return "arrowleft"
        case 0x7C: return "arrowright"
        case 0x7D: return "arrowdown"
        case 0x7E: return "arrowup"
        default:
            return keyCodes.first(where: { $0.value == keyCode })?.key ?? "vk_\(keyCode)"
        }
    }

    public static func keyCode(for name: String) -> UInt16? {
        keyCodes[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    public static func parseChord(_ raw: String) -> KeyChord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard !parts.isEmpty else { return nil }

        // Single modifier press like "shift" or "cmd"
        if parts.count == 1 {
            let key = parts[0].lowercased()
            guard let code = keyCodes[key] else { return nil }
            var mods: Set<ModifierKey> = []
            if let m = ModifierKey.parse(key) { mods.insert(m) }
            return KeyChord(keyCode: code, modifiers: mods, keyName: key)
        }

        var mods: Set<ModifierKey> = []
        for modToken in parts.dropLast() {
            guard let m = ModifierKey.parse(modToken) else { return nil }
            mods.insert(m)
        }
        let mainKey = parts.last!.lowercased()
        guard let code = keyCodes[mainKey] else { return nil }
        if let m = ModifierKey.parse(mainKey) { mods.insert(m) }
        return KeyChord(keyCode: code, modifiers: mods, keyName: mainKey)
    }
}
