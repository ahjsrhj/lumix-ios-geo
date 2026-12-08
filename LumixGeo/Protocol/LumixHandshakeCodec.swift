import Foundation

enum LumixCodecError: LocalizedError {
    case invalidKeyLength
    case invalidBlockLength
    case invalidPayloadLength
    case invalidHexFingerprint

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return "握手密钥必须为 4 字节。"
        case .invalidBlockLength:
            return "握手数据长度必须为 4 的倍数。"
        case .invalidPayloadLength:
            return "加密载荷长度前缀与实际数据不匹配。"
        case .invalidHexFingerprint:
            return "证书指纹必须为 64 个十六进制字符。"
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

    /// `xorTransform` 的严格逆运算。
    ///
    /// 编码时 `enc[i+0] = padded[i+3] ^ key[0] … enc[i+3] = padded[i+0] ^ key[3]`，
    /// 因此解密为 `dec[i+0] = enc[i+3] ^ key[3] … dec[i+3] = enc[i+0] ^ key[0]`
    /// （等价于用倒序密钥调用 `xorTransform`）。
    static func decode(_ encoded: Data, key: Data) throws -> Data {
        try xorTransform(encoded, key: Data(key.reversed()))
    }

    /// 解密并解包 LUMIX 长度前缀载荷（`WIFI_PASSWORD` 等）。
    ///
    /// - 载荷布局：`[len][raw 0..<len][zero/FF 填充]`，总长度为 4 的倍数。
    /// - 解密后取 `dec[0]` 作为正文长度，并校验 `1 + len <= dec.count` 防止畸形数据越界。
    static func decodePayload(_ encoded: Data, key: Data) throws -> Data {
        let decrypted = try decode(encoded, key: key)
        guard let lengthByte = decrypted.first else {
            throw LumixCodecError.invalidPayloadLength
        }
        let length = Int(lengthByte)
        let base = decrypted.startIndex
        guard 1 + length <= decrypted.count else {
            throw LumixCodecError.invalidPayloadLength
        }
        return Data(decrypted[(base + 1)..<(base + 1 + length)])
    }

    /// 解密 Wi-Fi 密码（ASCII/UTF-8 字符串）。
    static func decodeWiFiPassword(_ encoded: Data, key: Data) throws -> String {
        let payload = try decodePayload(encoded, key: key)
        guard let password = String(data: payload, encoding: .utf8) else {
            throw LumixCodecError.invalidPayloadLength
        }
        return password
    }

    /// 解析相机自签证书 SHA-256 指纹（ASCII 十六进制，允许 `:` / 空白分隔）。
    static func parseCertificateFingerprint(_ text: String) throws -> Data {
        let filtered = text.filter { !$0.isWhitespace && $0 != ":" }
        guard filtered.count == 64,
              filtered.allSatisfy({ $0.isHexDigit }) else {
            throw LumixCodecError.invalidHexFingerprint
        }

        var bytes = Data(capacity: 32)
        var index = filtered.startIndex
        while index < filtered.endIndex {
            let next = filtered.index(index, offsetBy: 2)
            guard let byte = UInt8(filtered[index..<next], radix: 16) else {
                throw LumixCodecError.invalidHexFingerprint
            }
            bytes.append(byte)
            index = next
        }
        return bytes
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
