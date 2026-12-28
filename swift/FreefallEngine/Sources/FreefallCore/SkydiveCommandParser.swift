import Foundation

public enum SkydiveDSLCommand: Equatable, Sendable {
    case move(x: Double, y: Double, relative: Bool, speed: CursorSpeed?)
    case click(button: MouseButtonKind, count: Int, x: Double?, y: Double?)
    case drag(from: FFPoint, to: FFPoint, waypoints: [FFPoint], button: MouseButtonKind)
    case scroll(dy: Int, dx: Int)
    case press(chord: KeyChord)
    case holdKey(chord: KeyChord)
    case holdMouse(button: MouseButtonKind)
    case release
    case text(String)
    case hotkey(SymbolicHotKeyName)
    case sleep(milliseconds: Int)
    case confirm(milliseconds: Int, x: Double, y: Double)
    case cancelConfirmation
    case draw(OverlayAnnotation)
    case clearAnnotations(id: String?)

    public var isDrawingOnly: Bool {
        switch self {
        case .draw, .clearAnnotations: return true
        default: return false
        }
    }

    /// Explicit whitelist of genuinely display-independent commands. Every pointer-dependent
    /// command (including coordinate-free `click`, `hold mouse`, and `scroll`) requires an active display (#5).
    public var isDisplayIndependent: Bool {
        switch self {
        case .sleep, .release, .cancelConfirmation, .clearAnnotations, .press, .holdKey, .text, .hotkey:
            return true
        case .move, .click, .drag, .scroll, .holdMouse, .confirm, .draw:
            return false
        }
    }

    public var requiresActiveDisplay: Bool {
        !isDisplayIndependent
    }
}

public struct DSLParseError: Error, LocalizedError, Equatable, CustomStringConvertible, Sendable {
    public let line: Int
    public let message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }

    public var description: String {
        "Line \(line): \(message)"
    }

    public var errorDescription: String? {
        description
    }
}

/// Parses Skydive's compact line-oriented desktop command syntax into typed commands.
public enum SkydiveCommandParser {
    public static let maxSleepMs = 60_000
    public static let maxConfirmMs = 60_000
    public static let maxScrollPixels = 100_000

