import Foundation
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
}
