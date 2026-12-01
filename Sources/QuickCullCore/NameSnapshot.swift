import Foundation

/// An immutable, search-ready copy of a `NameStore`.
///
/// Built off the main thread whenever the store changes. A keystroke reads
/// the latest finished snapshot and never waits for a rebuild, a walk, a
/// disk read or a lock held by the writer.
///
/// Names are folded once (case, diacritics, width) into flat byte buffers, so
/// a query is a `memmem` over contiguous memory: a quarter of a million file
/// names in a few milliseconds, with no per-name allocation.
public final class NameSnapshot {
    public struct Hits {
        public var folders: [VolumeNameEntry] = []
        public var files: [VolumeNameEntry] = []
        /// True when the file scan stopped at its candidate cap.
        public var truncated = false
    }

    public static let empty = NameSnapshot(store: NameStore())

    // Folders, in breadth-first order. Index 0.. include one root per volume
    // (parent == -1), which is never returned.
    private var fName: [String] = []
    private var fParent: [Int32] = []
    private var fDepth: [Int32] = []
    private var fModified: [Double] = []
    private var fVolume: [Int32] = []
    private var fFoldedLen: [Int32] = []
    private var fRelStart: [Int32] = [0]     // count + 1
    private var fRel: [UInt8] = []           // "/a/b/c" folded, per folder
    private var rootPaths: [Int32: String] = [:]

    // Files.
    private var nName: [String] = []
    private var nParent: [Int32] = []
    private var nModified: [Double] = []
    private var nStart: [Int32] = [0]        // count + 1
    private var nBlob: [UInt8] = []          // folded names, each followed by 0

    private var volumeNames: [String] = []
    private var volumeRoots: [String] = []

    public private(set) var folderCount = 0
    public private(set) var fileCount = 0
    public let revision: Int

    public init(store: NameStore) {
        revision = store.revision
        var volumeIndex: [String: Int32] = [:]
        for root in store.volumes.keys.sorted() {
            volumeIndex[root] = Int32(volumeRoots.count)
            volumeRoots.append(root)
            volumeNames.append(store.volumes[root] ?? PathNorm.lastComponent(of: root))
        }
        var queue: [(path: String, index: Int32)] = []
        for (v, root) in volumeRoots.enumerated() {
            let i = Int32(fName.count)
            fName.append("")
            fParent.append(-1)
            fDepth.append(0)
            fModified.append(0)
            fVolume.append(Int32(v))
            fFoldedLen.append(0)
            fRelStart.append(Int32(fRel.count))
            rootPaths[i] = root
            queue.append((root, i))
        }
        var head = 0
        while head < queue.count {
            let (path, parentIndex) = queue[head]
            head += 1
            guard let listing = store.dirs[path] else { continue }
            let volume = fVolume[Int(parentIndex)]
            let parentDepth = fDepth[Int(parentIndex)]
            // Copied once per directory: appending a slice of `fRel` to
            // itself would copy the whole buffer for every folder.
            let parentRel = Array(fRel[Int(fRelStart[Int(parentIndex)])..<Int(fRelStart[Int(parentIndex) + 1])])
            for kid in listing.kids {
                if kid.isFolder {
                    let i = Int32(fName.count)
                    let folded = FolderSearchIndex.fold(kid.name)
                    fName.append(kid.name)
                    fParent.append(parentIndex)
                    fDepth.append(parentDepth + 1)
                    fModified.append(kid.modified)
                    fVolume.append(volume)
                    fFoldedLen.append(Int32(folded.utf8.count))
                    fRel.append(contentsOf: parentRel)
                    fRel.append(0x2F)
                    fRel.append(contentsOf: folded.utf8)
                    fRelStart.append(Int32(fRel.count))
                    queue.append((path == "/" ? "/" + kid.name : path + "/" + kid.name, i))
                } else {
                    nName.append(kid.name)
                    nParent.append(parentIndex)
                    nModified.append(kid.modified)
                    nBlob.append(contentsOf: FolderSearchIndex.fold(kid.name).utf8)
                    nBlob.append(0)
                    nStart.append(Int32(nBlob.count))
                }
            }
        }
        folderCount = fName.count - volumeRoots.count
        fileCount = nName.count
    }

    // MARK: - Query

