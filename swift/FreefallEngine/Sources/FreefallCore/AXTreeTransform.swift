import Foundation

/// Raw Accessibility node captured from macOS AXUIElement before pruning.
public struct RawAXNode: Codable, Equatable, Sendable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var label: String?
    public var value: String?
    public var roleDescription: String?
    public var identifier: String?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    public var actions: [String]
    public var frame: FFRect?
    public var children: [RawAXNode]
    /// Internal path index from root used to bind rendered element IDs back to live AXUIElements.
    public var sourcePath: [Int]

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        roleDescription: String? = nil,
        identifier: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        selected: Bool = false,
        actions: [String] = [],
        frame: FFRect? = nil,
        children: [RawAXNode] = [],
        sourcePath: [Int] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.roleDescription = roleDescription
        self.identifier = identifier
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.actions = actions
        self.frame = frame
        self.children = children
        self.sourcePath = sourcePath
    }

    public var totalNodeCount: Int {
        var count = 1
        for child in children { count += child.totalNodeCount }
        return count
    }

    public var displayText: String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let l = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let v = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Preserve distinct AXDescription (`label`) alongside `title` (e.g. title "×" + description "Delete row", R24 #6)
        if !t.isEmpty && !l.isEmpty {
            if t == l || t.localizedCaseInsensitiveContains(l) { return t }
            if l.localizedCaseInsensitiveContains(t) { return l }
            return "\(t) (\(l))"
        }
        if !t.isEmpty { return t }
        if !l.isEmpty { return l }
        return v
    }

    public var isInteractive: Bool {
        let interactiveRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
            "AXMenuItem", "AXMenuBarItem", "AXTextField", "AXTextArea", "AXComboBox",
            "AXLink", "AXSlider", "AXTab", "AXIncrementor", "AXDisclosureTriangle",
            "AXSearchField", "AXSwitch"
        ]
        if interactiveRoles.contains(role) { return true }
        return actions.contains { $0 == "AXPress" || $0 == "AXConfirm" || $0 == "AXShowMenu" }
    }

    public var isContainerRole: Bool {
        let containers: Set<String> = [
            "AXGroup", "AXGeneric", "AXSplitGroup", "AXLayoutArea", "AXUnknown", "AXSection"
        ]
        return containers.contains(role)
    }

    public var hasSemanticInfo: Bool {
        !displayText.isEmpty || isInteractive || focused || selected || role == "AXWindow" || role == "AXApplication"
            || role == "AXWebArea"
    }
}

/// Safe finite integer rounding helper shared across full-tree and diff formatting.
public func safeAXInt(_ value: Double) -> Int {
    guard value.isFinite else { return 0 }
    let clamped = min(max(value, Double(Int32.min)), Double(Int32.max))
    return Int(clamped.rounded())
}

/// Rendered, compact accessibility element with structured equality (no delimiter-collision signatures).
public struct RenderedAXElement: Codable, Equatable, Sendable {
    public var elementID: Int
    public var role: String
    public var text: String
    public var value: String?
    public var identifier: String?
    public var focused: Bool
    public var selected: Bool
    public var enabled: Bool
    public var actions: [String]
    public var frame: FFRect?
    public var depth: Int
    public var parentElementID: Int?
    public var orderIndex: Int
    public var sourcePath: [Int]

    public func hasSameRenderedState(as other: RenderedAXElement) -> Bool {
        elementID == other.elementID && role.utf8.elementsEqual(other.role.utf8)
            && text.utf8.elementsEqual(other.text.utf8) && Self.exactOptionalUTF8Equal(value, other.value)
            && Self.exactOptionalUTF8Equal(identifier, other.identifier) && focused == other.focused
            && selected == other.selected && enabled == other.enabled
            && Self.exactStringArrayUTF8Equal(actions, other.actions) && frame == other.frame && depth == other.depth
            && parentElementID == other.parentElementID && orderIndex == other.orderIndex
            && sourcePath == other.sourcePath
    }

    private static func exactOptionalUTF8Equal(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            return a.utf8.elementsEqual(b.utf8)
        default:
            return false
        }
    }

    private static func exactStringArrayUTF8Equal(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if !a.utf8.elementsEqual(b.utf8) { return false }
        }
        return true
    }
}

