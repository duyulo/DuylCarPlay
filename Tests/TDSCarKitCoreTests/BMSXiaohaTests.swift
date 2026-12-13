import Foundation
import XCTest
@testable import TDSCarKitCore

final class BMSXiaohaTests: XCTestCase {
    private let selected = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let other = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private func sample(_ name: String = "HBB12SOC078", deviceID: UUID? = nil,
                        family: BMSFamily = .xiaoha, accepting: Bool = true, uptime: Double = 10) -> ANTBMSSample? {
        BMSXiaohaAdvertisement.sample(name: name, deviceID: deviceID ?? selected, selectedID: selected,
            family: family, acceptingUpdates: accepting, uptime: uptime)
    }

    func testOnlyCompleteSOCNamesProduceValidPercentages() {
        for (name, soc) in [("HBB12SOC000", 0), ("HBB12SOC078", 78), ("HBB12SOC100", 100), (" hbb12soc001 ", 1)] {
            XCTAssertEqual(BMSFamily.advertisedSOC(name), soc)
            XCTAssertEqual(BMSFamily.identify(name: name), .xiaoha)
        }
        for name in ["HBB12SOC101", "HBB12SOC999", "HBB12SOC78", "HBB12SOC078X", "HBB12SOC-01",
                     "HBB12SOC+01", "HBBSOC078", "HBB12SOC０７８", "BT-AUDIO", "小哈锂电"] {
            XCTAssertNil(BMSFamily.advertisedSOC(name), name)
            XCTAssertNil(sample(name), name)
        }
        XCTAssertEqual(BMSFamily.identify(name: "小哈锂电"), .xiaoha) // Hint alone never creates a reading.
        XCTAssertEqual(BMSFamily.identify(name: "HBB12SOC078", services: ["FF00"]), .jbd)
        XCTAssertEqual(BMSFamily.identify(name: "小哈锂电", services: ["FEE9"]), .yanyang)
        XCTAssertNil(BMSFamily.identify(name: "unknown", services: ["FFE0"]))
    }

    func testOnlySelectedDeviceAndEnabledBroadcastFamilyCanUpdate() {
        XCTAssertNotNil(sample())
        XCTAssertNil(sample(deviceID: other))
        XCTAssertNil(sample(family: .ant))
        XCTAssertNil(sample(family: .dl))
        XCTAssertNil(sample(accepting: false))
        XCTAssertNil(BMSXiaohaAdvertisement.sample(name: "HBB12SOC078", deviceID: selected,
            selectedID: nil, family: .xiaoha, acceptingUpdates: true, uptime: 10))
        for uptime in [-1.0, .nan, .infinity] { XCTAssertNil(sample(uptime: uptime)) }
    }

    func testBroadcastFamilyNeverConnectsOrEmitsGATTRequests() {
        XCTAssertFalse(BMSFamily.xiaoha.supportsGATT)
        XCTAssertTrue(BMSFamily.xiaoha.channels.isEmpty)
        let parser = BMSReadOnlyProtocol(family: .xiaoha)
        for now in [0.0, 1, 4, 30] {
            XCTAssertNil(parser.nextRequest(now: now))
            XCTAssertTrue(parser.append(Data(repeating: 0xff, count: 20000), now: now).isEmpty)
            XCTAssertTrue(parser.buffer.isEmpty)
        }
        for frame in [Data(), ANTBMSProtocol.realtimeRequest, Data("stateread".utf8)] {
            XCTAssertFalse(parser.permitsRequest(frame))
            XCTAssertFalse(BMSReadOnlyProtocol.permits(frame, family: .xiaoha))
        }
    }

    func testZeroSOCIsRealAndAllOtherFieldsRemainUnavailable() throws {
        let value = try XCTUnwrap(sample("HBB12SOC000")).reading
        XCTAssertEqual(value.family, .xiaoha)
        XCTAssertEqual(value.available, ["charge"])
        XCTAssertEqual(ANTBMSCardConfiguration.Field.charge.text(value), "0%")
        for field in ANTBMSCardConfiguration.Field.allCases where field != .charge {
            XCTAssertTrue(field.text(value).contains("--"), field.rawValue)
        }
        XCTAssertTrue(value.cells.isEmpty); XCTAssertTrue(value.temperatures.isEmpty)
        XCTAssertNil(value.cellDelta); XCTAssertNil(value.stateOfHealth)
        var capabilities = BMSFieldCapabilities(family: .xiaoha)
        capabilities.observe(value)
        XCTAssertEqual(capabilities.observed, [.charge])
        XCTAssertEqual(capabilities.recommendedFields, [.charge])
        for field in ANTBMSCardConfiguration.Field.allCases where field != .charge {
            XCTAssertEqual(capabilities.availability(of: field, reading: value), .notProvided)
        }
        var statistics = ANTBMSSessionStatistics()
        XCTAssertTrue(statistics.append(try XCTUnwrap(sample("HBB12SOC000")), now: 10))
        XCTAssertEqual(statistics.firstCharge, 0)
        XCTAssertNil(statistics.minimumVoltage); XCTAssertNil(statistics.peakAbsoluteCurrent)
        XCTAssertNil(statistics.peakAbsolutePower)
    }

    func testMissingBroadcastsExpireAndNewValidBroadcastRestoresFreshness() throws {
        let first = try XCTUnwrap(sample(uptime: 10))
        XCTAssertTrue(first.isFresh(at: 14))
        XCTAssertFalse(first.isFresh(at: 15.1))
        XCTAssertNil(sample("HBB12SOC101", uptime: 16))
        let resumed = try XCTUnwrap(sample("HBB12SOC077", uptime: 17))
        XCTAssertTrue(resumed.isFresh(at: 17))
        XCTAssertEqual(resumed.reading.stateOfCharge, 77)
    }

    func testLabelsGroupingAndConnectionPresentationDescribeBroadcastOnly() throws {
        XCTAssertEqual(BMSFamily.xiaoha.category, .protectionBoard)
        XCTAssertEqual(BMSFamily.Category.protectionBoard.families.last, .xiaoha)
        XCTAssertEqual(try JSONDecoder().decode(BMSFamily.self, from: JSONEncoder().encode(BMSFamily.xiaoha)), .xiaoha)
        let state = BMSConnectionPresentation(enabled: true, hasSelection: true, family: .xiaoha,
            phase: .receiving, hasFreshData: true, lastReadingAge: 2, reason: "")
        XCTAssertEqual(state.title, "广播电量正常")
        XCTAssertTrue(state.detail.contains("仅提供电量"))
        let expired = BMSConnectionPresentation(enabled: true, hasSelection: true, family: .xiaoha,
            phase: .receiving, hasFreshData: false, lastReadingAge: 7, reason: "等待新广播")
        XCTAssertEqual(expired.tone, .attention)
    }
}