    /// Folders and files whose own name, or (for a multi-word query) any
    /// folder above them, contains every word. Case, accents and width are
    /// ignored. Folders are ranked: whole word, then prefix, then substring,
    /// then match only through a parent; ties go to the shallower, newer one.
    public func search(query: String, folderLimit: Int = 24, fileLimit: Int = 24,
                       isCancelled: () -> Bool = { false }) -> Hits {
        var hits = Hits()
        let words = VolumeNameQuery.tokens(in: query).map { Array($0.utf8) }
        guard !words.isEmpty else { return hits }
        let tokens = words.sorted { $0.count > $1.count }

        // ---- Folders: scan every folder's relative path.
        var buckets: [[Int32]] = [[], [], [], []]
        fRel.withUnsafeBufferPointer { rel in
            fRelStart.withUnsafeBufferPointer { start in
                fParent.withUnsafeBufferPointer { parent in
                    var i = 0
                    let n = fName.count
                    while i < n {
                        if i & 0x1FFF == 0, isCancelled() { return }
                        defer { i += 1 }
                        if parent[i] < 0 { continue }
                        let lo = Int(start[i]), hi = Int(start[i + 1])
                        let base = rel.baseAddress! + lo
                        let len = hi - lo
                        var all = true
                        for token in tokens where !Self.contains(base, len, token) { all = false; break }
                        if !all { continue }
                        let ownLen = Int(fFoldedLen[i])
                        let own = base + (len - ownLen)
                        buckets[Self.tier(own, ownLen, words)].append(Int32(i))
                    }
                }
            }
        }
        if isCancelled() { return hits }
        var chosen: [Int32] = []
        for var bucket in buckets where chosen.count < folderLimit {
            if bucket.count > 1 {
                bucket.sort { folderBefore(Int($0), Int($1)) }
            }
            chosen.append(contentsOf: bucket.prefix(folderLimit - chosen.count))
        }
        hits.folders = chosen.map(folderEntry)

        // ---- Files: one memmem pass over all file names per needle. A file
        // must carry at least one of the words in its own name, so try the
        // longest word first and the others only if it finds nothing.
        guard tokens[0].count >= 2, fileLimit > 0 else { return hits }
        let cap = 20_000
        var fileBuckets: [[Int32]] = [[], [], [], []]
        var found = 0
        for needle in tokens.prefix(3) where needle.count >= 2 && found == 0 {
            nBlob.withUnsafeBufferPointer { blob in
                nStart.withUnsafeBufferPointer { start in
                    guard let base = blob.baseAddress, blob.count > 0 else { return }
                    var cursor = 0
                    var scanned = 0
                    while cursor < blob.count, found < cap {
                        scanned += 1
                        if scanned & 0x3FF == 0, isCancelled() { return }
                        guard let hit = needle.withUnsafeBytes({ raw in
                            memmem(base + cursor, blob.count - cursor, raw.baseAddress, raw.count)
                        }) else { break }
                        let offset = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                        let file = Self.fileIndex(containing: offset, in: start)
                        let lo = Int(start[file]), hi = Int(start[file + 1]) - 1   // drop the 0
                        cursor = Int(start[file + 1])
                        let name = base + lo
                        let nameLen = hi - lo
                        var all = true
                        for token in tokens where token != needle {
                            if Self.contains(name, nameLen, token) { continue }
                            let p = Int(nParent[file])
                            let rlo = Int(fRelStart[p]), rhi = Int(fRelStart[p + 1])
                            if fRel.withUnsafeBufferPointer({ Self.contains($0.baseAddress! + rlo, rhi - rlo, token) }) { continue }
                            all = false; break
                        }
                        if !all { continue }
                        found += 1
                        fileBuckets[Self.tier(name, nameLen, words)].append(Int32(file))
                    }
                }
            }
        }
        if isCancelled() { return hits }
        hits.truncated = found >= cap
        var chosenFiles: [Int32] = []
        for var bucket in fileBuckets where chosenFiles.count < fileLimit {
            if bucket.count > 1 { bucket.sort { fileBefore(Int($0), Int($1)) } }
            chosenFiles.append(contentsOf: bucket.prefix(fileLimit - chosenFiles.count))
        }
        hits.files = chosenFiles.map(fileEntry)
        return hits
    }

    // MARK: - Ranking