public enum AXDiffKind: String, Codable, Equatable, Sendable {
    case insert
    case update
    case remove
}

/// Lossless diff entry containing full state + ordering index + parentElementID so
/// `applyDiff(previous, diffs)` reconstructs the exact ordered `RenderedAXElement` list.
public struct AXDiffEntry: Codable, Equatable, Sendable {
    public var kind: AXDiffKind
    public var elementID: Int
    public var role: String
    public var text: String
    public var value: String?
    public var identifier: String?
    public var focused: Bool
    public var selected: Bool
    public var enabled: Bool
    public var actions: [String]
    public var depth: Int
    public var parentElementID: Int?
    public var orderIndex: Int
    public var frame: FFRect?
    public var sourcePath: [Int]

    public func toRenderedElement() -> RenderedAXElement {
        RenderedAXElement(
            elementID: elementID,
            role: role,
            text: text,
            value: value,
            identifier: identifier,
            focused: focused,
            selected: selected,
            enabled: enabled,
            actions: actions,
            frame: frame,
            depth: depth,
            parentElementID: parentElementID,
            orderIndex: orderIndex,
            sourcePath: sourcePath
        )
    }
}

public struct RenderedAXTree: Codable, Equatable, Sendable {
    public var revision: Int
    public var elements: [RenderedAXElement]
    public var focusedElementID: Int?
    public var textPresentation: String
    public var nextElementID: Int
    public var truncated: Bool

    public init(
        revision: Int,
        elements: [RenderedAXElement],
        focusedElementID: Int?,
        textPresentation: String,
        nextElementID: Int = 1,
        truncated: Bool = false
    ) {
        self.revision = revision
        self.elements = elements
        self.focusedElementID = focusedElementID
        self.textPresentation = textPresentation
        self.nextElementID = nextElementID
        self.truncated = truncated
    }
}

/// Reimplements Skydive's `ComputerUseCore.UIElementTreeTransformation` pipeline
/// and lossless `UIElementRenderDifference` diffing engine.
public enum AXTreeTransform {
    public static func transform(_ root: RawAXNode) -> RawAXNode {
        var node = pruneEmptyDisabledElements(root)
        node = pruneNonDescriptiveSubtrees(node) ?? node
        node = mergeTextOnlySiblings(node)
        node = flattenRedundantHierarchy(node)
        node = mergeSingleItemGroups(node)
        return node
    }

    public static func pruneEmptyDisabledElements(_ node: RawAXNode) -> RawAXNode {
        var copy = node
        copy.children = node.children.compactMap { child -> RawAXNode? in
            let pruned = pruneEmptyDisabledElements(child)
            if !pruned.enabled && pruned.displayText.isEmpty && pruned.children.isEmpty {
                return nil
            }
            return pruned
        }
        return copy
    }

    public static func pruneNonDescriptiveSubtrees(_ node: RawAXNode) -> RawAXNode? {
        var copy = node
        copy.children = node.children.compactMap { pruneNonDescriptiveSubtrees($0) }
        if !copy.hasSemanticInfo && copy.children.isEmpty {
            return nil
        }
        return copy
    }

    public static func mergeTextOnlySiblings(_ node: RawAXNode) -> RawAXNode {
        var copy = node
        let processed = node.children.map { mergeTextOnlySiblings($0) }
        var merged: [RawAXNode] = []
        for child in processed {
            if child.role == "AXStaticText" && child.children.isEmpty && !child.isInteractive,
                var last = merged.last,
                last.role == "AXStaticText" && last.children.isEmpty && !last.isInteractive
            {
                let prevText = last.displayText
                let nextText = child.displayText
                if !nextText.isEmpty && nextText != prevText {
                    last.title = prevText.isEmpty ? nextText : "\(prevText) \(nextText)"
                    if let f1 = last.frame, let f2 = child.frame, f1.isFinite, f2.isFinite {
                        let minX = min(f1.minX, f2.minX)
                        let minY = min(f1.minY, f2.minY)
                        let maxX = max(f1.maxX, f2.maxX)
                        let maxY = max(f1.maxY, f2.maxY)
                        last.frame = FFRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                    }
                    merged[merged.count - 1] = last
                }
            } else {
                merged.append(child)
            }
        }
        copy.children = merged
        return copy
    }

