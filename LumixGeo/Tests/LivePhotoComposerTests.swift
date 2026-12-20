import AVFoundation
import CoreVideo
import Foundation
import Photos
import XCTest
@testable import LumixGeo

final class LivePhotoComposerTests: XCTestCase {
    func testDefaultSelectionUsesAtMostThreeSeconds() {
        let selection = LivePhotoSelection(sourceDuration: 10)

        XCTAssertEqual(selection.start, 0, accuracy: 0.0001)
        XCTAssertEqual(selection.end, 3, accuracy: 0.0001)
        XCTAssertEqual(selection.duration, 3, accuracy: 0.0001)
        XCTAssertEqual(selection.cover, 1.5, accuracy: 0.0001)
    }

    func testShortVideoDoesNotExpandToThreeSeconds() {
        let selection = LivePhotoSelection(sourceDuration: 1.2)

        XCTAssertEqual(selection.start, 0, accuracy: 0.0001)
        XCTAssertEqual(selection.end, 1.2, accuracy: 0.0001)
        XCTAssertEqual(selection.duration, 1.2, accuracy: 0.0001)
    }

    func testMovingStartPastEndUsesLargestValidWindow() {
        let initial = LivePhotoSelection(sourceDuration: 10)
        let moved = initial.updatingStart(8)

        XCTAssertEqual(moved.start, 8, accuracy: 0.0001)
        XCTAssertEqual(moved.end, 10, accuracy: 0.0001)
        XCTAssertEqual(moved.duration, 2, accuracy: 0.0001)
    }

    func testMovingStartKeepsEndWhenStillValid() {
        let initial = LivePhotoSelection(
            sourceDuration: 10,
            start: 4,
            end: 7,
            cover: 5
        )
        let moved = initial.updatingStart(5)

        XCTAssertEqual(moved.start, 5, accuracy: 0.0001)
        XCTAssertEqual(moved.end, 7, accuracy: 0.0001)
        XCTAssertEqual(moved.duration, 2, accuracy: 0.0001)
    }

    func testStartClampsAtEndOfVideo() {
        let selection = LivePhotoSelection(sourceDuration: 10)
            .updatingStart(99)

        XCTAssertEqual(selection.start, 9.5, accuracy: 0.0001)
        XCTAssertEqual(selection.end, 10, accuracy: 0.0001)
        XCTAssertEqual(selection.duration, 0.5, accuracy: 0.0001)
    }

    func testEndCannotExceedThreeSecondWindow() {
        let selection = LivePhotoSelection(sourceDuration: 20)
            .updatingEnd(12)

        XCTAssertEqual(selection.start, 0, accuracy: 0.0001)
        XCTAssertEqual(selection.end, 3, accuracy: 0.0001)
        XCTAssertEqual(selection.duration, 3, accuracy: 0.0001)
    }

    func testEndCannotMoveBeforeMinimumSpan() {
        let initial = LivePhotoSelection(
            sourceDuration: 20,
            start: 5,
            end: 8,
            cover: 6
        )
        let moved = initial.updatingEnd(4)

        XCTAssertEqual(moved.start, 5, accuracy: 0.0001)
        XCTAssertEqual(moved.end, 5.5, accuracy: 0.0001)
        XCTAssertEqual(moved.cover, 5.5, accuracy: 0.0001)
    }

    func testCoverIsClampedIntoSelectedSegment() {
        let initial = LivePhotoSelection(
            sourceDuration: 10,
            start: 4,
            end: 7,
            cover: 5.5
        )

        XCTAssertEqual(initial.updatingCover(99).cover, 7, accuracy: 0.0001)
        XCTAssertEqual(initial.updatingCover(-10).cover, 4, accuracy: 0.0001)
    }

    func testCoverOffsetIsRelativeToTrimmedClip() {
        let selection = LivePhotoSelection(
            sourceDuration: 10,
            start: 4,
            end: 7,
            cover: 5.25
        )

        XCTAssertEqual(selection.coverOffset, 1.25, accuracy: 0.0001)
    }

    func testCoverOffsetLeavesSafetyMarginAtClipEnd() {
        let selection = LivePhotoSelection(
            sourceDuration: 10,
            start: 4,
            end: 7,
            cover: 7
        )

        XCTAssertLessThanOrEqual(selection.coverOffset, 3 - (1.0 / 30.0) + 0.0001)
        XCTAssertGreaterThan(selection.coverOffset, 2.9)
    }

    func testNonFiniteDurationProducesUnusableSelection() {
        let selection = LivePhotoSelection(sourceDuration: .nan)

        XCTAssertFalse(selection.isUsable)
        XCTAssertEqual(selection.duration, 0, accuracy: 0.0001)
    }

