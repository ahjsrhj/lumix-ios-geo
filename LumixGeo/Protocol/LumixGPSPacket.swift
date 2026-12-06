import Foundation

struct LumixGPSPacket: Equatable {
    static let gpsEpochOffset: TimeInterval = 315_964_800
    static let activeStatus: UInt8 = 0x41

    let gpsEpochSeconds: Int32
    let latitudeE7: Int32
    let longitudeE7: Int32
    let altitudeMeters: Int16
    let status: UInt8
    let reserved: UInt8

    init(
        unixTimestamp: TimeInterval,
        latitude: Double,
        longitude: Double,
        altitude: Double
    ) {
        gpsEpochSeconds = Self.clampToInt32(
            (unixTimestamp - Self.gpsEpochOffset).rounded(.towardZero)
        )
        latitudeE7 = Self.clampToInt32((latitude * 10_000_000).rounded(.towardZero))
        longitudeE7 = Self.clampToInt32((longitude * 10_000_000).rounded(.towardZero))
        altitudeMeters = Self.clampToInt16(altitude.rounded(.towardZero))
        status = Self.activeStatus
        reserved = 0x00
    }

    init(date: Date, latitude: Double, longitude: Double, altitude: Double) {
        self.init(
            unixTimestamp: date.timeIntervalSince1970,
            latitude: latitude,
            longitude: longitude,
            altitude: altitude
        )
    }

    init(
        gpsEpochSeconds: Int32,
        latitudeE7: Int32,
        longitudeE7: Int32,
        altitudeMeters: Int16,
        status: UInt8,
        reserved: UInt8
    ) {
        self.gpsEpochSeconds = gpsEpochSeconds
        self.latitudeE7 = latitudeE7
        self.longitudeE7 = longitudeE7
        self.altitudeMeters = altitudeMeters
        self.status = status
        self.reserved = reserved
    }

    var encoded: Data {
        var data = Data(capacity: 16)
        data.appendLittleEndian(gpsEpochSeconds)
        data.appendLittleEndian(latitudeE7)
        data.appendLittleEndian(longitudeE7)
        data.appendLittleEndian(altitudeMeters)
        data.append(status)
        data.append(reserved)
        return data
    }

    var latitude: Double {
        Double(latitudeE7) / 10_000_000
    }

    var longitude: Double {
        Double(longitudeE7) / 10_000_000
    }

    static func decode(_ data: Data) -> LumixGPSPacket? {
        guard data.count == 16 else {
            return nil
        }

        let base = data.startIndex
        return LumixGPSPacket(
            gpsEpochSeconds: data.readLittleEndianInt32(at: 0),
            latitudeE7: data.readLittleEndianInt32(at: 4),
            longitudeE7: data.readLittleEndianInt32(at: 8),
            altitudeMeters: data.readLittleEndianInt16(at: 12),
            status: data[base + 14],
            reserved: data[base + 15]
        )
    }

    private static func clampToInt32(_ value: Double) -> Int32 {
        guard value.isFinite else {
            return 0
        }
        if value >= Double(Int32.max) {
            return .max
        }
        if value <= Double(Int32.min) {
            return .min
        }
        return Int32(value)
    }

    private static func clampToInt16(_ value: Double) -> Int16 {
        guard value.isFinite else {
            return 0
        }
        if value >= Double(Int16.max) {
            return .max
        }
        if value <= Double(Int16.min) {
            return .min
        }
        return Int16(value)
    }
}

extension Data {
    var lumixHexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndianValue = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndianValue) { bytes in
            append(contentsOf: bytes)
        }
    }

    func readLittleEndianInt32(at offset: Int) -> Int32 {
        let base = startIndex + offset
        let raw =
            UInt32(self[base]) |
            UInt32(self[base + 1]) << 8 |
            UInt32(self[base + 2]) << 16 |
            UInt32(self[base + 3]) << 24
        return Int32(bitPattern: raw)
    }

    func readLittleEndianInt16(at offset: Int) -> Int16 {
        let base = startIndex + offset
        let raw = UInt16(self[base]) | UInt16(self[base + 1]) << 8
        return Int16(bitPattern: raw)
    }
}
