import Foundation
import ApplicationServices
import CUACore

/// Pure capability selection: no AX calls, and no invented action/attribute names.
/// Candidates are ordered by layer first, then nearest ancestor first.
enum AXScrollPlan {
    struct Capability {
        var actions: [String] = []
        var attributes: [String] = []
        var value: Double?
        var valueSettable = false
        var buttonActions: [String: [String]] = [:]
    }
    enum Operation: Equatable {
        case action(String)
        case value
        case button(String)
        var path: String {
            switch self {
            case .action: "ax-scroll-action"
            case .value: "ax-scrollbar-value"
            case .button: "ax-scrollbar-button"
            }
        }
    }
    struct Candidate: Equatable {
        var ancestor: Int
        var operation: Operation
    }
    static func candidates(_ capabilities: [Capability], direction: CUAScrollDirection, pages: Double) -> [Candidate] {
        guard pages.isFinite, pages > 0 else { return [] }
        let suffix: String
        switch direction {
        case .up: suffix = "Up"
        case .down: suffix = "Down"
        case .left: suffix = "Left"
        case .right: suffix = "Right"
        }
        // Fractional pages cannot be represented by a discrete AX action. Large
        // requests avoid unbounded RPC loops; the value route remains available.
        let discrete = pages.rounded(.towardZero) == pages && pages <= 100
        var result: [Candidate] = []
        if discrete {
            for (index, capability) in capabilities.enumerated() {
                for name in ["AXScroll\(suffix)ByPage", "AXScroll\(suffix)"] where capability.actions.contains(name) {
                    result.append(Candidate(ancestor: index, operation: .action(name)))
                }
            }
        }
        for (index, capability) in capabilities.enumerated() where capability.attributes.contains("AXValue") && capability.valueSettable && capability.value?.isFinite == true {
            result.append(Candidate(ancestor: index, operation: .value))
        }
        if discrete {
            let prefix = direction == .down || direction == .right ? "AXIncrement" : "AXDecrement"
            for (index, capability) in capabilities.enumerated() {
                for name in [prefix + "PageButton", prefix + "Button"] where capability.attributes.contains(name) && capability.buttonActions[name]?.contains("AXPress") == true {
                    result.append(Candidate(ancestor: index, operation: .button(name)))
                }
            }
        }
        return result
    }
    struct ValueChange {
        var value: Double
        var assumption: String
    }
    static func valueChange(current: Double, minimum: Double?, maximum: Double?, pages: Double, increasing: Bool) -> ValueChange? {
        guard current.isFinite, pages.isFinite, pages > 0 else { return nil }
        let lower: Double, upper: Double, assumption: String
        if let minimum, let maximum, minimum.isFinite, maximum.isFinite, maximum > minimum,
           (maximum - minimum).isFinite {
            lower = minimum; upper = maximum
            assumption = "AXMinValue/AXMaxValue range; one page approximated as 10% of range"
        } else {
            lower = 0; upper = 1
            assumption = "Missing/invalid min/max: assume 0...1, one page = 0.1; clamp current +/- page increment"
        }
        let amount = (upper - lower) * 0.1 * pages
        return ValueChange(value: min(upper, max(lower, current + (increasing ? amount : -amount))), assumption: assumption)
    }
    static func didChange(
        beforeValues: [Int: Double],
        afterValues: [Int: Double],
        beforeFrames: [Int: CUARect],
        afterFrames: [Int: CUARect]
    ) -> Bool? {
        var matchedFrames = 0
        for (index, before) in beforeFrames {
            if let after = afterFrames[index] {
                matchedFrames += 1
                if abs(after.x - before.x) > 0.5 || abs(after.y - before.y) > 0.5 {
                    return true
                }
            }
        }
        // When all sampled child frames remain comparable before and after,
        // actual content displacement is authoritative over scrollbar AXValue
        // (some custom scroll views update AXValue without moving content).
        // If any sampled element vanished (e.g. virtualized rows behind a sticky
        // header), fall through to scrollbarValues instead of assuming no scroll.
        if !beforeFrames.isEmpty && matchedFrames == beforeFrames.count {
            return false
        }
        var comparableValues = false
        for (index, before) in beforeValues {
            if let after = afterValues[index] {
                comparableValues = true
                if abs(after - before) > 0.000001 {
                    return true
                }
            }
        }
        if !beforeFrames.isEmpty {
            return nil
        }
        return comparableValues ? false : nil
    }
}

