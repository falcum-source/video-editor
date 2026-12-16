import XCTest
@testable import Editor

final class SavedPanelTests: XCTestCase {
    func testInvalidLayoutsDoNotEnableThirdColumnOrReusePreviousDock() throws {
        let reader = SavedPanelReader()
        let valid = try JSONEncoder().encode(PanelArrangement())
        for malformed in [
            "invalid",
            #"{"groups":[],"selected":[]}"#,
            #"{"groups":["Left",["Project","Effects","Effect Controls","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[]}"#,
            #"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[],"stackingOrder":[]}"#
        ] {
            XCTAssertNotNil(reader.read(valid).custom)
            let data = Data(malformed.utf8)
            for _ in 0..<2 {
                let fallback = reader.read(data)
                XCTAssertTrue(fallback.corrupt)
                XCTAssertNil(fallback.custom)
                XCTAssertFalse(fallback.landscapeSplit(requested: true))
            }
            let standard = reader.read(Data())
            XCTAssertNil(standard.custom)
            XCTAssertFalse(standard.corrupt)
            XCTAssertTrue(standard.landscapeSplit(requested: true))
        }
    }

    func testReopenCustomTabsAndFloatingPanels() throws {
        let reader = SavedPanelReader()
        var custom = PanelArrangement()
        custom.move(.controls, to: .left)
        custom.reveal(.effects)
        XCTAssertEqual(reader.read(try JSONEncoder().encode(custom)).custom, custom)
        custom.float(.controls)
        custom.float(.sequence)
        custom.place(.sequence, frame: CGRect(x: 40, y: 30, width: 500, height: 400))
        XCTAssertEqual(reader.read(try JSONEncoder().encode(custom)).custom, custom)
        let old = #"{"groups":["Left",["Project","Effects"],"Centre",["Program"],"Bottom",["Sequence"]],"selected":[],"returnDock":"Right"}"#
        let legacy = try XCTUnwrap(reader.read(Data(old.utf8)).custom)
        XCTAssertEqual(legacy.windows, [.controls])
    }
}
