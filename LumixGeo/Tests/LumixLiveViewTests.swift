import Foundation
import XCTest
#if canImport(LumixGeo)
@testable import LumixGeo
#endif

final class LumixLiveViewTests: XCTestCase {
    // MARK: - 包头解析（Big-Endian / startIndex / 越界）

    func testPacketHeaderDecodesBigEndianFieldsAndRotate() throws {
        let payload = Data([0xFF, 0xD8, 0x11, 0x22, 0x33, 0xFF, 0xD9])
        let sourceID = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        let datagram = makePacket(
            version: 0x0102,
            sequenceNumber: 0x0102_0304,
            dataFlag: 0x01,
            sourceID: sourceID,
            sourceSubID: 0x0A,
            dataType: 0x0B,
            reserved1: 0x0C,
            pts: 0x89AB_CDEF,
            totalDataSize: 0x0001_2345,
            dataOffset: 0x0000_0400,
            exHeaderSize: 16,
            rotateByte: 6,
            payload: payload
        )

        let header = try XCTUnwrap(LumixLiveViewPacketHeader.parse(datagram))
        XCTAssertEqual(header.totalSize, UInt16(32 + 16 + payload.count))
        XCTAssertEqual(header.version, 0x0102)
        XCTAssertEqual(header.sequenceNumber, 0x0102_0304)
        XCTAssertEqual(header.dataFlag, 0x01)
        XCTAssertEqual(header.sourceID, sourceID)
        XCTAssertEqual(header.sourceSubID, 0x0A)
        XCTAssertEqual(header.dataType, 0x0B)
        XCTAssertEqual(header.reserved1, 0x0C)
        XCTAssertEqual(header.pts, 0x89AB_CDEF)
        XCTAssertEqual(header.totalDataSize, 0x0001_2345)
        XCTAssertEqual(header.dataOffset, 0x0000_0400)
        XCTAssertEqual(header.exHeaderSize, 16)
        XCTAssertEqual(header.headerLength, 48)
        XCTAssertEqual(header.payloadLength, payload.count)
        XCTAssertEqual(header.rawRotate, 6)
        XCTAssertEqual(header.orientation, .right)
    }

