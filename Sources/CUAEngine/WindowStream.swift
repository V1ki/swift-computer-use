import Foundation
import ScreenCaptureKit
import CoreVideo
import AppKit
import CUACore

/// Keeps one low-framerate ScreenCaptureKit stream per target window.
///
/// Why a stream instead of one-shot screenshots:
/// - macOS attributes a persistent `SCStream` to the hosting app and shows the
///   system "sharing" indicator / Video-menu live preview — the same UI the
///   original Codex Computer Use surfaces. One-shot `SCScreenshotManager`
///   captures only flash the sensor indicator briefly.
/// - Subsequent frames are nearly free, so AX/OCR actions during a task do not
///   pay a cold capture each time.
///
/// Sessions stay alive for `idleTimeout` after the last request so the preview
/// remains visible while an agent works and disappears when it goes idle.
public actor WindowStream {
    public static let shared = WindowStream()

    // MARK: - Sendable boxes
    // ScreenCaptureKit types are not Sendable. They never leave the capture
    // pipeline; boxing is only to satisfy Swift 6 region checks on older
    // toolchains.

    struct PixelFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let capturedUptimeNs: UInt64

        init(buffer: CVPixelBuffer, capturedUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            self.buffer = buffer
            self.capturedUptimeNs = capturedUptimeNs
        }
    }

    /// Owns the stream and its output object so both stay alive together.
    final class StreamBox: @unchecked Sendable {
        let stream: SCStream
        let output: SCStreamOutput

        init(stream: SCStream, output: SCStreamOutput) {
            self.stream = stream
            self.output = output
        }
    }

    struct ShareableWindow: @unchecked Sendable {
        let window: SCWindow
    }

    private struct Session {
        let box: StreamBox?
        var latest: PixelFrame?
        var lastUsed: Date
    }

    private var sessions: [UInt32: Session] = [:]
    private var starting: Set<UInt32> = []
    private var labels: [UInt32: String] = [:]
    private var globalDirtyUptimeNs: UInt64 = 0
    private var windowDirtyUptimeNs: [UInt32: UInt64] = [:]
    private var cleanupTask: Task<Void, Never>?
    private let idleTimeout: TimeInterval = 20
    private let stalePollTimeoutNs: UInt64

    public init(stalePollTimeoutNs: UInt64 = 600_000_000) {
        self.stalePollTimeoutNs = stalePollTimeoutNs
    }

    /// Associates a human-readable app label with a window for the preview UI.
    public func setLabel(_ app: String, windowID: UInt32) {
        labels[windowID] = app
    }

    /// Marks cached stream frames older than or equal to `dirtyUptimeNs` stale after mutating actions.
    public func markDirty(windowID: UInt32? = nil, at dirtyUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        if let windowID {
            windowDirtyUptimeNs[windowID] = max(windowDirtyUptimeNs[windowID] ?? 0, dirtyUptimeNs)
        } else {
            globalDirtyUptimeNs = max(globalDirtyUptimeNs, dirtyUptimeNs)
        }
    }

    private func isFresh(_ frame: PixelFrame, for windowID: UInt32) -> Bool {
        let watermark = max(globalDirtyUptimeNs, windowDirtyUptimeNs[windowID] ?? 0)
        return watermark == 0 || frame.capturedUptimeNs > watermark
    }

    /// Test seam: installs or updates a synthetic session frame without starting SCStream.
    func injectFrameForTesting(windowID: UInt32, frame: PixelFrame) {
        if var existing = sessions[windowID] {
            existing.latest = frame
            sessions[windowID] = existing
        } else {
            sessions[windowID] = Session(box: nil, latest: frame, lastUsed: Date())
        }
    }

    /// Latest frame for a window, starting a stream if needed.
    /// Returns nil when ScreenCaptureKit cannot share that window or when a dirty
    /// stream produces no fresh frame within 0.6s; callers then fall back to `SCScreenshotManager`.
    public func image(windowID: UInt32, timeout: TimeInterval = 2.0) async -> CGImage? {
        if let session = sessions[windowID], let frame = session.latest {
            if isFresh(frame, for: windowID) {
                sessions[windowID]?.lastUsed = Date()
                scheduleCleanup()
                return Self.makeImage(frame.buffer)
            }
            let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ stalePollTimeoutNs
            while DispatchTime.now().uptimeNanoseconds < deadlineNs {
                try? await Task.sleep(nanoseconds: 20_000_000)
                if let updated = sessions[windowID]?.latest, isFresh(updated, for: windowID) {
                    sessions[windowID]?.lastUsed = Date()
                    scheduleCleanup()
                    return Self.makeImage(updated.buffer)
                }
            }
            CUALogger(CUALog.engine).debug("window stream frame for \(windowID) still stale after \(Double(stalePollTimeoutNs) / 1_000_000_000)s; falling back")
            return nil
        }
        if sessions[windowID] == nil, !starting.contains(windowID) {
            starting.insert(windowID)
            defer { starting.remove(windowID) }
            do {
                let shared = try await Self.shareableWindow(windowID: windowID)
                let box = try await Self.startStream(shared) { [weak self] frame in
                    Task { await self?.receive(windowID: windowID, frame: frame) }
                }
                sessions[windowID] = Session(box: box, latest: nil, lastUsed: Date())
                CUALogger(CUALog.engine).info("capture stream started for window \(windowID)")
                scheduleCleanup()
            } catch {
                CUALogger(CUALog.engine).debug("window stream start failed for \(windowID): \(error)")
                return nil
            }
        }
        // Poll for the first fresh frame with a hard deadline; no continuations to leak.
        let attempts = max(4, Int(timeout * 20))
        for _ in 0..<attempts {
            if let frame = sessions[windowID]?.latest, isFresh(frame, for: windowID) {
                sessions[windowID]?.lastUsed = Date()
                scheduleCleanup()
                return Self.makeImage(frame.buffer)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        CUALogger(CUALog.engine).debug("window stream produced no frame for \(windowID) within \(timeout)s")
        return nil
    }

    /// Explicit stop (service shutdown / tests).
    public func stopAll() async {
        for (_, session) in sessions {
            if let box = session.box {
                try? await box.stream.stopCapture()
            }
        }
        sessions.removeAll()
        globalDirtyUptimeNs = 0
        windowDirtyUptimeNs.removeAll()
        cleanupTask?.cancel()
        cleanupTask = nil
    }

    private func receive(windowID: UInt32, frame: PixelFrame) {
        guard var session = sessions[windowID] else { return }
        session.latest = frame
        // Do NOT touch lastUsed here: streaming frames would keep the session
        // alive forever. The idle deadline is refreshed only by requests.
        sessions[windowID] = session
        if let jpeg = Self.thumbnailJPEG(frame.buffer) {
            let label = labels[windowID]
            Task { await PreviewHub.shared.publish(CUAPreviewFrame(jpeg: jpeg, app: label, windowID: windowID)) }
        }
    }

    /// Downscales to a preview-sized JPEG (~480px wide); full-res frames are
    /// only used for OCR/screenshots.
    private nonisolated static func thumbnailJPEG(_ buffer: CVPixelBuffer, maxWidth: Int = 480) -> Data? {
        guard let image = makeImage(buffer) else { return nil }
        let scale = min(1.0, Double(maxWidth) / Double(image.width))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private func scheduleCleanup() {
        cleanupTask?.cancel()
        cleanupTask = Task { [idleTimeout] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            let now = Date()
            for (windowID, session) in self.sessions where now.timeIntervalSince(session.lastUsed) > idleTimeout {
                if let box = session.box {
                    try? await box.stream.stopCapture()
                }
                self.sessions.removeValue(forKey: windowID)
                CUALogger(CUALog.engine).info("capture stream stopped for window \(windowID)")
            }
            if !self.sessions.isEmpty { self.scheduleCleanup() }
        }
    }

    // MARK: - Nonisolated ScreenCaptureKit setup

    /// Fetches the SCWindow in a nonisolated helper and returns it through an
    /// @unchecked Sendable box.
    private nonisolated static func shareableWindow(windowID: UInt32) async throws -> ShareableWindow {
        guard CGPreflightScreenCaptureAccess() else { throw CUAError.permissionMissing("ScreenRecording") }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw CUAError(code: .elementNotFound, message: "Window \(windowID) is not shareable")
        }
        return ShareableWindow(window: window)
    }

    /// Builds, wires and starts the stream entirely off-actor so no
    /// non-Sendable ScreenCaptureKit value crosses an isolation boundary.
    private nonisolated static func startStream(
        _ shared: ShareableWindow,
        handler: @escaping @Sendable (PixelFrame) -> Void
    ) async throws -> StreamBox {
        let window = shared.window
        let scale = scale(for: window.frame)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(window.frame.width * scale))
        configuration.height = max(2, Int(window.frame.height * scale))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 2) // 2 fps
        configuration.showsCursor = false
        if #available(macOS 13.0, *) { configuration.capturesAudio = false }
        if #available(macOS 14.0, *) {
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true
        }
        if #available(macOS 14.2, *) {
            configuration.includeChildWindows = false
        }
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        let output = StreamOutput(handler: handler)
        try stream.addStreamOutput(output, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "dev.v1ki.swiftcua.stream"))
        try await stream.startCapture()
        return StreamBox(stream: stream, output: output)
    }

    private nonisolated static func scale(for frame: CGRect) -> Double {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var display = CGMainDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(center, 1, &display, &count) != .success || count == 0 {
            return Double(NSScreen.main?.backingScaleFactor ?? 2)
        }
        guard let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 else {
            return Double(NSScreen.main?.backingScaleFactor ?? 2)
        }
        return max(1, Double(mode.pixelWidth) / Double(mode.width))
    }

    private nonisolated static func makeImage(_ buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        return context.makeImage()
    }
}

/// Small `SCStreamOutput` shim (delegate protocols are not actor-friendly).
final class StreamOutput: NSObject, SCStreamOutput {
    private let handler: @Sendable (WindowStream.PixelFrame) -> Void

    init(handler: @escaping @Sendable (WindowStream.PixelFrame) -> Void) {
        self.handler = handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handler(WindowStream.PixelFrame(buffer: buffer))
    }
}
