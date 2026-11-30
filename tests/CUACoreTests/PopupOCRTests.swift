import XCTest
@testable import CUACore

final class PopupOCRTests: XCTestCase {
    func testPopupRegionDecodesWithoutChangingLegacyRequests() throws {
        let data = Data(#"{"app":"test","text":"引用","ocrOnly":true,"composited":true,"region":{"x":200,"y":300,"width":460,"height":800}}"#.utf8)
        let params = try JSONDecoder().decode(FindTextParams.self, from: data)
        XCTAssertEqual(params.region?.y, 300)
        XCTAssertEqual(params.region?.height, 800)
        XCTAssertNil(FindTextParams(app: "test", text: "引用").region)
        XCTAssertEqual(try JSONDecoder().decode(FindTextParams.self, from: JSONEncoder().encode(params)), params)
    }
}
