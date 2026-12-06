import XCTest

final class LumixCodecTests: XCTestCase {
    func testPadProducesLengthPrefixedFFBlock() {
        let raw = Data((0...15).map(UInt8.init))
        XCTAssertEqual(
            LumixHandshakeCodec.pad(raw),
            Data(hex: "10 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F FF FF FF")
        )
    }

    func testPadInsertsZeroPaddingBeforeFFTerminator() {
        let raw = Data((0...14).map(UInt8.init))
        XCTAssertEqual(
            LumixHandshakeCodec.pad(raw),
            Data(hex: "0F 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 00 FF FF FF")
        )
    }

    func testXORTransformMatchesLumixBlockReversal() throws {
        let raw = Data((0...15).map(UInt8.init))
        let key = Data([0x01, 0x02, 0x03, 0x04])
        let encoded = try LumixHandshakeCodec.encode(raw, key: key)
        XCTAssertEqual(
            encoded,
            Data(hex: "03 03 03 14 07 07 07 07 0B 0B 0B 03 0F 0F 0F 0F FE FD FC 0B")
        )
    }

    func testAppInfoIsFixed32ByteZeroPaddedASCII() {
        let data = LumixHandshakeCodec.appInfo()
        XCTAssertEqual(data.count, 32)
        XCTAssertEqual(
            String(data: data.prefix(28), encoding: .ascii),
            "LUMIX LUT Creators APP 3.1.0"
        )
        XCTAssertEqual(Array(data.suffix(4)), [0x00, 0x00, 0x00, 0x00])
    }

    func testGPSPacketMatches16ByteLittleEndianLayout() {
        let packet = LumixGPSPacket(
            unixTimestamp: 1_796_548_110,
            latitude: 31.230416,
            longitude: 121.473701,
            altitude: 12.9
        )

        XCTAssertEqual(packet.gpsEpochSeconds, 1_480_583_310)
        XCTAssertEqual(
            packet.encoded,
            Data(hex: "8E E8 3F 58 20 62 9D 12 72 6A 67 48 0C 00 41 00")
        )
    }

    func testGPSPacketDecodeRoundTrip() {
        let packet = LumixGPSPacket(
            unixTimestamp: 1_796_548_110,
            latitude: -31.230416,
            longitude: 121.473701,
            altitude: -12.9
        )
        let decoded = LumixGPSPacket.decode(packet.encoded)
        XCTAssertEqual(decoded, packet)
        XCTAssertEqual(decoded?.status, 0x41)
        XCTAssertEqual(decoded?.reserved, 0x00)
    }

    func testGPSPacketRejectsWrongLength() {
        XCTAssertNil(LumixGPSPacket.decode(Data(repeating: 0, count: 15)))
    }

    func testGPSPacketHandlesNonFiniteValuesWithoutTrapping() {
        let packet = LumixGPSPacket(
            unixTimestamp: .nan,
            latitude: .nan,
            longitude: .infinity,
            altitude: .nan
        )

        XCTAssertEqual(packet.gpsEpochSeconds, 0)
        XCTAssertEqual(packet.latitudeE7, 0)
        XCTAssertEqual(packet.longitudeE7, 0)
        XCTAssertEqual(packet.altitudeMeters, 0)
        XCTAssertEqual(packet.status, 0x41)
    }

    func testTimePacketUsesBigEndianYearAndOffset() {
        let timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let packet = LumixTimePacket(
            date: Date(timeIntervalSince1970: 1_796_548_110),
            timeZone: timeZone
        )

        XCTAssertEqual(
            packet.encoded,
            Data(hex: "07 EA 0C 06 09 08 1E 01 E0 00")
        )
        XCTAssertEqual(LumixTimePacket.decode(packet.encoded), packet)
    }

    func testTimePacketStoresRawOffsetAndSeparateDaylightSavingFlag() {
        let timeZone = TimeZone(identifier: "America/New_York")!
        let packet = LumixTimePacket(
            date: Date(timeIntervalSince1970: 1_782_907_200),
            timeZone: timeZone
        )

        XCTAssertEqual(packet.timeZoneOffsetMinutes, -300)
        XCTAssertTrue(packet.daylightSaving)
        XCTAssertEqual(
            packet.encoded,
            Data(hex: "07 EA 07 01 0C 00 00 FE D4 01")
        )
    }

    func testDecodersRespectDataSliceStartIndex() throws {
        let gpsBytes = Data(hex: "8E E8 3F 58 20 62 9D 12 72 6A 67 48 0C 00 41 00")
        let timeBytes = Data(hex: "07 EA 0C 06 09 08 1E 01 E0 00")
        let gpsSlice = (Data([0xFF]) + gpsBytes)[1...]
        let timeSlice = (Data([0xFF]) + timeBytes)[1...]
        let padded = LumixHandshakeCodec.pad(Data((0...15).map(UInt8.init)))
        let paddedSlice = (Data([0xFF]) + padded)[1...]
        let keySlice = (Data([0xAA, 0x01, 0x02, 0x03, 0x04]))[1...]

        XCTAssertEqual(
            LumixGPSPacket.decode(gpsSlice)?.encoded,
            gpsBytes
        )
        XCTAssertEqual(
            LumixTimePacket.decode(timeSlice)?.encoded,
            timeBytes
        )
        XCTAssertEqual(
            try LumixHandshakeCodec.xorTransform(paddedSlice, key: keySlice),
            Data(hex: "03 03 03 14 07 07 07 07 0B 0B 0B 03 0F 0F 0F 0F FE FD FC 0B")
        )
    }
}

private extension Data {
    init(hex: String) {
        let bytes = hex
            .split(whereSeparator: \.isWhitespace)
            .compactMap { UInt8($0, radix: 16) }
        self.init(bytes)
    }
}
