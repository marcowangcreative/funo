import XCTest
@testable import QuickCullCore

final class NameSnapshotTests: XCTestCase {
    private let root = "/Volumes/Extreme Pro"

    private func entry(_ path: String, folder: Bool, modified: TimeInterval = 100, volumeRoot: String? = nil) -> VolumeNameEntry {
        let r = volumeRoot ?? root
        return VolumeNameEntry(path: path, isFolder: folder,
                               depth: VolumeNameQuery.depth(of: path, volumeRoot: r),
                               modified: modified, volumeName: PathNorm.lastComponent(of: r), volumeRoot: r)
    }

    private func snapshot(_ entries: [VolumeNameEntry]) -> NameSnapshot {
        NameSnapshot(store: NameStore(entries: entries))
    }

    private func sample() -> NameSnapshot {
        snapshot([
            entry("\(root)/Ashley", folder: true),
            entry("\(root)/Ashley and Will", folder: true),
            entry("\(root)/Ashley and Will/MWP12345.CR3", folder: false),
            entry("\(root)/Ashley and Will/Selects", folder: true),
            entry("\(root)/Ashley and Will/Selects/MWP12399.CR3", folder: false),
            entry("\(root)/MW-V4023", folder: true),
            entry("\(root)/lilly and luke", folder: true),
            entry("\(root)/Flowe Collective", folder: true),
            entry("\(root)/Café Édition", folder: true),
            entry("\(root)/Café Édition/Tarte Tatin.JPG", folder: false),
            entry("/Volumes/MWP2026/Ashley Archive", folder: true, volumeRoot: "/Volumes/MWP2026")
        ])
    }

    func testFolderFoundByPartialCaseInsensitiveName() {
        let hits = sample().search(query: "ASHL")
        // Folders whose own name matches come first; a folder inside one
        // (Selects) trails them.
        XCTAssertEqual(Set(hits.folders.prefix(3).map(\.name)), ["Ashley", "Ashley and Will", "Ashley Archive"])
        XCTAssertEqual(hits.folders.last?.name, "Selects")
        XCTAssertEqual(sample().search(query: "flowe").folders.map(\.name), ["Flowe Collective"])
        XCTAssertEqual(sample().search(query: "v4023").folders.map(\.name), ["MW-V4023"])
        XCTAssertEqual(sample().search(query: "LUKE").folders.map(\.name), ["lilly and luke"])
    }

    func testDiacriticInsensitive() {
        XCTAssertEqual(sample().search(query: "cafe edition").folders.map(\.name), ["Café Édition"])
        XCTAssertEqual(sample().search(query: "CAFÉ").folders.map(\.name), ["Café Édition"])
        XCTAssertEqual(sample().search(query: "tarte").files.map(\.name), ["Tarte Tatin.JPG"])
    }

    func testResultsCarryTheRealPathAndVolume() {
        let hit = sample().search(query: "will").folders.first
        XCTAssertEqual(hit?.path, "\(root)/Ashley and Will")
        XCTAssertEqual(hit?.volumeName, "Extreme Pro")
        XCTAssertEqual(hit?.volumeRoot, root)
        XCTAssertEqual(hit?.isFolder, true)
        let other = sample().search(query: "archive").folders.first
        XCTAssertEqual(other?.path, "/Volumes/MWP2026/Ashley Archive")
        XCTAssertEqual(other?.volumeName, "MWP2026")
    }

    func testRanksWholeWordBeforePrefixBeforeSubstring() {
        let snap = snapshot([
            entry("\(root)/Unwillingly", folder: true),
            entry("\(root)/Will Jones", folder: true),
            entry("\(root)/Willow", folder: true),
            entry("\(root)/Ashley and Will", folder: true)
        ])
        XCTAssertEqual(snap.search(query: "will").folders.map(\.name),
                       ["Ashley and Will", "Will Jones", "Willow", "Unwillingly"])
    }

