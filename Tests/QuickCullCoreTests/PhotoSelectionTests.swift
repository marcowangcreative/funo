import XCTest
@testable import QuickCullCore

/// Finder-style multi-select. The order is the photos a view is showing
/// after sort and filters — hidden photos are simply not in it.
final class PhotoSelectionTests: XCTestCase {

    private let roll = ["a", "b", "c", "d", "e", "f", "g", "h"]

    private func selection() -> PhotoSelection<String> {
        PhotoSelection(order: roll)
    }

    /// Selected ids in visible order, so failures read left to right.
    private func chosen(_ selection: PhotoSelection<String>) -> [String] {
        selection.order.filter { selection.selected.contains($0) }
    }

    func testClickSelectsOnePhotoAndSetsTheAnchor() {
        var s = selection()
        s.click("c")
        XCTAssertEqual(chosen(s), ["c"])
        XCTAssertEqual(s.anchor, "c")
        XCTAssertNil(s.lead)
        s.click("f")
        XCTAssertEqual(chosen(s), ["f"])
        XCTAssertEqual(s.anchor, "f")
    }

    func testShiftClickSelectsTheInclusiveRangeInEitherDirection() {
        var s = selection()
        s.click("c")
        s.shiftClick("f")
        XCTAssertEqual(chosen(s), ["c", "d", "e", "f"])
        XCTAssertEqual(s.anchor, "c", "shift-click does not move the anchor")
        XCTAssertEqual(s.lead, "f")
        // Crossing back over the anchor replaces the range; it does not
        // keep both sides.
        s.shiftClick("a")
        XCTAssertEqual(chosen(s), ["a", "b", "c"])
        XCTAssertEqual(s.anchor, "c")
        XCTAssertEqual(s.lead, "a")
    }

    func testRepeatedShiftClicksGrowAndShrinkTheSameRange() {
        var s = selection()
        s.click("c")
        s.shiftClick("e")
        XCTAssertEqual(chosen(s), ["c", "d", "e"])
        s.shiftClick("g")
        XCTAssertEqual(chosen(s), ["c", "d", "e", "f", "g"])
        s.shiftClick("d")
        XCTAssertEqual(chosen(s), ["c", "d"])
        XCTAssertEqual(s.anchor, "c")
    }

    func testCommandClickTogglesWithoutClearingAndMovesTheAnchor() {
        var s = selection()
        s.click("c")
        s.shiftClick("e")
        s.commandClick("a")
        XCTAssertEqual(chosen(s), ["a", "c", "d", "e"])
        XCTAssertEqual(s.anchor, "a")
        XCTAssertNil(s.lead)
        s.commandClick("d")
        XCTAssertEqual(chosen(s), ["a", "c", "e"])
        XCTAssertFalse(s.selected.contains("d"))
        XCTAssertEqual(s.anchor, "d")
    }

    /// The sequence Marco described: shift after a command-click starts a
    /// new range at the new anchor and keeps the earlier selection. A
    /// second shift-click grows or shrinks only that new range.
    func testShiftAfterCommandClickKeepsEarlierSelectionAndAdjustsTheNewRange() {
        var s = selection()
        s.click("c")
        s.shiftClick("e")
        s.commandClick("a")
        s.shiftClick("g")
        XCTAssertEqual(chosen(s), ["a", "b", "c", "d", "e", "f", "g"])
        XCTAssertEqual(s.anchor, "a")
        s.shiftClick("b")
        XCTAssertEqual(chosen(s), ["a", "b", "c", "d", "e"])
        XCTAssertFalse(s.selected.contains("f"))
        XCTAssertFalse(s.selected.contains("g"))
    }

    func testCommandClickDeselectThenShiftReincludesTheAnchorInTheNewRange() {
        var s = selection()
        s.click("b")
        s.shiftClick("e")
        s.commandClick("c")
        XCTAssertEqual(chosen(s), ["b", "d", "e"])
        s.shiftClick("g")
        XCTAssertEqual(chosen(s), ["b", "c", "d", "e", "f", "g"])
        XCTAssertEqual(s.anchor, "c")
    }

    func testCommandClickingTheOnlyPhotoOffThenShiftSelectsTheRange() {
        var s = selection()
        s.click("c")
        s.commandClick("c")
        XCTAssertTrue(s.selected.isEmpty)
        XCTAssertEqual(s.anchor, "c")
        s.shiftClick("e")
        XCTAssertEqual(chosen(s), ["c", "d", "e"])
    }

