import Foundation
import ApplicationServices
import CUACore

/// Hash/equality wrapper around `AXUIElement` using public `CFHash` + `CFEqual`.
struct AXElementKey: Hashable, @unchecked Sendable {
    let element: AXUIElement

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

/// Baseline stored per `(sessionKey, app, windowID)` for incremental diff rendering.
struct AXDiffBaseline: Sendable {
    let pid: Int32
    let windowID: UInt32?
    let limit: Int
    let depth: Int
    let truncated: Bool
    let windowTitle: String?
    let nodes: [CUAAccessibilityNode]
}

/// Stable element index assignment and per-parent LIS ($O(n \log n)$) structural AX tree diff.
enum AXTreeDiff {
    struct FlatLine: Equatable, Sendable {
        let index: Int
        let parentIndex: Int?
        let depth: Int
        let body: String
    }

    /// Reassigns `CUAAccessibilityNode.index` and `elements` table entries so surviving
    /// `AXUIElement`s keep their previous `Int` index across consecutive captures of the
    /// same `(sessionKey, app, windowID)` and newly discovered elements receive strictly
    /// monotonic next indices.
    static func stabilize(
        _ snapshot: AXSnapshot,
        previous: AXSnapshot?
    ) -> AXSnapshot {
        guard let previous, previous.stamp.pid == snapshot.stamp.pid else {
            var initial = snapshot
            initial.nextIndex = max(snapshot.nextIndex, (snapshot.elements.keys.max() ?? -1) + 1)
            return initial
        }

        var previousIndexByElement: [AXElementKey: Int] = [:]
        previousIndexByElement.reserveCapacity(previous.elements.count)
        for (index, element) in previous.elements {
            previousIndexByElement[AXElementKey(element: element)] = index
        }

        var nextIndex = max(previous.nextIndex, (previous.elements.keys.max() ?? -1) + 1)
        var newElements: [Int: AXUIElement] = [:]
        newElements.reserveCapacity(snapshot.elements.count)
        var assignedByRawIndex: [Int: Int] = [:]
        assignedByRawIndex.reserveCapacity(snapshot.elements.count)

        func remap(_ node: CUAAccessibilityNode) -> CUAAccessibilityNode {
            let stableIndex: Int
            if let already = assignedByRawIndex[node.index] {
                stableIndex = already
            } else if let rawElement = snapshot.elements[node.index] {
                let key = AXElementKey(element: rawElement)
                if let existing = previousIndexByElement[key], newElements[existing] == nil {
                    stableIndex = existing
                } else {
                    stableIndex = nextIndex
                    nextIndex += 1
                }
                newElements[stableIndex] = rawElement
                assignedByRawIndex[node.index] = stableIndex
            } else {
                stableIndex = nextIndex
                nextIndex += 1
                assignedByRawIndex[node.index] = stableIndex
            }

            var updated = node
            updated.index = stableIndex
            updated.children = node.children.map(remap)
            return updated
        }

        var updated = snapshot
        updated.nodes = snapshot.nodes.map(remap)
        updated.elements = newElements
        updated.nextIndex = nextIndex
        return updated
    }

    static func flatten(_ nodes: [CUAAccessibilityNode]) -> [FlatLine] {
        var lines: [FlatLine] = []
        func visit(_ node: CUAAccessibilityNode, parentIndex: Int?, depth: Int) {
            guard AXFormat.isRenderable(node) else { return }
            lines.append(FlatLine(
                index: node.index,
                parentIndex: parentIndex,
                depth: depth,
                body: AXFormat.nodeBody(node)
            ))
            for child in node.children {
                visit(child, parentIndex: node.index, depth: depth + 1)
            }
        }
        for root in nodes {
            visit(root, parentIndex: nil, depth: 0)
        }
        return lines
    }

