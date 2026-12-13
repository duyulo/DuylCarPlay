import XCTest
@testable import TDSCarKitCore

final class BMSCapacityTests: XCTestCase {
    func testReportedZeroRemainsAvailableAndMissingDataRemainsUnknown() {
        var values = BMSValues(); values.capacity = 170; values.remaining = 0
        let reading = values.reading(.ant)
        var capabilities = BMSFieldCapabilities(family: .ant)
        capabilities.observe(reading)
        XCTAssertEqual(capabilities.availability(of: .capacity, reading: reading), .available)
        XCTAssertEqual(capabilities.availability(of: .remaining, reading: reading), .available)
        XCTAssertEqual(ANTBMSCardConfiguration.Field.capacity.text(reading), "170.00Ah")
        XCTAssertEqual(ANTBMSCardConfiguration.Field.remaining.text(reading), "0.00Ah")
        let missing = BMSValues().reading(.ant)
        XCTAssertEqual(capabilities.availability(of: .remaining, reading: missing), .temporarilyMissing)
        XCTAssertEqual(ANTBMSCardConfiguration.Field.remaining.text(missing), "--Ah")
        XCTAssertEqual(capabilities.availability(of: .remaining, reading: nil), .temporarilyMissing)
    }

    func testCapacitySourceAndCalculatedRemainingExplanationStayExplicit() {
        var values = BMSValues(); values.capacity = 170; values.remaining = 85
        values.details["剩余容量来源"] = "SOC × 额定容量（计算值）"
        let reading = values.reading(.luxing)
        let capabilities = BMSFieldCapabilities(family: .luxing)
        XCTAssertEqual(capabilities.explanation(of: .capacity, reading: reading), "设备提供的额定或配置容量，不代表实测健康容量")
        XCTAssertEqual(capabilities.explanation(of: .remaining, reading: reading), "SOC × 额定容量（计算值）")
        let reported = values.reading(.ant)
        var direct = reported; direct.extraDetails.removeValue(forKey: "剩余容量来源")
        XCTAssertEqual(BMSFieldCapabilities(family: .ant).explanation(of: .remaining, reading: direct), "设备报告的剩余容量")
    }

    func testLegacyProtocolsDoNotAdvertiseUnsupportedCapacity() {
        for (family, variant) in [(BMSFamily.jikong, "JK04"), (.yanyang, "旧 A")] {
            var values = BMSValues(); values.voltage = 80; values.details["协议"] = variant
            let reading = values.reading(family)
            var capabilities = BMSFieldCapabilities(family: family); capabilities.observe(reading)
            XCTAssertEqual(capabilities.availability(of: .capacity, reading: reading), .notProvided)
            XCTAssertEqual(capabilities.availability(of: .remaining, reading: reading), .notProvided)
        }
    }
}
