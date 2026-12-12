import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// 相机叶证书 SHA-256 指纹校验器（供 HTTPS 与 DTLS 媒体层共用）。
///
/// iOS 平台优先使用系统 `CryptoKit.SHA256`；Linux 无 `CryptoKit` 时自动回落至内建
/// FIPS 180-4 纯 Swift SHA-256 实现，保证纯 Foundation 单测在 Linux 容器直接可跑。
enum LumixLiveViewPinVerifier {
    /// SHA-256 摘要固定长度为 32 字节。
    static let sha256DigestLength = 32

    /// 计算证书 DER 字节流的 SHA-256 指纹（支持任意 `startIndex` 的 `Data` 切片）。
    static func sha256Fingerprint(of derData: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: derData))
        #else
        return pureSwiftSHA256(derData)
        #endif
    }

    /// 校验服务端叶证书 DER 摘要是否与期望指纹完全一致。
    ///
    /// 空证书、空指纹或非 32 字节指纹一律返回 `false`，避免在未初始化 Pin 时误放行。
    static func matches(leafCertificateDER: Data, expectedFingerprint: Data) -> Bool {
        guard !leafCertificateDER.isEmpty, expectedFingerprint.count == sha256DigestLength else {
            return false
        }
        let actual = sha256Fingerprint(of: leafCertificateDER)
        guard actual.count == sha256DigestLength else {
            return false
        }

        // 常量时间逐字节异或比较，避免短路比较带来时序差异。
        var diff: UInt8 = 0
        for (lhs, rhs) in zip(actual, expectedFingerprint) {
            diff |= (lhs ^ rhs)
        }
        return diff == 0
    }

    /// FIPS 180-4 标准纯 Swift SHA-256 实现（不依赖平台加密库，亦供单测跨平台自检）。
    static func pureSwiftSHA256(_ data: Data) -> Data {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]

        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        // 按元素遍历拷贝为连续字节数组，彻底规避 Data 切片 startIndex != 0 问题。
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count + 72)
        bytes.append(contentsOf: data)

        let bitLength = UInt64(data.count) &* 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> shift) & 0xFF))
        }

        @inline(__always)
        func rotateRight(_ value: UInt32, by bits: UInt32) -> UInt32 {
            (value >> bits) | (value << (32 - bits))
        }

        var w = [UInt32](repeating: 0, count: 64)
        var blockOffset = 0
        while blockOffset < bytes.count {
            for i in 0..<16 {
                let j = blockOffset + i * 4
                w[i] = (UInt32(bytes[j]) << 24)
                    | (UInt32(bytes[j + 1]) << 16)
                    | (UInt32(bytes[j + 2]) << 8)
                    | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotateRight(w[i - 15], by: 7) ^ rotateRight(w[i - 15], by: 18) ^ (w[i - 15] >> 3)
                let s1 = rotateRight(w[i - 2], by: 17) ^ rotateRight(w[i - 2], by: 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4
            var f = h5
            var g = h6
            var h = h7

            for i in 0..<64 {
                let s1 = rotateRight(e, by: 6) ^ rotateRight(e, by: 11) ^ rotateRight(e, by: 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotateRight(a, by: 2) ^ rotateRight(a, by: 13) ^ rotateRight(a, by: 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            h5 = h5 &+ f
            h6 = h6 &+ g
            h7 = h7 &+ h

            blockOffset += 64
        }

        var digest = Data(capacity: sha256DigestLength)
        for word in [h0, h1, h2, h3, h4, h5, h6, h7] {
            digest.append(UInt8((word >> 24) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8(word & 0xFF))
        }
        return digest
    }
}

/// LUMIX 实时监看 UDP 媒体包头（32 字节 Big-Endian 固定头 + `exheadersize` 扩展区）。
///
/// 字节布局严格对齐 `K5/Q0.java:209-230`（`K5/L0.f8012a`）：
/// - `0..1`   `totalsize`（UInt16 BE）
/// - `2..3`   `version`（UInt16 BE）
/// - `4..7`   `seqno`（UInt32 BE）
/// - `8`      `dataflag`（UInt8）
/// - `9..14`  `srcid`（6 字节）
/// - `15`     `srcsubid`（UInt8）
/// - `16`     `datatype`（UInt8）
/// - `17`     `reserve1`（UInt8）
/// - `18..21` `pts`（UInt32 BE，无符号，天然支持 `0` 与 `>= 0x8000_0000`）
/// - `22..25` `totaldatasize`（UInt32 BE）
/// - `26..29` `dataoffset`（UInt32 BE）
/// - `30..31` `exheadersize`（UInt16 BE）
/// - `32 + 10 = 42` 扩展区内的 `Q0.rotate`（UInt8，仅当 `exheadersize >= 11` 时存在）
struct LumixLiveViewPacketHeader: Sendable, Equatable {
    static let fixedHeaderSize = 32
    static let passThroughSequenceNumber: UInt32 = 0xFFFF_FFFF
    static let singlePacketTotalDataSize: UInt32 = 0xFFFF_FFFF
    /// `K5/Q0.java:221-229`：`exheadertype(2) + crntzoomval(2) + 6 个单字节缩放字段 = 10`，第 11 字节为 `rotate`。
    static let rotateExtensionOffset = 10
    static let minimumExtensionSizeForRotate = 11

    let totalSize: UInt16
    let version: UInt16
    let sequenceNumber: UInt32
    let dataFlag: UInt8
    let sourceID: Data
    let sourceSubID: UInt8
    let dataType: UInt8
    let reserved1: UInt8
    let pts: UInt32
    let totalDataSize: UInt32
    let dataOffset: UInt32
    let exHeaderSize: UInt16
    /// 扩展区 `Q0.rotate` 原始字节（仅在 `exHeaderSize >= 11` 时读取）。
    let rawRotate: UInt8?

    /// 固定头 + 扩展区总字节数（`32 + exheadersize`）。
    var headerLength: Int {
        Self.fixedHeaderSize + Int(exHeaderSize)
    }

    /// 按 `Q0.l()` 计算的单包载荷长度：`totalsize - 32 - exheadersize`。
    var payloadLength: Int {
        Int(totalSize) - headerLength
    }

    /// 经 `RemoteShootingActivity.Y0` 规则映射后的顺时针旋转角度。
    var orientation: LiveViewFrameOrientation {
        LiveViewFrameOrientation(lumixRotateCode: rawRotate)
    }

    /// 是否命中严格直通分支（`seqno == 0xFFFF_FFFF && dataflag == 0x00`）。
    var isPassThrough: Bool {
        sequenceNumber == Self.passThroughSequenceNumber && dataFlag == 0x00
    }

    /// 解析 UDP 报文头；严格基于 `data.startIndex` 读取，任何长度越界均返回 `nil`。
    static func parse(_ data: Data) -> LumixLiveViewPacketHeader? {
        guard data.count >= fixedHeaderSize else {
            return nil
        }

        let base = data.startIndex
        let totalSize = readUInt16BE(data, base: base, offset: 0)
        let exHeaderSize = readUInt16BE(data, base: base, offset: 30)
        let headerLength = fixedHeaderSize + Int(exHeaderSize)

        // 越界保护：totalsize 必须覆盖完整固定头与扩展区，且不得超出实际收到的报文长度。
        guard Int(totalSize) >= headerLength, Int(totalSize) <= data.count else {
            return nil
        }

        let version = readUInt16BE(data, base: base, offset: 2)
        let sequenceNumber = readUInt32BE(data, base: base, offset: 4)
        let dataFlag = data[base + 8]
        let sourceID = Data(data[(base + 9)..<(base + 15)])
        let sourceSubID = data[base + 15]
        let dataType = data[base + 16]
        let reserved1 = data[base + 17]
        let pts = readUInt32BE(data, base: base, offset: 18)
        let totalDataSize = readUInt32BE(data, base: base, offset: 22)
        let dataOffset = readUInt32BE(data, base: base, offset: 26)

        let rawRotate: UInt8?
        if Int(exHeaderSize) >= minimumExtensionSizeForRotate {
            rawRotate = data[base + fixedHeaderSize + rotateExtensionOffset]
        } else {
            rawRotate = nil
        }

        return LumixLiveViewPacketHeader(
            totalSize: totalSize,
            version: version,
            sequenceNumber: sequenceNumber,
            dataFlag: dataFlag,
            sourceID: sourceID,
            sourceSubID: sourceSubID,
            dataType: dataType,
            reserved1: reserved1,
            pts: pts,
            totalDataSize: totalDataSize,
            dataOffset: dataOffset,
            exHeaderSize: exHeaderSize,
            rawRotate: rawRotate
        )
    }

    init(
        totalSize: UInt16,
        version: UInt16,
        sequenceNumber: UInt32,
        dataFlag: UInt8,
        sourceID: Data,
        sourceSubID: UInt8,
        dataType: UInt8,
        reserved1: UInt8,
        pts: UInt32,
        totalDataSize: UInt32,
        dataOffset: UInt32,
        exHeaderSize: UInt16,
        rawRotate: UInt8?
    ) {
        self.totalSize = totalSize
        self.version = version
        self.sequenceNumber = sequenceNumber
        self.dataFlag = dataFlag
        self.sourceID = sourceID
        self.sourceSubID = sourceSubID
        self.dataType = dataType
        self.reserved1 = reserved1
        self.pts = pts
        self.totalDataSize = totalDataSize
        self.dataOffset = dataOffset
        self.exHeaderSize = exHeaderSize
        self.rawRotate = rawRotate
    }

    init?(data: Data) {
        guard let parsed = Self.parse(data) else {
            return nil
        }
        self = parsed
    }

    private static func readUInt16BE(_ data: Data, base: Data.Index, offset: Int) -> UInt16 {
        (UInt16(data[base + offset]) << 8) | UInt16(data[base + offset + 1])
    }

    private static func readUInt32BE(_ data: Data, base: Data.Index, offset: Int) -> UInt32 {
        (UInt32(data[base + offset]) << 24)
            | (UInt32(data[base + offset + 1]) << 16)
            | (UInt32(data[base + offset + 2]) << 8)
            | UInt32(data[base + offset + 3])
    }
}

/// LUMIX 实时监看分片重组器（严格对齐 `RemoteShootingActivity.E0` 与 `K5/Q0.l()` / `Q0.m()`）。
///
/// 关键约束：
/// 1. 越界报文（`totalsize < 32 + exheadersize` 或 `totalsize > data.count`）立刻丢弃并清空缓冲；
/// 2. 直通分支严格校验 `seqno == 0xFFFF_FFFF && dataflag == 0x00`；若 `seqno == 0xFFFF_FFFF` 但
///    `dataflag != 0x00` 则清空缓冲并回到等首片；
/// 3. 单片首片带哨兵长度（`seqno == 0 && (dataflag & 1) != 0 && totaldatasize == 0xFFFF_FFFF`）对齐
///    `K5/Q0.l()` 单片语义，清空残留分片并直接输出单包载荷；
/// 4. 多片首片必须满足 `seqno == 0 && (dataflag & 1) == 1`；续片校验连续 `seqno` 与无符号 `UInt32 pts`
///    （支持 `pts == 0` 及 `>= 0x8000_0000`），失序/丢包/重复包/换帧均直接清空并回到等首片；
/// 5. 单片/直通按 `Q0.l()` 从包尾取 `totalsize - 32 - exheadersize`，多片重组在尾片 `(dataflag & 2) != 0`
///    （兼容 Lab `(dataflag & 1) == 0`）时严格校验 `Σ 分片载荷 == totaldatasize` 后输出完整帧，
///    两分支均不依赖 `dataoffset`。
struct LumixLiveViewReassembler: Sendable {
    /// 重组缓冲上限（1 MiB，对齐 `RemoteShootingActivity.java:302` 的 `ByteBuffer.allocate(1048576)`）。
    static let maxReassemblyBufferBytes = 1_048_576

    private(set) var streamID: UUID
    private var activePTS: UInt32?
    private var lastSequenceNumber: UInt32?
    private var fragmentBuffer: Data

    init(streamID: UUID = UUID()) {
        self.streamID = streamID
        self.activePTS = nil
        self.lastSequenceNumber = nil
        self.fragmentBuffer = Data()
    }

    /// 当前是否正在累积多片帧（供单测与诊断观测内部状态复位行为）。
    var isAssemblingFrame: Bool {
        activePTS != nil
    }

    /// 当前已缓存的分片字节数。
    var bufferedByteCount: Int {
        fragmentBuffer.count
    }

    /// 切换到新会话流并清空所有半成品分片状态。
    mutating func reset(streamID: UUID) {
        self.streamID = streamID
        clearBuffer()
    }

    /// 喂入单个解密后的 UDP 报文；凑齐完整帧时返回 `LiveViewFrame`，否则返回 `nil`。
    mutating func ingest(_ datagram: Data, receivedAt: Date = Date()) -> LiveViewFrame? {
        guard let header = LumixLiveViewPacketHeader.parse(datagram) else {
            // 越界或残缺报文直接丢弃并复位，防止污染正在组装的上一帧。
            clearBuffer()
            return nil
        }

        // 直通与非法直通分支（seqno == 0xFFFF_FFFF）。
        if header.sequenceNumber == LumixLiveViewPacketHeader.passThroughSequenceNumber {
            clearBuffer()
            guard header.dataFlag == 0x00 else {
                // 非法直通（dataflag != 0x00）：清空缓冲并回到等首片。
                return nil
            }
            guard let payload = Self.extractSinglePacketPayload(from: datagram, header: header),
                  !payload.isEmpty else {
                return nil
            }
            return LiveViewFrame(
                streamID: streamID,
                jpegData: payload,
                pts: header.pts,
                orientation: header.orientation,
                rawRotate: header.rawRotate,
                receivedAt: receivedAt
            )
        }

        // 单片首片且带哨兵长度（seqno == 0 && (dataflag & 1) != 0 && totaldatasize == 0xFFFF_FFFF）：
        // 对齐 K5/Q0.l() 单片语义，直接从包尾截取 totalsize - 32 - exheadersize 输出并复位缓冲，
        // 避免落入分片分支后被 finalizeAssembledFrame 因哨兵长度静默丢弃。
        if header.sequenceNumber == 0,
           (header.dataFlag & 0x01) != 0,
           header.totalDataSize == LumixLiveViewPacketHeader.singlePacketTotalDataSize {
            clearBuffer()
            guard let payload = Self.extractSinglePacketPayload(from: datagram, header: header),
                  !payload.isEmpty,
                  payload.count <= Self.maxReassemblyBufferBytes else {
                return nil
            }
            return LiveViewFrame(
                streamID: streamID,
                jpegData: payload,
                pts: header.pts,
                orientation: header.orientation,
                rawRotate: header.rawRotate,
                receivedAt: receivedAt
            )
        }

        guard let chunk = Self.extractSinglePacketPayload(from: datagram, header: header) else {
            clearBuffer()
            return nil
        }

        // 等首片状态：仅接受 seqno == 0 && (dataflag & 1) == 1。
        if activePTS == nil {
            guard header.sequenceNumber == 0, (header.dataFlag & 0x01) == 1 else {
                return nil
            }
            guard chunk.count <= Self.maxReassemblyBufferBytes else {
                return nil
            }

            activePTS = header.pts
            lastSequenceNumber = 0
            fragmentBuffer.removeAll(keepingCapacity: true)
            fragmentBuffer.append(chunk)

            // 若首片同时置位尾片标志 (dataflag & 2) != 0，直接执行尾片校验并输出。
            if (header.dataFlag & 0x02) != 0 {
                return finalizeAssembledFrame(
                    finalHeader: header,
                    receivedAt: receivedAt
                )
            }
            return nil
        }

        // 续片状态：校验无符号 UInt32 pts 一致且 seqno 严格连续递增。
        guard let expectedPTS = activePTS,
              let previousSeq = lastSequenceNumber,
              header.pts == expectedPTS,
              previousSeq < UInt32.max,
              header.sequenceNumber == previousSeq + 1 else {
            // 丢包、乱序、重复包或 pts 切换均清空缓冲并回到「等首片」，不从当前包重开新帧。
            clearBuffer()
            return nil
        }

        guard fragmentBuffer.count + chunk.count <= Self.maxReassemblyBufferBytes else {
            clearBuffer()
            return nil
        }

        fragmentBuffer.append(chunk)
        lastSequenceNumber = header.sequenceNumber

        // 尾片分支：显式尾片位 (dataflag & 2) != 0，同时兼容 Lab else 分支 (dataflag & 1) == 0。
        let isFinalFragment = (header.dataFlag & 0x02) != 0 || (header.dataFlag & 0x01) == 0
        if isFinalFragment {
            return finalizeAssembledFrame(
                finalHeader: header,
                receivedAt: receivedAt
            )
        }

        return nil
    }

    /// 对齐 `K5/Q0.l(bArr)`：从报文尾部截取 `totalsize - 32 - exheadersize` 字节，不依赖 `dataoffset`。
    static func extractSinglePacketPayload(from datagram: Data, header: LumixLiveViewPacketHeader) -> Data? {
        let payloadLength = header.payloadLength
        guard payloadLength >= 0, payloadLength <= datagram.count else {
            return nil
        }
        let start = datagram.endIndex - payloadLength
        return Data(datagram[start..<datagram.endIndex])
    }

    /// 仅用于单测与 `K5/Q0.m(bArr, totaldatasize, exheadersize)` 语义对照，从完整重组报文尾部截取 `totaldatasize` 字节。
    ///
    /// 生产路径 `ingest` 已在 `finalizeAssembledFrame` 严格校验 `Σ 分片载荷 == totaldatasize` 并直接复用 `fragmentBuffer`，
    /// 不调用本方法，避免整帧二次拷贝。
    static func extractReassembledPayload(from reassembledPacket: Data, totalDataSize: UInt32) -> Data? {
        guard totalDataSize != LumixLiveViewPacketHeader.singlePacketTotalDataSize,
              totalDataSize > 0 else {
            return nil
        }
        let length = Int(totalDataSize)
        guard length <= reassembledPacket.count else {
            return nil
        }
        let start = reassembledPacket.endIndex - length
        return Data(reassembledPacket[start..<reassembledPacket.endIndex])
    }

    private mutating func finalizeAssembledFrame(
        finalHeader: LumixLiveViewPacketHeader,
        receivedAt: Date
    ) -> LiveViewFrame? {
        let assembledPayload = fragmentBuffer
        clearBuffer()

        // 强制校验 Σ 分片载荷 == totaldatasize，拦截截断、伪造长度或哨兵值 0xFFFF_FFFF；
        // 通过后 assembledPayload 必非空且与 Q0.m() 从末片拼合包尾截取 totaldatasize 字节等价，无需二次拷贝。
        guard finalHeader.totalDataSize != LumixLiveViewPacketHeader.singlePacketTotalDataSize,
              finalHeader.totalDataSize > 0,
              UInt64(assembledPayload.count) == UInt64(finalHeader.totalDataSize) else {
            return nil
        }

        return LiveViewFrame(
            streamID: streamID,
            jpegData: assembledPayload,
            pts: finalHeader.pts,
            orientation: finalHeader.orientation,
            rawRotate: finalHeader.rawRotate,
            receivedAt: receivedAt
        )
    }

    private mutating func clearBuffer() {
        activePTS = nil
        lastSequenceNumber = nil
        fragmentBuffer.removeAll(keepingCapacity: true)
    }
}