    /// 0 every word is a whole word of the name, 1 the name starts with the
    /// first word, 2 the name contains every word, 3 matched through a parent.
    private static func tier(_ own: UnsafePointer<UInt8>, _ len: Int, _ words: [[UInt8]]) -> Int {
        var wholeWords = true
        var inName = true
        for word in words {
            if !contains(own, len, word) { inName = false; wholeWords = false; break }
            if wholeWords, !hasWholeWord(own, len, word) { wholeWords = false }
        }
        if !inName { return 3 }
        if wholeWords { return 0 }
        if let first = words.first, len >= first.count, first.withUnsafeBytes({ memcmp(own, $0.baseAddress, first.count) }) == 0 {
            return 1
        }
        return 2
    }

    private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7A) || b >= 0x80
    }

    private static func hasWholeWord(_ own: UnsafePointer<UInt8>, _ len: Int, _ word: [UInt8]) -> Bool {
        var from = 0
        while from + word.count <= len {
            guard let hit = word.withUnsafeBytes({ memmem(own + from, len - from, $0.baseAddress, word.count) }) else { return false }
            let at = own.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            let beforeOK = at == 0 || !isWordByte(own[at - 1])
            let end = at + word.count
            let afterOK = end >= len || !isWordByte(own[end])
            if beforeOK && afterOK { return true }
            from = at + 1
        }
        return false
    }

    private static func contains(_ base: UnsafePointer<UInt8>, _ len: Int, _ token: [UInt8]) -> Bool {
        guard token.count <= len else { return false }
        return token.withUnsafeBytes { memmem(base, len, $0.baseAddress, token.count) != nil }
    }

    private static func fileIndex(containing offset: Int, in start: UnsafeBufferPointer<Int32>) -> Int {
        var lo = 0, hi = start.count - 1   // start has count+1 entries
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if Int(start[mid]) <= offset { lo = mid } else { hi = mid }
        }
        return lo
    }

    private func foldedName(ofFolder i: Int) -> ArraySlice<UInt8> {
        let hi = Int(fRelStart[i + 1])
        return fRel[(hi - Int(fFoldedLen[i]))..<hi]
    }

    private func folderBefore(_ a: Int, _ b: Int) -> Bool {
        if fDepth[a] != fDepth[b] { return fDepth[a] < fDepth[b] }
        if fModified[a] != fModified[b] { return fModified[a] > fModified[b] }
        let na = foldedName(ofFolder: a), nb = foldedName(ofFolder: b)
        if na.lexicographicallyPrecedes(nb) { return true }
        if nb.lexicographicallyPrecedes(na) { return false }
        return a < b
    }

    private func fileBefore(_ a: Int, _ b: Int) -> Bool {
        let da = fDepth[Int(nParent[a])], db = fDepth[Int(nParent[b])]
        if da != db { return da < db }
        if nModified[a] != nModified[b] { return nModified[a] > nModified[b] }
        return a < b
    }

    // MARK: - Results

    private func folderPath(_ i: Int) -> String {
        var parts: [String] = []
        var current = i
        while fParent[current] >= 0 {
            parts.append(fName[current])
            current = Int(fParent[current])
        }
        let root = rootPaths[Int32(current)] ?? ""
        let tail = parts.reversed().joined(separator: "/")
        return root == "/" ? "/" + tail : root + "/" + tail
    }

    private func volumeRootIndex(ofFolder i: Int) -> Int { Int(fVolume[i]) }

    private func folderEntry(_ index: Int32) -> VolumeNameEntry {
        let i = Int(index)
        let v = volumeRootIndex(ofFolder: i)
        return VolumeNameEntry(path: folderPath(i), name: fName[i], isFolder: true, depth: Int(fDepth[i]),
                               modified: fModified[i], volumeName: volumeNames[v], volumeRoot: volumeRoots[v])
    }

    private func fileEntry(_ index: Int32) -> VolumeNameEntry {
        let i = Int(index)
        let p = Int(nParent[i])
        let v = volumeRootIndex(ofFolder: p)
        let parentPath = fParent[p] < 0 ? (rootPaths[Int32(p)] ?? "") : folderPath(p)
        let path = parentPath == "/" ? "/" + nName[i] : parentPath + "/" + nName[i]
        return VolumeNameEntry(path: path, name: nName[i], isFolder: false, depth: Int(fDepth[p]) + 1,
                               modified: nModified[i], volumeName: volumeNames[v], volumeRoot: volumeRoots[v])
    }
}
