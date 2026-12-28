import AppKit
import CoreGraphics
import Foundation
import FreefallCore
import QuartzCore

private struct ConfirmationDrawReceipt: Equatable {
    let displayId: UInt32
    let confirmId: String
    let revision: UInt64
}

/// Native screen-point confirmation prompt specification — completely independent of
/// picture-width annotation scaling so the approval ID and instructions can NEVER scale offscreen (#18).
private struct ConfirmationOverlayState {
    let confirmId: String
    let displayId: UInt32
    let revision: UInt64
    let targetPoint: FFPoint
    let pictureWidth: Double
    let pictureHeight: Double
    let text: String
}

private final class OverlayCanvasView: NSView {
    let displayId: UInt32
    var annotations: [OverlayAnnotation] = []
    var confirmationState: ConfirmationOverlayState? = nil
    var targetOverlayRevision: UInt64 = 0
    var onDidRender: ((UInt32, UInt64, ConfirmationDrawReceipt?) -> Void)?
    private var previousDirtyRect: CGRect = .null

    init(frame: NSRect, displayId: UInt32) {
        self.displayId = displayId
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var isFlipped: Bool { true }

    func resetDirtyTracking() {
        previousDirtyRect = bounds
    }

    func computeAndAdvanceDirtyRect(forceFullBounds: Bool = false) -> CGRect {
        if forceFullBounds || confirmationState != nil {
            previousDirtyRect = bounds
            return bounds
        }
        var nextRect = CGRect.null
        for ann in annotations {
            nextRect = nextRect.union(conservativeBounds(for: ann))
        }
        let combined = previousDirtyRect.union(nextRect)
        previousDirtyRect = nextRect
        if combined.isNull || combined.isEmpty {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let clipped = combined.intersection(bounds)
        return clipped.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1) : clipped
    }

    private func conservativeBounds(for ann: OverlayAnnotation) -> CGRect {
        let pad: CGFloat = max(48.0, scaleScalar(ann.lineWidth, for: ann) * 6.0)
        switch ann.kind {
        case .circle, .arc:
            guard let cPt = ann.points.first, let rawR = ann.radius else { return bounds }
            let c = mapPoint(cPt, for: ann)
            let r = scaleScalar(rawR, for: ann) + pad
            return CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        case .label:
            guard let anchor = ann.points.first, let text = ann.text else { return bounds }
            let pt = mapPoint(anchor, for: ann)
            let baseSize = ann.fontSize ?? (ann.textStyle?.defaultFontSize ?? 15.0)
            let fontSize = max(10.0, scaleScalar(baseSize, for: ann))
            let lineCount = max(1, text.split(separator: "\n", omittingEmptySubsequences: false).count)
            let estW = CGFloat(text.count) * fontSize * 1.5 + 120.0
            let estH = CGFloat(lineCount) * fontSize * 2.2 + 48.0
            return CGRect(x: pt.x - 24, y: pt.y - 24, width: estW, height: estH)
        default:
            guard !ann.points.isEmpty else { return bounds }
            var minX = CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            for p in ann.points {
                let mp = mapPoint(p, for: ann)
                if mp.x < minX { minX = mp.x }
                if mp.y < minY { minY = mp.y }
                if mp.x > maxX { maxX = mp.x }
                if mp.y > maxY { maxY = mp.y }
            }
            return CGRect(x: minX - pad, y: minY - pad, width: (maxX - minX) + pad * 2, height: (maxY - minY) + pad * 2)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        for ann in annotations {
            drawAnnotation(ann, in: ctx)
        }

        // Render and strictly verify confirmation prompt geometry in native screen points (#18)
        var verifiedReceipt: ConfirmationDrawReceipt? = nil
        if let conf = confirmationState, conf.displayId == displayId {
            if drawVerifiedConfirmation(conf, in: ctx, dirtyRect: dirtyRect) {
                verifiedReceipt = ConfirmationDrawReceipt(
                    displayId: conf.displayId,
                    confirmId: conf.confirmId,
                    revision: conf.revision
                )
            }
        }
        onDidRender?(displayId, targetOverlayRevision, verifiedReceipt)
    }

    /// Lays out and draws the confirmation target marker + leader line + text pill in fixed native screen points.
    /// - Target bullseye is ALWAYS centered at the EXACT requested `(cx, cy)` (zero target offset)
    /// - Exact inclusive `dirtyRect` check (no 1pt expansion!) (#8)
    /// - Unconstrained-height text measurement so clipped text is NEVER certified (#8)
    /// - Requires non-overlapping pill placement that leaves the actual target center visible (#8)
    private func drawVerifiedConfirmation(_ conf: ConfirmationOverlayState, in ctx: CGContext, dirtyRect: CGRect)
        -> Bool
    {
        let sx = Double(bounds.width) / max(1.0, conf.pictureWidth)
        let sy = Double(bounds.height) / max(1.0, conf.pictureHeight)
        let cx = CGFloat(conf.targetPoint.x * sx)
        let cy = CGFloat(conf.targetPoint.y * sy)
        guard cx.isFinite && cy.isFinite else { return false }

        // Target coordinate must actually lie within this display canvas
        let eps: CGFloat = 0.5
        guard cx >= -eps && cx <= bounds.width + eps && cy >= -eps && cy <= bounds.height + eps else {
            return false
        }
        let clampedTarget = CGPoint(
            x: min(max(cx, 0.0), bounds.width),
            y: min(max(cy, 0.0), bounds.height)
        )
        // Exact inclusive containment in the ACTUAL dirtyRect (zero 1pt expansion!) (#8)
        guard
            clampedTarget.x >= dirtyRect.minX && clampedTarget.x <= dirtyRect.maxX && clampedTarget.y >= dirtyRect.minY
                && clampedTarget.y <= dirtyRect.maxY
        else {
            return false
        }

        let margin: CGFloat = 12.0
        guard bounds.width >= 160.0 && bounds.height >= 80.0 else { return false }

        // 1. Target bullseye centered EXACTLY on `clampedTarget` (distance from target == 0.0!)
        let ringRadius: CGFloat = 24.0
        let ringRect = CGRect(
            x: clampedTarget.x - ringRadius,
            y: clampedTarget.y - ringRadius,
            width: ringRadius * 2,
            height: ringRadius * 2
        )

        // 2. Measure COMPLETE wrapped confirmation text with UNCONSTRAINED height (#8)!
        let font = NSFont.systemFont(ofSize: 14.0, weight: .bold)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
        let attrStr = NSAttributedString(string: conf.text, attributes: attrs)
        let padX: CGFloat = 14.0
        let padY: CGFloat = 8.0
        let maxTextWidth = min(520.0, bounds.width - (margin * 2) - (padX * 2))
        guard maxTextWidth >= 100.0 else { return false }

        let measured = attrStr.boundingRect(
            with: NSSize(width: maxTextWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let textW = ceil(measured.width)
        let textH = ceil(measured.height)
        let pillW = textW + padX * 2
        let pillH = textH + padY * 2

        // Fail closed immediately if complete text pill cannot fit within the canvas margins (#8)
        guard pillW <= bounds.width - margin * 2 && pillH <= bounds.height - margin * 2 else {
            return false
        }

        // 3. Choose a non-overlapping pill placement that leaves the actual target center clearly visible (#8)
        let targetClearance = CGRect(
            x: clampedTarget.x - 12.0,
            y: clampedTarget.y - 12.0,
            width: 24.0,
            height: 24.0
        )
        let clampedCenterX = min(max(clampedTarget.x - pillW / 2.0, margin), bounds.width - margin - pillW)
        let clampedCenterY = min(max(clampedTarget.y - pillH / 2.0, margin), bounds.height - margin - pillH)
        let candidates: [CGRect] = [
            // Above target
            CGRect(x: clampedCenterX, y: clampedTarget.y - ringRadius - pillH - 12.0, width: pillW, height: pillH),
            // Below target
            CGRect(x: clampedCenterX, y: clampedTarget.y + ringRadius + 12.0, width: pillW, height: pillH),
            // Right of target
            CGRect(x: clampedTarget.x + ringRadius + 12.0, y: clampedCenterY, width: pillW, height: pillH),
            // Left of target
            CGRect(x: clampedTarget.x - ringRadius - pillW - 12.0, y: clampedCenterY, width: pillW, height: pillH),
            // Clamped top or bottom fallback (still verified non-overlapping with targetClearance!)
            CGRect(x: clampedCenterX, y: margin, width: pillW, height: pillH),
            CGRect(x: clampedCenterX, y: bounds.height - margin - pillH, width: pillW, height: pillH)
        ]

        guard
            let pillRect = candidates.first(where: { cand in
                bounds.contains(cand) && dirtyRect.contains(cand) && !cand.intersects(targetClearance)
            })
        else {
            // No valid non-overlapping layout fits inside the visible canvas & dirtyRect -> fail closed!
            return false
        }

        // Compute leader line anchor on the pill edge nearest to the exact target
        let anchorX = min(max(clampedTarget.x, pillRect.minX + 10.0), pillRect.maxX - 10.0)
        let anchorY = min(max(clampedTarget.y, pillRect.minY + 10.0), pillRect.maxY - 10.0)
        let leaderStart = CGPoint(x: anchorX, y: anchorY)

        ctx.saveGState()
        // Draw leader line connecting pill directly to exact target coordinate
        ctx.setLineWidth(2.5)
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.04, alpha: 0.95).cgColor)
        ctx.move(to: leaderStart)
        ctx.addLine(to: clampedTarget)
        ctx.strokePath()

        // Draw target ring + center bullseye dot centered EXACTLY at `clampedTarget`
        ctx.setLineWidth(4.0)
        ctx.setFillColor(NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.04, alpha: 0.25).cgColor)
        ctx.fillEllipse(in: ringRect)
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0).cgColor)
        ctx.strokeEllipse(in: ringRect)
        let dotRect = CGRect(x: clampedTarget.x - 5.0, y: clampedTarget.y - 5.0, width: 10.0, height: 10.0)
        ctx.setFillColor(NSColor(calibratedRed: 1.0, green: 0.25, blue: 0.2, alpha: 1.0).cgColor)
        ctx.fillEllipse(in: dotRect)

