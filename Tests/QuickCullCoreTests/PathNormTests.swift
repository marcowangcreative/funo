import XCTest
@testable import QuickCullCore

final class PathNormTests: XCTestCase {
    func testCollapsesDotsSlashesAndTrailingSlash() {
        XCTAssertEqual(PathNorm.normalize("/Volumes/Extreme Pro//Jobs/./Ashley/"), "/Volumes/Extreme Pro/Jobs/Ashley")
        XCTAssertEqual(PathNorm.normalize("/Volumes/X/a/b/../c"), "/Volumes/X/a/c")
        XCTAssertEqual(PathNorm.normalize("/"), "/")
        XCTAssertEqual(PathNorm.normalize("/.."), "/")
        XCTAssertEqual(PathNorm.normalize("a/../.."), "..")
    }

    func testParentAndLastComponent() {
        XCTAssertEqual(PathNorm.parent(of: "/Volumes/X/Jobs"), "/Volumes/X")
        XCTAssertEqual(PathNorm.parent(of: "/Users"), "/")
        XCTAssertEqual(PathNorm.lastComponent(of: "/Volumes/X/Jobs"), "Jobs")
    }

    func testMatchesFoundationForOrdinaryPaths() {
        for path in ["/Users/ada/Pictures", "/Volumes/MWP2026/Ashley and Will", "/Volumes/T9/a/./b/../c/"] {
            XCTAssertEqual(PathNorm.normalize(path), URL(fileURLWithPath: path).standardizedFileURL.path)
        }
    }

    func testDoesNotTouchTheDisk() {
        // Would block for a long time, or fail, on a real unresponsive mount.
        let start = Date()
        for i in 0..<20_000 { _ = PathNorm.normalize("/Volumes/NoSuchDrive\(i % 7)/Jobs/./Ashley/../Ashley") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testFoldFastPathAgreesWithFoundation() {
        for text in ["Ashley and Will", "MW-V4023", "lilly_and.luke", "Café Édition", "ＡＢＣ", "e\u{301}clair"] {
            let slow = text.precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                         locale: Locale(identifier: "en_US_POSIX"))
            XCTAssertEqual(FolderSearchIndex.fold(text), slow, text)
        }
    }

    func testIsOnVolume() {
        XCTAssertTrue(PathNorm.isOnVolume("/Volumes/Extreme Pro/Jobs/Ashley", root: "/Volumes/Extreme Pro"))
        XCTAssertTrue(PathNorm.isOnVolume("/Volumes/Extreme Pro", root: "/Volumes/Extreme Pro"))
        XCTAssertFalse(PathNorm.isOnVolume("/Volumes/Extreme Pro Backup/Jobs", root: "/Volumes/Extreme Pro"))
        XCTAssertTrue(PathNorm.isOnVolume("/Users/ada/Pictures", root: "/"))
        XCTAssertFalse(PathNorm.isOnVolume("/Volumes/MWP2026/Ashley", root: "/"))
    }
}
