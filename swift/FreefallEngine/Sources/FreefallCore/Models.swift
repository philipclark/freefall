import Foundation

public struct FFPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public var isFinite: Bool { x.isFinite && y.isFinite }
}

public struct FFRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isFinite: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2.0 }
    public var midY: Double { y + height / 2.0 }

    /// Canonical intersection between two top-left-origin rectangles.
    public func intersected(with other: FFRect) -> FFRect? {
        guard isFinite, other.isFinite, width > 0, height > 0, other.width > 0, other.height > 0 else {
            return nil
        }
        let ix1 = max(minX, other.minX)
        let iy1 = max(minY, other.minY)
        let ix2 = min(maxX, other.maxX)
        let iy2 = min(maxY, other.maxY)
        let iw = ix2 - ix1
        let ih = iy2 - iy1
        guard iw > 0, ih > 0 else { return nil }
        return FFRect(x: ix1, y: iy1, width: iw, height: ih)
    }
}

public struct FFColor: Codable, Equatable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let accentBlue = FFColor(r: 0.16, g: 0.56, b: 1.0, a: 1.0)
    public static let accentRed = FFColor(r: 1.0, g: 0.27, b: 0.23, a: 1.0)
    public static let accentGreen = FFColor(r: 0.19, g: 0.82, b: 0.35, a: 1.0)
    public static let accentYellow = FFColor(r: 1.0, g: 0.84, b: 0.04, a: 1.0)
    public static let accentOrange = FFColor(r: 1.0, g: 0.58, b: 0.0, a: 1.0)
    public static let accentPurple = FFColor(r: 0.69, g: 0.32, b: 0.87, a: 1.0)
    public static let white = FFColor(r: 1.0, g: 1.0, b: 1.0, a: 1.0)
    public static let black = FFColor(r: 0.0, g: 0.0, b: 0.0, a: 1.0)
    public static let clear = FFColor(r: 0.0, g: 0.0, b: 0.0, a: 0.0)

    public static func parse(_ raw: String) -> FFColor? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "red": return .accentRed
        case "blue": return .accentBlue
        case "green": return .accentGreen
        case "yellow": return .accentYellow
        case "orange": return .accentOrange
        case "purple", "magenta": return .accentPurple
        case "cyan", "teal": return FFColor(r: 0.2, g: 0.78, b: 0.9, a: 1.0)
        case "pink": return FFColor(r: 1.0, g: 0.22, b: 0.37, a: 1.0)
        case "white": return .white
        case "black": return .black
        case "gray", "grey": return FFColor(r: 0.55, g: 0.55, b: 0.58, a: 1.0)
        case "clear", "none", "transparent": return .clear
        default: break
        }
        guard s.hasPrefix("#") else { return nil }
        let hex = String(s.dropFirst())
        guard hex.count == 6 || hex.count == 8, let val = UInt64(hex, radix: 16) else {
            return nil
        }
        if hex.count == 6 {
            let r = Double((val >> 16) & 0xFF) / 255.0
            let g = Double((val >> 8) & 0xFF) / 255.0
            let b = Double(val & 0xFF) / 255.0
            return FFColor(r: r, g: g, b: b, a: 1.0)
        } else {
            let r = Double((val >> 24) & 0xFF) / 255.0
            let g = Double((val >> 16) & 0xFF) / 255.0
            let b = Double((val >> 8) & 0xFF) / 255.0
            let a = Double(val & 0xFF) / 255.0
            return FFColor(r: r, g: g, b: b, a: a)
        }
    }
}

public enum CursorSpeed: String, Codable, Equatable, Sendable {
    case deliberate
    case balanced
    case fast

    public var durationSeconds: Double {
        switch self {
        case .deliberate: return 0.45
        case .balanced: return 0.18
        case .fast: return 0.05
        }
    }

    public var stepsPerMove: Int {
        switch self {
        case .deliberate: return 28
        case .balanced: return 14
        case .fast: return 4
        }
    }
}

public enum MouseButtonKind: String, Codable, Equatable, Sendable {
    case left
    case right
    case middle
}

public enum LabelTextStyle: String, Codable, Equatable, Sendable, CaseIterable {
    case largeTitle
    case title1
    case title2
    case title3
    case headline
    case body
    case callout
    case subheadline
    case footnote
    case caption1
    case caption2

    public var defaultFontSize: Double {
        switch self {
        case .largeTitle: return 28
        case .title1: return 24
        case .title2: return 20
        case .title3: return 17
        case .headline: return 15
        case .body: return 14
        case .callout: return 13
        case .subheadline: return 12
        case .footnote: return 11
        case .caption1: return 11
        case .caption2: return 10
        }
    }
}

public struct InputSettings: Codable, Equatable, Sendable {
    public var cursorSpeed: CursorSpeed
    public var pressMilliseconds: Int
    public var textEventMilliseconds: Int
    public var keepMouseBelowMenuBar: Bool
    public var avoidDock: Bool
    public var menuBarHeight: Double
    public var dockHeight: Double

