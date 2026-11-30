import XCTest
import AppKit
import ApplicationServices
import CoreVideo
import CUACore
@testable import CUAEngine

final class SessionAndPasteTests: XCTestCase {
    @MainActor
    func testClipboardPasteLazyDeliveryBackupRestoreAndByteCap() async throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.setString("prior-value", forType: .string))

        var deliveredString: String?
        var deliveredMarkdown: String?
        try await ClipboardPaste.perform(pasteboard: pb, text: "**bold**", format: .md, maxBytes: 256, timeoutMs: 300) {
            deliveredString = pb.string(forType: .string)
            deliveredMarkdown = pb.data(forType: ClipboardPaste.markdownType).flatMap { String(data: $0, encoding: .utf8) }
        }
        XCTAssertEqual(deliveredString, "**bold**")
        XCTAssertEqual(deliveredMarkdown, "**bold**")
        XCTAssertEqual(pb.string(forType: .string), "prior-value")

        do {
            try await ClipboardPaste.perform(pasteboard: pb, text: "123456", format: .text, maxBytes: 4, triggerPaste: {})
            XCTFail("Expected payload byte cap error")
        } catch {
            XCTAssertEqual((error as? CUAError)?.code, .inputRejected)
            XCTAssertEqual(pb.string(forType: .string), "prior-value")
        }

        pb.clearContents()
        XCTAssertTrue(pb.setString("existing-over-cap", forType: .string))
        do {
            try await ClipboardPaste.perform(pasteboard: pb, text: "x", format: .text, maxBytes: 4, triggerPaste: {})
            XCTFail("Expected backup byte cap error")
        } catch {
            XCTAssertEqual((error as? CUAError)?.code, .inputRejected)
            XCTAssertEqual(pb.string(forType: .string), "existing-over-cap")
        }
    }

    func testPerSessionSetOptionsAndSnapshotIsolation() async throws {
        let running = try XCTUnwrap(NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated }))
        let appID = AppCatalog.identifier(running)
        let engine = SkyEngine()
        await engine.setTestOverrides(SkyEngine.TestOverrides(skipPermissionCheck: true, snapshotProvider: { app, window in
            AXSnapshot(
                stamp: IndexStamp(pid: app.processIdentifier, windowID: window?.id, capturedAt: Date()),
                elements: [0: AXUIElementCreateApplication(app.processIdentifier)],
                nodes: [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "Mock")],
                truncated: false, rootRole: "AXWindow"
            )
        }))
        await engine.setOptions(activate: true, sessionId: "s1")
        await engine.setOptions(activate: false, sessionId: "s2")
        let p1 = await engine.currentActivationPolicy(sessionId: "s1")
        let p2 = await engine.currentActivationPolicy(sessionId: "s2")
        let p0 = await engine.currentActivationPolicy(sessionId: nil)
        XCTAssertTrue(p1 && !p2 && !p0)

        _ = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "s1", includeScreenshot: false, includeText: true))
        let has1 = await engine.hasSnapshot(sessionId: "s1", app: appID)
        let has2Before = await engine.hasSnapshot(sessionId: "s2", app: appID)
        XCTAssertTrue(has1 && !has2Before)

        _ = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "s2", includeScreenshot: false, includeText: true))
        await engine.resetSessionState(sessionId: "s1")
        let has1After = await engine.hasSnapshot(sessionId: "s1", app: appID)
        let p1After = await engine.currentActivationPolicy(sessionId: "s1")
        let has2After = await engine.hasSnapshot(sessionId: "s2", app: appID)
        XCTAssertTrue(!has1After && !p1After && has2After)
    }

    func testWindowStreamDirtyWatermarkFreshness() async throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let stream = WindowStream(stalePollTimeoutNs: 30_000_000)
        await stream.injectFrameForTesting(windowID: 77, frame: WindowStream.PixelFrame(buffer: buffer, capturedUptimeNs: 100))
        let img1 = await stream.image(windowID: 77)
        await stream.markDirty(windowID: 77, at: 100)
        let img2 = await stream.image(windowID: 77)
        await stream.injectFrameForTesting(windowID: 77, frame: WindowStream.PixelFrame(buffer: buffer, capturedUptimeNs: 101))
        let img3 = await stream.image(windowID: 77)
        await stream.markDirty(windowID: nil, at: 150)
        let img4 = await stream.image(windowID: 77)
        XCTAssertTrue(img1 != nil && img2 == nil && img3 != nil && img4 == nil)
    }
}
