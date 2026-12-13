import Foundation

/// HBB name broadcasts expose SOC only. They are not a GATT connection or a full BMS frame.
public enum BMSXiaohaAdvertisement {
    public static func sample(name: String, deviceID: UUID, selectedID: UUID?, family: BMSFamily,
                              acceptingUpdates: Bool, uptime: TimeInterval) -> ANTBMSSample? {
        guard acceptingUpdates, family == .xiaoha, deviceID == selectedID,
              uptime.isFinite, uptime >= 0, let soc = BMSFamily.advertisedSOC(name) else { return nil }
        var values = BMSValues()
        values.soc = soc
        values.details["数据来源"] = "HBB 名称广播，只有电量"
        return ANTBMSSample(reading: values.reading(.xiaoha), uptime: uptime)
    }
}