    /// Computes a compact structural diff between two stabilized `CUAAccessibilityNode` trees:
    /// - Header with `[unchanged]` when identical
    /// - `~[idx] ...` for modified node attributes
    /// - `+[idx] (^parentIdx | >prevSiblingIdx) ...` for newly added nodes
    /// - `>[idx] (^parentIdx | >prevSiblingIdx)` for moved / reparented nodes (via per-parent $O(k \log k)$ LIS)
    /// - `Removed: ...` for deleted indices
    static func render(
        before beforeNodes: [CUAAccessibilityNode],
        after afterNodes: [CUAAccessibilityNode],
        beforeTitle: String? = nil,
        windowTitle: String? = nil
    ) -> String {
        let beforeLines = flatten(beforeNodes)
        let afterLines = flatten(afterNodes)
        let quotedTitle = AXFormat.quote(windowTitle ?? "Untitled")

        var beforeMap: [Int: (order: Int, line: FlatLine)] = [:]
        beforeMap.reserveCapacity(beforeLines.count)
        for (offset, line) in beforeLines.enumerated() {
            beforeMap[line.index] = (offset, line)
        }

        let retained = retainedByParentLIS(beforeMap: beforeMap, afterLines: afterLines)
        var changes: [String] = []
        var lastSiblingByParent: [Int?: Int] = [:]

        for line in afterLines {
            let indent = String(repeating: "  ", count: line.depth)
            let prevSibling = lastSiblingByParent.updateValue(line.index, forKey: line.parentIndex)
            let anchor = prevSibling.map { ">\($0)" } ?? (line.parentIndex.map { "^\($0)" } ?? "^root")

            if let previous = beforeMap[line.index] {
                if !retained.contains(line.index) {
                    changes.append("\(indent)>[\(line.index)] (\(anchor))")
                }
                if previous.line.body != line.body {
                    changes.append("\(indent)~[\(line.index)] \(line.body)")
                }
            } else {
                changes.append("\(indent)+[\(line.index)] (\(anchor)) \(line.body)")
            }
        }

        let afterIndices = Set(afterLines.map(\.index))
        let deleted = beforeLines.map(\.index).filter { !afterIndices.contains($0) }.sorted()
        let titleUnchanged = (beforeTitle ?? "Untitled") == (windowTitle ?? "Untitled")

        if changes.isEmpty && deleted.isEmpty && titleUnchanged {
            return "Window: \(quotedTitle); elements=\(afterLines.count); truncated=false [unchanged]"
        }

        var output = ["Window: \(quotedTitle); elements=\(afterLines.count); truncated=false [diff]"]
        output.append(contentsOf: changes)
        if !deleted.isEmpty {
            output.append("Removed: " + formatRanges(deleted))
        }
        return output.joined(separator: "\n")
    }

    /// Per-parent Longest Increasing Subsequence ($O(k \log k)$ per parent, $O(n \log n)$ overall).
    /// Surviving children in the LIS stay in place; any other surviving child emits an explicit `>` move.
    private static func retainedByParentLIS(
        beforeMap: [Int: (order: Int, line: FlatLine)],
        afterLines: [FlatLine]
    ) -> Set<Int> {
        var retained: Set<Int> = []
        let grouped = Dictionary(grouping: afterLines, by: \.parentIndex)

        for (parentIndex, siblings) in grouped {
            var tails: [(position: Int, siblingOffset: Int)] = []
            var predecessor = Array(repeating: -1, count: siblings.count)

            // Backwards traversal with negated positions computes LIS while preferring earlier
            // nodes on ties (e.g. an adjacent 2-element swap retains the first element in the new order).
            for i in siblings.indices.reversed() {
                let candidate = siblings[i]
                guard let previous = beforeMap[candidate.index],
                      previous.line.parentIndex == parentIndex else {
                    continue
                }
                let position = -previous.order
                var lo = 0
                var hi = tails.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if tails[mid].position < position {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                if lo > 0 {
                    predecessor[i] = tails[lo - 1].siblingOffset
                }
                if lo == tails.count {
                    tails.append((position, i))
                } else {
                    tails[lo] = (position, i)
                }
            }

            var cursor = tails.last?.siblingOffset ?? -1
            while cursor >= 0 {
                retained.insert(siblings[cursor].index)
                cursor = predecessor[cursor]
            }
        }

        return retained
    }

    static func formatRanges(_ sorted: [Int]) -> String {
        var parts: [String] = []
        var i = 0
        while i < sorted.count {
            let start = sorted[i]
            while i + 1 < sorted.count && sorted[i + 1] == sorted[i] + 1 {
                i += 1
            }
            let end = sorted[i]
            parts.append(start == end ? "\(start)" : "\(start)-\(end)")
            i += 1
        }
        return parts.joined(separator: ", ")
    }
}
