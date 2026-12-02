import XCTest
@testable import QuickCullCore

final class FaceDisplayPolicyTests: XCTestCase {

    func testBadgesHideWhenFacesAreOffOrUnknown() {
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: false, hasFaces: true, hasScores: true, stageReady: true), .hideAll)
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: true, hasFaces: false, hasScores: false, stageReady: true), .hideAll)
    }

    func testBadgesStayPutWhenScoresOrStageAreNotReady() {
        // The disappear bug: a layout or scroll pass hid every badge the
        // moment scores were evicted or the stage was mid-swap, and no later
        // pass put them back.
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: true, hasFaces: true, hasScores: false, stageReady: true), .keepExisting)
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: true, hasFaces: true, hasScores: true, stageReady: false), .keepExisting)
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: true, hasFaces: true, hasScores: false, stageReady: false), .keepExisting)
    }

    func testBadgesLayoutWhenEverythingIsReady() {
        XCTAssertEqual(FaceBadgeLayout.pass(enabled: true, hasFaces: true, hasScores: true, stageReady: true), .layout)
    }

    func testFailedRecutKeepsCropsAlreadyOnScreen() {
        XCTAssertTrue(FacesNavigation.retainCropsAfterFailedRecut(alreadyShowingThisPhoto: true))
        XCTAssertFalse(FacesNavigation.retainCropsAfterFailedRecut(alreadyShowingThisPhoto: false))
    }
}

final class LRUMemoryCacheTests: XCTestCase {

    func testEvictsOldestWhenFull() {
        var cache = LRUMemoryCache<String, Int>(capacity: 3)
        cache.set("a", 1)
        cache.set("b", 2)
        cache.set("c", 3)
        cache.set("d", 4)
        XCTAssertNil(cache.value(for: "a"))
        XCTAssertEqual(cache.value(for: "b"), 2)
        XCTAssertEqual(cache.value(for: "c"), 3)
        XCTAssertEqual(cache.value(for: "d"), 4)
        XCTAssertEqual(cache.count, 3)
    }

    func testTouchProtectsAnEntryFromEviction() {
        var cache = LRUMemoryCache<String, Int>(capacity: 3)
        cache.set("a", 1)
        cache.set("b", 2)
        cache.set("c", 3)
        XCTAssertEqual(cache.value(for: "a"), 1) // a is now most recent
        cache.set("d", 4)
        XCTAssertEqual(cache.value(for: "a"), 1)
        XCTAssertNil(cache.value(for: "b"))
        XCTAssertEqual(cache.value(for: "c"), 3)
        XCTAssertEqual(cache.value(for: "d"), 4)
    }

    func testReplaceDoesNotGrowPastCapacity() {
        var cache = LRUMemoryCache<String, Int>(capacity: 2)
        cache.set("a", 1)
        cache.set("b", 2)
        cache.set("a", 11)
        XCTAssertEqual(cache.count, 2)
        cache.set("c", 3)
        XCTAssertNil(cache.value(for: "b"))
        XCTAssertEqual(cache.value(for: "a"), 11)
        XCTAssertEqual(cache.value(for: "c"), 3)
    }

    func testRemoveAndRemoveAll() {
        var cache = LRUMemoryCache<String, Int>(capacity: 4)
        cache.set("a", 1)
        cache.set("b", 2)
        cache.remove("a")
        XCTAssertNil(cache.value(for: "a"))
        XCTAssertEqual(cache.count, 1)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.value(for: "b"))
    }
}
