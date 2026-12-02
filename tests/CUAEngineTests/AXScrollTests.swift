import XCTest
import CUACore
@testable import CUAEngine

final class AXScrollTests: XCTestCase {
    private func first(_ capabilities: [AXScrollPlan.Capability], direction: CUAScrollDirection = .down, pages: Double = 1) -> AXScrollPlan.Operation? {
        AXScrollPlan.candidates(capabilities, direction: direction, pages: pages).first?.operation
    }
    func testNoCapabilitiesHasNoRoute() {
        XCTAssertNil(first([]))
        XCTAssertNil(first([.init(actions: ["AXPress", "AXRaise"])]))
    }
    func testOnlyAdvertisedDirectionalActionsAreSelected() {
        XCTAssertEqual(first([.init(actions: ["AXScrollDownByPage", "AXScrollUpByPage"])]), .action("AXScrollDownByPage"))
        XCTAssertEqual(first([.init(actions: ["AXScrollUp"])], direction: .up), .action("AXScrollUp"))
        XCTAssertNil(first([.init(actions: ["AXScrollUpByPage"])]))
        XCTAssertEqual(first([.init(actions: ["AXScrollRightByPage"])], direction: .right), .action("AXScrollRightByPage"))
    }
    func testWritableReadableValueRoute() {
        XCTAssertEqual(first([.init(attributes: ["AXValue"], value: 0, valueSettable: true)]), .value)
        XCTAssertNil(first([.init(attributes: ["AXValue"], valueSettable: true)]))
        XCTAssertNil(first([.init(value: 0, valueSettable: true)]))
        XCTAssertNil(first([.init(attributes: ["AXValue"], value: .nan, valueSettable: true)]))
    }
    func testReadonlyScrollbarUsesAdvertisedPressButton() {
        let capability = AXScrollPlan.Capability(attributes: ["AXValue", "AXIncrementPageButton"], value: 0,
                                                 buttonActions: ["AXIncrementPageButton": ["AXPress"]])
        XCTAssertEqual(first([capability]), .button("AXIncrementPageButton"))
        XCTAssertNil(first([capability], direction: .up))
        XCTAssertNil(first([.init(attributes: ["AXIncrementButton"], buttonActions: ["AXIncrementButton": ["AXRaise"]])]))
        XCTAssertNil(first([.init(buttonActions: ["AXIncrementButton": ["AXPress"]])]))
    }
    func testLayerPriorityAcrossAncestorsAndFallbackOrder() {
        let value = AXScrollPlan.Capability(attributes: ["AXValue"], value: 0, valueSettable: true)
        let action = AXScrollPlan.Capability(actions: ["AXScrollDownByPage", "AXScrollDown"])
        let candidates = AXScrollPlan.candidates([value, action], direction: .down, pages: 2)
        XCTAssertEqual(candidates, [.init(ancestor: 1, operation: .action("AXScrollDownByPage")),
                                    .init(ancestor: 1, operation: .action("AXScrollDown")),
                                    .init(ancestor: 0, operation: .value)])
    }
    func testFractionalAndLargePagesNeverRoundUpDiscreteActions() {
        let capability = AXScrollPlan.Capability(actions: ["AXScrollDownByPage"], attributes: ["AXValue"], value: 0, valueSettable: true)
        XCTAssertEqual(first([capability], pages: 0.5), .value)
        XCTAssertEqual(first([capability], pages: 101), .value)
        XCTAssertNil(first([capability], pages: 0))
        XCTAssertNil(first([capability], pages: -.infinity))
    }
    func testValueRangeAndConservativeAssumptions() throws {
        let ranged = try XCTUnwrap(AXScrollPlan.valueChange(current: 40, minimum: 20, maximum: 120, pages: 2, increasing: true))
        XCTAssertEqual(ranged.value, 60)
        let fallback = try XCTUnwrap(AXScrollPlan.valueChange(current: 0.95, minimum: nil, maximum: nil, pages: 1, increasing: true))
        XCTAssertEqual(fallback.value, 1)
        XCTAssertTrue(fallback.assumption.contains("assume 0...1"))
        XCTAssertEqual(AXScrollPlan.valueChange(current: 0.1, minimum: nil, maximum: nil, pages: 2, increasing: false)?.value, 0)
        XCTAssertEqual(AXScrollPlan.valueChange(current: 0.5, minimum: 5, maximum: 2, pages: 0.5, increasing: true)?.value, 0.55)
        XCTAssertNil(AXScrollPlan.valueChange(current: .nan, minimum: nil, maximum: nil, pages: 1, increasing: true))
    }
    func testScrollParamsRemainSourceAndWireCompatible() throws {
        XCTAssertNil(ScrollParams(app: "test", direction: "down", pages: 1).strategy)
        let old = try CUACodec.decode(ScrollParams.self, from: .object(["app": "test", "direction": "down", "pages": 1]))
        XCTAssertNil(old.strategy)
        for strategy in ["auto", "ax", "events"] {
            let params = ScrollParams(app: "test", strategy: strategy)
            XCTAssertEqual(try CUACodec.decode(ScrollParams.self, from: CUACodec.encode(params)).strategy, strategy)
        }
    }
    func testDidChangeRejectsScrollbarOnlyDeltaWhenFramesAreStationary() {
        let stationary = [0: CUARect(x: 1910, y: -2117, width: 679, height: 2296),
                          1: CUARect(x: 1981, y: -170, width: 487, height: 41)]
        let jittered = [0: CUARect(x: 1910, y: -2117.3, width: 679, height: 2296),
                        1: CUARect(x: 1981.2, y: -170, width: 487, height: 41)]
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 1.0], afterValues: [0: 0.0],
                                              beforeFrames: stationary, afterFrames: stationary), false)
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 1.0], afterValues: [0: 0.9],
                                              beforeFrames: stationary, afterFrames: jittered), false)
    }
    func testDidChangeDetectsActualFrameDisplacement() {
        let before = [0: CUARect(x: 100, y: 200, width: 400, height: 600)]
        let movedY = [0: CUARect(x: 100, y: 80, width: 400, height: 600)]
        let movedX = [0: CUARect(x: 40, y: 200, width: 400, height: 600)]
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 1.0], afterValues: [0: 0.9],
                                              beforeFrames: before, afterFrames: movedY), true)
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [:], afterValues: [:],
                                              beforeFrames: before, afterFrames: movedX), true)
    }
    func testDidChangeFallsBackToScrollbarWhenNoComparableFrames() {
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 0.0], afterValues: [0: 0.2],
                                              beforeFrames: [:], afterFrames: [:]), true)
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 0.0], afterValues: [0: 0.0],
                                              beforeFrames: [:], afterFrames: [:]), false)
        XCTAssertNil(AXScrollPlan.didChange(beforeValues: [:], afterValues: [:],
                                            beforeFrames: [:], afterFrames: [:]))
        let vanished = [0: CUARect(x: 100, y: 200, width: 400, height: 40)]
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 1.0], afterValues: [0: 0.5],
                                              beforeFrames: vanished, afterFrames: [:]), true)
        XCTAssertNil(AXScrollPlan.didChange(beforeValues: [0: 1.0], afterValues: [0: 1.0],
                                            beforeFrames: vanished, afterFrames: [:]))
        // Sticky header stays stationary while virtualized row vanishes: fall back to scrollbarValues.
        let header = CUARect(x: 100, y: 100, width: 400, height: 32)
        let row = CUARect(x: 100, y: 140, width: 400, height: 40)
        XCTAssertEqual(AXScrollPlan.didChange(beforeValues: [0: 0.0], afterValues: [0: 0.5],
                                              beforeFrames: [0: header, 1: row], afterFrames: [0: header]), true)
        XCTAssertNil(AXScrollPlan.didChange(beforeValues: [0: 0.0], afterValues: [0: 0.0],
                                            beforeFrames: [0: header, 1: row], afterFrames: [0: header]))
    }
}
