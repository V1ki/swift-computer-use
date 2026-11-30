import Foundation
import AppKit
import ApplicationServices
import CUACore

struct SessionAppKey: Hashable, Sendable {
    let sessionKey: String
    let app: String
}

struct SessionWindowKey: Hashable, Sendable {
    let sessionKey: String
    let app: String
    let windowID: UInt32?
}

/// 真正的系统引擎。actor 使用通用执行器，AX/CG 同步调用不占 MainActor。
public actor SkyEngine: CUAEngine {
    struct TestOverrides: Sendable {
        var skipPermissionCheck = false
        var snapshotProvider: (@Sendable (NSRunningApplication, CUAWindowInfo?) throws -> AXSnapshot)?
        var axPress: (@Sendable (AXUIElement) -> AXError)?
    }

    @TaskLocal private static var activeGates: Set<UUID> = []
    private let engineID = UUID()
    private let gate = AsyncSerialGate()

    private var snapshots: [SessionAppKey: AXSnapshot] = [:]
    private var windowSnapshots: [SessionWindowKey: AXSnapshot] = [:]
    private var diffBaselines: [SessionWindowKey: AXDiffBaseline] = [:]
    private var activationOptions: [String: Bool] = [:]
    private var sessionGenerations: [String: UInt64] = [:]
    private var installedApps: [CUAAppInfo] = []
    private var installedAt = Date.distantPast
    private var generation: UInt64 = 0
    var testOverrides: TestOverrides?

    var allowActivation: Bool { InputSynthesis.context.allowActivation }

    static func sessionKey(_ sessionId: String?) -> String {
        sessionId ?? ""
    }

    // Nested actions (clickText -> findText) retain the original policy even if
    // another client calls setOptions while this actor is suspended in capture.
    func effectiveActivation(sessionId: String? = nil) -> Bool {
        InputSynthesis.context.trace == nil
            ? (activationOptions[Self.sessionKey(sessionId)] ?? false)
            : allowActivation
    }

    func setTestOverrides(_ overrides: TestOverrides?) {
        testOverrides = overrides
    }

    func currentActivationPolicy(sessionId: String?) -> Bool {
        activationOptions[Self.sessionKey(sessionId)] ?? false
    }

    func hasSnapshot(sessionId: String?, app: String, windowID: UInt32? = nil) -> Bool {
        let key = Self.sessionKey(sessionId)
        if let windowID {
            return windowSnapshots[SessionWindowKey(sessionKey: key, app: app, windowID: windowID)] != nil
        }
        return snapshots[SessionAppKey(sessionKey: key, app: app)] != nil
    }

    func serialized<T>(
        sessionId: String? = nil,
        action: String,
        _ body: () async throws -> T
    ) async throws -> T {
        let isNested = Self.activeGates.contains(engineID)
        if !isNested {
            try await gate.acquire()
        }
        defer {
            if !isNested {
                gate.release()
            }
        }
        let allow = effectiveActivation(sessionId: sessionId)
        let trace = CursorTrace(action: action, allowActivation: allow)
        let context = InputContext(
            allowActivation: allow,
            poster: InputSynthesis.context.poster,
            trace: trace
        )
        return try await Self.$activeGates.withValue(Self.activeGates.union([engineID])) {
            try await InputSynthesis.$context.withValue(context) {
                trace.record("before")
                defer { trace.record("after") }
                return try await body()
            }
        }
    }

    func runSerializedForTesting<T: Sendable>(
        sessionId: String? = nil,
        action: String = "test",
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await serialized(sessionId: sessionId, action: action) {
            try await body()
        }
    }

    public init() {}

    public func permissions() async -> CUAPermissions {
        let allow = effectiveActivation()
        let trace = CursorTrace(action: "permissions", allowActivation: allow)
        let context = InputContext(allowActivation: allow, poster: InputSynthesis.context.poster, trace: trace)
        return InputSynthesis.$context.withValue(context) {
            trace.record("before")
            defer { trace.record("after") }
            return CUAPermissions(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
        }
    }

    public func launchApp(_ app: String) async throws {
        try await serialized(action: "launchApp") {
            if (try? AppCatalog.running(app)) != nil { return }
            let url: URL?
            if app.hasPrefix("/") {
                let candidate = URL(fileURLWithPath: app)
                url = FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
            } else { url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) }
            guard let url else { throw CUAError(code: .appNotFound, message: "Cannot locate application '\(app)'") }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = allowActivation
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config) }
            catch { throw CUAError(code: .internalError, message: "Cannot launch \(app): \(error.localizedDescription)") }
        }
    }

    public func listApps(includeWindows: Bool) async throws -> [CUAAppInfo] {
        try await serialized(action: "listApps") {
            if Date().timeIntervalSince(installedAt) > 60 {
                installedApps = AppCatalog.installed(); installedAt = Date()
            }
            var result = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.id, $0) })
            for id in result.keys { result[id]?.isInstalled = true }
            let windows = includeWindows ? AppCatalog.windows() : []
            for running in NSWorkspace.shared.runningApplications where !running.isTerminated {
                let id = AppCatalog.identifier(running)
                let isInstalled = result[id]?.isInstalled ?? false
                // macOS 不提供公开的精确使用次数；不伪造 useCount 或将启动时间冒充 lastUsedDate。
                result[id] = CUAAppInfo(id: id, displayName: running.localizedName ?? result[id]?.displayName,
                                        isRunning: true, windows: windows.filter { $0.app == id })
                result[id]?.isInstalled = isInstalled
                result[id]?.pid = running.processIdentifier
                result[id]?.activationPolicy = running.activationPolicy == .regular ? "regular" : running.activationPolicy == .accessory ? "accessory" : "prohibited"
            }
            return result.values.sorted { ($0.displayName ?? $0.id).localizedCaseInsensitiveCompare($1.displayName ?? $1.id) == .orderedAscending }
        }
    }

    public func listWindows() async throws -> [CUAWindowInfo] {
        try await serialized(action: "listWindows") {
            AppCatalog.windows()
        }
    }

    /// Captures the AX tree and works around applications that only materialize
    /// their accessibility tree once they have been frontmost at least once
    /// (WeChat is the canonical example: before activation the app element only
    /// exposes menu bars). Never changes accessibility enablement flags.
    private func accessibilitySnapshot(app: NSRunningApplication, window: CUAWindowInfo?) throws -> AXSnapshot {
        if let overrides = testOverrides {
            if !overrides.skipPermissionCheck { try AXAccess.checkPermission() }
            if let provider = overrides.snapshotProvider {
                return try provider(app, window)
            }
        } else {
            try AXAccess.checkPermission()
        }
        let pid = app.processIdentifier
        let label = app.bundleIdentifier ?? app.localizedName ?? "\(pid)"
        var snapshot = try AccessibilityCapture().capture(pid: pid, window: window)

        // Lazy AX: WeChat & friends only build their tree after being frontmost
        // (or unhidden) once. Hidden windows also report zero AX windows.
        // Activating is opt-in; in background mode the caller gets the partial tree.
        if !snapshot.hasWindowRoot, allowActivation {
            CUALogger(CUALog.engine).debug("AX root=\(snapshot.rootRole ?? "nil") for \(label); activating to materialize tree")
            _ = app.activate(options: [.activateAllWindows])
            for _ in 0..<25 {
                usleep(60_000)
                if AXAccess.windowCount(pid: pid) > 0 { break }
            }
            snapshot = try AccessibilityCapture().capture(pid: pid, window: window)
        }

        return snapshot
    }

    private func targetWindowID(_ requested: UInt32?, match: CUATextMatch) -> UInt32? {
        requested ?? match.windowId
    }

    /// The app's primary window: AX main/focused window mapped to its
    /// window-server entry (public AX has no CGWindowID), then heuristic fallback.
    /// This prevents "largest window" from silently picking a detached chat or
    /// image window (real case: WeChat had a second 1080×1890 window).
    private func primaryWindow(app: String, pid: Int32, windows: [CUAWindowInfo]) -> CUAWindowInfo? {
        if let frame = AXAccess.primaryWindowFrame(pid: pid),
           let match = AppCatalog.window(matching: frame, app: app, windows: windows) {
            return match
        }
        return try? AppCatalog.targetWindow(app: app, windowID: nil, windows: windows)
    }

    /// Locate on-screen text: AX tree first, then on-screen OCR for AX-less apps.
    public func findText(_ params: FindTextParams) async throws -> [CUATextMatch] {
        try await serialized(sessionId: params.sessionId, action: "findText") {
            if testOverrides?.skipPermissionCheck != true {
                try AXAccess.checkPermission()
            }
            let running = try AppCatalog.running(params.app)
            let app = AppCatalog.identifier(running)
            let allWindows = AppCatalog.windows().filter { $0.app == app }
            if params.region != nil && (params.composited != true || params.ocrOnly != true) {
                throw CUAError.invalidParams("region requires composited OCR", method: "findText")
            }
            let requested = try params.windowId.map { try AppCatalog.targetWindow(app: app, windowID: $0, windows: allWindows) }
            var rawSnapshot = try accessibilitySnapshot(app: running, window: requested)
            let target = requested
                ?? rawSnapshot.rootFrame.flatMap { AppCatalog.window(matching: $0, app: app, windows: allWindows) }
                ?? (try? AppCatalog.targetWindow(app: app, windowID: nil, windows: allWindows))
            rawSnapshot.stamp = IndexStamp(pid: running.processIdentifier, windowID: target?.id, capturedAt: rawSnapshot.stamp.capturedAt)
            let sessionKey = Self.sessionKey(params.sessionId)
            let windowKey = SessionWindowKey(sessionKey: sessionKey, app: app, windowID: target?.id)
            let snapshot = AXTreeDiff.stabilize(rawSnapshot, previous: windowSnapshots[windowKey])
            let exact = params.exact ?? false
            var matches = params.ocrOnly == true
                ? []
                : TextMatch.tree(snapshot.nodes, query: params.text, exact: exact,
                                 windowOrigin: target?.bounds, windowId: target?.id)
            if !matches.isEmpty {
                // Cache the stabilized tree per session so clickText resolves `index` without recapturing.
                snapshots[SessionAppKey(sessionKey: sessionKey, app: app)] = snapshot
                windowSnapshots[windowKey] = snapshot
            } else if params.useOCR ?? true, let target, let width = target.bounds.width as Double?,
                      let height = target.bounds.height as Double?, width > 0, height > 0 {
                let shots: [CUAScreenshot]
                if params.composited == true {
                    guard running.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
                          target.isOnScreen else { throw CUAError(code: .inputRejected, message: "Composited OCR requires the target to be foreground and visible") }
                    if let region = params.region {
                        guard region.x.isFinite, region.y.isFinite, region.width.isFinite, region.height.isFinite,
                              region.width > 0, region.height > 0, region.width <= 4096, region.height <= 4096 else {
                            throw CUAError.invalidParams("Invalid OCR region", method: "findText")
                        }
                    }
                    shots = [try ScreenCapture.compositedWindow(target, region: params.region)]
                } else {
                    shots = try await ScreenCapture.capture(CaptureScreenshotParams(app: app, windowId: target.id), windows: allWindows)
                }
                if let shot = shots.first, let pointWidth = shot.width, let pointHeight = shot.height {
                    let boxes = try VisionText.recognize(
                        dataURL: shot.url, pointSize: CGSize(width: pointWidth, height: pointHeight)
                    )
                    matches = boxes.compactMap { box in
                        guard (params.composited == true && params.ocrOnly == true && params.text.isEmpty) || TextMatch.matches(box.text, query: params.text, exact: exact) else { return nil }
                        var rect = box.rect
                        rect.x += (shot.originX ?? target.bounds.x) - target.bounds.x
                        rect.y += (shot.originY ?? target.bounds.y) - target.bounds.y
                        return CUATextMatch(text: box.text, rect: rect, source: "ocr",
                                            confidence: box.confidence, windowId: target.id)
                    }
                }
            }
            let limit = max(1, min(params.limit ?? 20, 200))
            return Array(matches.prefix(limit))
        }
    }

    /// Clicks the best text match (AX press first, pixel click as fallback).
    public func clickText(_ params: ClickTextParams) async throws -> CUATextMatch {
        try await serialized(sessionId: params.sessionId, action: "clickText") {
            let matches = try await findText(FindTextParams(app: params.app, sessionId: params.sessionId,
                                                             text: params.text, exact: params.exact,
                                                             useOCR: params.useOCR, ocrOnly: params.ocrOnly,
                                                             windowId: params.windowId, limit: 50))
            guard let match = TextMatch.pick(matches) else {
                throw CUAError(code: .elementNotFound,
                               message: "No on-screen text matching '\(params.text)'",
                               data: .object(["text": .string(params.text)]))
            }
            let running = try AppCatalog.running(params.app)
            let app = AppCatalog.identifier(running)
            let resolvedWindowID = targetWindowID(params.windowId, match: match)
            _ = try prepareTarget(app, windowID: resolvedWindowID)
            if !allowActivation {
                guard let index = match.index else {
                    throw CUAError(code: .inputRejected,
                                   message: "Background click needs an AX element; OCR hit has no semantic action. Rerun with --activate",
                                   data: .object(["hint": .string("cua --activate ...")]))
                }
                let element = try resolve(running, index: index, windowID: params.windowId, sessionId: params.sessionId)
                if let press = testOverrides?.axPress {
                    try AXAccess.check(press(element), context: "AXPress")
                } else {
                    try AXAccess.check(AXUIElementPerformAction(element, kAXPressAction as CFString), context: "AXPress")
                }
                await WindowStream.shared.markDirty(windowID: resolvedWindowID)
                return match
            }
            // clickText always acts on the located rectangle: AXPress is not
            // reliable for apps whose buttons ignore it (WeChat sidebar buttons
            // expose AXPress but do not switch pages), and a visual click is the
            // behaviour the caller asked for ("click the text I see").
            let canvas = AppCatalog.windows().filter { $0.app == app }
            // Coordinates belong to the window the match came from; never silently
            // apply OCR/AX rects to a different (e.g. detached) window.
            let targetID = params.windowId ?? match.windowId
            let target: CUAWindowInfo? = try targetID.map { try AppCatalog.targetWindow(app: app, windowID: $0, windows: canvas) }
                ?? primaryWindow(app: app, pid: running.processIdentifier, windows: canvas)
                ?? (try? AppCatalog.targetWindow(app: app, windowID: nil, windows: canvas))
            guard let target else {
                throw CUAError(code: .elementNotFound, message: "Window for \(app) disappeared")
            }
            let point = Coordinates.global(CUAPoint(x: match.rect.x + match.rect.width / 2,
                                                    y: match.rect.y + match.rect.height / 2), in: target.bounds)
            if allowActivation {
                try InputSynthesis.click(at: point, button: .left, count: params.clickCount ?? 1, flags: [], duration: 20)
            } else {
                throw CUAError(code: .inputRejected,
                               message: "Background coordinate click is not supported by macOS public APIs; rerun with --activate",
                               data: .object(["hint": .string("cua --activate ...")]))
            }
            await WindowStream.shared.markDirty(windowID: target.id)
            return match
        }
    }

    public func getAppState(_ params: GetAppStateParams) async throws -> CUAAppState {
        try await serialized(sessionId: params.sessionId, action: "getAppState") {
            let limit = params.limit ?? 6000
            let depth = params.depth ?? 40
            guard (1...6000).contains(limit), (0...40).contains(depth) else {
                throw CUAError.invalidParams("limit must be 1...6000 and depth 0...40", method: "getAppState")
            }
            let running = try AppCatalog.running(params.app)
            let app = AppCatalog.identifier(running)
            let allWindows = AppCatalog.windows().filter { $0.app == app }
            // Preserve all window metadata; target selection remains separate.
            let visibleWindows = allWindows
            let sessionKey = Self.sessionKey(params.sessionId)
            let appKey = SessionAppKey(sessionKey: sessionKey, app: app)
            snapshots[appKey] = nil
            let currentGeneration = generation
            let currentSessionGeneration = sessionGenerations[sessionKey] ?? 0
            let wantText = params.includeText ?? true
            let wantScreenshot = params.includeScreenshot ?? true
            let requested = try params.windowId.map { try AppCatalog.targetWindow(app: app, windowID: $0, windows: allWindows) }

            // 先读 AX 根节点：它的 frame 是把公开 AX 窗口映射回窗口服务器条目的可靠桥梁
            // （公开 AX API 不暴露 CGWindowID）。
            var rawSnapshot: AXSnapshot?
            if wantText {
                rawSnapshot = try accessibilitySnapshot(app: running, window: requested)
            }
            let target = requested
                ?? rawSnapshot?.rootFrame.flatMap { AppCatalog.window(matching: $0, app: app, windows: allWindows) }
                ?? primaryWindow(app: app, pid: running.processIdentifier, windows: allWindows)

            var state = CUAAppState(app: app, windows: visibleWindows)
            state.info = inspectionInfo(running, window: target)

            if wantText, var rawSnapshot {
                guard generation == currentGeneration,
                      (sessionGenerations[sessionKey] ?? 0) == currentSessionGeneration else {
                    throw CUAError(code: .elementIndexStale, message: "Session reset during capture")
                }
                rawSnapshot.stamp = IndexStamp(pid: running.processIdentifier, windowID: target?.id, capturedAt: rawSnapshot.stamp.capturedAt)
                let windowKey = SessionWindowKey(sessionKey: sessionKey, app: app, windowID: target?.id)
                let snapshot = AXTreeDiff.stabilize(rawSnapshot, previous: windowSnapshots[windowKey])
                snapshots[appKey] = snapshot
                windowSnapshots[windowKey] = snapshot
                let bounded = AXFormat.bounded(AXFormat.filter(snapshot.nodes, query: params.query), limit: limit, depth: depth)
                let nodes = bounded.nodes
                let title = snapshot.rootTitle ?? target?.title
                let isTruncated = snapshot.truncated || bounded.truncated
                let tree: String
                if params.disableDiff == false, params.query == nil, !isTruncated,
                   let baseline = diffBaselines[windowKey],
                   baseline.pid == running.processIdentifier,
                   baseline.windowID == target?.id,
                   baseline.limit == limit,
                   baseline.depth == depth,
                   !baseline.truncated {
                    tree = AXTreeDiff.render(
                        before: baseline.nodes,
                        after: nodes,
                        beforeTitle: baseline.windowTitle,
                        windowTitle: title
                    )
                } else {
                    tree = AXFormat.render(nodes, windowTitle: title, truncated: isTruncated)
                }
                if params.query == nil {
                    diffBaselines[windowKey] = AXDiffBaseline(
                        pid: running.processIdentifier,
                        windowID: target?.id,
                        limit: limit,
                        depth: depth,
                        truncated: isTruncated,
                        windowTitle: title,
                        nodes: nodes
                    )
                }
                var focused: String?, selected: [String] = []
                func inspect(_ node: CUAAccessibilityNode) {
                    if node.states.contains("focused") { focused = "[\(node.index)] \(node.title ?? node.role)" }
                    if node.states.contains("selected") { selected.append("[\(node.index)] \(node.title ?? node.role)") }
                    node.children.forEach(inspect)
                }
                snapshot.nodes.forEach(inspect)
                let selectedText: String?
                if testOverrides?.snapshotProvider != nil {
                    selectedText = nil
                } else {
                    let axApp = AXUIElementCreateApplication(running.processIdentifier)
                    AXUIElementSetMessagingTimeout(axApp, 0.12)
                    let focusedElement = AXAccess.element(AXAccess.value(axApp, kAXFocusedUIElementAttribute))
                    selectedText = focusedElement.flatMap { AXAccess.value($0, kAXSelectedTextAttribute) as? String }
                }
                state.accessibility = CUAAccessibilityState(tree: tree, focusedElement: focused, selectedText: selectedText,
                                                            selectedElements: selected.isEmpty ? nil : selected)
                state.accessibility?.nodes = nodes
                state.accessibility?.truncated = isTruncated
                state.accessibility?.snapshotId = "\(running.processIdentifier):\(snapshot.stamp.capturedAt.timeIntervalSince1970)"
                state.text = "App: \(running.localizedName ?? app) (\(app))\n" + tree
            }
            if wantScreenshot {
                guard let target else { throw CUAError(code: .elementNotFound, message: "Application has no capturable window") }
                state.screenshot = try await ScreenCapture.capture(
                    CaptureScreenshotParams(app: app, sessionId: params.sessionId, windowId: target.id), windows: allWindows
                ).first
            }
            return state
        }
    }

    public func captureScreenshot(_ params: CaptureScreenshotParams) async throws -> [CUAScreenshot] {
        try await serialized(sessionId: params.sessionId, action: "captureScreenshot") {
            var canonical = params
            if let app = params.app {
                let running = try AppCatalog.running(app)
                let id = AppCatalog.identifier(running)
                canonical.app = id
                if canonical.windowId == nil {
                    let windows = AppCatalog.windows()
                    canonical.windowId = primaryWindow(app: id, pid: running.processIdentifier, windows: windows)?.id
                        ?? (try? AppCatalog.targetWindow(app: id, windowID: nil, windows: windows))?.id
                }
            }
            if canonical.composited == true {
                guard let app = canonical.app, canonical.displayId == nil,
                      let window = AppCatalog.windows().first(where: { $0.app == app && $0.id == canonical.windowId }),
                      window.isOnScreen == true,
                      NSWorkspace.shared.frontmostApplication.map({ AppCatalog.identifier($0) }) == app else {
                    throw CUAError(code: .inputRejected, message: "Composited capture requires the visible foreground target window")
                }
                if let r = canonical.region {
                    let b = window.bounds
                    guard r.x.isFinite, r.y.isFinite, r.width.isFinite, r.height.isFinite,
                          r.width > 0, r.height > 0, r.x >= b.x, r.y >= b.y,
                          r.x + r.width <= b.x + b.width, r.y + r.height <= b.y + b.height else {
                        throw CUAError.invalidParams("region must be inside the target window", method: "captureScreenshot")
                    }
                }
                return [try ScreenCapture.compositedWindow(window, region: canonical.region)]
            }
            if canonical.region != nil { throw CUAError.invalidParams("region requires composited capture", method: "captureScreenshot") }
            return try await ScreenCapture.capture(canonical, windows: AppCatalog.windows())
        }
    }

    public func resetSessionState() async {
        let allow = effectiveActivation()
        let trace = CursorTrace(action: "resetSessionState", allowActivation: allow)
        let context = InputContext(allowActivation: allow, poster: InputSynthesis.context.poster, trace: trace)
        InputSynthesis.$context.withValue(context) {
            trace.record("before")
            defer { trace.record("after") }
            snapshots.removeAll()
            windowSnapshots.removeAll()
            diffBaselines.removeAll()
            activationOptions.removeAll()
            sessionGenerations.removeAll()
            installedApps.removeAll()
            installedAt = .distantPast
            generation &+= 1
        }
    }

    public func resetSessionState(sessionId: String?) async {
        guard let sessionId else {
            await resetSessionState()
            return
        }
        let allow = effectiveActivation(sessionId: sessionId)
        let trace = CursorTrace(action: "resetSessionState", allowActivation: allow)
        let context = InputContext(allowActivation: allow, poster: InputSynthesis.context.poster, trace: trace)
        InputSynthesis.$context.withValue(context) {
            trace.record("before")
            defer { trace.record("after") }
            let key = Self.sessionKey(sessionId)
            snapshots = snapshots.filter { $0.key.sessionKey != key }
            windowSnapshots = windowSnapshots.filter { $0.key.sessionKey != key }
            diffBaselines = diffBaselines.filter { $0.key.sessionKey != key }
            activationOptions.removeValue(forKey: key)
            sessionGenerations[key, default: 0] &+= 1
        }
    }

    func dirtyWindowID(for app: NSRunningApplication, sessionId: String?, explicit windowID: UInt32?) -> UInt32? {
        if let windowID { return windowID }
        let id = AppCatalog.identifier(app)
        return snapshots[SessionAppKey(sessionKey: Self.sessionKey(sessionId), app: id)]?.stamp.windowID
    }

    func resolve(_ app: NSRunningApplication, index: Int, windowID: UInt32?, sessionId: String? = nil) throws -> AXUIElement {
        let id = AppCatalog.identifier(app)
        let key = SessionAppKey(sessionKey: Self.sessionKey(sessionId), app: id)
        guard let snapshot = snapshots[key] else {
            throw CUAError(code: .elementIndexStale, message: "Call getAppState before using element indices")
        }
        try snapshot.stamp.validate(pid: app.processIdentifier, windowID: windowID)
        let element = try IndexStamp.requireIndex(index, in: snapshot.elements)
        if testOverrides?.snapshotProvider == nil {
            var pid: pid_t = 0
            try AXAccess.check(AXUIElementGetPid(element, &pid), context: "Resolve index")
            guard pid == app.processIdentifier else {
                throw CUAError(code: .elementIndexStale, message: "Element belongs to an old process")
            }
        }
        return element
    }

    public func setOptions(activate: Bool, sessionId: String? = nil) async {
        let allow = effectiveActivation(sessionId: sessionId)
        let trace = CursorTrace(action: "setOptions", allowActivation: allow)
        trace.record("before")
        defer { trace.record("after requestedActivation=\(activate)") }
        let key = Self.sessionKey(sessionId)
        if activate {
            activationOptions[key] = true
        } else {
            activationOptions.removeValue(forKey: key)
        }
        CUALogger(CUALog.engine).info("activation policy [session=\(key.isEmpty ? "<default>" : key)]: \(activate ? "foreground (may raise windows)" : "background")")
    }

    /// Resolves the target app without raising it. All input paths post events
    /// directly to the app's event queue (`CGEventPostToPid`) or use AX
    /// semantic actions, so the user's foreground app and physical cursor are
    /// not intentionally changed. Target applications may have their own side effects.
    /// Activation (including lazy AX) always requires explicit opt-in.
    private func prepareTarget(_ id: String, windowID: UInt32?) throws -> NSRunningApplication {
        if testOverrides?.skipPermissionCheck != true {
            try AXAccess.checkPermission()
        }
        let app = try AppCatalog.running(id)
        if let windowID {
            _ = try AppCatalog.targetWindow(app: AppCatalog.identifier(app), windowID: windowID, windows: AppCatalog.windows())
        }
        if allowActivation {
            guard ensureActive(app) else { throw CUAError(code: .inputRejected, message: "Target did not become foreground; no global input posted") }
        }
        return app
    }

    /// Activates an app and waits for the *actual* frontmost process.
    /// `Thread.sleep` does not deliver AppKit notifications, so a plain
    /// `app.isActive` poll can report a stale value (observed on WeChat after
    /// it had been hidden); pumping the run loop fixes that.
    @discardableResult
    private func ensureActive(_ app: NSRunningApplication) -> Bool {
        guard allowActivation else { return false }
        let pid = app.processIdentifier
        if app.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        _ = app.unhide()
        var options: NSApplication.ActivationOptions = [.activateAllWindows]
        if #unavailable(macOS 14.0) {
            // Older AppKit otherwise refuses activation from an accessory service
            // while a different app is active. This is only reached with --activate.
            options.insert(.activateIgnoringOtherApps)
        }
        _ = app.activate(options: options)
        for _ in 0..<25 {
            let tick = ProcessInfo.processInfo.systemUptime
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            // A worker's run loop can have no sources and return immediately.
            // Give asynchronous WindowServer activation its actual settling time.
            let remaining = 0.04 - (ProcessInfo.processInfo.systemUptime - tick)
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func point(app: NSRunningApplication, sessionId: String? = nil, index: Int?, x: Double?, y: Double?, windowID: UInt32?) throws -> CGPoint {
        if let index {
            let element = try resolve(app, index: index, windowID: windowID, sessionId: sessionId)
            guard let frame = AXAccess.frame(element), frame.width > 0, frame.height > 0 else {
                throw CUAError(code: .elementNotFound, message: "Element has no usable frame")
            }
            return Coordinates.center(frame)
        }
        let canvas = AppCatalog.windows()
        let identifier = AppCatalog.identifier(app)
        let window: CUAWindowInfo
        if let windowID {
            window = try AppCatalog.targetWindow(app: identifier, windowID: windowID, windows: canvas)
        } else {
            if let primary = primaryWindow(app: identifier, pid: app.processIdentifier, windows: canvas) {
                window = primary
            } else {
                window = try AppCatalog.targetWindow(app: identifier, windowID: nil, windows: canvas)
            }
        }
        guard (x == nil) == (y == nil), x?.isFinite != false, y?.isFinite != false else {
            throw CUAError.invalidParams("x and y must be supplied together and finite", method: "input")
        }
        return Coordinates.global(CUAPoint(x: x ?? window.bounds.width / 2, y: y ?? window.bounds.height / 2), in: window.bounds)
    }

    private func focus(_ element: AXUIElement, pid: pid_t) throws {
        let result = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if result != .success {
            guard let frame = AXAccess.frame(element) else { try AXAccess.check(result, context: "Focus element"); return }
            if allowActivation {
                try InputSynthesis.click(at: Coordinates.center(frame), button: .left, count: 1, flags: [], duration: 20)
            } else {
                try InputSynthesis.click(at: Coordinates.center(frame), button: .left, count: 1, flags: [], duration: 20, pid: pid)
            }
        }
    }

    public func click(_ params: ClickParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "click") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            var path = "ax-press"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            guard let button = CUAMouseButton.parse(params.mouseButton ?? "left") else { throw CUAError.invalidParams("Invalid mouse button", method: "click") }
            let duration = try InputSynthesis.duration(params.durationMilliseconds)
            let count = params.clickCount ?? 1
            guard (1...10).contains(count) else { throw CUAError.invalidParams("clickCount must be 1...10", method: "click") }
            var flags: CGEventFlags = []
            if let key = params.key {
                if let modifier = KeyChord.modifier(key) { flags = modifier }
                else { flags = try KeyChord.parse(key).flags }
            }
            guard (params.elementIndex != nil && params.x == nil && params.y == nil) || (params.elementIndex == nil && params.x?.isFinite == true && params.y?.isFinite == true),
                  ["window", "global"].contains(params.coordinateSpace ?? "window"), ["auto", "coordinate", "ax"].contains(params.strategy ?? "auto") else {
                throw CUAError.invalidParams("Specify element OR finite x/y; coordinateSpace window|global; strategy auto|coordinate|ax", method: "click")
            }
            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            if let index = params.elementIndex, params.strategy != "coordinate", params.key == nil, button == .left, count == 1, params.durationMilliseconds == nil {
                let element = try resolve(app, index: index, windowID: params.windowId, sessionId: params.sessionId)
                let status = testOverrides?.axPress?(element) ?? AXUIElementPerformAction(element, kAXPressAction as CFString)
                if status == .success {
                    let res = outcome()
                    await WindowStream.shared.markDirty(windowID: targetWindow)
                    return res
                }
                if status == .invalidUIElement || status == .cannotComplete { try AXAccess.check(status, context: "Press element") }
            }
            if params.strategy == "ax" { throw CUAError(code: .unsupported, message: "AXPress unavailable for requested click") }
            path = allowActivation ? "global-coordinate" : "pid-coordinate"
            let location = try params.coordinateSpace == "global" && params.elementIndex == nil
                ? CGPoint(x: params.x!, y: params.y!)
                : point(app: app, sessionId: params.sessionId, index: params.elementIndex, x: params.x, y: params.y, windowID: params.windowId)
            if !allowActivation, params.elementIndex == nil {
                // Public API cannot deliver a background mouse click: CGEventPostToPid
                // reaches the app's queue but AppKit controls ignore it without a key
                // window (verified against TextEdit/WeChat in re/06).
                throw CUAError(code: .inputRejected,
                               message: "Background coordinate click is not supported by macOS public APIs; rerun with --activate",
                               data: .object(["hint": .string("cua --activate ...")]))
            }
            if allowActivation {
                try InputSynthesis.click(at: location, button: button, count: count, flags: flags, duration: duration)
            } else {
                try InputSynthesis.click(at: location, button: button, count: count, flags: flags, duration: duration,
                                         pid: app.processIdentifier)
            }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func pressKey(_ params: PressKeyParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "pressKey") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: nil, sessionId: params.sessionId, windowID: params.windowId)
            let path = allowActivation ? "global-keyboard" : "pid-keyboard"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: nil,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let chord = try KeyChord.parse(params.key)
            let duration = try InputSynthesis.duration(params.durationMilliseconds)
            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            if allowActivation { try InputSynthesis.key(chord, duration: duration) }
            else { try InputSynthesis.key(chord, duration: duration, pid: app.processIdentifier) }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func typeText(_ params: TypeTextParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "typeText") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            var path = allowActivation ? "global-unicode" : "pid-unicode"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            if let index = params.elementIndex {
                let element = try resolve(app, index: index, windowID: params.windowId, sessionId: params.sessionId)
                // AX direct write keeps the target app in background (no key window needed).
                if let current = AXAccess.value(element, kAXValueAttribute) as? String,
                   AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString,
                                                (current + params.text) as CFString) == .success {
                    path = "ax-set:AXValue"
                    let res = outcome()
                    await WindowStream.shared.markDirty(windowID: targetWindow)
                    return res
                }
                try focus(element, pid: app.processIdentifier)
            }
            if #available(macOS 13.0, *) {
                if allowActivation { try InputSynthesis.text(params.text) }
                else { try InputSynthesis.text(params.text, pid: app.processIdentifier) }
            } else {
                // Monterey may discard Unicode CGEvents (observed in TextEdit).
                // Paste preserves the selection semantics and restores clipboard data.
                // The same app ignores background paste shortcuts; do not report
                // that path as successful or activate it without explicit opt-in.
                guard allowActivation else {
                    throw CUAError(code: .unsupported, message: "On macOS 12, text input requires --activate or a writable --element for background AX input")
                }
                path = "global-pasteboard-keyboard"
                try await InputSynthesis.paste(params.text, format: .text)
            }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func scroll(_ params: ScrollParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "scroll") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            let path = allowActivation ? "global-scroll" : "pid-scroll"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let strategy = params.strategy ?? "auto"
            guard ["auto", "ax", "events"].contains(strategy) else {
                throw CUAError.invalidParams("strategy must be auto|ax|events", method: "scroll")
            }
            // Resolve/validate without prepareTarget: even --activate must not
            // activate an app unless we actually fall back to input events.
            if testOverrides?.skipPermissionCheck != true {
                try AXAccess.checkPermission()
            }
            let app = try AppCatalog.running(params.app)
            if let windowID = params.windowId {
                _ = try AppCatalog.targetWindow(app: AppCatalog.identifier(app), windowID: windowID, windows: AppCatalog.windows())
            }
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            var dx = params.scrollX ?? 0, dy = params.scrollY ?? 0
            if let raw = params.direction {
                guard let direction = CUAScrollDirection.parse(raw) else { throw CUAError.invalidParams("Invalid scroll direction", method: "scroll") }
                let window = try AppCatalog.targetWindow(app: AppCatalog.identifier(app), windowID: params.windowId, windows: AppCatalog.windows())
                let extent = direction == .left || direction == .right ? window.bounds.width : window.bounds.height
                let amount = params.pixels ?? ((params.pages ?? 1) * extent * 0.85)
                switch direction {
                case .up: dy = -amount
                case .down: dy = amount
                case .left: dx = -amount
                case .right: dx = amount
                }
            }
            guard dx.isFinite, dy.isFinite, abs(dx) <= 1_000_000, abs(dy) <= 1_000_000 else { throw CUAError.invalidParams("Scroll deltas are out of range", method: "scroll") }
            var attempts: [JSONValue] = []
            // Pixel and raw-delta requests retain their exact event semantics;
            // discrete AX actions cannot faithfully represent those distances.
            if strategy != "events", let raw = params.direction,
               let direction = CUAScrollDirection.parse(raw), params.pixels == nil,
               params.scrollX == nil, params.scrollY == nil, (params.pages ?? 1) > 0 {
                let target: AXUIElement?
                if let index = params.elementIndex {
                    target = try resolve(app, index: index, windowID: params.windowId, sessionId: params.sessionId)
                } else {
                    let location = try point(app: app, sessionId: params.sessionId, index: nil, x: params.x, y: params.y, windowID: params.windowId)
                    let root = AXUIElementCreateApplication(app.processIdentifier)
                    AXUIElementSetMessagingTimeout(root, 0.08)
                    var hit: AXUIElement?
                    let status = AXUIElementCopyElementAtPosition(root, Float(location.x), Float(location.y), &hit)
                    var pid: pid_t = 0
                    // A background hit test may return the occluding foreground
                    // app. Never act on a different process.
                    if status == .success, let hit, AXUIElementGetPid(hit, &pid) == .success, pid == app.processIdentifier { target = hit }
                    else { target = nil }
                }
                if let target, var ax = AXScroll.attempt(target: target, direction: direction, pages: params.pages ?? 1, attempts: &attempts) {
                    ax.evidence["desktopBefore"] = desktop
                    ax.evidence["desktopAfter"] = desktopInfo()
                    await WindowStream.shared.markDirty(windowID: targetWindow)
                    return CUAActionResult(changed: ax.changed, path: ax.path, evidence: .object(ax.evidence))
                }
            }
            if strategy == "ax" {
                throw CUAError(code: .unsupported, message: "No supported AX scroll route for this target/request; no input events posted", data: .object(["attempts": .array(attempts)]))
            }
            _ = try prepareTarget(params.app, windowID: params.windowId)
            let location = try point(app: app, sessionId: params.sessionId, index: params.elementIndex, x: params.x, y: params.y, windowID: params.windowId)
            // CG 的正值是上/左；协议的正值是下/右。
            if allowActivation {
                try InputSynthesis.mouse(.mouseMoved, at: location)
                let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                    wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
                event?.location = location
                try InputSynthesis.post(event)
            } else {
                try InputSynthesis.scroll(at: location, dx: dx, dy: dy, pid: app.processIdentifier)
            }
            var eventResult = outcome()
            var evidence = eventResult.evidence.objectValue ?? [:]
            evidence["axAttempts"] = .array(attempts)
            evidence["strategy"] = .string(strategy)
            eventResult.evidence = .object(evidence)
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return eventResult
        }
    }

    public func setValue(_ params: SetValueParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "setValue") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            var path = "ax-set:AXValue"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            let element = try resolve(app, index: params.elementIndex, windowID: params.windowId, sessionId: params.sessionId)
            let status = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, params.value as CFString)
            if status == .success {
                let res = outcome()
                await WindowStream.shared.markDirty(windowID: targetWindow)
                return res
            }
            if status == .invalidUIElement || status == .cannotComplete { try AXAccess.check(status, context: "Set value") }
            path = allowActivation ? "global-keyboard-replace" : "pid-keyboard-replace"
            try focus(element, pid: app.processIdentifier)
            if allowActivation {
                try InputSynthesis.key(KeyChord.parse("Cmd+a"))
                if params.value.isEmpty { try InputSynthesis.key(KeyChord.parse("BackSpace")) }
                else { try InputSynthesis.text(params.value) }
            } else {
                try InputSynthesis.key(KeyChord.parse("Cmd+a"), pid: app.processIdentifier)
                if params.value.isEmpty { try InputSynthesis.key(KeyChord.parse("BackSpace"), pid: app.processIdentifier) }
                else { try InputSynthesis.text(params.value, pid: app.processIdentifier) }
            }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func drag(_ params: DragParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "drag") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: nil, sessionId: params.sessionId, windowID: params.windowId)
            let path = allowActivation ? "global-drag" : "pid-drag"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: nil,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            let start = try point(app: app, sessionId: params.sessionId, index: nil, x: params.fromX, y: params.fromY, windowID: params.windowId)
            let end = try point(app: app, sessionId: params.sessionId, index: nil, x: params.toX, y: params.toY, windowID: params.windowId)
            if allowActivation {
                try InputSynthesis.mouse(.leftMouseDown, at: start)
                defer { try? InputSynthesis.mouse(.leftMouseUp, at: end) }
                for step in 1...24 {
                    InputSynthesis.pause(15)
                    let t = Double(step) / 24
                    try InputSynthesis.mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t,
                                                                           y: start.y + (end.y - start.y) * t))
                }
            } else {
                try InputSynthesis.drag(from: start, to: end, pid: app.processIdentifier)
            }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func paste(_ params: PasteParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "paste") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: nil, sessionId: params.sessionId, windowID: params.windowId)
            let path = allowActivation ? "global-pasteboard-keyboard" : "pid-pasteboard-keyboard"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: nil,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            guard let format = CUAPasteFormat(rawValue: params.format ?? "text") else { throw CUAError.invalidParams("Invalid paste format", method: "paste") }
            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            if allowActivation { try await InputSynthesis.paste(params.text, format: format) }
            else { try await InputSynthesis.paste(params.text, format: format, pid: app.processIdentifier) }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func selectText(_ params: SelectTextParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "selectText") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            var path = "ax-set:AXSelectedTextRange"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            guard let type = CUASelectionType(rawValue: params.selectionType ?? "text") else { throw CUAError.invalidParams("Invalid selectionType", method: "selectText") }
            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            let element = try resolve(app, index: params.elementIndex, windowID: params.windowId, sessionId: params.sessionId)
            guard let source = AXAccess.value(element, kAXValueAttribute) as? String else { throw CUAError(code: .inputRejected, message: "Element has no readable text") }
            var range = try TextInput.selection(in: source, text: params.text, prefix: params.prefix, suffix: params.suffix, type: type)
            try focus(element, pid: app.processIdentifier)
            if let value = AXValueCreate(.cfRange, &range) {
                let status = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
                if status == .success {
                    let res = outcome()
                    await WindowStream.shared.markDirty(windowID: targetWindow)
                    return res
                }
                if status == .invalidUIElement || status == .cannotComplete { try AXAccess.check(status, context: "Select text") }
            }
            path = allowActivation ? "global-keyboard-selection" : "pid-keyboard-selection"
            // 回退按 grapheme 移动光标，而非将 UTF-16 代理对误算成两次方向键。
            let ns = source as NSString
            let prefixCount = ns.substring(to: range.location).count
            let count = ns.substring(with: NSRange(location: range.location, length: range.length)).count
            guard prefixCount + count <= 4000 else { throw CUAError(code: .inputRejected, message: "Keyboard selection fallback exceeds 4000 characters") }
            if allowActivation {
                try InputSynthesis.key(KeyChord.parse("Cmd+Home"))
                for _ in 0..<prefixCount { try InputSynthesis.key(KeyChord.parse("Right"), duration: 0) }
                for _ in 0..<count { try InputSynthesis.key(KeyChord.parse("Shift+Right"), duration: 0) }
            } else {
                try InputSynthesis.key(KeyChord.parse("Cmd+Home"), pid: app.processIdentifier)
                for _ in 0..<prefixCount { try InputSynthesis.key(KeyChord.parse("Right"), duration: 0, pid: app.processIdentifier) }
                for _ in 0..<count { try InputSynthesis.key(KeyChord.parse("Shift+Right"), duration: 0, pid: app.processIdentifier) }
            }
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }

    public func performSecondaryAction(_ params: PerformSecondaryActionParams) async throws -> CUAActionResult {
        try await serialized(sessionId: params.sessionId, action: "performSecondaryAction") {
            let desktop = desktopInfo()
            let before = observe(params.app, index: params.elementIndex, sessionId: params.sessionId, windowID: params.windowId)
            var path = "ax-action"
            func outcome() -> CUAActionResult {
                result(before: before, desktop: desktop, app: params.app, index: params.elementIndex,
                       sessionId: params.sessionId, windowID: params.windowId, path: path)
            }

            let app = try prepareTarget(params.app, windowID: params.windowId)
            let targetWindow = dirtyWindowID(for: app, sessionId: params.sessionId, explicit: params.windowId)
            let element = try resolve(app, index: params.elementIndex, windowID: params.windowId, sessionId: params.sessionId)
            let action = try AXPrimitive.name(params.action, available: AXAccess.actions(element))
            path = "ax-action:\(action)"
            guard allowActivation || action.caseInsensitiveCompare(kAXRaiseAction) != .orderedSame else {
                throw CUAError(code: .inputRejected, message: "AXRaise is forbidden in background mode; rerun with --activate")
            }
            try AXAccess.check(AXUIElementPerformAction(element, action as CFString), context: "Perform \(action)")
            let res = outcome()
            await WindowStream.shared.markDirty(windowID: targetWindow)
            return res
        }
    }
}