    func testPacketHeaderAndReassemblerRespectNonZeroSliceStartIndex() throws {
        let payload = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9])
        let raw = makePacket(
            sequenceNumber: 0xFFFF_FFFF,
            dataFlag: 0x00,
            pts: 42,
            totalDataSize: 0xFFFF_FFFF,
            exHeaderSize: 12,
            rotateByte: 8,
            payload: payload
        )

        let prefixed = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]) + raw + Data([0xFA, 0xCE])
        let slice = prefixed[5..<(5 + raw.count)]
        XCTAssertEqual(slice.startIndex, 5)

        let header = try XCTUnwrap(LumixLiveViewPacketHeader.parse(slice))
        XCTAssertEqual(header.pts, 42)
        XCTAssertEqual(header.rawRotate, 8)
        XCTAssertEqual(header.orientation, .left)
        XCTAssertEqual(header.sourceID.startIndex, 0)

        let streamID = UUID()
        var reassembler = LumixLiveViewReassembler(streamID: streamID)
        let frame = try XCTUnwrap(reassembler.ingest(slice))
        XCTAssertEqual(frame.streamID, streamID)
        XCTAssertEqual(frame.jpegData, payload)
        XCTAssertEqual(frame.pts, 42)
        XCTAssertEqual(frame.orientation, .left)
        XCTAssertEqual(frame.rawRotate, 8)
    }

    func testPacketHeaderRejectsOutOfBoundsAndMalformedPackets() {
        // 少于 32 字节固定头
        XCTAssertNil(LumixLiveViewPacketHeader.parse(Data(repeating: 0, count: 31)))
        XCTAssertNil(LumixLiveViewPacketHeader.parse(Data()))

        // totalsize < 32 + exheadersize
        let smallTotal = makePacket(
            overrideTotalSize: 40,
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 1,
            totalDataSize: 10,
            exHeaderSize: 12, // 32 + 12 = 44 > 40
            payload: Data(repeating: 0x11, count: 10)
        )
        XCTAssertNil(LumixLiveViewPacketHeader.parse(smallTotal))

        // totalsize > data.count
        let truncated = makePacket(
            overrideTotalSize: 100,
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 1,
            totalDataSize: 60,
            exHeaderSize: 8,
            payload: Data(repeating: 0x22, count: 10) // 实际长度仅 50 < 100
        )
        XCTAssertNil(LumixLiveViewPacketHeader.parse(truncated))

        // 正在重组半成品帧时收到越界包必须清空缓冲并复位
        var reassembler = LumixLiveViewReassembler()
        let first = makePacket(
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 100,
            totalDataSize: 8,
            payload: Data([1, 2, 3, 4])
        )
        XCTAssertNil(reassembler.ingest(first))
        XCTAssertTrue(reassembler.isAssemblingFrame)

        XCTAssertNil(reassembler.ingest(truncated))
        XCTAssertFalse(reassembler.isAssemblingFrame)
        XCTAssertEqual(reassembler.bufferedByteCount, 0)
    }

    // MARK: - 直通与非法直通分支

    func testPassThroughOutputsFrameDirectlyAndClearsPendingFragments() throws {
        let streamID = UUID()
        var reassembler = LumixLiveViewReassembler(streamID: streamID)

        // 先放入半帧分片，再收到合法直通包应清空半帧并直接输出
        let danglingFirst = makePacket(
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 10,
            totalDataSize: 10,
            payload: Data([1, 2, 3])
        )
        XCTAssertNil(reassembler.ingest(danglingFirst))
        XCTAssertTrue(reassembler.isAssemblingFrame)

        let jpeg = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])
        let passThrough = makePacket(
            sequenceNumber: 0xFFFF_FFFF,
            dataFlag: 0x00,
            pts: 20,
            totalDataSize: 0xFFFF_FFFF,
            dataOffset: 0xDEAD_BEEF, // 证明 Q0.l() 不依赖 dataoffset
            exHeaderSize: 11,
            rotateByte: 3,
            payload: jpeg
        )
        let receivedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let frame = try XCTUnwrap(reassembler.ingest(passThrough, receivedAt: receivedAt))
        XCTAssertFalse(reassembler.isAssemblingFrame)
        XCTAssertEqual(frame.streamID, streamID)
        XCTAssertEqual(frame.jpegData, jpeg)
        XCTAssertEqual(frame.pts, 20)
        XCTAssertEqual(frame.orientation, .down)
        XCTAssertEqual(frame.rawRotate, 3)
        XCTAssertEqual(frame.receivedAt, receivedAt)
    }

    func testInvalidPassThroughWithNonZeroDataFlagResetsBuffer() {
        var reassembler = LumixLiveViewReassembler()
        let first = makePacket(
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 77,
            totalDataSize: 8,
            payload: Data([1, 2, 3, 4])
        )
        XCTAssertNil(reassembler.ingest(first))
        XCTAssertTrue(reassembler.isAssemblingFrame)

        for illegalFlag: UInt8 in [0x01, 0x02, 0x03, 0xFF] {
            let bad = makePacket(
                sequenceNumber: 0xFFFF_FFFF,
                dataFlag: illegalFlag,
                pts: 77,
                totalDataSize: 0xFFFF_FFFF,
                payload: Data([0xFF, 0xD8, 0xFF, 0xD9])
            )
            XCTAssertNil(reassembler.ingest(bad))
            XCTAssertFalse(reassembler.isAssemblingFrame)
            XCTAssertEqual(reassembler.bufferedByteCount, 0)
        }

        // 清空后收到旧帧续片（seqno=1）必须被忽略，直到收到新首片 seqno=0
        let staleContinuation = makePacket(
            sequenceNumber: 1,
            dataFlag: 0x02,
            pts: 77,
            totalDataSize: 8,
            payload: Data([5, 6, 7, 8])
        )
        XCTAssertNil(reassembler.ingest(staleContinuation))
        XCTAssertFalse(reassembler.isAssemblingFrame)
    }

    func testSinglePacketFirstFragmentWithSentinelTotalDataSizeOutputsViaQ0l() throws {
        let streamID = UUID()
        var reassembler = LumixLiveViewReassembler(streamID: streamID)

        // 先放入半帧残留分片，再收到 seqno=0 且带哨兵长度 0xFFFF_FFFF 的单片首片，应清空残留并按 Q0.l() 输出
        XCTAssertNil(
            reassembler.ingest(
                makePacket(
                    sequenceNumber: 0,
                    dataFlag: 0x01,
                    pts: 100,
                    totalDataSize: 10,
                    payload: Data([0x01, 0x02, 0x03])
                )
            )
        )
        XCTAssertTrue(reassembler.isAssemblingFrame)

        let jpeg = Data([0xFF, 0xD8, 0x31, 0x32, 0x33, 0xFF, 0xD9])
        let receivedAt = Date(timeIntervalSince1970: 1_700_000_123)
        for flag: UInt8 in [0x01, 0x03] {
            let extraMiddle = Data([0xAA, 0xBB])
            let packet = makePacket(
                overrideTotalSize: UInt16(32 + 11 + jpeg.count),
                sequenceNumber: 0,
                dataFlag: flag,
                pts: 0x8000_0001 + UInt32(flag),
                totalDataSize: 0xFFFF_FFFF,
                dataOffset: 0x1234_5678, // 验证 Q0.l() 不依赖 dataoffset
                exHeaderSize: 11,
                rotateByte: 6,
                payload: extraMiddle + jpeg
            )
            // 使用非零 startIndex 切片验证提取安全性
            let sliced = (Data([0xDE, 0xAD]) + packet)[2...]
            let frame = try XCTUnwrap(reassembler.ingest(sliced, receivedAt: receivedAt))
            XCTAssertEqual(frame.streamID, streamID)
            XCTAssertEqual(frame.jpegData, jpeg)
            XCTAssertEqual(frame.pts, 0x8000_0001 + UInt32(flag))
            XCTAssertEqual(frame.orientation, .right)
            XCTAssertEqual(frame.rawRotate, 6)
            XCTAssertEqual(frame.receivedAt, receivedAt)
            XCTAssertFalse(reassembler.isAssemblingFrame)
            XCTAssertEqual(reassembler.bufferedByteCount, 0)
        }

        // 空载荷单片首片应返回 nil 并保持空闲状态
        let emptySentinel = makePacket(
            sequenceNumber: 0,
            dataFlag: 0x01,
            pts: 500,
            totalDataSize: 0xFFFF_FFFF,
            payload: Data()
        )
        XCTAssertNil(reassembler.ingest(emptySentinel))
        XCTAssertFalse(reassembler.isAssemblingFrame)
        XCTAssertEqual(reassembler.bufferedByteCount, 0)
    }

    // MARK: - 分片重组（首片 / 乱序 / 丢包 / 重复包 / 无符号 pts / Q0.l & Q0.m）

    func testReassemblerRejectsNonFirstPacketsWhenIdle() {
        var reassembler = LumixLiveViewReassembler()

        // seqno != 0
        XCTAssertNil(
            reassembler.ingest(
                makePacket(sequenceNumber: 1, dataFlag: 0x01, pts: 10, totalDataSize: 8, payload: Data([1, 2]))
            )
        )
        // seqno == 0 但 (dataflag & 1) == 0
        XCTAssertNil(
            reassembler.ingest(
                makePacket(sequenceNumber: 0, dataFlag: 0x00, pts: 10, totalDataSize: 2, payload: Data([1, 2]))
            )
        )
        XCTAssertNil(
            reassembler.ingest(
                makePacket(sequenceNumber: 0, dataFlag: 0x02, pts: 10, totalDataSize: 2, payload: Data([1, 2]))
            )
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)
    }

    func testReassemblerHandlesUnsignedPTSZeroAndHighBit() throws {
        var reassembler = LumixLiveViewReassembler()

        for ptsValue: UInt32 in [0, 0x8000_0000, 0xFFFF_FFFE, 0xFFFF_FFFF] {
            let chunk0 = Data([0xFF, 0xD8, 0x10])
            let chunk1 = Data([0x20, 0x30])
            let chunk2 = Data([0x40, 0xFF, 0xD9])
            let total = UInt32(chunk0.count + chunk1.count + chunk2.count)

            let p0 = makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: ptsValue, totalDataSize: total, payload: chunk0)
            let p1 = makePacket(sequenceNumber: 1, dataFlag: 0x01, pts: ptsValue, totalDataSize: total, payload: chunk1)
            let p2 = makePacket(
                sequenceNumber: 2,
                dataFlag: 0x02,
                pts: ptsValue,
                totalDataSize: total,
                dataOffset: 0xCAFE_BABE,
                exHeaderSize: 11,
                rotateByte: 6,
                payload: chunk2
            )

            // 用非零 startIndex 切片喂入，验证全程不假设 startIndex == 0
            let s0 = (Data([0xAA]) + p0)[1...]
            let s1 = (Data([0xBB, 0xCC]) + p1)[2...]
            let s2 = (Data([0xDD, 0xEE, 0xFF]) + p2)[3...]

            XCTAssertNil(reassembler.ingest(s0))
            XCTAssertNil(reassembler.ingest(s1))
            let frame = try XCTUnwrap(reassembler.ingest(s2))
            XCTAssertEqual(frame.pts, ptsValue)
            XCTAssertEqual(frame.jpegData, chunk0 + chunk1 + chunk2)
            XCTAssertEqual(frame.orientation, .right)
            XCTAssertEqual(frame.rawRotate, 6)
            XCTAssertFalse(reassembler.isAssemblingFrame)
        }
    }

    func testReassemblerResetsToWaitingFirstOnPacketLossOutOfOrderDuplicateAndPTSChange() throws {
        var reassembler = LumixLiveViewReassembler()

        // 1. 丢包（seq 0 -> seq 2）
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 1, totalDataSize: 6, payload: Data([1, 2])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 2, dataFlag: 0x02, pts: 1, totalDataSize: 6, payload: Data([5, 6])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)

        // 2. 重复包（seq 0 -> seq 0）
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 2, totalDataSize: 4, payload: Data([1, 2])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 2, totalDataSize: 4, payload: Data([1, 2])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)

        // 3. 乱序（seq 0 -> seq 1 -> seq 0）
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 3, totalDataSize: 6, payload: Data([1, 2])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 1, dataFlag: 0x01, pts: 3, totalDataSize: 6, payload: Data([3, 4])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 3, totalDataSize: 6, payload: Data([1, 2])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)

        // 4. pts 切换时清空并回到「等首片」（不从新帧首片直接续拼，对齐 RemoteShootingActivity.java:735-739）
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 100, totalDataSize: 4, payload: Data([1, 2])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 200, totalDataSize: 4, payload: Data([9, 9])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)
        // pts=200 的续片不会被接收
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 1, dataFlag: 0x02, pts: 200, totalDataSize: 4, payload: Data([8, 8])))
        )

        // 5. 回到等首片后，下一完整帧可正常恢复
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 300, totalDataSize: 4, payload: Data([0xFF, 0xD8])))
        )
        let recovered = try XCTUnwrap(
            reassembler.ingest(makePacket(sequenceNumber: 1, dataFlag: 0x02, pts: 300, totalDataSize: 4, payload: Data([0xFF, 0xD9])))
        )
        XCTAssertEqual(recovered.pts, 300)
        XCTAssertEqual(recovered.jpegData, Data([0xFF, 0xD8, 0xFF, 0xD9]))
    }

    func testReassemblerUsesQ0lForSingleAndQ0mWithSumCheckForMultiFragment() throws {
        // 1. Q0.l()：当报文长度大于 totalsize 时，仍按 totalsize - 32 - exheadersize 从包尾截取
        let tailPayload = Data([0xFF, 0xD8, 0x55, 0x66, 0xFF, 0xD9])
        let extraMiddleBytes = Data([0x99, 0x88, 0x77])
        let singlePacket = makePacket(
            overrideTotalSize: UInt16(32 + 4 + tailPayload.count),
            sequenceNumber: 0xFFFF_FFFF,
            dataFlag: 0x00,
            pts: 55,
            totalDataSize: 0xFFFF_FFFF,
            dataOffset: 12345,
            exHeaderSize: 4,
            payload: extraMiddleBytes + tailPayload
        )
        let singleHeader = try XCTUnwrap(LumixLiveViewPacketHeader.parse(singlePacket))
        XCTAssertEqual(singleHeader.payloadLength, tailPayload.count)
        XCTAssertEqual(
            LumixLiveViewReassembler.extractSinglePacketPayload(from: singlePacket, header: singleHeader),
            tailPayload
        )

        // 2. Q0.m()：多片重组总长 > UInt16.max（70_000 字节），末片 totalsize 仅代表末片长度，
        // 完整帧必须按 4 字节 totaldatasize（Q0.m）截取并校验 Σ 分片载荷 == totaldatasize。
        let chunkSize = 1400
        let totalBytes = 70_000 // > 65535，2 字节 totalsize 无法表示
        let fullImage = Data((0..<totalBytes).map { UInt8($0 & 0xFF) })
        let fragmentCount = totalBytes / chunkSize
        XCTAssertEqual(fragmentCount * chunkSize, totalBytes)

        var reassembler = LumixLiveViewReassembler()
        var output: LiveViewFrame?
        for index in 0..<fragmentCount {
            let start = index * chunkSize
            let chunk = fullImage[start..<(start + chunkSize)]
            let isLast = (index == fragmentCount - 1)
            let packet = makePacket(
                sequenceNumber: UInt32(index),
                dataFlag: isLast ? 0x02 : 0x01,
                pts: 999,
                totalDataSize: UInt32(totalBytes),
                dataOffset: 0xFFFF_0000, // 干扰值，验证不依赖 dataoffset
                exHeaderSize: 11,
                rotateByte: isLast ? 3 : 1,
                payload: Data(chunk)
            )
            let maybeFrame = reassembler.ingest(packet)
            if isLast {
                output = maybeFrame
            } else {
                XCTAssertNil(maybeFrame)
            }
        }

        let frame = try XCTUnwrap(output)
        XCTAssertEqual(frame.jpegData.count, totalBytes)
        XCTAssertEqual(frame.jpegData, fullImage)
        XCTAssertEqual(frame.orientation, .down)
        XCTAssertEqual(frame.rawRotate, 3)

        // 直接验证仅用于测试与语义对照的 Q0.m() 静态提取方法在非零 startIndex 切片下同样精确取尾
        let fakeReassembled = Data([0xAA, 0xBB]) + Data(repeating: 0x00, count: 43) + fullImage
        let slicedReassembled = fakeReassembled[2...]
        XCTAssertEqual(
            LumixLiveViewReassembler.extractReassembledPayload(from: slicedReassembled, totalDataSize: UInt32(totalBytes)),
            fullImage
        )
        XCTAssertNil(
            LumixLiveViewReassembler.extractReassembledPayload(from: slicedReassembled, totalDataSize: 0xFFFF_FFFF)
        )

        // 3. Σ 分片载荷 != totaldatasize 必须丢弃并复位
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 1000, totalDataSize: 10, payload: Data([1, 2, 3])))
        )
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 1, dataFlag: 0x02, pts: 1000, totalDataSize: 10, payload: Data([4, 5, 6])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)

        // 4. 多片尾片 totaldatasize == 0xFFFF_FFFF 仍必须拒绝（首片为正常多片分片，仅尾片异常携带哨兵值）
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 1001, totalDataSize: 4, payload: Data([1, 2])))
        )
        XCTAssertTrue(reassembler.isAssemblingFrame)
        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 1, dataFlag: 0x02, pts: 1001, totalDataSize: 0xFFFF_FFFF, payload: Data([3, 4])))
        )
        XCTAssertFalse(reassembler.isAssemblingFrame)
    }

    func testReassemblerResetUpdatesStreamIDAndClearsPendingState() throws {
        let streamA = UUID()
        let streamB = UUID()
        var reassembler = LumixLiveViewReassembler(streamID: streamA)

        XCTAssertNil(
            reassembler.ingest(makePacket(sequenceNumber: 0, dataFlag: 0x01, pts: 1, totalDataSize: 4, payload: Data([1, 2])))
        )
        XCTAssertTrue(reassembler.isAssemblingFrame)

        reassembler.reset(streamID: streamB)
        XCTAssertFalse(reassembler.isAssemblingFrame)
        XCTAssertEqual(reassembler.streamID, streamB)

        let frame = try XCTUnwrap(
            reassembler.ingest(
                makePacket(sequenceNumber: 0xFFFF_FFFF, dataFlag: 0x00, pts: 2, totalDataSize: 0xFFFF_FFFF, payload: Data([0xFF, 0xD8, 0xFF, 0xD9]))
            )
        )
        XCTAssertEqual(frame.streamID, streamB)
    }

    // MARK: - Q0.rotate 映射

    func testRotateOrientationMappingMatchesLumixLabY0() {
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 3), .down)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 6), .right)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 8), .left)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 1), .up)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 0), .up)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: 99), .up)
        XCTAssertEqual(LiveViewFrameOrientation(lumixRotateCode: nil), .up)

        // exheadersize < 11 时扩展区不含 rotate 字段，rawRotate 为 nil，朝向默认 .up
        let noRotatePacket = makePacket(
            sequenceNumber: 0xFFFF_FFFF,
            dataFlag: 0x00,
            pts: 1,
            totalDataSize: 0xFFFF_FFFF,
            exHeaderSize: 10,
            payload: Data([0xFF, 0xD8, 0xFF, 0xD9])
        )
        let parsed = LumixLiveViewPacketHeader.parse(noRotatePacket)
        XCTAssertNil(parsed?.rawRotate)
        XCTAssertEqual(parsed?.orientation, .up)
    }

    // MARK: - Pin SHA-256 校验

    func testPinVerifierSHA256MatchesNISTVectorsAndRejectsEmptyOrMismatch() {
        // FIPS 180-4 标准向量：""
        XCTAssertEqual(
            LumixLiveViewPinVerifier.pureSwiftSHA256(Data()),
            Data(hexString: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        )
        XCTAssertEqual(
            LumixLiveViewPinVerifier.sha256Fingerprint(of: Data()),
            Data(hexString: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        )

        // FIPS 180-4 标准向量："abc"
        let abc = Data("abc".utf8)
        let abcDigest = Data(hexString: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(LumixLiveViewPinVerifier.pureSwiftSHA256(abc), abcDigest)
        XCTAssertEqual(LumixLiveViewPinVerifier.sha256Fingerprint(of: abc), abcDigest)

        // FIPS 180-4 跨 64 字节边界多分组向量
        let twoBlock = Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        let twoBlockDigest = Data(hexString: "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(LumixLiveViewPinVerifier.pureSwiftSHA256(twoBlock), twoBlockDigest)
        XCTAssertEqual(LumixLiveViewPinVerifier.sha256Fingerprint(of: twoBlock), twoBlockDigest)

        // matches 正常匹配（含非零 startIndex 切片）
        let paddedCert = Data([0xAA, 0xBB]) + twoBlock + Data([0xCC])
        let certSlice = paddedCert[2..<(2 + twoBlock.count)]
        XCTAssertTrue(LumixLiveViewPinVerifier.matches(leafCertificateDER: certSlice, expectedFingerprint: twoBlockDigest))

        // 篡改单比特即拒绝
        var tamperedDigest = twoBlockDigest
        tamperedDigest[31] ^= 0x01
        XCTAssertFalse(LumixLiveViewPinVerifier.matches(leafCertificateDER: certSlice, expectedFingerprint: tamperedDigest))

        // 空证书、空指纹、非 32 字节指纹均返回 false
        XCTAssertFalse(LumixLiveViewPinVerifier.matches(leafCertificateDER: Data(), expectedFingerprint: LumixLiveViewPinVerifier.sha256Fingerprint(of: Data())))
        XCTAssertFalse(LumixLiveViewPinVerifier.matches(leafCertificateDER: abc, expectedFingerprint: Data()))
        XCTAssertFalse(LumixLiveViewPinVerifier.matches(leafCertificateDER: abc, expectedFingerprint: Data(repeating: 0, count: 31)))
        XCTAssertFalse(LumixLiveViewPinVerifier.matches(leafCertificateDER: abc, expectedFingerprint: Data(repeating: 0, count: 33)))
    }

    // MARK: - 端口分配器 1234...2048

    func testPortAllocatorEmits1235FirstAndWraps2048To1234() {
        var allocator = LiveViewPortAllocator()
        XCTAssertEqual(allocator.nextPort(), 1235)
        XCTAssertEqual(allocator.nextPort(), 1236)

        // 从 1237 推进到 2048（共 812 次）
        var lastPort: UInt16 = 1236
        for expected in UInt16(1237)...UInt16(2048) {
            lastPort = allocator.nextPort()
            XCTAssertEqual(lastPort, expected)
        }
        XCTAssertEqual(lastPort, 2048)

        // 到达 2048 后回绕为 1234 并立即发出 1234，再下一拍回到 1235
        XCTAssertEqual(allocator.nextPort(), 1234)
        XCTAssertEqual(allocator.nextPort(), 1235)

        // 越界初值应自动归一化到 1234，首次发出 1235
        var clamped = LiveViewPortAllocator(initialPort: 9999)
        XCTAssertEqual(clamped.nextPort(), 1235)
    }

    // MARK: - HTTPS 请求编码与严格响应解码

    func testStartStreamRequestEncodesUDPPortNumberKey() throws {
        let encoded = try JSONEncoder().encode(LiveViewStartStreamRequest(udpPortNumber: 1235))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["UDPPortNumber"] as? Int, 1235)
        XCTAssertEqual(object.count, 1)
    }

    func testResponseHeaderRequiresStrictResponseCode200AndAcceptsStringOrArrayMessages() throws {
        let decoder = JSONDecoder()

        // 实机 DC-S9 Messages 为 String
        let stringMsgJSON = Data(#"{"ResponseCode":200,"Messages":"ok"}"#.utf8)
        let stringHeader = try decoder.decode(LiveViewResponseHeader.self, from: stringMsgJSON)
        XCTAssertEqual(stringHeader.responseCode, 200)
        XCTAssertEqual(stringHeader.messages, ["ok"])
        XCTAssertTrue(stringHeader.isSuccess)

        // 空字符串 Messages 解为空数组
        let emptyStringJSON = Data(#"{"ResponseCode":200,"Messages":""}"#.utf8)
        let emptyStringHeader = try decoder.decode(LiveViewResponseHeader.self, from: emptyStringJSON)
        XCTAssertEqual(emptyStringHeader.messages, [])
        XCTAssertTrue(emptyStringHeader.isSuccess)

        // 数组形式 Messages 兼容
        let arrayMsgJSON = Data(#"{"ResponseCode":400,"Messages":["err_busy","retry"]}"#.utf8)
        let arrayHeader = try decoder.decode(LiveViewResponseHeader.self, from: arrayMsgJSON)
        XCTAssertEqual(arrayHeader.responseCode, 400)
        XCTAssertEqual(arrayHeader.messages, ["err_busy", "retry"])
        XCTAssertFalse(arrayHeader.isSuccess)

        // ResponseCode == 0 绝不算成功
        let zeroCodeJSON = Data(#"{"ResponseCode":0,"Messages":"ok"}"#.utf8)
        let zeroHeader = try decoder.decode(LiveViewResponseHeader.self, from: zeroCodeJSON)
        XCTAssertEqual(zeroHeader.responseCode, 0)
        XCTAssertFalse(zeroHeader.isSuccess)

        // 缺失 ResponseCode 直接解码失败
        let missingCodeJSON = Data(#"{"Messages":"ok"}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(LiveViewResponseHeader.self, from: missingCodeJSON))
    }

    func testStartAndStopStreamResponseDefaultResultToMinusOneAndRequireCode200() throws {
        let decoder = JSONDecoder()

        // 正常成功
        let ok = try decoder.decode(
            LiveViewStartStreamResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200,"Messages":""},"Data":{"Result":0}}"#.utf8)
        )
        XCTAssertEqual(ok.resultCode, 0)
        XCTAssertTrue(ok.isSuccess)

        // ResponseCode == 0 必失败（即便 Result == 0）
        let zeroHeader = try decoder.decode(
            LiveViewStartStreamResponse.self,
            from: Data(#"{"Header":{"ResponseCode":0},"Data":{"Result":0}}"#.utf8)
        )
        XCTAssertEqual(zeroHeader.resultCode, 0)
        XCTAssertFalse(zeroHeader.isSuccess)

        // Result 字段缺失默认为 -1，必失败
        let missingResult = try decoder.decode(
            LiveViewStartStreamResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{}}"#.utf8)
        )
        XCTAssertEqual(missingResult.resultCode, -1)
        XCTAssertFalse(missingResult.isSuccess)

        // Data 整个缺失默认为 -1，必失败
        let missingData = try decoder.decode(
            LiveViewStopStreamResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200}}"#.utf8)
        )
        XCTAssertEqual(missingData.resultCode, -1)
        XCTAssertFalse(missingData.isSuccess)

        // 非 0 错误码（如 3 = err_busy）
        let busy = try decoder.decode(
            LiveViewStopStreamResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{"Result":3}}"#.utf8)
        )
        XCTAssertEqual(busy.resultCode, 3)
        XCTAssertFalse(busy.isSuccess)
    }

    func testPortResponseValidatesCode200AndPortRangeStrictly() throws {
        let decoder = JSONDecoder()

        // 合法端口（边界 1、常规 49152、上界 65534）
        for valid in [1, 49152, 65534] {
            let json = Data("{\"Header\":{\"ResponseCode\":200},\"Data\":{\"LvPort\":\(valid)}}".utf8)
            let response = try decoder.decode(LiveViewPortResponse.self, from: json)
            XCTAssertEqual(response.validPort, UInt16(valid))
        }

        // 缺失 LvPort 无默认值
        let missingPort = try decoder.decode(
            LiveViewPortResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{}}"#.utf8)
        )
        XCTAssertNil(missingPort.data?.lvPort)
        XCTAssertNil(missingPort.validPort)

        // 越界端口（<= 0 或 >= 65535，特别验证 0 与 65535 严格拒绝）
        for invalid in [-1, 0, 65535, 70000] {
            let json = Data("{\"Header\":{\"ResponseCode\":200},\"Data\":{\"LvPort\":\(invalid)}}".utf8)
            let response = try decoder.decode(LiveViewPortResponse.self, from: json)
            XCTAssertNil(response.validPort, "端口 \(invalid) 不应被接受")
        }

        // ResponseCode == 0 时即便 LvPort 在区间内也必须判无效
        let zeroHeader = try decoder.decode(
            LiveViewPortResponse.self,
            from: Data(#"{"Header":{"ResponseCode":0},"Data":{"LvPort":50000}}"#.utf8)
        )
        XCTAssertNil(zeroHeader.validPort)

        // Header 缺失必无效
        let missingHeader = try decoder.decode(
            LiveViewPortResponse.self,
            from: Data(#"{"Data":{"LvPort":50000}}"#.utf8)
        )
        XCTAssertNil(missingHeader.validPort)

        // 显式携带非零 Result 必无效
        let failedResult = try decoder.decode(
            LiveViewPortResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{"LvPort":50000,"Result":12}}"#.utf8)
        )
        XCTAssertNil(failedResult.validPort)
    }

    func testCommandResponseRequiresCode200() throws {
        let decoder = JSONDecoder()

        let okNoData = try decoder.decode(
            LiveViewCommandResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200,"Messages":""}}"#.utf8)
        )
        XCTAssertTrue(okNoData.isSuccess)

        let okWithZeroResult = try decoder.decode(
            LiveViewCommandResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{"Result":0}}"#.utf8)
        )
        XCTAssertTrue(okWithZeroResult.isSuccess)

        let rejectedResult = try decoder.decode(
            LiveViewCommandResponse.self,
            from: Data(#"{"Header":{"ResponseCode":200},"Data":{"Result":3}}"#.utf8)
        )
        XCTAssertFalse(rejectedResult.isSuccess)

        let zeroCode = try decoder.decode(
            LiveViewCommandResponse.self,
            from: Data(#"{"Header":{"ResponseCode":0},"Data":{"Result":0}}"#.utf8)
        )
        XCTAssertFalse(zeroCode.isSuccess)

        let missingHeader = try decoder.decode(
            LiveViewCommandResponse.self,
            from: Data(#"{}"#.utf8)
        )
        XCTAssertFalse(missingHeader.isSuccess)
    }

    // MARK: - 状态模型与灰度开关

    func testStreamStateOwnsCameraSessionMatchesLifecycleContract() {
        XCTAssertFalse(LiveViewStreamState.idle.ownsCameraSession)
        XCTAssertFalse(LiveViewStreamState.waitingWiFi.ownsCameraSession)
        XCTAssertFalse(LiveViewStreamState.blockedByAlbumTransfer.ownsCameraSession)
        XCTAssertFalse(LiveViewStreamState.failed(.cameraOccupied).ownsCameraSession)

        XCTAssertTrue(LiveViewStreamState.startingStream.ownsCameraSession)
        XCTAssertTrue(LiveViewStreamState.requestingPort.ownsCameraSession)
        XCTAssertTrue(LiveViewStreamState.receiving.ownsCameraSession)
        XCTAssertTrue(LiveViewStreamState.stalled.ownsCameraSession)
        XCTAssertTrue(LiveViewStreamState.stopping.ownsCameraSession)
    }

    func testFeatureFlagDefaultsToFalseAndPersistsChanges() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: LiveViewFeature.defaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: LiveViewFeature.defaultsKey)
            } else {
                defaults.removeObject(forKey: LiveViewFeature.defaultsKey)
            }
        }

        defaults.removeObject(forKey: LiveViewFeature.defaultsKey)
        XCTAssertFalse(LiveViewFeature.isEnabled)

        LiveViewFeature.isEnabled = true
        XCTAssertTrue(LiveViewFeature.isEnabled)

        LiveViewFeature.isEnabled = false
        XCTAssertFalse(LiveViewFeature.isEnabled)
    }

    // MARK: - 测试构造辅助

    private func makePacket(
        overrideTotalSize: UInt16? = nil,
        version: UInt16 = 0x0001,
        sequenceNumber: UInt32,
        dataFlag: UInt8,
        sourceID: Data = Data([0, 0, 0, 0, 0, 0]),
        sourceSubID: UInt8 = 0,
        dataType: UInt8 = 0,
        reserved1: UInt8 = 0,
        pts: UInt32,
        totalDataSize: UInt32,
        dataOffset: UInt32 = 0,
        exHeaderSize: UInt16 = 0,
        rotateByte: UInt8? = nil,
        payload: Data
    ) -> Data {
        let computedTotal = overrideTotalSize ?? UInt16(32 + Int(exHeaderSize) + payload.count)
        var data = Data(capacity: 32 + Int(exHeaderSize) + payload.count)
        data.appendBigEndian(computedTotal)
        data.appendBigEndian(version)
        data.appendBigEndian(sequenceNumber)
        data.append(dataFlag)
        if sourceID.count == 6 {
            data.append(sourceID)
        } else {
            data.append(contentsOf: [0, 0, 0, 0, 0, 0])
        }
        data.append(sourceSubID)
        data.append(dataType)
        data.append(reserved1)
        data.appendBigEndian(pts)
        data.appendBigEndian(totalDataSize)
        data.appendBigEndian(dataOffset)
        data.appendBigEndian(exHeaderSize)

        var ext = Data(repeating: 0, count: Int(exHeaderSize))
        if let rotateByte, Int(exHeaderSize) >= LumixLiveViewPacketHeader.minimumExtensionSizeForRotate {
            ext[LumixLiveViewPacketHeader.rotateExtensionOffset] = rotateByte
        }
        data.append(ext)
        data.append(payload)
        return data
    }

    #if os(Linux)
    static var allTests: [(String, (LumixLiveViewTests) -> () throws -> Void)] {
        [
            ("testPacketHeaderDecodesBigEndianFieldsAndRotate", testPacketHeaderDecodesBigEndianFieldsAndRotate),
            ("testPacketHeaderAndReassemblerRespectNonZeroSliceStartIndex", testPacketHeaderAndReassemblerRespectNonZeroSliceStartIndex),
            ("testPacketHeaderRejectsOutOfBoundsAndMalformedPackets", testPacketHeaderRejectsOutOfBoundsAndMalformedPackets),
            ("testPassThroughOutputsFrameDirectlyAndClearsPendingFragments", testPassThroughOutputsFrameDirectlyAndClearsPendingFragments),
            ("testInvalidPassThroughWithNonZeroDataFlagResetsBuffer", testInvalidPassThroughWithNonZeroDataFlagResetsBuffer),
            ("testSinglePacketFirstFragmentWithSentinelTotalDataSizeOutputsViaQ0l", testSinglePacketFirstFragmentWithSentinelTotalDataSizeOutputsViaQ0l),
            ("testReassemblerRejectsNonFirstPacketsWhenIdle", testReassemblerRejectsNonFirstPacketsWhenIdle),
            ("testReassemblerHandlesUnsignedPTSZeroAndHighBit", testReassemblerHandlesUnsignedPTSZeroAndHighBit),
            ("testReassemblerResetsToWaitingFirstOnPacketLossOutOfOrderDuplicateAndPTSChange", testReassemblerResetsToWaitingFirstOnPacketLossOutOfOrderDuplicateAndPTSChange),
            ("testReassemblerUsesQ0lForSingleAndQ0mWithSumCheckForMultiFragment", testReassemblerUsesQ0lForSingleAndQ0mWithSumCheckForMultiFragment),
            ("testReassemblerResetUpdatesStreamIDAndClearsPendingState", testReassemblerResetUpdatesStreamIDAndClearsPendingState),
            ("testRotateOrientationMappingMatchesLumixLabY0", testRotateOrientationMappingMatchesLumixLabY0),
            ("testPinVerifierSHA256MatchesNISTVectorsAndRejectsEmptyOrMismatch", testPinVerifierSHA256MatchesNISTVectorsAndRejectsEmptyOrMismatch),
            ("testPortAllocatorEmits1235FirstAndWraps2048To1234", testPortAllocatorEmits1235FirstAndWraps2048To1234),
            ("testStartStreamRequestEncodesUDPPortNumberKey", testStartStreamRequestEncodesUDPPortNumberKey),
            ("testResponseHeaderRequiresStrictResponseCode200AndAcceptsStringOrArrayMessages", testResponseHeaderRequiresStrictResponseCode200AndAcceptsStringOrArrayMessages),
            ("testStartAndStopStreamResponseDefaultResultToMinusOneAndRequireCode200", testStartAndStopStreamResponseDefaultResultToMinusOneAndRequireCode200),
            ("testPortResponseValidatesCode200AndPortRangeStrictly", testPortResponseValidatesCode200AndPortRangeStrictly),
            ("testCommandResponseRequiresCode200", testCommandResponseRequiresCode200),
            ("testStreamStateOwnsCameraSessionMatchesLifecycleContract", testStreamStateOwnsCameraSessionMatchesLifecycleContract),
            ("testFeatureFlagDefaultsToFalseAndPersistsChanges", testFeatureFlagDefaultsToFalseAndPersistsChanges),
        ]
    }
    #endif
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    init(hexString: String) {
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            let byte = UInt8(hexString[index..<next], radix: 16)!
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
