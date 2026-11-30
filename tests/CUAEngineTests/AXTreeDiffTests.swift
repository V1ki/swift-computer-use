import XCTest
import AppKit
import ApplicationServices
import CUACore
@testable import CUAEngine

final class AXTreeDiffTests: XCTestCase {
    func testStabilizePreservesSurvivingIndicesAndAssignsMonotonicNewIndices() {
        let eRoot = AXUIElementCreateApplication(1001)
        let eA = AXUIElementCreateApplication(1002)
        let eB = AXUIElementCreateApplication(1003)
        let eC = AXUIElementCreateApplication(1004)
        let now = Date()
        let raw1 = AXSnapshot(
            stamp: IndexStamp(pid: 77, windowID: 10, capturedAt: now),
            elements: [0: eRoot, 1: eA, 2: eB],
            nodes: [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "W", children: [
                CUAAccessibilityNode(index: 1, role: "AXButton", title: "A"),
                CUAAccessibilityNode(index: 2, role: "AXButton", title: "B")
            ])],
            truncated: false
        )
        let first = AXTreeDiff.stabilize(raw1, previous: nil)
        XCTAssertEqual(first.nextIndex, 3)

        let raw2 = AXSnapshot(
            stamp: IndexStamp(pid: 77, windowID: 10, capturedAt: now),
            elements: [0: eRoot, 1: eB, 2: eC],
            nodes: [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "W", children: [
                CUAAccessibilityNode(index: 1, role: "AXButton", title: "B"),
                CUAAccessibilityNode(index: 2, role: "AXButton", title: "C")
            ])],
            truncated: false
        )
        let second = AXTreeDiff.stabilize(raw2, previous: first)
        XCTAssertEqual(second.nodes[0].index, 0)
        XCTAssertEqual(second.nodes[0].children.map(\.index), [2, 3])
        XCTAssertEqual(second.nextIndex, 4)
        XCTAssertTrue(CFEqual(second.elements[2], eB))
        XCTAssertTrue(CFEqual(second.elements[3], eC))

        var newPidSnap = raw2
        newPidSnap.stamp = IndexStamp(pid: 88, windowID: 10, capturedAt: now)
        XCTAssertEqual(AXTreeDiff.stabilize(newPidSnap, previous: second).nodes[0].children.map(\.index), [1, 2])
    }

    func testRenderDiffUnchangedReorderInsertModifyAndDelete() {
        let before = [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "Main", children: [
            CUAAccessibilityNode(index: 1, role: "AXButton", title: "A"),
            CUAAccessibilityNode(index: 2, role: "AXButton", title: "B"),
            CUAAccessibilityNode(index: 3, role: "AXButton", title: "C"),
            CUAAccessibilityNode(index: 4, role: "AXButton", title: "D")
        ])]
        XCTAssertTrue(AXTreeDiff.render(before: before, after: before, beforeTitle: "Main", windowTitle: "Main").hasSuffix("[unchanged]"))

        let after = [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "Main", children: [
            CUAAccessibilityNode(index: 4, role: "AXButton", title: "D"),
            CUAAccessibilityNode(index: 1, role: "AXButton", title: "A-edited"),
            CUAAccessibilityNode(index: 2, role: "AXButton", title: "B"),
            CUAAccessibilityNode(index: 5, role: "AXButton", title: "E")
        ])]
        let diff = AXTreeDiff.render(before: before, after: after, beforeTitle: "Main", windowTitle: "Main")
        XCTAssertTrue(diff.contains("[diff]"))
        XCTAssertTrue(diff.contains("  >[4] (^0)"))
        XCTAssertFalse(diff.contains(">[1]"))
        XCTAssertFalse(diff.contains(">[2]"))
        XCTAssertTrue(diff.contains("  ~[1] button \"A-edited\""))
        XCTAssertTrue(diff.contains("  +[5] (>2) button \"E\""))
        XCTAssertTrue(diff.contains("Removed: 3"))
        XCTAssertEqual(AXTreeDiff.formatRanges([2, 3, 4, 7]), "2-4, 7")
    }

    func testChildRecoveryIsolatesBrokenSiblingsAndHonorsBudget() {
        var budget = 30
        let broken: Set<Int> = [3, 7]
        let result = AXChildRecovery.recover(count: 10, maxValues: 10, chunkSize: 4, budget: &budget, isExpired: { false }) { start, len in
            let slice = Array(start..<(start + len))
            return slice.contains(where: { broken.contains($0) }) ? nil : slice
        }
        XCTAssertEqual(result.elements, [0, 1, 2, 4, 5, 6, 8, 9])
        XCTAssertFalse(result.truncated)

        var tinyBudget = 1
        let cut = AXChildRecovery.recover(count: 10, maxValues: 10, chunkSize: 4, budget: &tinyBudget, isExpired: { false }) { Array($0..<($0 + $1)) }
        XCTAssertEqual(cut.elements, [0, 1, 2, 3])
        XCTAssertTrue(cut.truncated)
    }

    func testEngineGetAppStateDiffModesAndClickTextReentrancy() async throws {
        let running = try XCTUnwrap(NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated }))
        let appID = AppCatalog.identifier(running)
        final class Box: @unchecked Sendable { var phase = 0; var pressed = 0 }
        let box = Box()
        let r = CUARect(x: 10, y: 10, width: 60, height: 20)
        let engine = SkyEngine()
        await engine.setTestOverrides(SkyEngine.TestOverrides(skipPermissionCheck: true, snapshotProvider: { app, win in
            let eWin = AXUIElementCreateApplication(2001), eA = AXUIElementCreateApplication(2002), eB = AXUIElementCreateApplication(2003), eC = AXUIElementCreateApplication(2004)
            let nodes: [CUAAccessibilityNode] = box.phase == 0
                ? [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "W", children: [CUAAccessibilityNode(index: 1, role: "AXButton", title: "Alpha", frame: r), CUAAccessibilityNode(index: 2, role: "AXButton", title: "Beta", frame: r)])]
                : [CUAAccessibilityNode(index: 0, role: "AXWindow", title: "W", children: [CUAAccessibilityNode(index: 1, role: "AXButton", title: "Beta-2", frame: r), CUAAccessibilityNode(index: 2, role: "AXButton", title: "Gamma", frame: r)])]
            let els: [Int: AXUIElement] = box.phase == 0 ? [0: eWin, 1: eA, 2: eB] : [0: eWin, 1: eB, 2: eC]
            return AXSnapshot(stamp: IndexStamp(pid: app.processIdentifier, windowID: win?.id, capturedAt: Date()), elements: els, nodes: nodes, truncated: false, rootTitle: "W", rootRole: "AXWindow")
        }, axPress: { _ in box.pressed += 1; return .success }))
        let s0 = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "d", includeScreenshot: false))
        let s1 = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "d", includeScreenshot: false, disableDiff: false))
        box.phase = 1
        let s2 = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "d", includeScreenshot: false, disableDiff: false))
        let s3 = try await engine.getAppState(GetAppStateParams(app: appID, sessionId: "d", includeScreenshot: false, disableDiff: true))
        XCTAssertTrue(s0.text.contains("[1] button \"Alpha\"") && s1.text.hasSuffix("[unchanged]"))
        XCTAssertTrue(s2.text.contains("[diff]") && s2.text.contains("~[2]") && s2.text.contains("+[3]") && s2.text.contains("Removed: 1"))
        XCTAssertTrue(!s3.text.contains("[diff]") && s3.text.contains("[2] button \"Beta-2\"") && s3.text.contains("[3] button \"Gamma\""))
        let hit = try await engine.clickText(ClickTextParams(app: appID, sessionId: "d", text: "Gamma", useOCR: false))
        XCTAssertTrue(hit.index == 3 && box.pressed == 1)
    }
}