    func testShallowerAndNewerFirstWithinATier() {
        let snap = snapshot([
            entry("\(root)/a", folder: true),
            entry("\(root)/a/b", folder: true),
            entry("\(root)/c", folder: true),
            entry("\(root)/a/b/Smith", folder: true, modified: 900),
            entry("\(root)/Smith", folder: true, modified: 100),
            entry("\(root)/c/Smith", folder: true, modified: 500)
        ])
        XCTAssertEqual(snap.search(query: "smith").folders.map(\.path),
                       ["\(root)/Smith", "\(root)/c/Smith", "\(root)/a/b/Smith"])
    }

    func testFilesMatchOnTheirOwnNameOrAFolderAbove() {
        let snap = sample()
        XCTAssertEqual(Set(snap.search(query: "mwp123").files.map(\.name)), ["MWP12345.CR3", "MWP12399.CR3"])
        XCTAssertEqual(snap.search(query: "mwp12399 selects").files.map(\.name), ["MWP12399.CR3"])
        // Two words: the folder name one word, the file name the other.
        XCTAssertEqual(snap.search(query: "ashley 12345").files.map(\.path),
                       ["\(root)/Ashley and Will/MWP12345.CR3"])
    }

    func testFoldersMatchThroughAParentWord() {
        let found = sample().search(query: "ashley selects").folders.map(\.path)
        XCTAssertEqual(found, ["\(root)/Ashley and Will/Selects"])
    }

    func testEmptyAndNoMatchQueries() {
        XCTAssertTrue(sample().search(query: "").folders.isEmpty)
        XCTAssertTrue(sample().search(query: "   ").files.isEmpty)
        XCTAssertTrue(sample().search(query: "zzzzz").folders.isEmpty)
        XCTAssertTrue(NameSnapshot.empty.search(query: "ashley").folders.isEmpty)
    }

    func testLimitsApply() {
        let snap = snapshot((0..<100).map { entry("\(root)/Job \($0)", folder: true) })
        XCTAssertEqual(snap.search(query: "job", folderLimit: 10).folders.count, 10)
    }

    func testCancelledQueryReturnsNothingQuickly() {
        let hits = sample().search(query: "ashley", isCancelled: { true })
        XCTAssertTrue(hits.folders.isEmpty)
        XCTAssertTrue(hits.files.isEmpty)
    }

    func testBootVolumeRoot() {
        let snap = snapshot([
            entry("/Users", folder: true, volumeRoot: "/"),
            entry("/Users/ada", folder: true, volumeRoot: "/"),
            entry("/Users/ada/Ashley.jpg", folder: false, volumeRoot: "/")
        ])
        XCTAssertEqual(snap.search(query: "ada").folders.map(\.path), ["/Users/ada"])
        XCTAssertEqual(snap.search(query: "ashley").files.map(\.path), ["/Users/ada/Ashley.jpg"])
    }

    /// A drive-sized tree must answer a keystroke in a few milliseconds.
    func testBigTreeSearchIsFast() {
        var entries: [VolumeNameEntry] = []
        for job in 0..<400 {
            let folder = "\(root)/Job \(job) Wedding"
            entries.append(entry(folder, folder: true))
            for day in 0..<3 {
                let sub = "\(folder)/Day \(day)"
                entries.append(entry(sub, folder: true))
                for n in 0..<200 {
                    entries.append(entry("\(sub)/MWP\(job)\(day)\(n).CR3", folder: false))
                }
            }
        }
        entries.append(entry("\(root)/Needle Folder", folder: true))
        let snap = snapshot(entries)
        XCTAssertEqual(snap.fileCount, 240_000)
        var worst: TimeInterval = 0
        for query in ["needle", "nee", "wed", "mwp1", "job 399 day 2", "zzzz"] {
            let start = Date()
            let hits = snap.search(query: query)
            worst = max(worst, Date().timeIntervalSince(start))
            if query == "needle" { XCTAssertEqual(hits.folders.map(\.name), ["Needle Folder"]) }
        }
        XCTAssertLessThan(worst, 0.25, "worst query took \(worst * 1000) ms over 240k files")
    }
}
