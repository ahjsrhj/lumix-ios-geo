import Foundation

enum LumixCodecError: LocalizedError {
    case invalidKeyLength
    case invalidBlockLength

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return "握手密钥必须为 4 字节。"
        case .invalidBlockLength:
            return "握手数据长度必须为 4 的倍数。"
        }
    }
}

enum LumixHandshakeCodec {
    static func pad(_ raw: Data) -> Data {
        precondition(raw.count <= 255, "LUMIX 握手载荷不能超过 255 字节")

        let zeroPad = raw.count % 4 == 0 ? 0 : 4 - raw.count % 4
        let bodyLength = 1 + raw.count + zeroPad
        let totalLength = bodyLength % 4 == 0 ? bodyLength : bodyLength + 4 - bodyLength % 4

        var padded = Data(repeating: 0xFF, count: totalLength)
        padded[0] = UInt8(raw.count)
        padded.replaceSubrange(1..<(1 + raw.count), with: raw)

        if zeroPad > 0 {
            padded.replaceSubrange(
                (1 + raw.count)..<bodyLength,
                with: Data(repeating: 0x00, count: zeroPad)
            )
        }

        return padded
    }

    static func xorTransform(_ padded: Data, key: Data) throws -> Data {
        guard key.count == 4 else {
            throw LumixCodecError.invalidKeyLength
        }
        guard padded.count.isMultiple(of: 4) else {
            throw LumixCodecError.invalidBlockLength
        }

        let paddedBase = padded.startIndex
        let keyBase = key.startIndex
        var output = Data(count: padded.count)
        for offset in stride(from: 0, to: padded.count, by: 4) {
            output[offset] = padded[paddedBase + offset + 3] ^ key[keyBase]
            output[offset + 1] = padded[paddedBase + offset + 2] ^ key[keyBase + 1]
            output[offset + 2] = padded[paddedBase + offset + 1] ^ key[keyBase + 2]
            output[offset + 3] = padded[paddedBase + offset] ^ key[keyBase + 3]
        }
        return output
    }

    static func encode(_ raw: Data, key: Data) throws -> Data {
        try xorTransform(pad(raw), key: key)
    }

    static func encodeAppUUID(_ uuid: UUID, key: Data) throws -> Data {
        try encode(uuidBytes(uuid), key: key)
    }

    static func encodeFriendlyName(_ name: String, key: Data) throws -> Data {
        try encode(Data(name.utf8), key: key)
    }

    static func appInfo(version: String = "3.1.0") -> Data {
        let text = "LUMIX LUT Creators APP \(version)"
        var payload = Data(text.utf8.prefix(32))
        if payload.count < 32 {
            payload.append(Data(repeating: 0x00, count: 32 - payload.count))
        }
        return payload
    }

    static func uuidBytes(_ uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }
}