    func testShiftArrowUsesTheSameAnchorAndPinnedSet() {
        var s = selection()
        s.click("c")
        XCTAssertEqual(s.extendLead(by: 2), "e")
        XCTAssertEqual(chosen(s), ["c", "d", "e"])
        XCTAssertEqual(s.anchor, "c")
        s.extendLead(by: 2)
        XCTAssertEqual(chosen(s), ["c", "d", "e", "f", "g"])
        s.extendLead(by: -3)
        XCTAssertEqual(chosen(s), ["c", "d"])
        // Command-click commits c,d and starts a new range at a.
        s.commandClick("a")
        XCTAssertEqual(s.extendLead(by: 1), "b")
        XCTAssertEqual(chosen(s), ["a", "b", "c", "d"])
        // Shrink the new range back to the anchor. c and d stay.
        XCTAssertEqual(s.extendLead(by: -1), "a")
        XCTAssertEqual(chosen(s), ["a", "c", "d"])
        XCTAssertEqual(s.anchor, "a")
    }

    func testShiftArrowByARowDeltaExtendsThatManyVisiblePhotos() {
        var s = selection()
        s.click("a")
        // A 4-wide grid: shift-down moves the lead by one row.
        XCTAssertEqual(s.extendLead(by: 4), "e")
        XCTAssertEqual(chosen(s), ["a", "b", "c", "d", "e"])
    }

    func testShiftArrowClampsAtTheEndsOfTheVisibleOrder() {
        var s = PhotoSelection(order: ["a", "b", "c"])
        s.click("b")
        XCTAssertEqual(s.extendLead(by: 10), "c")
        XCTAssertEqual(chosen(s), ["b", "c"])
        XCTAssertEqual(s.extendLead(by: -10), "a")
        XCTAssertEqual(chosen(s), ["a", "b"])
        XCTAssertEqual(s.anchor, "b")
    }

    func testPlainArrowCollapsesToTheEdgeInTheDirectionOfTravel() {
        var s = selection()
        s.click("b")
        s.shiftClick("d")
        XCTAssertEqual(s.move(by: 1), "e")
        XCTAssertEqual(chosen(s), ["e"])
        XCTAssertEqual(s.anchor, "e")
        s.click("b")
        s.shiftClick("d")
        XCTAssertEqual(s.move(by: -1), "a")
        XCTAssertEqual(chosen(s), ["a"])
        s.click("a")
        XCTAssertEqual(s.move(by: -3), "a")
        XCTAssertEqual(s.move(by: 20), "h")
    }

    func testSelectAllClearsTheAnchorSoTheNextShiftClickStartsFresh() {
        var s = PhotoSelection(order: ["a", "b", "c", "d"])
        s.selectAll()
        XCTAssertEqual(chosen(s), ["a", "b", "c", "d"])
        XCTAssertNil(s.anchor)
        s.shiftClick("c")
        XCTAssertEqual(chosen(s), ["c"])
        XCTAssertEqual(s.anchor, "c")
    }

    func testShiftArrowAfterSelectAllStartsAtTheFirstVisiblePhoto() {
        // A keypress has no clicked photo. The grid's existing behavior
        // anchors on the first selected visible photo, then steps.
        var s = PhotoSelection(order: ["a", "b", "c", "d"])
        s.selectAll()
        XCTAssertEqual(s.extendLead(by: 1), "b")
        XCTAssertEqual(chosen(s), ["a", "b"])
        XCTAssertEqual(s.anchor, "a")
    }

    func testClearDropsTheAnchor() {
        var s = selection()
        s.click("c")
        s.shiftClick("e")
        s.clear()
        XCTAssertTrue(s.selected.isEmpty)
        XCTAssertNil(s.anchor)
        s.shiftClick("b")
        XCTAssertEqual(chosen(s), ["b"])
    }

    func testRestoredSelectionIsPinnedUnderTheFocusAnchor() {
        // Closing the loupe hands the grid back a working set. Shift-click
        // extends from the focused photo and does not throw the set away.
        var s = selection()
        s.select(ids: ["a", "c", "e"], focus: "c")
        XCTAssertEqual(s.anchor, "c")
        XCTAssertEqual(chosen(s), ["a", "c", "e"])
        s.shiftClick("g")
        XCTAssertEqual(chosen(s), ["a", "c", "d", "e", "f", "g"])
        s.shiftClick("c")
        XCTAssertEqual(chosen(s), ["a", "c", "e"])
    }

