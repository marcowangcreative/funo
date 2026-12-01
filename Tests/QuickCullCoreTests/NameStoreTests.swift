import XCTest
@testable import QuickCullCore

final class NameStoreTests: XCTestCase {
    private let root = "/Volumes/Extreme Pro"

    private func entry(_ path: String, folder: Bool, modified: TimeInterval = 100) -> VolumeNameEntry {
        VolumeNameEntry(path: path, isFolder: folder,
                        depth: VolumeNameQuery.depth(of: path, volumeRoot: root),
                        modified: modified, volumeName: "Extreme Pro", volumeRoot: root)
    }

    private func sample() -> NameStore {
        NameStore(entries: [
            entry("\(root)/Jobs", folder: true),
            entry("\(root)/Jobs/Ashley and Will", folder: true),
            entry("\(root)/Jobs/Ashley and Will/MWP12345.CR3", folder: false),
            entry("\(root)/Jobs/Lilly and Luke", folder: true),
            entry("\(root)/Jobs/Lilly and Luke/IMG_0001.CR3", folder: false)
        ])
    }

    func testRoundTripsEntries() {
        let store = sample()
        XCTAssertEqual(store.entryCount, 5)
        XCTAssertEqual(Set(store.entries().map(\.path)), [
            "\(root)/Jobs", "\(root)/Jobs/Ashley and Will", "\(root)/Jobs/Ashley and Will/MWP12345.CR3",
            "\(root)/Jobs/Lilly and Luke", "\(root)/Jobs/Lilly and Luke/IMG_0001.CR3"
        ])
    }

    func testRemoveFolderDropsDescendantsOnly() {
        var store = sample()
        store.remove(path: "\(root)/Jobs/Ashley and Will", includingDescendants: true)
        XCTAssertEqual(Set(store.entries().map(\.name)), ["Jobs", "Lilly and Luke", "IMG_0001.CR3"])
    }

    /// The bug: a rescan of a folder replaced its subtree and dropped the
    /// folder's own row, so any folder an event touched left search.
    func testSubtreeReplaceKeepsTheFolderItself() {
        var store = sample()
        let folder = entry("\(root)/Jobs/Ashley and Will", folder: true)
        store.replaceSubtree(prefix: folder.path,
                             entries: [entry("\(folder.path)/MWP99999.CR3", folder: false)],
                             selfEntry: folder)
        let names = Set(store.entries().map(\.name))
        XCTAssertTrue(names.contains("Ashley and Will"))
        XCTAssertTrue(names.contains("MWP99999.CR3"))
        XCTAssertFalse(names.contains("MWP12345.CR3"))
        XCTAssertTrue(names.contains("Lilly and Luke"))
    }

    func testListingReplaceKeepsSubfoldersContents() {
        var store = sample()
        store.replaceListing(dir: "\(root)/Jobs", kids: [
            entry("\(root)/Jobs/Ashley and Will", folder: true),
            entry("\(root)/Jobs/New Job", folder: true)
        ])
        let names = Set(store.entries().map(\.name))
        XCTAssertTrue(names.contains("MWP12345.CR3"))
        XCTAssertTrue(names.contains("New Job"))
        XCTAssertFalse(names.contains("Lilly and Luke"))
        XCTAssertFalse(names.contains("IMG_0001.CR3"))
    }

    func testWalkGenerationReplacesAListingOnceThenAppends() {
        var store = NameStore(entries: [entry("\(root)/Old.CR3", folder: false)])
        store.insert([entry("\(root)/A.CR3", folder: false)], generation: 1)
        store.insert([entry("\(root)/B.CR3", folder: false)], generation: 1)
        XCTAssertEqual(Set(store.entries().map(\.name)), ["A.CR3", "B.CR3"])
    }

    func testPurgeDropsDirectoriesTheWalkNeverSaw() {
        var store = NameStore()
        store.insert(sample().entries(), generation: 1)                         // loaded from the cache
        store.insert([entry("\(root)/Jobs", folder: true)], generation: 2)   // walk touched Jobs only
        store.purgeVolume(root: root, olderThan: 2)
        XCTAssertEqual(store.entries().map(\.name), ["Jobs"])
    }

    func testNoteFoldersAddsMissingNeverRemoves() {
        var store = sample()
        store.mergeFolders(parent: "\(root)/Jobs",
                           folders: [(name: "MW-V4023", modified: 0), (name: "Ashley and Will", modified: 0)],
                           volumeName: "Extreme Pro")
        let names = store.entries().map(\.name)
        XCTAssertTrue(names.contains("MW-V4023"))
        XCTAssertTrue(names.contains("Lilly and Luke"))
        XCTAssertEqual(names.filter { $0 == "Ashley and Will" }.count, 1)
    }

    func testNoteFoldersBuildsMissingAncestors() {
        var store = NameStore()
        store.mergeFolders(parent: "\(root)/Deep/Er", folders: [(name: "Here", modified: 0)], volumeName: "Extreme Pro")
        XCTAssertEqual(Set(store.entries().map(\.path)), [
            "\(root)/Deep", "\(root)/Deep/Er", "\(root)/Deep/Er/Here"
        ])
    }

    func testRekeyMovesTheTree() {
        var store = sample()
        store.rekey(from: "\(root)/Jobs/Ashley and Will", to: "\(root)/Jobs/Ashley+Will", volumeName: "Extreme Pro", volumeRoot: root)
        let paths = Set(store.entries().map(\.path))
        XCTAssertTrue(paths.contains("\(root)/Jobs/Ashley+Will"))
        XCTAssertTrue(paths.contains("\(root)/Jobs/Ashley+Will/MWP12345.CR3"))
        XCTAssertFalse(paths.contains("\(root)/Jobs/Ashley and Will"))
    }

    func testRemoveVolume() {
        var store = sample()
        store.removeVolume(root: root)
        XCTAssertTrue(store.isEmpty)
    }
}
