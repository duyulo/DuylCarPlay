import Foundation
import XCTest
@testable import TDSCarKitCore

final class BMSScanResultsTests: XCTestCase {
    func testSignalChangesKeepEveryTapTargetInPlace() {
        var scan = BMSScanResults()
        let ids = (0..<24).map { _ in UUID() }
        for id in ids {
            scan.record(id: id, name: "BMS", family: .ant, rssi: -75)
        }
        let originalRows = scan.devices
        for round in 0..<50 {
            for (offset, id) in ids.reversed().enumerated() {
                scan.record(id: id, name: nil, family: nil, rssi: -35 - (round + offset) % 65)
            }
            XCTAssertEqual(scan.devices, originalRows)
        }

        let late = UUID()
        scan.record(id: late, name: "Strongest", family: .jbd, rssi: -20)
        XCTAssertEqual(scan.devices.map(\.id), ids + [late])
        XCTAssertEqual(scan.signalStrength[ids.last!], -84)
        XCTAssertEqual(scan[ids[10]]?.id, ids[10])
    }

    func testPartialAdvertisementsImproveLabelsWithoutMovingOrDuplicatingRows() {
        var scan = BMSScanResults()
        let a = UUID(), b = UUID()
        scan.record(id: a, name: nil, family: nil, rssi: 127)
        scan.record(id: b, name: "ANT", family: .ant, rssi: -45)
        XCTAssertNil(scan.signalStrength[a])

        scan.record(id: a, name: "ANT", family: .ant, rssi: -70)
        scan.record(id: a, name: nil, family: nil, rssi: 127)
        scan.record(id: a, name: "", family: nil, rssi: 127)
        XCTAssertEqual(scan.devices.map(\.id), [a, b])
        XCTAssertEqual(scan[a]?.name, "ANT")
        XCTAssertEqual(scan[a]?.family, .ant)
        XCTAssertEqual(scan.signalStrength[a], -70)

        scan = BMSScanResults()
        scan.record(id: b, name: nil, family: nil, rssi: 127)
        XCTAssertEqual(scan.devices.map(\.id), [b])
        XCTAssertNil(scan[a])
        XCTAssertNil(scan[b]?.name)
        XCTAssertNil(scan.signalStrength[b])
    }
}