    public static func flattenRedundantHierarchy(_ node: RawAXNode) -> RawAXNode {
        var copy = node
        var newChildren: [RawAXNode] = []
        for child in node.children {
            let flattened = flattenRedundantHierarchy(child)
            if flattened.isContainerRole && !flattened.hasSemanticInfo && !flattened.children.isEmpty {
                newChildren.append(contentsOf: flattened.children)
            } else {
                newChildren.append(flattened)
            }
        }
        copy.children = newChildren
        return copy
    }

    public static func mergeSingleItemGroups(_ node: RawAXNode) -> RawAXNode {
        var copy = node
        copy.children = node.children.map { child -> RawAXNode in
            var cur = mergeSingleItemGroups(child)
            while cur.isContainerRole && !cur.hasSemanticInfo && cur.children.count == 1 {
                cur = cur.children[0]
            }
            return cur
        }
        return copy
    }

    /// Renders the transformed tree into a flat ordered list using multi-pass identity resolution:
    /// 1. Pass 1: Live identity matching (`idResolver`, e.g., CoreFoundation `CFEqual` on live AXUIElements)
    ///    runs across ALL kept nodes first so identifier fallbacks can never steal a live element's ID.
    /// 2. Pass 2: Explicit `identifier` matching ONLY when the identifier is unique in BOTH the
    ///    remaining unmatched previous population AND the remaining unmatched current population.
    /// 3. Pass 3 (when `idResolver == nil`): Unique `(role, text)` matching ONLY when unique in BOTH
    ///    remaining unmatched populations (counts occurrences explicitly so odd duplicate counts stay ambiguous).
    /// 4. Pass 4: Allocate fresh monotonically increasing IDs for remaining unmatched nodes.
    public static func render(
        _ root: RawAXNode,
        revision: Int = 1,
        maxElements: Int? = 400,
        previous: RenderedAXTree? = nil,
        idResolver: ((RawAXNode) -> Int?)? = nil
    ) -> RenderedAXTree {
        let transformed = transform(root)

        struct CollectedNode {
            let node: RawAXNode
            let shortRole: String
            let depth: Int
            let parentIdx: Int?
        }

        var collected: [CollectedNode] = []
        var hitElementCap = false
        func collect(_ node: RawAXNode, depth: Int, parentIdx: Int?) {
            if let limit = maxElements, collected.count >= limit {
                hitElementCap = true
                return
            }
            let myIdx = collected.count
            let shortRole = node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role
            collected.append(CollectedNode(node: node, shortRole: shortRole, depth: depth, parentIdx: parentIdx))
            for child in node.children {
                collect(child, depth: depth + 1, parentIdx: myIdx)
            }
        }
        collect(transformed, depth: 0, parentIdx: nil)

        var assignedIDs = [Int?](repeating: nil, count: collected.count)
        var usedPrevIDs = Set<Int>()
        var nextID = previous?.nextElementID ?? 1

        // Pass 1: Live identity resolution (`CFEqual`) across all collected nodes first
        if let resolver = idResolver {
            for idx in 0..<collected.count {
                if let matched = resolver(collected[idx].node), !usedPrevIDs.contains(matched) {
                    assignedIDs[idx] = matched
                    usedPrevIDs.insert(matched)
                }
            }
        }

        // Pass 2: Unique `identifier` across unmatched previous AND unmatched current populations
        // Uses byte-exact UTF-8 keys so distinct Unicode normalizations never collide.
        if let prev = previous {
            var prevIdentCount: [[UInt8]: Int] = [:]
            var prevIdentID: [[UInt8]: Int] = [:]
            for el in prev.elements where !usedPrevIDs.contains(el.elementID) {
                if let ident = el.identifier, !ident.isEmpty {
                    let key = Array(ident.utf8)
                    prevIdentCount[key, default: 0] += 1
                    prevIdentID[key] = el.elementID
                }
            }
            var currIdentCount: [[UInt8]: Int] = [:]
            for idx in 0..<collected.count where assignedIDs[idx] == nil {
                if let ident = collected[idx].node.identifier, !ident.isEmpty {
                    let key = Array(ident.utf8)
                    currIdentCount[key, default: 0] += 1
                }
            }
            for idx in 0..<collected.count where assignedIDs[idx] == nil {
                if let ident = collected[idx].node.identifier, !ident.isEmpty {
                    let key = Array(ident.utf8)
                    if prevIdentCount[key] == 1, currIdentCount[key] == 1,
                        let matched = prevIdentID[key], !usedPrevIDs.contains(matched)
                    {
                        assignedIDs[idx] = matched
                        usedPrevIDs.insert(matched)
                    }
                }
            }

            // Pass 3 (pure RawAXNode fallback when no live resolver is supplied):
            // Collision-free structured `(roleUTF8, textUTF8)` key across unmatched previous AND current populations (#21).
            if idResolver == nil {
                struct RoleTextKey: Hashable {
                    let roleUTF8: [UInt8]
                    let textUTF8: [UInt8]
                }
                var prevRTCount: [RoleTextKey: Int] = [:]
                var prevRTID: [RoleTextKey: Int] = [:]
                for el in prev.elements where !usedPrevIDs.contains(el.elementID) {
                    if !el.text.isEmpty {
                        let key = RoleTextKey(roleUTF8: Array(el.role.utf8), textUTF8: Array(el.text.utf8))
                        prevRTCount[key, default: 0] += 1
                        prevRTID[key] = el.elementID
                    }
                }
                var currRTCount: [RoleTextKey: Int] = [:]
                for idx in 0..<collected.count where assignedIDs[idx] == nil {
                    let text = collected[idx].node.displayText
                    if !text.isEmpty {
                        let key = RoleTextKey(
                            roleUTF8: Array(collected[idx].shortRole.utf8), textUTF8: Array(text.utf8))
                        currRTCount[key, default: 0] += 1
                    }
                }
                for idx in 0..<collected.count where assignedIDs[idx] == nil {
                    let text = collected[idx].node.displayText
                    if !text.isEmpty {
                        let key = RoleTextKey(
                            roleUTF8: Array(collected[idx].shortRole.utf8), textUTF8: Array(text.utf8))
                        if prevRTCount[key] == 1, currRTCount[key] == 1,
                            let matched = prevRTID[key], !usedPrevIDs.contains(matched)
                        {
                            assignedIDs[idx] = matched
                            usedPrevIDs.insert(matched)
                        }
                    }
                }
            }
        }

        // Pass 4: Allocate fresh IDs for all remaining unmatched nodes, guaranteed disjoint from all reserved IDs (#23)
        if let maxUsed = usedPrevIDs.max(), maxUsed >= nextID {
            nextID = maxUsed + 1
        }
        var finalIDs = [Int](repeating: 0, count: collected.count)
        for idx in 0..<collected.count {
            if let existing = assignedIDs[idx] {
                finalIDs[idx] = existing
            } else {
                while usedPrevIDs.contains(nextID) {
                    nextID += 1
                }
                finalIDs[idx] = nextID
                usedPrevIDs.insert(nextID)
                nextID += 1
            }
        }

        var elements: [RenderedAXElement] = []
        elements.reserveCapacity(collected.count)
        var focusedID: Int? = nil

        for idx in 0..<collected.count {
            let item = collected[idx]
            let id = finalIDs[idx]
            let parentID = item.parentIdx.map { finalIDs[$0] }
            if item.node.focused {
                focusedID = id
            }
            let validFrame: FFRect?
            if let f = item.node.frame, f.isFinite, f.midX.isFinite, f.midY.isFinite {
                validFrame = f
            } else {
                validFrame = nil
            }
            elements.append(
                RenderedAXElement(
                    elementID: id,
                    role: item.shortRole,
                    text: item.node.displayText,
                    value: item.node.value,
                    identifier: item.node.identifier,
                    focused: item.node.focused,
                    selected: item.node.selected,
                    enabled: item.node.enabled,
                    actions: item.node.actions.map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 },
                    frame: validFrame,
                    depth: item.depth,
                    parentElementID: parentID,
                    orderIndex: idx,
                    sourcePath: item.node.sourcePath
                ))
        }