        // Draw clamped pill badge + wrapped text
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2), blur: 8, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setFillColor(NSColor(calibratedRed: 0.1, green: 0.1, blue: 0.14, alpha: 0.94).cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setLineWidth(1.5)
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.04, alpha: 0.9).cgColor)
        ctx.addPath(pillPath)
        ctx.strokePath()

        let textRect = CGRect(x: pillRect.minX + padX, y: pillRect.minY + padY, width: textW, height: textH)
        attrStr.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        ctx.restoreGState()
        return true
    }

    private func mapPoint(_ p: FFPoint, for ann: OverlayAnnotation) -> CGPoint {
        let picW = ann.pictureWidth ?? Double(bounds.width)
        let picH = ann.pictureHeight ?? Double(bounds.height)
        let sx = Double(bounds.width) / max(1, picW)
        let sy = Double(bounds.height) / max(1, picH)
        return CGPoint(x: p.x * sx, y: p.y * sy)
    }

    private func scaleScalar(_ v: Double, for ann: OverlayAnnotation) -> CGFloat {
        let picW = ann.pictureWidth ?? Double(bounds.width)
        return CGFloat(v * (Double(bounds.width) / max(1, picW)))
    }

    private func nsColor(_ c: FFColor) -> NSColor {
        NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }

    private func drawAnnotation(_ ann: OverlayAnnotation, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let lineWidth = max(1.0, scaleScalar(ann.lineWidth, for: ann))
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch ann.kind {
        case .box, .rect, .fill:
            guard ann.points.count >= 2 else { return }
            let p1 = mapPoint(ann.points[0], for: ann)
            let p2 = mapPoint(ann.points[1], for: ann)
            let rect = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
            let corner = ann.kind == .box ? min(8.0, min(rect.width, rect.height) * 0.15) : 0.0
            let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            if let fill = ann.fillColor {
                ctx.setFillColor(nsColor(fill).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            }
            if let stroke = ann.strokeColor {
                ctx.setStrokeColor(nsColor(stroke).cgColor)
                ctx.addPath(path)
                ctx.strokePath()
            }

        case .platter:
            guard ann.points.count >= 2 else { return }
            let p1 = mapPoint(ann.points[0], for: ann)
            let p2 = mapPoint(ann.points[1], for: ann)
            let rect = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
            let r = min(scaleScalar(ann.cornerRadius ?? 16.0, for: ann), min(rect.width, rect.height) / 2.0)
            let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.setShadow(
                offset: CGSize(width: 0, height: -4), blur: 18, color: NSColor.black.withAlphaComponent(0.28).cgColor)
            let fill = ann.fillColor ?? FFColor(r: 0.12, g: 0.14, b: 0.18, a: 0.72)
            ctx.setFillColor(nsColor(fill).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
            ctx.setLineWidth(1.25)
            ctx.addPath(path)
            ctx.strokePath()

        case .circle:
            guard let centerPt = ann.points.first, let rawR = ann.radius else { return }
            let c = mapPoint(centerPt, for: ann)
            let r = scaleScalar(rawR, for: ann)
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            if let fill = ann.fillColor {
                ctx.setFillColor(nsColor(fill).cgColor)
                ctx.fillEllipse(in: rect)
            }
            if let stroke = ann.strokeColor {
                ctx.setStrokeColor(nsColor(stroke).cgColor)
                ctx.strokeEllipse(in: rect)
            }

        case .arc:
            guard let centerPt = ann.points.first, let rawR = ann.radius else { return }
            let c = mapPoint(centerPt, for: ann)
            let r = scaleScalar(rawR, for: ann)
            let startRad = CGFloat((ann.startAngle ?? 0) * .pi / 180.0)
            let endRad = CGFloat((ann.endAngle ?? 180) * .pi / 180.0)
            ctx.setStrokeColor(nsColor(ann.strokeColor ?? .accentBlue).cgColor)
            ctx.addArc(center: c, radius: r, startAngle: startRad, endAngle: endRad, clockwise: false)
            ctx.strokePath()

        case .line, .arrow:
            guard ann.points.count >= 2 else { return }
            let p1 = mapPoint(ann.points[0], for: ann)
            let p2 = mapPoint(ann.points[1], for: ann)
            let color = nsColor(ann.strokeColor ?? .accentRed).cgColor
            ctx.setStrokeColor(color)
            ctx.move(to: p1)
            ctx.addLine(to: p2)
            ctx.strokePath()

            if ann.kind == .arrow {
                let angle = atan2(p2.y - p1.y, p2.x - p1.x)
                let headLen = max(12.0, lineWidth * 4.2)
                let spread: CGFloat = .pi / 6.5
                let left = CGPoint(x: p2.x - headLen * cos(angle - spread), y: p2.y - headLen * sin(angle - spread))
                let right = CGPoint(x: p2.x - headLen * cos(angle + spread), y: p2.y - headLen * sin(angle + spread))
                ctx.setFillColor(color)
                ctx.move(to: p2)
                ctx.addLine(to: left)
                ctx.addLine(to: right)
                ctx.closePath()
                ctx.fillPath()
            }

        case .polyline, .ink:
            guard ann.points.count >= 2 else { return }
            let mapped = ann.points.map { mapPoint($0, for: ann) }
            var strokeColor = ann.strokeColor ?? .accentRed
            if ann.inkTool == "marker" || ann.inkTool == "highlighter" {
                strokeColor.a = min(strokeColor.a, 0.42)
            }
            ctx.setStrokeColor(nsColor(strokeColor).cgColor)
            ctx.move(to: mapped[0])
            if ann.kind == .ink && mapped.count >= 3 {
                for i in 1..<(mapped.count - 1) {
                    let mid = CGPoint(x: (mapped[i].x + mapped[i + 1].x) / 2, y: (mapped[i].y + mapped[i + 1].y) / 2)
                    ctx.addQuadCurve(to: mid, control: mapped[i])
                }
                ctx.addLine(to: mapped.last!)
            } else {
                for p in mapped.dropFirst() {
                    ctx.addLine(to: p)
                }
            }
            ctx.strokePath()

        case .label:
            guard let anchor = ann.points.first, let text = ann.text, !text.isEmpty else { return }
            let pt = mapPoint(anchor, for: ann)
            let baseSize = ann.fontSize ?? (ann.textStyle?.defaultFontSize ?? 15.0)
            let fontSize = max(10.0, scaleScalar(baseSize, for: ann))
            let weight: NSFont.Weight = ann.emphasized ? .bold : .semibold
            let font: NSFont
            if let fn = ann.fontName, let custom = NSFont(name: fn, size: fontSize) {
                font = custom
            } else {
                font = NSFont.systemFont(ofSize: fontSize, weight: weight)
            }
            let fg = nsColor(ann.strokeColor ?? .white)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fg
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let textSize = attrStr.size()
            let padX: CGFloat = 10
            let padY: CGFloat = 5
            let pillRect = CGRect(
                x: pt.x,
                y: pt.y,
                width: textSize.width + padX * 2,
                height: textSize.height + padY * 2
            )
            if let bg = ann.fillColor, bg.a > 0.01 {
                let path = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -2), blur: 8, color: NSColor.black.withAlphaComponent(0.3).cgColor)
                ctx.setFillColor(nsColor(bg).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
            }
            attrStr.draw(at: CGPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
        }
    }
}

enum OverlayBatchOp {
    case upsert(OverlayAnnotation)
    case clear(String?)
}

/// Manages click-through transparent overlay windows across connected displays.
/// - Strictly separates internal confirmation UI from public annotations
/// - Renders confirmation prompts in fixed native screen points clamped wholly within display bounds
/// - Certifies confirmation ONLY after verified CGContext rendering of ring + complete unclamped text
final class DrawingOverlayManager: @unchecked Sendable {
    static let reservedConfirmationPrefix = "freefall-confirm-"

    private let stateLock = NSLock()
    /// Serializes `syncRender` write -> verify -> rollback transactions so two concurrent failing
    /// synchronous writes can never capture each other's unverified state as a rollback baseline (R17 #8).
    /// Lock ordering: ALWAYS `syncRenderLock` -> (`stateLock` OR `DispatchQueue.main.sync` -> `stateLock`);
    /// main thread NEVER acquires `syncRenderLock`.
    private let syncRenderLock = NSLock()
    private var windows: [UInt32: NSWindow] = [:]
    private var views: [UInt32: OverlayCanvasView] = [:]
    private var annotationsByID: [String: OverlayAnnotation] = [:]
    private var order: [String] = []
    private var activeConfirmation: ConfirmationOverlayState? = nil
    private var confirmationRevCounter: UInt64 = 0
    private var lastVerifiedConfirmationReceipt: ConfirmationDrawReceipt? = nil
    private var overlayRevCounter: UInt64 = 0
    private var lastWriterRevById: [String: UInt64] = [:]
    private var screenSyncSweptPriorRev: [String: (syncRev: UInt64, priorRev: UInt64)] = [:]
    private var lastClearAllRev: UInt64 = 0
    private var activeSyncRenderRev: UInt64? = nil
    private var recentScreenSyncs: [(rev: UInt64, activeIDs: Set<UInt32>)] = []
    private var lastRenderedOverlayRevByDisplay: [UInt32: UInt64] = [:]
    private var redrawScheduled = false
    private var _renderedGeneration: UInt64 = 0
    private var _hasWindows = false

    var onDisplayDisconnected: ((UInt32) -> Void)?
    var onConfirmationPresentationLost: ((String, String) -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncWindowFramesToScreens()
        }
    }

    var hasActiveOverlayWindows: Bool {
        stateLock.withLock { _hasWindows }
    }

    var renderedGeneration: UInt64 {
        stateLock.withLock { _renderedGeneration }
    }

    func listAnnotations() -> [OverlayAnnotation] {
        stateLock.withLock { order.compactMap { annotationsByID[$0] } }
    }

    /// Returns `true` if any screen-configuration sync occurred AFTER `targetRev` during which
    /// the annotation's explicit `displayId` was absent from the connected display set (R18 #4).
    /// Must be called under `stateLock`.
    private func isDisplayDisconnectedAfter(_ ann: OverlayAnnotation, targetRev: UInt64) -> Bool {
        guard let did = ann.displayId else { return false }
        for snap in recentScreenSyncs where snap.rev > targetRev {
            if !snap.activeIDs.contains(did) {
                return true
            }
        }
        return false
    }

    /// Returns `true` if `targetRev` is still the effective owner for rolling back `id` — either
    /// directly (`lastWriterRevById[id] == targetRev`), or when the ONLY subsequent writer was
    /// `syncWindowFramesToScreens` sweeping this unverified write's disconnected target display (R19 #4).
    /// Must be called under `stateLock`.
    private func isStillOwnerForRollback(id: String, targetRev: UInt64) -> Bool {
        guard lastClearAllRev <= targetRev else { return false }
        if lastWriterRevById[id] == targetRev {
            return true
        }
        if let currentRev = lastWriterRevById[id],
            let swept = screenSyncSweptPriorRev[id],
            swept.syncRev == currentRev,
            swept.priorRev == targetRev
        {
            return true
        }
        return false
    }

    /// Keeps `lastWriterRevById` bounded over long-lived daemons by trimming only the oldest
    /// absent-ID tombstones strictly older than any in-flight `syncRender` revision (must be called under `stateLock`, R17 #7).
    private func pruneAbsentWriterRevsIfNeeded() {
        guard lastWriterRevById.count > 4096 else { return }
        let protectedCutoff = activeSyncRenderRev ?? UInt64.max
        let absentEntries = lastWriterRevById.filter { annotationsByID[$0.key] == nil && $0.value < protectedCutoff }
        guard absentEntries.count > 2048 else { return }
        let sortedOldest = absentEntries.sorted { $0.value < $1.value }
        let dropCount = absentEntries.count - 2048
        for i in 0..<dropCount {
            let k = sortedOldest[i].key
            lastWriterRevById.removeValue(forKey: k)
            screenSyncSweptPriorRev.removeValue(forKey: k)
        }
    }

    @discardableResult
    func upsert(annotation: OverlayAnnotation, syncRender: Bool = false) throws -> UInt64 {
        if syncRender { syncRenderLock.lock() }
        defer { if syncRender { syncRenderLock.unlock() } }

        let targetDisplayId = annotation.displayId ?? CGMainDisplayID()
        let (shouldSchedule, targetRev, previousAnnotation, savedOrder): (Bool, UInt64, OverlayAnnotation?, [String]) =
            stateLock.withLock {
                let initialOrder = order
                overlayRevCounter &+= 1
                let rev = overlayRevCounter
                let prev = annotationsByID[annotation.id]
                if prev == nil {
                    if !order.contains(annotation.id) {
                        order.append(annotation.id)
                    }
                }
                annotationsByID[annotation.id] = annotation
                lastWriterRevById[annotation.id] = rev
                screenSyncSweptPriorRev.removeValue(forKey: annotation.id)
                if syncRender {
                    activeSyncRenderRev = rev
                    redrawScheduled = false
                    return (false, rev, prev, initialOrder)
                }
                let s = !redrawScheduled
                redrawScheduled = true
                return (s, rev, prev, initialOrder)
            }

        if syncRender {
            defer {
                stateLock.withLock {
                    if activeSyncRenderRev == targetRev {
                        activeSyncRenderRev = nil
                    }
                    pruneAbsentWriterRevsIfNeeded()
                }
            }
            var verified = false
            DispatchQueue.main.sync {
                guard self.screenForDisplayID(targetDisplayId) != nil,
                    self.ensureWindow(for: targetDisplayId) != nil
                else {
                    return
                }
                self.flushRedraw(forceDisplay: true)
                let revReached = self.stateLock.withLock {
                    (self.lastRenderedOverlayRevByDisplay[targetDisplayId] ?? 0) >= targetRev
                }
                let winVisible =
                    (self.windows[targetDisplayId]?.isVisible ?? false)
                    && (self.windows[targetDisplayId]?.alphaValue ?? 0) >= 0.99
                verified = revReached && winVisible
            }
            guard verified else {
                // Roll back ONLY if no later clear-all or concurrent client write superseded this write.
                // If only a screen sync swept this write's disconnected target display, still restore `prev`
                // in its original z-order provided `prev`'s own display remains connected (P3-3, R16 #7, R17 #6, R18 #4, R19 #4, R20 #4).
                stateLock.withLock {
                    if isStillOwnerForRollback(id: annotation.id, targetRev: targetRev) {
                        overlayRevCounter &+= 1
                        let rollbackRev = overlayRevCounter
                        if let prev = previousAnnotation, !isDisplayDisconnectedAfter(prev, targetRev: targetRev) {
                            annotationsByID[annotation.id] = prev
                        } else {
                            annotationsByID.removeValue(forKey: annotation.id)
                        }
                        lastWriterRevById[annotation.id] = rollbackRev
                        screenSyncSweptPriorRev.removeValue(forKey: annotation.id)
                        let liveKeys = Set(annotationsByID.keys)
                        var rebuiltOrder: [String] = []
                        rebuiltOrder.reserveCapacity(liveKeys.count)
                        var seen = Set<String>()
                        for id in savedOrder where liveKeys.contains(id) && !seen.contains(id) {
                            rebuiltOrder.append(id)
                            seen.insert(id)
                        }
                        for id in order where liveKeys.contains(id) && !seen.contains(id) {
                            rebuiltOrder.append(id)
                            seen.insert(id)
                        }
                        for id in liveKeys where !seen.contains(id) {
                            rebuiltOrder.append(id)
                            seen.insert(id)
                        }
                        order = rebuiltOrder
                    }
                }
                DispatchQueue.main.sync {
                    self.flushRedraw(forceDisplay: false)
                }
                throw NSError(
                    domain: "FreefallOverlay", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Overlay syncRender failed: display \(targetDisplayId) did not produce a verified draw receipt for revision \(targetRev)."
                    ])
            }
            return renderedGeneration
        } else if shouldSchedule {
            DispatchQueue.main.async { self.flushRedraw(forceDisplay: false) }
        }
        return renderedGeneration
    }

    private enum BatchOverlayValue: Equatable {
        case present(OverlayAnnotation)
        case absent
    }

    /// Atomically applies a batch of overlay operations (`overlay.draw_dsl`).
    /// When `syncRender == true`, serializes write->verify->rollback via `syncRenderLock` and protects
    /// rollback tombstones until completion so even >4,096 cleared annotations roll back cleanly (R15 #2, R16 #7, R17 #6/#7/#8).
    func applyBatch(_ ops: [OverlayBatchOp], syncRender: Bool = false) throws -> (
        ids: [String], renderedGeneration: UInt64
    ) {
        if syncRender { syncRenderLock.lock() }
        defer { if syncRender { syncRenderLock.unlock() } }

        let mainID = CGMainDisplayID()
        let (
            shouldSchedule, targetRev, savedOrder, touchedPrev, upsertedDisplays, clearedDisplays, drawnIds, hadClearAll
        ): (Bool, UInt64, [String], [String: BatchOverlayValue], Set<UInt32>, Set<UInt32>, [String], Bool) =
            stateLock.withLock {
                overlayRevCounter &+= 1
                let rev = overlayRevCounter
                if syncRender {
                    activeSyncRenderRev = rev
                }
                let initialOrder = order
                var prevById: [String: BatchOverlayValue] = [:]
                var upDisplays = Set<UInt32>()
                var clrDisplays = Set<UInt32>()
                var ids: [String] = []
                var clearAll = false

                for op in ops {
                    switch op {
                    case .upsert(let ann):
                        if prevById[ann.id] == nil {
                            prevById[ann.id] = annotationsByID[ann.id].map { .present($0) } ?? .absent
                        }
                        if annotationsByID[ann.id] == nil && !order.contains(ann.id) {
                            order.append(ann.id)
                        }
                        annotationsByID[ann.id] = ann
                        lastWriterRevById[ann.id] = rev
                        screenSyncSweptPriorRev.removeValue(forKey: ann.id)
                        upDisplays.insert(ann.displayId ?? mainID)
                        ids.append(ann.id)
                    case .clear(let cid):
                        if let cid = cid, !cid.isEmpty {
                            if prevById[cid] == nil {
                                prevById[cid] = annotationsByID[cid].map { .present($0) } ?? .absent
                            }
                            if let removed = annotationsByID.removeValue(forKey: cid) {
                                clrDisplays.insert(removed.displayId ?? mainID)
                            }
                            order.removeAll { $0 == cid }
                            lastWriterRevById[cid] = rev
                            screenSyncSweptPriorRev.removeValue(forKey: cid)
                        } else {
                            clearAll = true
                            for (existingId, ann) in annotationsByID {
                                if prevById[existingId] == nil {
                                    prevById[existingId] = .present(ann)
                                }
                                clrDisplays.insert(ann.displayId ?? mainID)
                            }
                            annotationsByID.removeAll()
                            order.removeAll()
                            lastClearAllRev = rev
                            lastWriterRevById.removeAll()
                            screenSyncSweptPriorRev.removeAll()
                            for touchedId in prevById.keys {
                                lastWriterRevById[touchedId] = rev
                            }
                        }
                    }
                }
                if syncRender {
                    redrawScheduled = false
                    return (false, rev, initialOrder, prevById, upDisplays, clrDisplays, ids, clearAll)
                }
                pruneAbsentWriterRevsIfNeeded()
                let s = !redrawScheduled
                redrawScheduled = true
                return (s, rev, initialOrder, prevById, upDisplays, clrDisplays, ids, clearAll)
            }

        if syncRender {
            defer {
                stateLock.withLock {
                    if activeSyncRenderRev == targetRev {
                        activeSyncRenderRev = nil
                    }
                    pruneAbsentWriterRevsIfNeeded()
                }
            }
            let activeDisplaysAfterBatch: Set<UInt32> = stateLock.withLock {
                var s = Set<UInt32>()
                for ann in annotationsByID.values {
                    s.insert(ann.displayId ?? mainID)
                }
                return s
            }
            var failedReason: String? = nil
            DispatchQueue.main.sync {
                let mustRenderDisplays = upsertedDisplays.intersection(activeDisplaysAfterBatch)
                for did in mustRenderDisplays {
                    guard self.screenForDisplayID(did) != nil,
                        self.ensureWindow(for: did) != nil
                    else {
                        failedReason = "Display \(did) unavailable for syncRender batch."
                        return
                    }
                }
                let clearCandidates = hadClearAll ? Set(self.windows.keys).union(clearedDisplays) : clearedDisplays
                let existingClearedWindows = clearCandidates.filter {
                    self.windows[$0] != nil && self.screenForDisplayID($0) != nil
                }
                self.flushRedraw(forceDisplay: true)
                let renderedMap = self.stateLock.withLock { self.lastRenderedOverlayRevByDisplay }
                for did in mustRenderDisplays {
                    let revReached = (renderedMap[did] ?? 0) >= targetRev
                    let winVisible =
                        (self.windows[did]?.isVisible ?? false) && (self.windows[did]?.alphaValue ?? 0) >= 0.99
                    if !revReached || !winVisible {
                        failedReason =
                            "Display \(did) did not produce a verified draw receipt for batch revision \(targetRev)."
                        return
                    }
                }
                for did in existingClearedWindows {
                    if (renderedMap[did] ?? 0) < targetRev {
                        failedReason = "Display \(did) did not confirm clear receipt for batch revision \(targetRev)."
                        return
                    }
                }
            }
            if let reason = failedReason {
                // Roll back ONLY entries where this batch is still the last writer AND no later
                // clear-all superseded this batch, restoring original z-order without resurrecting
                // annotations cleared by another session or display disconnect (R15 #2, R16 #7, R17 #6/#7/#8)!
                stateLock.withLock {
                    if lastClearAllRev <= targetRev {
                        overlayRevCounter &+= 1
                        let rollbackRev = overlayRevCounter
                        var anyChanged = false
                        for (id, prevVal) in touchedPrev {
                            guard isStillOwnerForRollback(id: id, targetRev: targetRev) else { continue }
                            switch prevVal {
                            case .present(let prev):
                                if isDisplayDisconnectedAfter(prev, targetRev: targetRev) {
                                    annotationsByID.removeValue(forKey: id)
                                } else {
                                    annotationsByID[id] = prev
                                }
                            case .absent:
                                annotationsByID.removeValue(forKey: id)
                            }
                            lastWriterRevById[id] = rollbackRev
                            screenSyncSweptPriorRev.removeValue(forKey: id)
                            anyChanged = true
                        }
                        if anyChanged {
                            let liveKeys = Set(annotationsByID.keys)
                            var rebuiltOrder: [String] = []
                            rebuiltOrder.reserveCapacity(liveKeys.count)
                            var seen = Set<String>()
                            for id in savedOrder where liveKeys.contains(id) && !seen.contains(id) {
                                rebuiltOrder.append(id)
                                seen.insert(id)
                            }
                            for id in order where liveKeys.contains(id) && !seen.contains(id) {
                                rebuiltOrder.append(id)
                                seen.insert(id)
                            }
                            for id in liveKeys where !seen.contains(id) {
                                rebuiltOrder.append(id)
                                seen.insert(id)
                            }
                            order = rebuiltOrder
                        }
                    }
                }
                DispatchQueue.main.sync {
                    self.flushRedraw(forceDisplay: false)
                }
                throw NSError(
                    domain: "FreefallOverlay", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Overlay batch syncRender failed: \(reason)"
                    ])
            }
            return (ids: drawnIds, renderedGeneration: renderedGeneration)
        } else if shouldSchedule {
            DispatchQueue.main.async { self.flushRedraw(forceDisplay: false) }
        }
        return (ids: drawnIds, renderedGeneration: renderedGeneration)
    }

    @discardableResult
    func clear(id: String?, syncRender: Bool = false) throws -> UInt64 {
        if syncRender { syncRenderLock.lock() }
        defer { if syncRender { syncRenderLock.unlock() } }

        let mainID = CGMainDisplayID()
        let (shouldSchedule, targetRev, affectedDisplays): (Bool, UInt64, Set<UInt32>) = stateLock.withLock {
            overlayRevCounter &+= 1
            let rev = overlayRevCounter
            var displays = Set<UInt32>()
            if let id = id, !id.isEmpty {
                if let removed = annotationsByID.removeValue(forKey: id) {
                    displays.insert(removed.displayId ?? mainID)
                }
                order.removeAll { $0 == id }
                lastWriterRevById[id] = rev
                screenSyncSweptPriorRev.removeValue(forKey: id)
                pruneAbsentWriterRevsIfNeeded()
            } else {
                for ann in annotationsByID.values {
                    displays.insert(ann.displayId ?? mainID)
                }
                annotationsByID.removeAll()
                order.removeAll()
                lastClearAllRev = rev
                lastWriterRevById.removeAll()
                screenSyncSweptPriorRev.removeAll()
            }
            if syncRender {
                redrawScheduled = false
                return (false, rev, displays)
            }
            let s = !redrawScheduled
            redrawScheduled = true
            return (s, rev, displays)
        }

        if syncRender {
            var failedDisplay: UInt32? = nil
            DispatchQueue.main.sync {
                let candidateDisplays =
                    (id == nil || id?.isEmpty == true)
                    ? Set(self.windows.keys).union(affectedDisplays)
                    : affectedDisplays
                let existingWindowsToVerify = candidateDisplays.filter {
                    self.windows[$0] != nil && self.screenForDisplayID($0) != nil
                }
                self.flushRedraw(forceDisplay: true)
                let renderedMap = self.stateLock.withLock { self.lastRenderedOverlayRevByDisplay }
                for did in existingWindowsToVerify {
                    if (renderedMap[did] ?? 0) < targetRev {
                        failedDisplay = did
                        break
                    }
                }
            }
            if let did = failedDisplay {
                throw NSError(
                    domain: "FreefallOverlay", code: 409,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Overlay clear syncRender failed: display \(did) did not confirm draw receipt for revision \(targetRev)."
                    ])
            }
            return renderedGeneration
        } else if shouldSchedule {
            DispatchQueue.main.async { self.flushRedraw(forceDisplay: false) }
        }
        return renderedGeneration
    }

    /// Synchronously presents a private confirmation prompt on `displayId` in native screen points,
    /// clamped wholly inside the display bounds, and requires an exact CGContext draw receipt before returning `true`.
    func presentConfirmation(
        confirmId: String,
        displayId: UInt32,
        targetPoint: FFPoint,
        pictureWidth: Double,
        pictureHeight: Double,
        text: String
    ) -> Bool {
        guard !text.isEmpty else { return false }
        let revision: UInt64 = stateLock.withLock {
            confirmationRevCounter &+= 1
            let rev = confirmationRevCounter
            activeConfirmation = ConfirmationOverlayState(
                confirmId: confirmId,
                displayId: displayId,
                revision: rev,
                targetPoint: targetPoint,
                pictureWidth: pictureWidth,
                pictureHeight: pictureHeight,
                text: text
            )
            lastVerifiedConfirmationReceipt = nil
            redrawScheduled = false
            return rev
        }

        let expected = ConfirmationDrawReceipt(displayId: displayId, confirmId: confirmId, revision: revision)
        var verified = false
        DispatchQueue.main.sync {
            guard self.screenForDisplayID(displayId) != nil,
                self.ensureWindow(for: displayId) != nil
            else {
                return
            }
            self.flushRedraw(forceDisplay: true, forceFullConfirmationBounds: true)
            let receiptMatched = self.stateLock.withLock { self.lastVerifiedConfirmationReceipt == expected }
            let winVisible =
                (self.windows[displayId]?.isVisible ?? false) && (self.windows[displayId]?.alphaValue ?? 0) >= 0.99
            verified = receiptMatched && winVisible
        }

        if !verified {
            dismissConfirmation(confirmId: confirmId, syncRender: true)
            return false
        }
        return true
    }

    func isConfirmationPresented(confirmId: String, displayId: UInt32) -> Bool {
        stateLock.withLock {
            guard let cur = activeConfirmation,
                cur.confirmId == confirmId,
                cur.displayId == displayId,
                let receipt = lastVerifiedConfirmationReceipt,
                receipt.confirmId == confirmId,
                receipt.displayId == displayId,
                receipt.revision == cur.revision
            else {
                return false
            }
            return true
        }
    }

    func dismissConfirmation(confirmId: String? = nil, syncRender: Bool = true) {
        let shouldRedraw: Bool = stateLock.withLock {
            if let cur = activeConfirmation {
                if let cid = confirmId, cur.confirmId != cid { return false }
                activeConfirmation = nil
                lastVerifiedConfirmationReceipt = nil
                redrawScheduled = !syncRender
                return true
            }
            // Even if `activeConfirmation` was already invalidated by display change or failed redraw,
            // still clear any stale `OverlayCanvasView.confirmationState` and redraw (#10)!
            lastVerifiedConfirmationReceipt = nil
            return true
        }
        guard shouldRedraw else { return }
        if syncRender {
            DispatchQueue.main.sync {
                for view in self.views.values {
                    if let cid = confirmId {
                        if view.confirmationState?.confirmId == cid {
                            view.confirmationState = nil
                        }
                    } else {
                        view.confirmationState = nil
                    }
                }
                self.flushRedraw(forceDisplay: true)
            }
        } else {
            DispatchQueue.main.async {
                for view in self.views.values {
                    if let cid = confirmId {
                        if view.confirmationState?.confirmId == cid {
                            view.confirmationState = nil
                        }
                    } else {
                        view.confirmationState = nil
                    }
                }
                self.flushRedraw(forceDisplay: false)
            }
        }
    }

    private func ensureWindow(for displayId: UInt32) -> OverlayCanvasView? {
        if let existing = views[displayId] {
            return existing
        }
        guard let screen = screenForDisplayID(displayId) else { return nil }
        let localRect = CGRect(origin: .zero, size: screen.frame.size)
        let win = NSWindow(
            contentRect: localRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.backgroundColor = .clear
        win.isOpaque = false
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.isReleasedWhenClosed = false

        let canvas = OverlayCanvasView(frame: localRect, displayId: displayId)
        canvas.wantsLayer = true
        canvas.onDidRender = { [weak self] renderedDisplayId, renderedOverlayRev, receipt in
            guard let self = self else { return }
            let failedConfirmId: String? = self.stateLock.withLock {
                self._renderedGeneration &+= 1
                if renderedOverlayRev > (self.lastRenderedOverlayRevByDisplay[renderedDisplayId] ?? 0) {
                    self.lastRenderedOverlayRevByDisplay[renderedDisplayId] = renderedOverlayRev
                }
                if let r = receipt {
                    self.lastVerifiedConfirmationReceipt = r
                    return nil
                }
                if let conf = self.activeConfirmation, conf.displayId == renderedDisplayId {
                    // A subsequent redraw on the confirmation display failed to verify presentation:
                    // immediately revoke the old receipt and notify InputGuard (#4)!
                    self.lastVerifiedConfirmationReceipt = nil
                    self.activeConfirmation = nil
                    return conf.confirmId
                }
                return nil
            }
            if let cid = failedConfirmId {
                // Schedule removal of any obsolete prompt from the canvas immediately (#10)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if self.views[renderedDisplayId]?.confirmationState?.confirmId == cid {
                        self.views[renderedDisplayId]?.confirmationState = nil
                        self.flushRedraw(forceDisplay: true)
                    }
                }
                self.onConfirmationPresentationLost?(
                    cid, "Confirmation overlay failed verified redraw on display \(renderedDisplayId)")
            }
        }
        win.contentView = canvas
        win.orderFrontRegardless()

        windows[displayId] = win
        views[displayId] = canvas
        stateLock.withLock { _hasWindows = !windows.isEmpty }
        return canvas
    }

    private func syncWindowFramesToScreens() {
        var activeIDs = Set<UInt32>()
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let did = num.uint32Value
                activeIDs.insert(did)
                if let win = windows[did] {
                    win.setFrame(screen.frame, display: true)
                    views[did]?.frame = CGRect(origin: .zero, size: screen.frame.size)
                    views[did]?.resetDirtyTracking()
                    views[did]?.needsDisplay = true
                }
            }
        }
        var removedDisplays: [UInt32] = []
        for (did, win) in windows where !activeIDs.contains(did) {
            win.orderOut(nil)
            win.close()
            windows.removeValue(forKey: did)
            views.removeValue(forKey: did)
            removedDisplays.append(did)
        }
        let lostConfirmation: (String, UInt32)? = stateLock.withLock {
            _hasWindows = !windows.isEmpty
            let removedSet = Set(removedDisplays)
            for did in removedSet {
                lastRenderedOverlayRevByDisplay.removeValue(forKey: did)
            }
            // Always record screen-sync revision and active display set so in-flight syncRender rollbacks
            // never resurrect cleared/moved annotations belonging to a disconnected display (R17 #6, R18 #4).
            overlayRevCounter &+= 1
            let screenSyncRev = overlayRevCounter
            recentScreenSyncs.append((rev: screenSyncRev, activeIDs: activeIDs))
            if recentScreenSyncs.count > 16 {
                recentScreenSyncs.removeFirst(recentScreenSyncs.count - 16)
            }
            let staleIds = annotationsByID.compactMap { (id, ann) -> String? in
                guard let did = ann.displayId else { return nil }
                return (removedSet.contains(did) || !activeIDs.contains(did)) ? id : nil
            }
            if !staleIds.isEmpty {
                for id in staleIds {
                    let priorRev = lastWriterRevById[id] ?? 0
                    annotationsByID.removeValue(forKey: id)
                    lastWriterRevById[id] = screenSyncRev
                    screenSyncSweptPriorRev[id] = (syncRev: screenSyncRev, priorRev: priorRev)
                }
                let staleSet = Set(staleIds)
                order.removeAll { staleSet.contains($0) }
                pruneAbsentWriterRevsIfNeeded()
            }
            if let conf = activeConfirmation {
                // Any display parameter/geometry change while a confirmation is pending invalidates
                // the previously verified presentation (even if the display ID stayed present) (#4).
                activeConfirmation = nil
                lastVerifiedConfirmationReceipt = nil
                return (conf.confirmId, conf.displayId)
            }
            return nil
        }
        if let (cid, did) = lostConfirmation {
            // Clear the obsolete canvas confirmation state immediately on main thread and redraw (#10)
            if views[did]?.confirmationState?.confirmId == cid {
                views[did]?.confirmationState = nil
            }
            flushRedraw(forceDisplay: true)
            let reason =
                activeIDs.contains(did)
                ? "Display \(did) configuration or geometry changed while confirmation was pending"
                : "Target display \(did) disconnected"
            onConfirmationPresentationLost?(cid, reason)
        }
        for did in removedDisplays {
            onDisplayDisconnected?(did)
        }
    }

    private func flushRedraw(forceDisplay: Bool, forceFullConfirmationBounds: Bool = false) {
        let (snapshot, conf, currentRev): ([OverlayAnnotation], ConfirmationOverlayState?, UInt64) = stateLock.withLock
        {
            redrawScheduled = false
            return (order.compactMap { annotationsByID[$0] }, activeConfirmation, overlayRevCounter)
        }

        let mainID = CGMainDisplayID()
        var grouped: [UInt32: [OverlayAnnotation]] = [:]
        for ann in snapshot {
            let did = ann.displayId ?? mainID
            grouped[did, default: []].append(ann)
        }

        var targetDisplays = Set(grouped.keys)
        if let c = conf {
            targetDisplays.insert(c.displayId)
        }

        func commitView(_ view: OverlayCanvasView, win: NSWindow?, forceFull: Bool) {
            view.targetOverlayRevision = currentRev
            let dirty = view.computeAndAdvanceDirtyRect(forceFullBounds: forceFull)
            view.setNeedsDisplay(dirty)
            if forceDisplay {
                let targetRev = currentRev
                view.displayIfNeeded()
                let reachedRev = self.stateLock.withLock {
                    (self.lastRenderedOverlayRevByDisplay[view.displayId] ?? 0) >= targetRev
                }
                if !reachedRev {
                    view.layer?.setNeedsDisplay(dirty)
                    view.layer?.displayIfNeeded()
                }
                CATransaction.flush()
            }
        }

        for (did, win) in windows {
            let pubList = grouped[did] ?? []
            let confForDisplay = (conf?.displayId == did) ? conf : nil

            if !pubList.isEmpty || confForDisplay != nil {
                if win.alphaValue < 1.0 {
                    win.alphaValue = 1.0
                }
                if let view = views[did] {
                    view.annotations = pubList
                    view.confirmationState = confForDisplay
                    commitView(view, win: win, forceFull: forceFullConfirmationBounds && confForDisplay != nil)
                }
            } else {
                if let view = views[did] {
                    view.annotations = []
                    view.confirmationState = nil
                    commitView(view, win: win, forceFull: false)
                }
                if win.alphaValue > 0.0 {
                    win.alphaValue = 0.0
                }
            }
        }

        for did in targetDisplays where windows[did] == nil {
            let pubList = grouped[did] ?? []
            let confForDisplay = (conf?.displayId == did) ? conf : nil
            guard !pubList.isEmpty || confForDisplay != nil else { continue }
            if let view = ensureWindow(for: did) {
                view.annotations = pubList
                view.confirmationState = confForDisplay
                commitView(view, win: windows[did], forceFull: forceFullConfirmationBounds && confForDisplay != nil)
            }
        }
    }

    private func screenForDisplayID(_ id: UInt32) -> NSScreen? {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                num.uint32Value == id
            {
                return screen
            }
        }
        return nil
    }
}