    func testTrimmingStartClampsAtEndMinusMinimumSpanAndSlidesPastThreeSeconds() {
        let initial = LivePhotoSelection(
            sourceDuration: 10,
            start: 3,
            end: 6,
            cover: 4.5
        )

        let shortened = initial.trimmingStart(4.2)
        XCTAssertEqual(shortened.start, 4.2, accuracy: 0.0001)
        XCTAssertEqual(shortened.end, 6.0, accuracy: 0.0001)

        let clamped = initial.trimmingStart(5.9)
        XCTAssertEqual(clamped.start, 5.5, accuracy: 0.0001)
        XCTAssertEqual(clamped.end, 6.0, accuracy: 0.0001)
        XCTAssertEqual(clamped.cover, 5.5, accuracy: 0.0001)

        let slidLeft = initial.trimmingStart(1.0)
        XCTAssertEqual(slidLeft.start, 1.0, accuracy: 0.0001)
        XCTAssertEqual(slidLeft.end, 4.0, accuracy: 0.0001)
        XCTAssertEqual(slidLeft.cover, 4.0, accuracy: 0.0001)
    }

    func testTrimmingEndClampsAtStartPlusMinimumSpanAndSlidesPastThreeSeconds() {
        let initial = LivePhotoSelection(
            sourceDuration: 10,
            start: 2,
            end: 5,
            cover: 3.5
        )

        let shortened = initial.trimmingEnd(3.5)
        XCTAssertEqual(shortened.start, 2.0, accuracy: 0.0001)
        XCTAssertEqual(shortened.end, 3.5, accuracy: 0.0001)

        let clamped = initial.trimmingEnd(2.1)
        XCTAssertEqual(clamped.start, 2.0, accuracy: 0.0001)
        XCTAssertEqual(clamped.end, 2.5, accuracy: 0.0001)
        XCTAssertEqual(clamped.cover, 2.5, accuracy: 0.0001)

        let slidRight = initial.trimmingEnd(7.5)
        XCTAssertEqual(slidRight.start, 4.5, accuracy: 0.0001)
        XCTAssertEqual(slidRight.end, 7.5, accuracy: 0.0001)
        XCTAssertEqual(slidRight.cover, 4.5, accuracy: 0.0001)
    }

    func testMovingWindowPreservesDurationAndTargetsTappedCoverFrame() {
        let initial = LivePhotoSelection(
            sourceDuration: 10,
            start: 0,
            end: 2,
            cover: 1
        )

        let movedMiddle = initial.movingWindow(centeredAt: 6.2)
        XCTAssertEqual(movedMiddle.start, 5.2, accuracy: 0.0001)
        XCTAssertEqual(movedMiddle.end, 7.2, accuracy: 0.0001)
        XCTAssertEqual(movedMiddle.cover, 6.2, accuracy: 0.0001)

        let movedTail = initial.movingWindow(centeredAt: 9.6)
        XCTAssertEqual(movedTail.start, 8.0, accuracy: 0.0001)
        XCTAssertEqual(movedTail.end, 10.0, accuracy: 0.0001)
        XCTAssertEqual(movedTail.cover, 9.6, accuracy: 0.0001)
    }

    /// 完整走一遍 AVAssetExportSession + AVAssetWriter 元数据封装。
    /// 这条用例的价值不是像素结果，而是让模拟器直接暴露 AVFoundation
    /// 在错误 metadata item / format hint 下抛出的 Objective-C 异常。
    func testPrepareBuildsValidatedLivePhotoPair() async throws {
        let sourceURL = try await makeTestVideo()
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
        }

        let composer = LivePhotoComposer()
        defer {
            composer.cleanup()
        }

        let info = try await LivePhotoComposer.videoInfo(for: sourceURL)
        XCTAssertEqual(info.duration, 1.2, accuracy: 0.08)