    public static let pressMsRange = 5...5000
    public static let textEventMsRange = 1...1000

    public init(
        cursorSpeed: CursorSpeed = .balanced,
        pressMilliseconds: Int = 35,
        textEventMilliseconds: Int = 8,
        keepMouseBelowMenuBar: Bool = false,
        avoidDock: Bool = false,
        menuBarHeight: Double = 25,
        dockHeight: Double = 0
    ) {
        self.cursorSpeed = cursorSpeed
        self.pressMilliseconds = min(max(pressMilliseconds, Self.pressMsRange.lowerBound), Self.pressMsRange.upperBound)
        self.textEventMilliseconds = min(max(textEventMilliseconds, Self.textEventMsRange.lowerBound), Self.textEventMsRange.upperBound)
        self.keepMouseBelowMenuBar = keepMouseBelowMenuBar
        self.avoidDock = avoidDock
        self.menuBarHeight = max(0, menuBarHeight)
        self.dockHeight = max(0, dockHeight)
    }
}

/// Maps between picture pixel coordinates (used by vision, click, and overlay tools)
/// and macOS global Quartz display coordinates (top-left origin of primary display).
public struct CoordinateMapper: Codable, Equatable, Sendable {
    public let displayBounds: FFRect
    /// Usable screen frame (excluding menu bar and Dock on all sides) in Quartz top-left coordinates.
    public let visibleBounds: FFRect?
    public let pictureWidth: Double
    public let pictureHeight: Double

    public init(
        displayBounds: FFRect,
        pictureWidth: Double,
        pictureHeight: Double,
        visibleBounds: FFRect? = nil
    ) {
        self.displayBounds = displayBounds
        self.visibleBounds = visibleBounds
        self.pictureWidth = max(1, pictureWidth)
        self.pictureHeight = max(1, pictureHeight)
    }

    public func pictureToGlobal(_ p: FFPoint) -> FFPoint {
        let nx = p.x / pictureWidth
        let ny = p.y / pictureHeight
        return FFPoint(
            x: displayBounds.x + nx * displayBounds.width,
            y: displayBounds.y + ny * displayBounds.height
        )
    }

    public func globalToPicture(_ p: FFPoint) -> FFPoint {
        let nx = (p.x - displayBounds.x) / max(1, displayBounds.width)
        let ny = (p.y - displayBounds.y) / max(1, displayBounds.height)
        return FFPoint(
            x: nx * pictureWidth,
            y: ny * pictureHeight
        )
    }

    public func globalRectToPicture(_ r: FFRect) -> FFRect {
        let tl = globalToPicture(FFPoint(x: r.x, y: r.y))
        let br = globalToPicture(FFPoint(x: r.maxX, y: r.maxY))
        return FFRect(
            x: tl.x,
            y: tl.y,
            width: max(0, br.x - tl.x),
            height: max(0, br.y - tl.y)
        )
    }

    /// Half-open pixel-input bounds: `0 <= x < pictureWidth` and `0 <= y < pictureHeight`.
    public func isInsidePicture(_ p: FFPoint) -> Bool {
        p.isFinite &&
            p.x >= 0 && p.x < pictureWidth &&
            p.y >= 0 && p.y < pictureHeight
    }

    /// Inclusive geometric-edge bounds for overlay shapes that may touch the outer border.
    public func isInsidePictureInclusive(_ p: FFPoint) -> Bool {
        p.isFinite &&
            p.x >= 0 && p.x <= pictureWidth &&
            p.y >= 0 && p.y <= pictureHeight
    }

    public func clampGlobal(_ p: FFPoint, settings: InputSettings) -> FFPoint {
        var minX = displayBounds.minX
        var maxX = displayBounds.maxX - 1
        var minY = displayBounds.minY
        var maxY = displayBounds.maxY - 1

        if settings.keepMouseBelowMenuBar {
            let visibleTop = visibleBounds?.minY ?? (displayBounds.minY + settings.menuBarHeight)
            minY = max(minY, max(visibleTop, displayBounds.minY + settings.menuBarHeight))
        }
        if settings.avoidDock {
            if let vb = visibleBounds {
                // Respect left, right, or bottom Dock placement from real screen visibleFrame
                minX = max(minX, vb.minX)
                maxX = min(maxX, vb.maxX - 1)
                maxY = min(maxY, vb.maxY - 1)
            }
            if settings.dockHeight > 0 {
                maxY = min(maxY, displayBounds.maxY - settings.dockHeight - 1)
            }
        }

        let clampedX = min(max(p.x, minX), max(minX, maxX))
        let clampedY = min(max(p.y, minY), max(minY, maxY))
        return FFPoint(x: clampedX, y: clampedY)
    }
}

public enum DrawingKind: String, Codable, Equatable, Sendable {
    case box
    case rect
    case fill
    case circle
    case arc
    case line
    case arrow
    case polyline
    case ink
    case label
    case platter
}

