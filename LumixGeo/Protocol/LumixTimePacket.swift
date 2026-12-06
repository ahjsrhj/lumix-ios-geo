import Foundation

struct LumixTimePacket: Equatable {
    let year: UInt16
    let month: UInt8
    let day: UInt8
    let hour: UInt8
    let minute: UInt8
    let second: UInt8
    let timeZoneOffsetMinutes: Int16
    let daylightSaving: Bool

    init(date: Date, timeZone: TimeZone = .current) {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )

        year = UInt16(clamping: components.year ?? 1970)
        month = UInt8(clamping: components.month ?? 1)
        day = UInt8(clamping: components.day ?? 1)
        hour = UInt8(clamping: components.hour ?? 0)
        minute = UInt8(clamping: components.minute ?? 0)
        second = UInt8(clamping: components.second ?? 0)
        daylightSaving = timeZone.isDaylightSavingTime(for: date)
        let rawOffsetSeconds =
            timeZone.secondsFromGMT(for: date) -
            Int(timeZone.daylightSavingTimeOffset(for: date))
        timeZoneOffsetMinutes = Int16(clamping: rawOffsetSeconds / 60)
    }

    var encoded: Data {
        var data = Data(capacity: 10)
        data.append(UInt8(year >> 8))
        data.append(UInt8(year & 0x00FF))
        data.append(month)
        data.append(day)
        data.append(hour)
        data.append(minute)
        data.append(second)

        let offset = UInt16(bitPattern: timeZoneOffsetMinutes)
        data.append(UInt8(offset >> 8))
        data.append(UInt8(offset & 0x00FF))
        data.append(daylightSaving ? 0x01 : 0x00)
        return data
    }

    static func decode(_ data: Data) -> LumixTimePacket? {
        guard data.count == 10 else {
            return nil
        }

        let base = data.startIndex
        let year = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        let offsetRaw = UInt16(data[base + 7]) << 8 | UInt16(data[base + 8])
        return LumixTimePacket(
            year: year,
            month: data[base + 2],
            day: data[base + 3],
            hour: data[base + 4],
            minute: data[base + 5],
            second: data[base + 6],
            timeZoneOffsetMinutes: Int16(bitPattern: offsetRaw),
            daylightSaving: data[base + 9] == 0x01
        )
    }

    private init(
        year: UInt16,
        month: UInt8,
        day: UInt8,
        hour: UInt8,
        minute: UInt8,
        second: UInt8,
        timeZoneOffsetMinutes: Int16,
        daylightSaving: Bool
    ) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.timeZoneOffsetMinutes = timeZoneOffsetMinutes
        self.daylightSaving = daylightSaving
    }
}