        let selection = LivePhotoSelection(
            sourceDuration: info.duration,
            start: 0.1,
            end: 1.0,
            cover: 0.5
        )
        let prepared = try await composer.prepare(
            sourceURL: sourceURL,
            selection: selection
        ) { _ in }

        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.imageURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.videoURL.path))
        XCTAssertEqual(prepared.duration, 0.9, accuracy: 0.08)
        XCTAssertEqual(prepared.coverOffset, 0.4, accuracy: 0.05)

        let livePhoto = try await composer.makeLivePhoto(from: prepared)
        XCTAssertNotNil(livePhoto)
    }

    func testPrepareKeepsOrOmitsSourceAudioTrack() async throws {
        let videoURL = try await makeTestVideo()
        let audioURL = try makeTestAudio(duration: 1.2)
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LivePhotoComposerTests-\(UUID().uuidString)-audio.mov")
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: audioURL)
            try? FileManager.default.removeItem(at: sourceURL)
        }

        _ = try await muxTestAudio(
            videoURL: videoURL,
            audioURL: audioURL,
            to: sourceURL
        )
        let sourceAudioTracks = try await AVURLAsset(url: sourceURL)
            .loadTracks(withMediaType: .audio)
        XCTAssertEqual(sourceAudioTracks.count, 1)

        let selection = LivePhotoSelection(
            sourceDuration: 1.2,
            start: 0,
            end: 1,
            cover: 0.5
        )

        let audibleComposer = LivePhotoComposer()
        defer {
            audibleComposer.cleanup()
        }
        let audible = try await audibleComposer.prepare(
            sourceURL: sourceURL,
            selection: selection,
            includeAudio: true
        ) { _ in }
        let audibleTracks = try await AVURLAsset(url: audible.videoURL)
            .loadTracks(withMediaType: .audio)
        XCTAssertEqual(audibleTracks.count, 1)

        let mutedComposer = LivePhotoComposer()
        defer {
            mutedComposer.cleanup()
        }
        let muted = try await mutedComposer.prepare(
            sourceURL: sourceURL,
            selection: selection,
            includeAudio: false
        ) { _ in }
        let mutedTracks = try await AVURLAsset(url: muted.videoURL)
            .loadTracks(withMediaType: .audio)
        XCTAssertTrue(mutedTracks.isEmpty)
    }

    private func makeTestAudio(duration: TimeInterval) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LivePhotoComposerTests-\(UUID().uuidString).caf")
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: 44_100,
            channels: 1
        ) else {
            throw LivePhotoComposerError.videoWriteFailed("测试音频格式创建失败。")
        }
        let frameCount = AVAudioFrameCount(duration * format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ) else {
            throw LivePhotoComposerError.videoWriteFailed("测试音频缓冲创建失败。")
        }
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            for frame in 0..<Int(frameCount) {
                channel[frame] = 0.1
            }
        }

        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: format.settings
            )
            try file.write(from: buffer)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func muxTestAudio(
        videoURL: URL,
        audioURL: URL,
        to outputURL: URL
    ) async throws -> URL {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        let composition = AVMutableComposition()
        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        guard let sourceVideoTrack = try await videoAsset
            .loadTracks(withMediaType: .video)
            .first,
              let sourceAudioTrack = try await audioAsset
            .loadTracks(withMediaType: .audio)
            .first,
              let compositionVideoTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
              ),
              let compositionAudioTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
              ) else {
            throw LivePhotoComposerError.videoWriteFailed("测试音视频合成轨道创建失败。")
        }

        try compositionVideoTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: videoDuration),
            of: sourceVideoTrack,
            at: .zero
        )
        try compositionAudioTrack.insertTimeRange(
            CMTimeRange(
                start: .zero,
                duration: CMTimeMinimum(videoDuration, audioDuration)
            ),
            of: sourceAudioTrack,
            at: .zero
        )
        compositionVideoTrack.preferredTransform = try await sourceVideoTrack
            .load(.preferredTransform)

        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw LivePhotoComposerError.videoWriteFailed("测试音视频导出会话创建失败。")
        }
        try? FileManager.default.removeItem(at: outputURL)
        session.outputURL = outputURL
        session.outputFileType = .mov
        session.shouldOptimizeForNetworkUse = false
        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw LivePhotoComposerError.videoWriteFailed(
                session.error?.localizedDescription ?? "测试音视频导出失败。"
            )
        }
        return outputURL
    }

    private func makeTestVideo() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LivePhotoComposerTests-\(UUID().uuidString).mov")
        var didFinish = false
        defer {
            if !didFinish {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let width = 320
        let height = 240
        let frameRate: Int32 = 30
        let frameCount = 36

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        guard writer.canAdd(input) else {
            throw LivePhotoComposerError.videoWriteFailed("测试视频轨道无法写入。")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? LivePhotoComposerError.videoWriteFailed("测试视频写入无法开始。")
        }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw writer.error ?? LivePhotoComposerError.videoWriteFailed("测试视频写入中断。")
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard let pool = adaptor.pixelBufferPool else {
                throw LivePhotoComposerError.videoWriteFailed("测试视频缺少像素缓冲池。")
            }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else {
                throw LivePhotoComposerError.videoWriteFailed("测试视频像素缓冲创建失败。")
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let byteCount = CVPixelBufferGetBytesPerRow(pixelBuffer)
                    * CVPixelBufferGetHeight(pixelBuffer)
                _ = memset(baseAddress, 0x80, byteCount)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let presentationTime = CMTime(
                value: CMTimeValue(frame),
                timescale: frameRate
            )
            guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                throw writer.error ?? LivePhotoComposerError.videoWriteFailed("测试视频帧写入失败。")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? LivePhotoComposerError.videoWriteFailed("测试视频写入未完成。")
        }
        didFinish = true
        return url
    }
}