public struct AnnotationValidationError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct OverlayAnnotation: Codable, Equatable, Sendable {
    public var id: String
    public var kind: DrawingKind
    public var displayId: UInt32?
    public var points: [FFPoint]
    public var radius: Double?
    public var startAngle: Double?
    public var endAngle: Double?
    public var strokeColor: FFColor?
    public var fillColor: FFColor?
    public var lineWidth: Double
    public var text: String?
    public var textStyle: LabelTextStyle?
    public var fontSize: Double?
    public var fontName: String?
    public var emphasized: Bool
    public var cornerRadius: Double?
    public var inkTool: String?
    public var inkSpeed: Double?
    public var pictureWidth: Double?
    public var pictureHeight: Double?

    public init(
        id: String,
        kind: DrawingKind,
        displayId: UInt32? = nil,
        points: [FFPoint] = [],
        radius: Double? = nil,
        startAngle: Double? = nil,
        endAngle: Double? = nil,
        strokeColor: FFColor? = nil,
        fillColor: FFColor? = nil,
        lineWidth: Double = 3.0,
        text: String? = nil,
        textStyle: LabelTextStyle? = nil,
        fontSize: Double? = nil,
        fontName: String? = nil,
        emphasized: Bool = false,
        cornerRadius: Double? = nil,
        inkTool: String? = nil,
        inkSpeed: Double? = nil,
        pictureWidth: Double? = nil,
        pictureHeight: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayId = displayId
        self.points = points
        self.radius = radius
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.strokeColor = strokeColor
        self.fillColor = fillColor
        self.lineWidth = lineWidth
        self.text = text
        self.textStyle = textStyle
        self.fontSize = fontSize
        self.fontName = fontName
        self.emphasized = emphasized
        self.cornerRadius = cornerRadius
        self.inkTool = inkTool
        self.inkSpeed = inkSpeed
        self.pictureWidth = pictureWidth
        self.pictureHeight = pictureHeight
    }

    /// Shared geometry and required-field validation used by both DSL and direct RPC paths.
    public func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnnotationValidationError("Annotation id must be non-empty.")
        }
        guard lineWidth.isFinite, lineWidth > 0, lineWidth <= 200 else {
            throw AnnotationValidationError("Annotation lineWidth must be finite and in (0, 200].")
        }
        guard points.allSatisfy(\.isFinite) else {
            throw AnnotationValidationError("All annotation coordinates must be finite.")
        }

        switch kind {
        case .box, .rect, .fill, .platter:
            guard points.count >= 2 else {
                throw AnnotationValidationError("\(kind.rawValue) requires two corner points (x1,y1) and (x2,y2).")
            }
            guard points[1].x > points[0].x && points[1].y > points[0].y else {
                throw AnnotationValidationError("\(kind.rawValue) requires x2 > x1 and y2 > y1.")
            }
            if let cr = cornerRadius, (!cr.isFinite || cr < 0) {
                throw AnnotationValidationError("cornerRadius must be finite and nonnegative.")
            }
        case .circle:
            guard points.count >= 1 else {
                throw AnnotationValidationError("circle requires a center point (x, y).")
            }
            guard let r = radius, r.isFinite, r > 0 else {
                throw AnnotationValidationError("circle requires a positive finite radius.")
            }
        case .arc:
            guard points.count >= 1 else {
                throw AnnotationValidationError("arc requires a center point (x, y).")
            }
            guard let r = radius, r.isFinite, r > 0 else {
                throw AnnotationValidationError("arc requires a positive finite radius.")
            }
            if let sa = startAngle, !sa.isFinite {
                throw AnnotationValidationError("arc startAngle must be finite.")
            }
            if let ea = endAngle, !ea.isFinite {
                throw AnnotationValidationError("arc endAngle must be finite.")
            }
        case .line, .arrow:
            guard points.count >= 2 else {
                throw AnnotationValidationError("\(kind.rawValue) requires two endpoints.")
            }
            guard points[0] != points[1] else {
                throw AnnotationValidationError("\(kind.rawValue) endpoints must be distinct.")
            }
        case .polyline, .ink:
            guard points.count >= 2 else {
                throw AnnotationValidationError("\(kind.rawValue) requires at least two points.")
            }
            guard let first = points.first,
                  points.dropFirst().contains(where: { $0 != first }) else {
                throw AnnotationValidationError("\(kind.rawValue) requires at least two distinct points.")
            }
        case .label:
            guard points.count >= 1 else {
                throw AnnotationValidationError("label requires an anchor point (x, y).")
            }
            guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                throw AnnotationValidationError("label requires non-empty text.")
            }
            if let fs = fontSize, (!fs.isFinite || fs <= 0 || fs > 300) {
                throw AnnotationValidationError("label fontSize must be finite and in (0, 300].")
            }
        }
    }
}