        let sanitizeLineText: (String) -> String = { raw in
            var out = ""
            out.reserveCapacity(raw.count)
            for scalar in raw.unicodeScalars {
                switch scalar.value {
                case 0x0a, 0x0d, 0x0b, 0x0c, 0x85, 0x2028, 0x2029:
                    out.append(" ")
                default:
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        }

        var lines: [String] = []
        lines.reserveCapacity(elements.count)
        for el in elements {
            let indent = String(repeating: "  ", count: min(el.depth, 10))
            var parts: [String] = ["\(indent)#\(el.elementID) [\(el.role)]"]
            if !el.text.isEmpty {
                let clipped = el.text.count > 120 ? String(el.text.prefix(120)) + "..." : el.text
                parts.append("\"\(sanitizeLineText(clipped))\"")
            }
            if let v = el.value, !v.isEmpty, v != el.text {
                let clipped = v.count > 80 ? String(v.prefix(80)) + "..." : v
                parts.append("val=\"\(sanitizeLineText(clipped))\"")
            }
            if el.focused { parts.append("*FOCUSED*") }
            if el.selected { parts.append("*SELECTED*") }
            if !el.enabled { parts.append("(disabled)") }
            if let f = el.frame {
                parts.append(
                    "@(\(safeAXInt(f.midX)),\(safeAXInt(f.midY)) \(safeAXInt(f.width))x\(safeAXInt(f.height)))")
            }
            if !el.actions.isEmpty {
                parts.append("{\(el.actions.joined(separator: ","))}")
            }
            lines.append(parts.joined(separator: " "))
        }

        return RenderedAXTree(
            revision: revision,
            elements: elements,
            focusedElementID: focusedID,
            textPresentation: lines.joined(separator: "\n"),
            nextElementID: nextID,
            truncated: hitElementCap
        )
    }

    /// Computes a lossless, collision-free structured diff keyed by stable `elementID`.
    public static func diff(previous: RenderedAXTree, current: RenderedAXTree) -> [AXDiffEntry] {
        var prevByID: [Int: RenderedAXElement] = [:]
        for el in previous.elements {
            prevByID[el.elementID] = el
        }
        var currByID: [Int: RenderedAXElement] = [:]
        for el in current.elements {
            currByID[el.elementID] = el
        }

        var changes: [AXDiffEntry] = []
        for el in current.elements {
            if let old = prevByID[el.elementID] {
                if !old.hasSameRenderedState(as: el) {
                    changes.append(makeDiffEntry(kind: .update, el: el))
                }
            } else {
                changes.append(makeDiffEntry(kind: .insert, el: el))
            }
        }
        for old in previous.elements where currByID[old.elementID] == nil {
            changes.append(makeDiffEntry(kind: .remove, el: old))
        }
        return changes
    }

    /// Reconstructs the exact ordered element list by applying `diffs` to `previous`.
    public static func applyDiff(previous: RenderedAXTree, diffs: [AXDiffEntry]) -> [RenderedAXElement] {
        var byID: [Int: RenderedAXElement] = [:]
        for el in previous.elements {
            byID[el.elementID] = el
        }
        for d in diffs {
            switch d.kind {
            case .remove:
                byID.removeValue(forKey: d.elementID)
            case .insert, .update:
                byID[d.elementID] = d.toRenderedElement()
            }
        }
        return byID.values.sorted { $0.orderIndex < $1.orderIndex }
    }

    private static func makeDiffEntry(kind: AXDiffKind, el: RenderedAXElement) -> AXDiffEntry {
        AXDiffEntry(
            kind: kind,
            elementID: el.elementID,
            role: el.role,
            text: el.text,
            value: el.value,
            identifier: el.identifier,
            focused: el.focused,
            selected: el.selected,
            enabled: el.enabled,
            actions: el.actions,
            depth: el.depth,
            parentElementID: el.parentElementID,
            orderIndex: el.orderIndex,
            frame: el.frame,
            sourcePath: el.sourcePath
        )
    }
}