    private static func trimLeadingSpaces(_ s: Substring) -> Substring {
        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == " " || ch == "\t" {
                idx = s.index(after: idx)
            } else {
                break
            }
        }
        return s[idx...]
    }

    private static func trimTrailingSpaces(_ s: Substring) -> Substring {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            let ch = s[prev]
            if ch == " " || ch == "\t" || ch == "\r" {
                end = prev
            } else {
                break
            }
        }
        return s[..<end]
    }

    /// Returns the UTF-8 byte length of a Unicode newline sequence at `i`, or `0` if not a newline.
    /// Matches `\n`, `\r`, `\r\n`, `\v`, `\f`, `\u{0085}` (`C2 85`), `\u{2028}` (`E2 80 A8`), `\u{2029}` (`E2 80 A9`).
    @inline(__always)
    private static func utf8NewlineLength(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int) -> Int {
        let b = bytes[i]
        if b == 0x0A || b == 0x0B || b == 0x0C { return 1 }
        if b == 0x0D {
            return (i + 1 < bytes.count && bytes[i + 1] == 0x0A) ? 2 : 1
        }
        if b == 0xC2 && i + 1 < bytes.count && bytes[i + 1] == 0x85 {
            return 2
        }
        if b == 0xE2 && i + 2 < bytes.count && bytes[i + 1] == 0x80 && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) {
            return 3
        }
        return 0
    }

    /// Narrowly scoped, zero-grapheme raw UTF-8 scanner for standalone `.cancelConfirmation` scripts (#9):
    /// - Scans raw UTF-8 bytes directly (3 MB comment scripts finish in ~1–2 ms instead of ~400 ms!)
    /// - Rejects non-cancellation candidates IMMEDIATELY upon seeing the first non-comment command line
    ///   without invoking the full DSL command/drawing parser
    /// - Preserves exact Unicode-newline, comment (`#`, `//`), and quote/escape token parity with `parseScript`
    public static func isStandaloneCancelConfirmation(_ script: String) -> Bool {
        func scan(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            let n = buf.count
            var i = 0
            var matchedCancel = false

            while i < n {
                // Skip leading ASCII space / tab on this line
                while i < n && (buf[i] == 0x20 || buf[i] == 0x09) {
                    i += 1
                }
                if i >= n { break }

                let nlLen = utf8NewlineLength(buf, at: i)
                if nlLen > 0 {
                    i += nlLen
                    continue
                }

                // Skip `#` or `//` comment lines straight to the next newline byte
                let first = buf[i]
                if first == 0x23 || (first == 0x2F && i + 1 < n && buf[i + 1] == 0x2F) {
                    while i < n {
                        let nl = utf8NewlineLength(buf, at: i)
                        if nl > 0 {
                            i += nl
                            break
                        }
                        i += 1
                    }
                    continue
                }

                // Second meaningful command line -> immediate bailout!
                if matchedCancel {
                    return false
                }

                // Find end of this meaningful line (raw UTF-8 byte scan)
                let lineStart = i
                var lineEnd = i
                while i < n {
                    let nl = utf8NewlineLength(buf, at: i)
                    if nl > 0 {
                        lineEnd = i
                        i += nl
                        break
                    }
                    i += 1
                    lineEnd = i
                }
                while lineEnd > lineStart
                    && (buf[lineEnd - 1] == 0x20 || buf[lineEnd - 1] == 0x09 || buf[lineEnd - 1] == 0x0D)
                {
                    lineEnd -= 1
                }

                // Tokenize ONLY this single line directly on raw UTF-8 bytes (supports quoted tokens & `\"` escapes)
                // Any standalone cancel command has at most 2 tokens ("cancel_confirmation" or "confirm" + "cancel"),
                // each <= 19 bytes; bail out immediately on >2 tokens or oversized token!
                var tokens: [[UInt8]] = []
                tokens.reserveCapacity(2)
                var cur: [UInt8] = []
                cur.reserveCapacity(20)
                var hasToken = false
                var inQuotes = false
                var escaped = false

                var p = lineStart
                while p < lineEnd {
                    let b = buf[p]
                    if escaped {
                        if cur.count >= 24 { return false }
                        cur.append(b)
                        escaped = false
                        hasToken = true
                    } else if b == 0x5C && inQuotes {  // '\'
                        escaped = true
                    } else if b == 0x22 {  // '"'
                        inQuotes = !inQuotes
                        hasToken = true
                    } else if (b == 0x20 || b == 0x09) && !inQuotes {
                        if hasToken {
                            if tokens.count >= 2 { return false }
                            tokens.append(cur)
                            cur.removeAll(keepingCapacity: true)
                            hasToken = false
                        }
                    } else {
                        if cur.count >= 24 { return false }
                        cur.append(b)
                        hasToken = true
                    }
                    p += 1
                }
                if inQuotes || escaped { return false }
                if hasToken {
                    if tokens.count >= 2 { return false }
                    tokens.append(cur)
                }

                @inline(__always)
                func asciiEqualsLower(_ bytes: [UInt8], _ literal: StaticString) -> Bool {
                    let count = literal.utf8CodeUnitCount
                    guard bytes.count == count else { return false }
                    return literal.withUTF8Buffer { lit in
                        for k in 0..<count {
                            var c = bytes[k]
                            if c >= 0x41 && c <= 0x5A { c &+= 0x20 }
                            if c != lit[k] { return false }
                        }
                        return true
                    }
                }

                if tokens.count == 1 && asciiEqualsLower(tokens[0], "cancel_confirmation") {
                    matchedCancel = true
                } else if tokens.count == 2 && asciiEqualsLower(tokens[0], "confirm")
                    && asciiEqualsLower(tokens[1], "cancel")
                {
                    matchedCancel = true
                } else {
                    return false
                }
            }
            return matchedCancel
        }

        var copy = script
        if let fast = copy.withUTF8({ buf in scan(buf) }) as Bool? {
            return fast
        }
        let arr = Array(script.utf8)
        return arr.withUnsafeBufferPointer { scan($0) }
    }

    public static func parseScript(_ script: String) throws -> [SkydiveDSLCommand] {
        var commands: [SkydiveDSLCommand] = []
        let lines = script.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        commands.reserveCapacity(lines.count)
        for (idx, rawLine) in lines.enumerated() {
            let lineNum = idx + 1
            let noCR = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
            let leadingTrimmed = trimLeadingSpaces(noCR)
            if leadingTrimmed.isEmpty { continue }
            let firstChar = leadingTrimmed[leadingTrimmed.startIndex]
            if firstChar == "#" || leadingTrimmed.hasPrefix("//") {
                continue
            }
            let cmd = try parseLine(String(leadingTrimmed), lineNumber: lineNum)
            commands.append(cmd)
        }
        return commands
    }

    public static func parseLine(_ rawLine: String, lineNumber: Int = 1) throws -> SkydiveDSLCommand {
        let sub = rawLine.last == "\r" ? rawLine.dropLast() : rawLine[...]
        let leadingTrimmed = trimLeadingSpaces(sub)
        if leadingTrimmed == "text" || leadingTrimmed.hasPrefix("text ") || leadingTrimmed.hasPrefix("text\t") {
            let payload = leadingTrimmed.count > 5 ? String(leadingTrimmed.dropFirst(5)) : ""
            guard !payload.isEmpty else {
                throw DSLParseError(line: lineNumber, message: "Use text <string> with non-empty text.")
            }
            return .text(payload)
        }

        let line = String(trimTrailingSpaces(leadingTrimmed))
        if line.hasPrefix("label ") {
            return try parseLabel(line, lineNumber: lineNumber)
        }

        let tokens = try tokenize(line, lineNumber: lineNumber)
        guard let first = tokens.first else {
            throw DSLParseError(line: lineNumber, message: "Empty command.")
        }

        let verb = first.lowercased()
        let args = Array(tokens.dropFirst())

        if verb.hasPrefix("move") && verb.count > 4 {
            let coordPart = String(first.dropFirst(4))
            return try parseMove([coordPart] + args, lineNumber: lineNumber)
        }
        if verb.hasPrefix("scroll") && verb.count > 6 {
            let rest = String(first.dropFirst(6))
            return try parseScroll([rest] + args, lineNumber: lineNumber)
        }
        if verb.hasPrefix("sleep") && verb.count > 5 {
            let rest = String(first.dropFirst(5))
            return try parseSleep([rest] + args, lineNumber: lineNumber)
        }

        switch verb {
        case "move":
            return try parseMove(args, lineNumber: lineNumber)
        case "click", "left_click", "right_click", "middle_click", "double_click", "triple_click":
            return try parseClick(verb: verb, args: args, lineNumber: lineNumber)
        case "drag":
            return try parseDrag(args, lineNumber: lineNumber)
        case "scroll":
            return try parseScroll(args, lineNumber: lineNumber)
        case "press", "key":
            guard args.count == 1, let chord = KeyMap.parseChord(args[0]) else {
                throw DSLParseError(line: lineNumber, message: "Use press KEY (e.g., press return or press cmd+k).")
            }
            return .press(chord: chord)
        case "hold":
            return try parseHold(args, lineNumber: lineNumber)
        case "release":
            guard args.isEmpty else {
                throw DSLParseError(line: lineNumber, message: "release takes no arguments and clears all holds.")
            }
            return .release
        case "hotkey":
            guard args.count == 1, let hk = SymbolicHotKeyName.parse(args[0]) else {
                throw DSLParseError(line: lineNumber, message: "Unknown symbolic hotkey: \(args.first ?? "").")
            }
            return .hotkey(hk)
        case "sleep":
            return try parseSleep(args, lineNumber: lineNumber)
        case "confirm":
            if args.count == 1 && args[0].lowercased() == "cancel" {
                return .cancelConfirmation
            }
            guard args.count == 2,
                let ms = Int(args[0]), ms > 0, ms <= maxConfirmMs,
                let (pt, isRel) = parsePointToken(args[1]), !isRel
            else {
                throw DSLParseError(
                    line: lineNumber,
                    message:
                        "Use confirm MILLISECONDS X,Y with duration in 1...\(maxConfirmMs) ms and absolute picture coordinates."
                )
            }
            return .confirm(milliseconds: ms, x: pt.x, y: pt.y)
        case "cancel_confirmation":
            guard args.isEmpty else {
                throw DSLParseError(line: lineNumber, message: "cancel_confirmation takes no arguments.")
            }
            return .cancelConfirmation
        case "box", "rect", "fill":
            return try parseBoxLike(kind: DrawingKind(rawValue: verb)!, args: args, lineNumber: lineNumber)
        case "line", "arrow":
            return try parseLineLike(kind: DrawingKind(rawValue: verb)!, args: args, lineNumber: lineNumber)
        case "circle":
            return try parseCircle(args, lineNumber: lineNumber)
        case "arc":
            return try parseArc(args, lineNumber: lineNumber)
        case "polyline":
            return try parsePolyline(args, lineNumber: lineNumber)
        case "ink", "pen", "pen2", "pen3", "marker":
            return try parseInk(tool: verb, args: args, lineNumber: lineNumber)
        case "platter":
            return try parsePlatter(args, lineNumber: lineNumber)
        case "clear_annotations", "clear":
            guard args.count <= 1 else {
                throw DSLParseError(
                    line: lineNumber, message: "Use clear_annotations [ID] with at most one annotation ID.")
            }
            if let id = args.first {
                guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DSLParseError(line: lineNumber, message: "Selective clear ID cannot be empty.")
                }
                return .clearAnnotations(id: id)
            }
            return .clearAnnotations(id: nil)
        default:
            throw DSLParseError(line: lineNumber, message: "Unknown command '\(first)'.")
        }
    }

    // MARK: - Sub-parsers

    private static func parseHold(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        if args.count == 2 {
            let kind = args[0].lowercased()
            if kind == "key" {
                guard let chord = KeyMap.parseChord(args[1]) else {
                    throw DSLParseError(line: lineNumber, message: "Unknown key for hold key: \(args[1]).")
                }
                return .holdKey(chord: chord)
            } else if kind == "mouse" {
                guard let btn = MouseButtonKind(rawValue: args[1].lowercased()) else {
                    throw DSLParseError(line: lineNumber, message: "Unknown mouse button for hold mouse: \(args[1]).")
                }
                return .holdMouse(button: btn)
            }
        }
        guard args.count == 1 else {
            throw DSLParseError(
                line: lineNumber, message: "Use hold KEY, hold key KEY, or hold [mouse] left|right|middle.")
        }
        if let btn = MouseButtonKind(rawValue: args[0].lowercased()) {
            return .holdMouse(button: btn)
        }
        guard let chord = KeyMap.parseChord(args[0]) else {
            throw DSLParseError(line: lineNumber, message: "Unknown key or button for hold: \(args[0]).")
        }
        return .holdKey(chord: chord)
    }

    private static func parseMove(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard args.count == 1 || args.count == 2,
            let first = args.first,
            let (pt, rel) = parsePointToken(first)
        else {
            throw DSLParseError(line: lineNumber, message: "Use move X,Y [SPEED] with two finite coordinates.")
        }
        var speed: CursorSpeed? = nil
        if args.count == 2 {
            guard let s = CursorSpeed(rawValue: args[1].lowercased()) else {
                throw DSLParseError(
                    line: lineNumber, message: "Invalid speed '\(args[1])'. Expected deliberate, balanced, or fast.")
            }
            speed = s
        }
        return .move(x: pt.x, y: pt.y, relative: rel, speed: speed)
    }

    private static func parseClick(verb: String, args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        var button: MouseButtonKind = .left
        var count = 1
        var pt: FFPoint? = nil

        switch verb {
        case "right_click": button = .right
        case "middle_click": button = .middle
        case "double_click": count = 2
        case "triple_click": count = 3
        default: break
        }

        for arg in args {
            let low = arg.lowercased()
            if let b = MouseButtonKind(rawValue: low) {
                button = b
            } else if low == "double" {
                count = 2
            } else if low == "triple" {
                count = 3
            } else if let n = Int(low), n >= 1 && n <= 3 {
                count = n
            } else if pt == nil, let (parsed, isRel) = parsePointToken(arg), !isRel {
                pt = parsed
            } else {
                throw DSLParseError(line: lineNumber, message: "Invalid click argument '\(arg)'.")
            }
        }
        return .click(button: button, count: count, x: pt?.x, y: pt?.y)
    }

    private static func parseDrag(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        var pts: [FFPoint] = []
        var button: MouseButtonKind = .left
        for arg in args {
            if let b = MouseButtonKind(rawValue: arg.lowercased()) {
                button = b
            } else if let (p, rel) = parsePointToken(arg), !rel {
                pts.append(p)
            } else {
                throw DSLParseError(
                    line: lineNumber, message: "Invalid drag token '\(arg)'. Use drag X1,Y1 [WX,WY ...] X2,Y2.")
            }
        }
        guard pts.count >= 2 else {
            throw DSLParseError(line: lineNumber, message: "Use drag X1,Y1 [WX,WY ...] X2,Y2 with at least two points.")
        }
        let from = pts.first!
        let to = pts.last!
        let mid = pts.count > 2 ? Array(pts.dropFirst().dropLast()) : []
        return .drag(from: from, to: to, waypoints: mid, button: button)
    }

    private static func parseScroll(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard args.count == 1 else {
            throw DSLParseError(line: lineNumber, message: "Use scroll DY or scroll DY,DX with integer pixels.")
        }
        let range = -maxScrollPixels...maxScrollPixels
        let parts = args[0].split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
            let dy = Int(parts[0]),
            range.contains(dy)
        else {
            throw DSLParseError(
                line: lineNumber,
                message:
                    "Use scroll DY or scroll DY,DX with integer pixels in -\(maxScrollPixels)...\(maxScrollPixels).")
        }
        let dx: Int
        if parts.count == 2 {
            guard let parsedDx = Int(parts[1]), range.contains(parsedDx) else {
                throw DSLParseError(
                    line: lineNumber,
                    message:
                        "Use scroll DY or scroll DY,DX with integer pixels in -\(maxScrollPixels)...\(maxScrollPixels)."
                )
            }
            dx = parsedDx
        } else {
            dx = 0
        }
        return .scroll(dy: dy, dx: dx)
    }

    private static func parseSleep(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        if args.isEmpty {
            return .sleep(milliseconds: 250)
        }
        guard args.count == 1, let ms = Int(args[0]), ms >= 0, ms <= maxSleepMs else {
            throw DSLParseError(line: lineNumber, message: "Use sleep or sleep MILLISECONDS (0...\(maxSleepMs)).")
        }
        return .sleep(milliseconds: ms)
    }

    private static func parseBoxLike(kind: DrawingKind, args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard let first = args.first, let vals = parseNumberTuple(first, count: 4) else {
            throw DSLParseError(
                line: lineNumber,
                message: "Use \(kind.rawValue) X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME].")
        }
        let opts = try parseStyleOptions(Array(args.dropFirst()), lineNumber: lineNumber)
        let stroke = opts.stroke ?? (kind == .fill ? nil : (opts.color ?? .accentBlue))
        let fill = opts.fill ?? (kind == .fill ? (opts.color ?? FFColor(r: 0.16, g: 0.56, b: 1.0, a: 0.25)) : nil)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: kind,
            points: [FFPoint(x: vals[0], y: vals[1]), FFPoint(x: vals[2], y: vals[3])],
            strokeColor: stroke,
            fillColor: fill,
            lineWidth: opts.width ?? 3.0
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parseLineLike(kind: DrawingKind, args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        let p1: FFPoint
        let p2: FFPoint
        let rest: [String]
        if let first = args.first, let vals = parseNumberTuple(first, count: 4) {
            p1 = FFPoint(x: vals[0], y: vals[1])
            p2 = FFPoint(x: vals[2], y: vals[3])
            rest = Array(args.dropFirst())
        } else if args.count >= 2,
            let (a, relA) = parsePointToken(args[0]), !relA,
            let (b, relB) = parsePointToken(args[1]), !relB
        {
            p1 = a
            p2 = b
            rest = Array(args.dropFirst(2))
        } else {
            throw DSLParseError(
                line: lineNumber,
                message: "Use \(kind.rawValue) X1,Y1,X2,Y2 (or X1,Y1 X2,Y2) [COLOR] [stroke COLOR] [width N] [id NAME]."
            )
        }
        let opts = try parseStyleOptions(rest, lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: kind,
            points: [p1, p2],
            strokeColor: opts.stroke ?? opts.color ?? .accentRed,
            lineWidth: opts.width ?? 3.5
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parseCircle(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard let first = args.first, let vals = parseNumberTuple(first, count: 3) else {
            throw DSLParseError(
                line: lineNumber, message: "Use circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]."
            )
        }
        let opts = try parseStyleOptions(Array(args.dropFirst()), lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .circle,
            points: [FFPoint(x: vals[0], y: vals[1])],
            radius: vals[2],
            strokeColor: opts.stroke ?? opts.color ?? .accentRed,
            fillColor: opts.fill,
            lineWidth: opts.width ?? 3.5
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parseArc(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard let first = args.first, let vals = parseNumberTuple(first, count: 5) else {
            throw DSLParseError(
                line: lineNumber, message: "Use arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME].")
        }
        let opts = try parseStyleOptions(Array(args.dropFirst()), lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .arc,
            points: [FFPoint(x: vals[0], y: vals[1])],
            radius: vals[2],
            startAngle: vals[3],
            endAngle: vals[4],
            strokeColor: opts.stroke ?? opts.color ?? .accentBlue,
            lineWidth: opts.width ?? 3.5
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parsePolyline(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        var pts: [FFPoint] = []
        var idx = 0
        while idx < args.count {
            if let (pt, rel) = parsePointToken(args[idx]), !rel {
                pts.append(pt)
                idx += 1
            } else {
                break
            }
        }
        let opts = try parseStyleOptions(Array(args[idx...]), lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .polyline,
            points: pts,
            strokeColor: opts.stroke ?? opts.color ?? .accentOrange,
            lineWidth: opts.width ?? 3.5
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parseInk(tool: String, args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        var pts: [FFPoint] = []
        var speed: Double? = nil
        var rest: [String] = []
        for arg in args {
            if arg.hasPrefix("@"), rest.isEmpty, let spd = Double(arg.dropFirst()), spd >= 1, spd <= 10000 {
                speed = spd
            } else if let (pt, rel) = parsePointToken(arg), !rel, rest.isEmpty {
                pts.append(pt)
            } else {
                rest.append(arg)
            }
        }
        let opts = try parseStyleOptions(rest, lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .ink,
            points: pts,
            strokeColor: opts.stroke ?? opts.color ?? .accentRed,
            lineWidth: opts.width ?? (tool == "marker" ? 14.0 : 4.5),
            inkTool: tool,
            inkSpeed: speed
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parsePlatter(_ args: [String], lineNumber: Int) throws -> SkydiveDSLCommand {
        guard let first = args.first, let vals = parseNumberTuple(first, count: 4) else {
            throw DSLParseError(
                line: lineNumber,
                message:
                    "platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]; nonempty corners, radius is nonnegative.")
        }
        let opts = try parseStyleOptions(Array(args.dropFirst()), lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .platter,
            points: [FFPoint(x: vals[0], y: vals[1]), FFPoint(x: vals[2], y: vals[3])],
            fillColor: opts.tint ?? opts.fill ?? opts.color ?? FFColor(r: 0.12, g: 0.14, b: 0.18, a: 0.72),
            lineWidth: 1.0,
            cornerRadius: opts.radius ?? 16.0
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func parseLabel(_ line: String, lineNumber: Int) throws -> SkydiveDSLCommand {
        // Locate ':' delimiter outside double-quoted strings
        guard let colonIdx = findUnquotedColon(in: line) else {
            throw DSLParseError(
                line: lineNumber,
                message: "label X,Y [COLOR] [style STYLE | size N] [font \"NAME\"] [emphasized] [id NAME] : TEXT")
        }
        let header = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        let text = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        let tokens = try tokenize(header, lineNumber: lineNumber)
        guard tokens.count >= 2, let (pt, rel) = parsePointToken(tokens[1]), !rel else {
            throw DSLParseError(line: lineNumber, message: "label requires absolute X,Y coordinates.")
        }
        let opts = try parseStyleOptions(Array(tokens.dropFirst(2)), lineNumber: lineNumber)
        let ann = OverlayAnnotation(
            id: opts.id ?? UUID().uuidString,
            kind: .label,
            points: [pt],
            strokeColor: opts.color ?? .white,
            fillColor: opts.fill ?? FFColor(r: 0.1, g: 0.1, b: 0.14, a: 0.85),
            text: text,
            textStyle: opts.textStyle ?? .headline,
            fontSize: opts.size,
            fontName: opts.fontName,
            emphasized: opts.emphasized
        )
        return try validateAndWrap(ann, lineNumber: lineNumber)
    }

    private static func validateAndWrap(_ ann: OverlayAnnotation, lineNumber: Int) throws -> SkydiveDSLCommand {
        do {
            try ann.validate()
            return .draw(ann)
        } catch {
            throw DSLParseError(line: lineNumber, message: error.localizedDescription)
        }
    }

    private static func findUnquotedColon(in s: String) -> String.Index? {
        var inQuotes = false
        var escaped = false
        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inQuotes {
                escaped = true
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == ":" && !inQuotes {
                return idx
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    // MARK: - Option parsing helpers

    private struct StyleOptions {
        var color: FFColor?
        var fill: FFColor?
        var stroke: FFColor?
        var tint: FFColor?
        var width: Double?
        var radius: Double?
        var size: Double?
        var textStyle: LabelTextStyle?
        var fontName: String?
        var emphasized: Bool = false
        var id: String?
    }

    private static func parseStyleOptions(_ tokens: [String], lineNumber: Int) throws -> StyleOptions {
        var opts = StyleOptions()
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            let low = t.lowercased()
            switch low {
            case "fill":
                guard i + 1 < tokens.count, let c = FFColor.parse(tokens[i + 1]) else {
                    throw DSLParseError(line: lineNumber, message: "Invalid fill color.")
                }
                opts.fill = c; i += 2
            case "stroke":
                guard i + 1 < tokens.count, let c = FFColor.parse(tokens[i + 1]) else {
                    throw DSLParseError(line: lineNumber, message: "Invalid stroke color.")
                }
                opts.stroke = c; i += 2
            case "tint":
                guard i + 1 < tokens.count, let c = FFColor.parse(tokens[i + 1]) else {
                    throw DSLParseError(line: lineNumber, message: "Invalid tint color.")
                }
                opts.tint = c; i += 2
            case "width":
                guard i + 1 < tokens.count, let w = Double(tokens[i + 1]), w.isFinite, w > 0 else {
                    throw DSLParseError(line: lineNumber, message: "Width must be a positive finite number.")
                }
                opts.width = w; i += 2
            case "radius":
                guard i + 1 < tokens.count, let r = Double(tokens[i + 1]), r.isFinite, r >= 0 else {
                    throw DSLParseError(line: lineNumber, message: "Radius must be nonnegative.")
                }
                opts.radius = r; i += 2
            case "size":
                guard i + 1 < tokens.count, let s = Double(tokens[i + 1]), s.isFinite, s > 0 else {
                    throw DSLParseError(line: lineNumber, message: "Size must be a positive finite number.")
                }
                opts.size = s; i += 2
            case "style":
                guard i + 1 < tokens.count,
                    let st = LabelTextStyle.allCases.first(where: {
                        $0.rawValue.lowercased() == tokens[i + 1].lowercased()
                    })
                else {
                    throw DSLParseError(line: lineNumber, message: "Invalid label text style.")
                }
                opts.textStyle = st; i += 2
            case "font":
                guard i + 1 < tokens.count, !tokens[i + 1].isEmpty else {
                    throw DSLParseError(line: lineNumber, message: "Missing font name.")
                }
                opts.fontName = tokens[i + 1]; i += 2
            case "id":
                guard i + 1 < tokens.count, !tokens[i + 1].trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DSLParseError(line: lineNumber, message: "Missing or empty id value.")
                }
                opts.id = tokens[i + 1]; i += 2
            case "emphasized":
                opts.emphasized = true; i += 1
            default:
                if let c = FFColor.parse(t), opts.color == nil {
                    opts.color = c; i += 1
                } else {
                    throw DSLParseError(line: lineNumber, message: "Unexpected option '\(t)'.")
                }
            }
        }
        return opts
    }

    private static func parsePointToken(_ token: String) -> (FFPoint, Bool)? {
        let parts = token.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        let s0 = String(parts[0])
        let s1 = String(parts[1])
        let isRel = s0.hasPrefix("+") || s0.hasPrefix("-") || s1.hasPrefix("+") || s1.hasPrefix("-")
        guard let x = Double(s0), let y = Double(s1), x.isFinite, y.isFinite else { return nil }
        return (FFPoint(x: x, y: y), isRel)
    }

    private static func parseNumberTuple(_ token: String, count: Int) -> [Double]? {
        let parts = token.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == count else { return nil }
        var vals: [Double] = []
        vals.reserveCapacity(count)
        for p in parts {
            guard !p.isEmpty, let v = Double(p), v.isFinite else { return nil }
            vals.append(v)
        }
        return vals
    }

    private static func tokenize(_ line: String, lineNumber: Int) throws -> [String] {
        // Fast path when no quotes or escapes are present
        if !line.utf8.contains(0x22) {  // '"'
            return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        }
        var result: [String] = []
        result.reserveCapacity(8)
        var current = ""
        var hasToken = false
        var inQuotes = false
        var escaped = false

        for ch in line {
            if escaped {
                current.append(ch)
                escaped = false
                hasToken = true
            } else if ch == "\\" && inQuotes {
                escaped = true
            } else if ch == "\"" {
                inQuotes.toggle()
                hasToken = true
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if hasToken {
                    result.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(ch)
                hasToken = true
            }
        }
        if inQuotes || escaped {
            throw DSLParseError(line: lineNumber, message: "Unterminated quoted string.")
        }
        if hasToken {
            result.append(current)
        }
        return result
    }
}
