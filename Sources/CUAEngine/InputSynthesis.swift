import Foundation
import AppKit
import ApplicationServices
import CUACore

/// 仅从 SkyEngine 的非 MainActor 隔离上下文调用；一次手势保持串行，避免按键交错。
enum InputSynthesis {
    @TaskLocal static var context = InputContext()

    static func requireGlobalPermission() throws {
        guard context.allowActivation else {
            context.trace?.record("blocked-global-post")
            throw CUAError(code: .inputRejected, message: "Global CGEvent injection is forbidden in background mode; explicitly enable --activate")
        }
    }
    static func pause(_ milliseconds: Int) { Thread.sleep(forTimeInterval: Double(max(0, min(milliseconds, 10_000))) / 1000) }
    static func duration(_ milliseconds: Int?) throws -> Int {
        let value = milliseconds ?? 20
        guard (0...10_000).contains(value) else { throw CUAError.invalidParams("durationMilliseconds must be 0...10000", method: "input") }
        return value
    }
    static func post(_ event: CGEvent?) throws {
        guard let event else { throw CUAError(code: .inputRejected, message: "Cannot allocate input event") }
        try requireGlobalPermission()
        context.trace?.posted(global: true)
        context.poster.postGlobal(event)
    }
    static func key(_ chord: KeyChord, duration: Int = 20) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: false) else {
            throw CUAError(code: .inputRejected, message: "Cannot allocate keyboard events")
        }
        down.flags = chord.flags; up.flags = chord.flags
        if let text = chord.unicode {
            let units = Array(text.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        try post(down)
        pause(duration)
        try post(up)
    }
    static func text(_ text: String) throws {
        for units in TextInput.chunks(text) {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                throw CUAError(code: .inputRejected, message: "Cannot allocate Unicode events")
            }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            try post(down); try post(up)
            pause(5)
        }
    }
    static func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left, flags: CGEventFlags = [], count: Int = 1) throws {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        try post(event)
    }
    static func click(at point: CGPoint, button: CUAMouseButton, count: Int, flags: CGEventFlags, duration: Int) throws {
        guard (1...10).contains(count) else { throw CUAError.invalidParams("clickCount must be 1...10", method: "click") }
        let cgButton: CGMouseButton = button == .left ? .left : button == .right ? .right : .center
        let down: CGEventType = button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown
        let up: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
        for i in 1...count {
            try mouse(down, at: point, button: cgButton, flags: flags, count: i)
            pause(duration)
            try mouse(up, at: point, button: cgButton, flags: flags, count: i)
            if i < count { pause(60) }
        }
    }
    static func paste(_ text: String, format: CUAPasteFormat, pid: pid_t? = nil) async throws {
        if pid == nil {
            try requireGlobalPermission()
        }
        let isLivePoster = context.poster is QuartzEventPoster
        let requireConsumption = (pid == nil) && isLivePoster
        let timeoutMs: UInt64 = !isLivePoster ? 40 : (pid == nil ? 1_000 : 250)
        let chord = try KeyChord.parse("Cmd+v")
        try await performPaste(
            useTemporaryPasteboard: !isLivePoster,
            text: text,
            format: format,
            timeoutMs: timeoutMs,
            requireConsumption: requireConsumption,
            chord: chord,
            pid: pid
        )
    }

    @MainActor
    private static func performPaste(
        useTemporaryPasteboard: Bool,
        text: String,
        format: CUAPasteFormat,
        timeoutMs: UInt64,
        requireConsumption: Bool,
        chord: KeyChord,
        pid: pid_t?
    ) async throws {
        let pb = useTemporaryPasteboard ? NSPasteboard.withUniqueName() : .general
        defer { if useTemporaryPasteboard { pb.releaseGlobally() } }
        try await ClipboardPaste.perform(
            pasteboard: pb,
            text: text,
            format: format,
            timeoutMs: timeoutMs,
            requireConsumption: requireConsumption
        ) {
            if let pid {
                try InputSynthesis.key(chord, pid: pid)
            } else {
                try InputSynthesis.key(chord)
            }
        }
    }
}

// MARK: - Background (pid-targeted) variants
//
// These bypass the global event stream. The receiving app can still react by
// activating itself or warping the cursor; public APIs cannot prevent that.
extension InputSynthesis {
    static func post(_ event: CGEvent?, to pid: pid_t) throws {
        guard let event else { throw CUAError(code: .inputRejected, message: "Cannot allocate input event") }
        context.trace?.posted(global: false)
        context.poster.post(event, to: pid)
    }

    static func click(at point: CGPoint, button: CUAMouseButton, count: Int, flags: CGEventFlags,
                      duration: Int, pid: pid_t) throws {
        guard (1...10).contains(count) else { throw CUAError.invalidParams("clickCount must be 1...10", method: "click") }
        let cgButton: CGMouseButton = button == .left ? .left : button == .right ? .right : .center
        let down: CGEventType = button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown
        let up: CGEventType = button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
        for i in 1...count {
            try mouse(down, at: point, button: cgButton, flags: flags, count: i, pid: pid)
            pause(duration)
            try mouse(up, at: point, button: cgButton, flags: flags, count: i, pid: pid)
            if i < count { pause(60) }
        }
    }

    static func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left,
                      flags: CGEventFlags = [], count: Int = 1, pid: pid_t) throws {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        try post(event, to: pid)
    }

    static func key(_ chord: KeyChord, duration: Int = 20, pid: pid_t) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: false) else {
            throw CUAError(code: .inputRejected, message: "Cannot allocate keyboard events")
        }
        down.flags = chord.flags; up.flags = chord.flags
        if let text = chord.unicode {
            let units = Array(text.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        try post(down, to: pid)
        pause(duration)
        try post(up, to: pid)
    }

    static func text(_ text: String, pid: pid_t) throws {
        for units in TextInput.chunks(text) {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                throw CUAError(code: .inputRejected, message: "Cannot allocate Unicode events")
            }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            try post(down, to: pid); try post(up, to: pid)
            pause(5)
        }
    }

    static func scroll(at point: CGPoint, dx: Double, dy: Double, pid: pid_t) throws {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                            wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
        event?.location = point
        try post(event, to: pid)
    }

    static func drag(from start: CGPoint, to end: CGPoint, pid: pid_t, steps: Int = 24) throws {
        try mouse(.leftMouseDown, at: start, pid: pid)
        defer { try? mouse(.leftMouseUp, at: end, pid: pid) }
        for step in 1...steps {
            pause(12)
            let t = Double(step) / Double(steps)
            try mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t,
                                                     y: start.y + (end.y - start.y) * t), pid: pid)
        }
    }
}