/// All mutations here are advertised AX actions/writes. Never activates, focuses,
/// warps the cursor, or posts an input event (even under foreground policy).
enum AXScroll {
    private struct Container {
        var element: AXUIElement
        var bar: AXUIElement?
        var buttons: [String: AXUIElement]
        var capability: AXScrollPlan.Capability
    }
    struct Outcome {
        var changed: Bool?
        var path: String
        var evidence: [String: JSONValue]
    }
    private static func attributes(_ element: AXUIElement) -> [String] { (try? AXAccess.attributes(element)) ?? [] }
    private static func value(_ element: AXUIElement, _ name: String, attributes: [String]) -> CFTypeRef? {
        attributes.contains(name) ? AXAccess.value(element, name) : nil
    }
    private static func number(_ element: AXUIElement, _ name: String, attributes: [String]) -> Double? {
        guard let raw = value(element, name, attributes: attributes), CFGetTypeID(raw) != CFBooleanGetTypeID(),
              let number = raw as? NSNumber, number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
    private static func frame(_ element: AXUIElement) -> CUARect? {
        let names = attributes(element)
        return AXAccess.frame(position: value(element, "AXPosition", attributes: names), size: value(element, "AXSize", attributes: names))
    }
    private static func containers(from target: AXUIElement, direction: CUAScrollDirection) -> [Container] {
        var result: [Container] = [], next: AXUIElement? = target
        let barName = direction == .up || direction == .down ? "AXVerticalScrollBar" : "AXHorizontalScrollBar"
        for _ in 0..<32 {
            guard let element = next, !result.contains(where: { CFEqual($0.element, element) }) else { break }
            AXUIElementSetMessagingTimeout(element, 0.08)
            let names = attributes(element)
            let role = value(element, "AXRole", attributes: names) as? String
            // Stop at the window boundary: never scroll another window or app.
            if role == "AXApplication" { break }
            let bar = AXAccess.element(value(element, barName, attributes: names))
            var capability = AXScrollPlan.Capability(actions: AXAccess.actions(element))
            var buttons: [String: AXUIElement] = [:]
            var validBar: AXUIElement?
            if let bar {
                let barNames = attributes(bar)
                if value(bar, "AXRole", attributes: barNames) as? String == "AXScrollBar" {
                    validBar = bar
                    capability.attributes = barNames
                    capability.value = number(bar, "AXValue", attributes: barNames)
                    if barNames.contains("AXValue") {
                        var settable = DarwinBoolean(false)
                        capability.valueSettable = AXUIElementIsAttributeSettable(bar, "AXValue" as CFString, &settable) == .success && settable.boolValue
                    }
                    for name in ["AXIncrementPageButton", "AXDecrementPageButton", "AXIncrementButton", "AXDecrementButton"] {
                        if let button = AXAccess.element(value(bar, name, attributes: barNames)) {
                            buttons[name] = button
                            capability.buttonActions[name] = AXAccess.actions(button)
                        }
                    }
                }
            }
            result.append(Container(element: element, bar: validBar, buttons: buttons, capability: capability))
            if role == "AXWindow" { break }
            next = AXAccess.element(value(element, "AXParent", attributes: names))
        }
        return result
    }
    private struct FrameSample {
        var element: AXUIElement
        var frame: CUARect
    }
    private struct Observation {
        var values: [Int: Double]
        var frames: [FrameSample]
        var json: JSONValue {
            .object(["scrollbarValues": .object(Dictionary(uniqueKeysWithValues: values.map { (String($0.key), .double($0.value)) })),
                     "visibleFrames": .array(frames.map { .object(["x": .double($0.frame.x), "y": .double($0.frame.y), "width": .double($0.frame.width), "height": .double($0.frame.height)]) })])
        }
    }
    private static func observe(_ containers: [Container], frameElements: [AXUIElement]) -> Observation {
        var values: [Int: Double] = [:]
        for (index, container) in containers.enumerated() {
            if let bar = container.bar, let current = number(bar, "AXValue", attributes: attributes(bar)) { values[index] = current }
        }
        return Observation(values: values, frames: frameElements.compactMap { element in frame(element).map { FrameSample(element: element, frame: $0) } })
    }
    /// Read only visible descendants of the nearest scrolling container. Bounded,
    /// stable references prevent child reordering from masquerading as displacement.
    private static func visibleElements(_ container: AXUIElement) -> [AXUIElement] {
        guard let viewport = frame(container) else { return [] }
        let rect = CGRect(x: viewport.x, y: viewport.y, width: viewport.width, height: viewport.height)
        var queue = [container], result: [AXUIElement] = [], visited: [AXUIElement] = []
        while !queue.isEmpty, visited.count < 64, result.count < 24 {
            let element = queue.removeFirst()
            guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
            visited.append(element)
            let names = attributes(element)
            let children = value(element, names.contains("AXVisibleChildren") ? "AXVisibleChildren" : "AXChildren", attributes: names) as? [AXUIElement] ?? []
            for child in children.prefix(24) {
                guard let bounds = frame(child), bounds.width > 0, bounds.height > 0,
                      rect.intersects(CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)) else { continue }
                let childNames = attributes(child)
                if value(child, "AXRole", attributes: childNames) as? String == "AXScrollBar" { continue }
                if result.count < 24 { result.append(child) }
                if queue.count < 64 { queue.append(child) }
            }
        }
        return result
    }
    private static func changed(_ before: Observation, _ after: Observation) -> Bool? {
        var beforeFrames: [Int: CUARect] = [:]
        var afterFrames: [Int: CUARect] = [:]
        for (index, sample) in before.frames.enumerated() {
            beforeFrames[index] = sample.frame
            if let matched = after.frames.first(where: { CFEqual($0.element, sample.element) }) {
                afterFrames[index] = matched.frame
            }
        }
        return AXScrollPlan.didChange(
            beforeValues: before.values,
            afterValues: after.values,
            beforeFrames: beforeFrames,
            afterFrames: afterFrames
        )
    }
    static func attempt(target: AXUIElement, direction: CUAScrollDirection, pages: Double, attempts: inout [JSONValue]) -> Outcome? {
        let containers = containers(from: target, direction: direction)
        let candidates = AXScrollPlan.candidates(containers.map(\.capability), direction: direction, pages: pages)
        guard !candidates.isEmpty else { return nil }
        let measured = containers.first { $0.bar != nil || !$0.capability.actions.filter { $0.hasPrefix("AXScroll") }.isEmpty }?.element ?? target
        let frames = visibleElements(measured)
        let before = observe(containers, frameElements: frames)
        for candidate in candidates {
            let container = containers[candidate.ancestor]
            var detail: [String: JSONValue] = ["path": .string(candidate.operation.path), "ancestor": .int(candidate.ancestor)]
            var accepted = 0
            var status = AXError.failure
            switch candidate.operation {
            case .action(let name):
                detail["action"] = .string(name)
                for _ in 0..<Int(pages) {
                    status = AXUIElementPerformAction(container.element, name as CFString)
                    if status != .success { break }
                    accepted += 1
                }
            case .value:
                guard let bar = container.bar else { continue }
                let names = attributes(bar)
                var settable = DarwinBoolean(false)
                guard names.contains("AXValue"), AXUIElementIsAttributeSettable(bar, "AXValue" as CFString, &settable) == .success, settable.boolValue,
                      let current = number(bar, "AXValue", attributes: names),
                      let change = AXScrollPlan.valueChange(current: current, minimum: number(bar, "AXMinValue", attributes: names), maximum: number(bar, "AXMaxValue", attributes: names), pages: pages, increasing: direction == .down || direction == .right) else { continue }
                detail["assumption"] = .string(change.assumption)
                detail["requestedValue"] = .double(change.value)
                status = AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: change.value))
                accepted = status == .success ? 1 : 0
            case .button(let name):
                guard let button = container.buttons[name] else { continue }
                detail["buttonAttribute"] = .string(name)
                detail["action"] = "AXPress"
                if !name.contains("Page") { detail["assumption"] = "One increment/decrement press per requested page; app determines step size" }
                for _ in 0..<Int(pages) {
                    status = AXUIElementPerformAction(button, "AXPress" as CFString)
                    if status != .success { break }
                    accepted += 1
                }
            }
            detail["acceptedCalls"] = .int(accepted)
            detail["lastAXError"] = .int(Int(status.rawValue))
            attempts.append(.object(detail))
            // Once any mutation is accepted, never replay the request through a
            // second route (including partial multi-page success or a boundary).
            if accepted > 0 {
                InputSynthesis.pause(60)
                let after = observe(containers, frameElements: frames)
                return Outcome(changed: changed(before, after), path: candidate.operation.path,
                               evidence: ["before": before.json, "after": after.json, "attempts": .array(attempts),
                                          "scope": "Visible child frame displacement (authoritative when measurable), falling back to scrollbar values; accepted AX call is not proof of scrolling"])
            }
        }
        return nil
    }
}