    func testEmptyOrderIgnoresEveryGesture() {
        var s = PhotoSelection<String>()
        s.click("a")
        s.commandClick("a")
        s.shiftClick("a")
        XCTAssertNil(s.extendLead(by: 1))
        XCTAssertNil(s.move(by: 1))
        s.selectAll()
        XCTAssertTrue(s.selected.isEmpty)
        XCTAssertNil(s.anchor)
    }

    func testGesturesIgnorePhotosMissingFromTheVisibleOrder() {
        var s = PhotoSelection(order: ["a", "c", "d"])
        s.click("b")
        XCTAssertTrue(s.selected.isEmpty)
        s.click("a")
        s.commandClick("b")
        s.shiftClick("b")
        XCTAssertEqual(chosen(s), ["a"])
        XCTAssertEqual(s.anchor, "a")
        XCTAssertFalse(s.selected.contains("b"))
    }

    func testRangeFollowsTheCurrentSortOrder() {
        var s = PhotoSelection(order: ["a", "b", "c", "d", "e"])
        s.click("b")
        s.commandClick("e")
        s.setOrder(["e", "d", "c", "b", "a"])
        s.shiftClick("c")
        XCTAssertEqual(chosen(s), ["e", "d", "c", "b"])
        XCTAssertFalse(s.selected.contains("a"))
        XCTAssertEqual(s.anchor, "e")
    }

    func testColorLabelFilterHidesPhotosFromTheRange() {
        // Red (1) is off. b and e are red, so the visible order skips them
        // and a shift from a to f must not select them.
        let labels = ["a": 0, "b": 1, "c": 0, "d": 3, "e": 1, "f": 0]
        let filter = ColorLabelFilter.State.showAll.toggling(1)
        let visible = ["a", "b", "c", "d", "e", "f"].filter { filter.shows(label: labels[$0]!) }
        XCTAssertEqual(visible, ["a", "c", "d", "f"])
        var s = PhotoSelection(order: visible)
        s.click("a")
        s.shiftClick("f")
        XCTAssertEqual(chosen(s), ["a", "c", "d", "f"])
        XCTAssertFalse(s.selected.contains("b"))
        XCTAssertFalse(s.selected.contains("e"))
    }

    func testHidingASelectedPhotoDropsItAndDoesNotBringItBack() {
        var s = PhotoSelection(order: ["a", "b", "c", "d", "e", "f"])
        s.click("a")
        s.shiftClick("f")
        let filter = ColorLabelFilter.State.showAll.toggling(1)
        let labels = ["a": 0, "b": 1, "c": 0, "d": 3, "e": 1, "f": 0]
        let visible = s.order.filter { filter.shows(label: labels[$0]!) }
        s.setOrder(visible)
        XCTAssertEqual(chosen(s), ["a", "c", "d", "f"])
        s.shiftClick("f")
        XCTAssertEqual(chosen(s), ["a", "c", "d", "f"])
        XCTAssertFalse(s.selected.contains("b"))
        XCTAssertFalse(s.selected.contains("e"))
    }

    func testLosingTheAnchorDropsHiddenPhotosAndTheNextShiftStartsFresh() {
        var s = selection()
        s.click("b")
        s.shiftClick("d")
        s.setOrder(["a", "c", "e"])
        XCTAssertNil(s.anchor)
        XCTAssertEqual(chosen(s), ["c"])
        XCTAssertFalse(s.selected.contains("b"))
        XCTAssertFalse(s.selected.contains("d"))
        s.shiftClick("e")
        XCTAssertEqual(chosen(s), ["e"])
    }

    func testRetargetAnchorPinsSurvivorsWhenTheOpenFrameChanges() {
        var s = PhotoSelection(order: ["a", "b", "c", "d"])
        s.click("b")
        s.shiftClick("d")
        s.setOrder(["a", "c"])
        XCTAssertNil(s.anchor)
        s.retargetAnchor("a")
        XCTAssertEqual(s.anchor, "a")
        XCTAssertEqual(chosen(s), ["a", "c"])
        s.shiftClick("c")
        XCTAssertEqual(chosen(s), ["a", "c"])
        s.shiftClick("a")
        XCTAssertEqual(chosen(s), ["a", "c"])
    }
}
