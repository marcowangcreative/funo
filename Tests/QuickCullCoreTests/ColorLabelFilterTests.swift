import XCTest
@testable import QuickCullCore

final class ColorLabelFilterTests: XCTestCase {

    private let red = 1
    private let yellow = 2
    private let green = 3
    private let blue = 4
    private let purple = 5

    func testDefaultShowsEveryClassIncludingUnlabeled() {
        let filter = ColorLabelFilter.State.showAll
        XCTAssertFalse(filter.hidesAnything)
        XCTAssertTrue(filter.showsUnlabeled)
        for label in 0...5 {
            XCTAssertTrue(filter.shows(label: label), "label \(label) should show by default")
        }
        XCTAssertEqual(filter.hiddenLabels, [])
    }

    func testOutOfRangeLabelsFollowTheNoColorBox() {
        var filter = ColorLabelFilter.State.showAll
        XCTAssertTrue(filter.shows(label: -1))
        XCTAssertTrue(filter.shows(label: 6))
        filter = filter.toggling(ColorLabelFilter.unlabeled)
        XCTAssertFalse(filter.shows(label: 0))
        XCTAssertFalse(filter.shows(label: 99))
        XCTAssertTrue(filter.shows(label: red))
    }

    func testNoColorBoxHidesOnlyUnlabeledPhotos() {
        let filter = ColorLabelFilter.State.showAll.toggling(ColorLabelFilter.unlabeled)
        XCTAssertTrue(filter.hidesAnything)
        XCTAssertFalse(filter.showsUnlabeled)
        XCTAssertFalse(filter.shows(label: 0))
        for label in 1...5 {
            XCTAssertTrue(filter.shows(label: label))
        }
        XCTAssertEqual(filter.hiddenLabels, [0])
    }

    func testEachColorTogglesIndependentlyOfNoColor() {
        let filter = ColorLabelFilter.State.showAll.toggling(red)
        XCTAssertFalse(filter.shows(label: red))
        XCTAssertTrue(filter.shows(label: yellow))
        XCTAssertTrue(filter.shows(label: green))
        XCTAssertTrue(filter.shows(label: blue))
        XCTAssertTrue(filter.shows(label: purple))
        XCTAssertTrue(filter.shows(label: 0), "unlabeled photos stay until the no-color box is off")
    }

    func testNoColorCombinesWithColorBoxes() {
        // Red off, no-color off: a photo shows only when its own box is on.
        let filter = ColorLabelFilter.State.showAll
            .toggling(red)
            .toggling(ColorLabelFilter.unlabeled)
        XCTAssertFalse(filter.shows(label: 0))
        XCTAssertFalse(filter.shows(label: red))
        XCTAssertTrue(filter.shows(label: yellow))
        XCTAssertTrue(filter.shows(label: purple))
        XCTAssertEqual(filter.hiddenLabels, [0, red])
    }

    func testTogglingTwiceReturnsToShowAll() {
        let once = ColorLabelFilter.State.showAll.toggling(green)
        let twice = once.toggling(green)
        XCTAssertEqual(twice, .showAll)
        XCTAssertFalse(twice.hidesAnything)
    }

    func testUnknownLabelDoesNotChangeState() {
        let filter = ColorLabelFilter.State.showAll.toggling(7)
        XCTAssertEqual(filter, .showAll)
    }

    func testAllBoxesOffHidesEverything() {
        var filter = ColorLabelFilter.State.showAll
        for label in ColorLabelFilter.allClasses {
            filter = filter.toggling(label)
        }
        XCTAssertTrue(filter.shown.isEmpty)
        for label in 0...5 {
            XCTAssertFalse(filter.shows(label: label))
        }
    }

    func testHiddenLabelsRoundTrip() {
        let filter = ColorLabelFilter.State.showAll
            .toggling(0)
            .toggling(blue)
        let restored = ColorLabelFilter.State(hiddenLabels: filter.hiddenLabels)
        XCTAssertEqual(restored, filter)
        XCTAssertEqual(ColorLabelFilter.State(hiddenLabels: []).hiddenLabels, [])
        XCTAssertEqual(ColorLabelFilter.State(hiddenLabels: [0, 4, 99]), filter)
    }

    func testContinuedSelectionStaysOnAPhotoThatRemainsVisible() {
        let order = ["a", "b", "c", "d"]
        let visible: Set<String> = ["a", "c", "d"]
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: order, focusID: "c", isStillVisible: visible.contains)
        XCTAssertEqual(focus, "c")
    }

    func testContinuedSelectionMovesToTheNextVisiblePhotoNotTheStart() {
        // c was focused and is now hidden. d is the next survivor — not a,
        // which is what jumping back to index 0 would do.
        let order = ["a", "b", "c", "d", "e"]
        let visible: Set<String> = ["a", "b", "d"]
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: order, focusID: "c", isStillVisible: visible.contains)
        XCTAssertEqual(focus, "d")
    }

    func testContinuedSelectionFallsBackToThePreviousVisiblePhoto() {
        let order = ["a", "b", "c"]
        let visible: Set<String> = ["a"]
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: order, focusID: "c", isStillVisible: visible.contains)
        XCTAssertEqual(focus, "a")
    }

    func testContinuedSelectionIsNilWhenNothingRemains() {
        let order = ["a", "b"]
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: order, focusID: "a", isStillVisible: { _ in false })
        XCTAssertNil(focus)
        let empty = ColorLabelFilter.continuedSelection(
            previousOrder: [], focusID: nil, isStillVisible: { _ in true })
        XCTAssertNil(empty)
    }

    func testContinuedSelectionWithoutAFocusUsesTheFirstSurvivor() {
        let order = ["a", "b", "c"]
        let visible: Set<String> = ["b", "c"]
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: order, focusID: nil, isStillVisible: visible.contains)
        XCTAssertEqual(focus, "b")
    }

    func testLabelChangeOnTheCurrentFrameLandsOnTheNextVisiblePhoto() {
        // Unlabeled "c" is the frame on screen. Turning the no-color box
        // off drops it; the loupe and the grid should sit on "d".
        let previous = ["a", "b", "c", "d"]
        let visible = ["a", "b", "d"]
        let merged = ColorLabelFilter.mergedVisibleOrder(previous: previous, visible: visible)
        XCTAssertEqual(merged, ["a", "b", "d"])
        let focus = ColorLabelFilter.continuedSelection(
            previousOrder: previous, focusID: "c",
            isStillVisible: { Set(visible).contains($0) })
        XCTAssertEqual(focus, "d")
        XCTAssertEqual(merged.firstIndex(of: focus!), 2)
    }

    func testMergedOrderKeepsOpenPhotosAndAppendsNewlyVisibleOnes() {
        let merged = ColorLabelFilter.mergedVisibleOrder(
            previous: ["b", "a", "c"],
            visible: ["a", "c", "d"])
        XCTAssertEqual(merged, ["a", "c", "d"])
    }

    func testShowRuleMatchesTheBoxThatIsOn() {
        // Spec: a photo shows if its label's box is on, or it is unlabeled
        // and the no-color box is on.
        let shown: Set<Int> = [0, yellow, blue]
        let filter = ColorLabelFilter.State(shown: shown)
        let photos: [(label: Int, visible: Bool)] = [
            (0, true),
            (red, false),
            (yellow, true),
            (green, false),
            (blue, true),
            (purple, false)
        ]
        for photo in photos {
            XCTAssertEqual(filter.shows(label: photo.label), photo.visible,
                           "label \(photo.label)")
        }
    }
}
