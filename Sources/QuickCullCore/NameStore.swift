import Foundation

/// Every folder and file name on the mounted drives, keyed by directory.
///
/// The old index was one flat array. Every FSEvents change did `removeAll`
/// with a path-prefix test over the whole array (hundreds of thousands of
/// entries), and one such pass per event kept the index queue at 94% CPU for
/// minutes. Search waited on that queue. Here a change touches only the
/// directory it names, so it costs the size of that listing.
///
/// A value type: the service mutates it on its own queue and hands a copy to
/// the snapshot builder, which never blocks the mutating side.
public struct NameStore {
    public struct Kid: Equatable {
        public var name: String
        public var isFolder: Bool
        public var modified: TimeInterval
    }

    public struct Dir {
        public var kids: [Kid] = []
        /// The scan generation that last wrote this listing. A volume walk
        /// replaces a listing the first time it sees it, then appends. A
        /// listing written by an event, not a walk, is never purged.
        var generation = Int.max
    }

    public private(set) var dirs: [String: Dir] = [:]
    /// Volume root path -> volume display name.
    public private(set) var volumes: [String: String] = [:]
    /// Bumped on every change that adds, removes or renames a FOLDER.
    public private(set) var folderRevision = 0
    public private(set) var revision = 0

    public init() {}

    public init(entries: [VolumeNameEntry]) {
        self.init()
        insert(entries)
    }

    public var isEmpty: Bool { dirs.isEmpty }

    // MARK: - Writes

    public mutating func registerVolume(root: String, name: String) {
        if volumes[root] != name { volumes[root] = name; folderRevision += 1; revision += 1 }
    }

    /// Append entries (any order, any depth). A name already listed in its
    /// directory is updated, not repeated.
    public mutating func insert(_ entries: [VolumeNameEntry], generation: Int? = nil) {
        guard !entries.isEmpty else { return }
        var byParent: [String: [Kid]] = [:]
        for entry in entries {
            if volumes[entry.volumeRoot] == nil { volumes[entry.volumeRoot] = entry.volumeName }
            byParent[PathNorm.parent(of: entry.path), default: []]
                .append(Kid(name: entry.name, isFolder: entry.isFolder, modified: entry.modified))
        }
        for (dir, kids) in byParent {
            var listing = dirs.removeValue(forKey: dir) ?? Dir()
            if let generation, listing.generation != generation {
                listing.kids.removeAll(keepingCapacity: true)
                listing.generation = generation
            }
            if listing.kids.isEmpty {
                listing.kids = kids
            } else {
                var at: [String: Int] = [:]
                at.reserveCapacity(listing.kids.count)
                for (i, kid) in listing.kids.enumerated() { at[kid.name] = i }
                for kid in kids {
                    if let i = at[kid.name] { listing.kids[i] = kid }
                    else { at[kid.name] = listing.kids.count; listing.kids.append(kid) }
                }
            }
            dirs[dir] = listing
        }
        revision += 1
        folderRevision += 1
    }

    /// A drive was walked from scratch: anything the walk did not see is gone.
    public mutating func purgeVolume(root: String, olderThan generation: Int) {
        for (path, dir) in dirs where dir.generation < generation && Self.volumeRoot(of: path) == root {
            dirs[path] = nil
        }
        // Folder kids whose listing vanished stay as empty folders; a kid
        // for a removed folder is dropped by the walk's own parent listing.
        revision += 1
        folderRevision += 1
    }

    public mutating func removeVolume(root: String) {
        for path in dirs.keys where Self.volumeRoot(of: path) == root { dirs[path] = nil }
        volumes[root] = nil
        revision += 1
        folderRevision += 1
    }

    /// Replace everything at and under `prefix` with `entries` (a recursive
    /// rescan, so the entries are the descendants). `selfEntry` is the folder
    /// itself: the walk never lists the directory it starts from, so without
    /// it the folder drops out of its parent and out of search.
    public mutating func replaceSubtree(prefix: String, entries: [VolumeNameEntry], selfEntry: VolumeNameEntry?) {
        removeTree(prefix)
        removeKid(path: prefix)
        if let selfEntry { insert([selfEntry]) }
        insert(entries)
    }

    /// Replace one directory's own listing (names added or removed in it).
    /// Folders that are still there keep their contents.
    public mutating func replaceListing(dir: String, kids: [VolumeNameEntry]) {
        let old = dirs[dir]?.kids ?? []
        let keep = Set(kids.filter(\.isFolder).map(\.name))
        for kid in old where kid.isFolder && !keep.contains(kid.name) {
            removeTree(dir == "/" ? "/" + kid.name : dir + "/" + kid.name)
        }
        var listing = dirs[dir] ?? Dir()
        listing.kids = kids.map { Kid(name: $0.name, isFolder: $0.isFolder, modified: $0.modified) }
        dirs[dir] = listing
        if let first = kids.first, volumes[first.volumeRoot] == nil { volumes[first.volumeRoot] = first.volumeName }
        revision += 1
        if old.filter(\.isFolder).map(\.name).sorted() != kids.filter(\.isFolder).map(\.name).sorted() { folderRevision += 1 }
    }

    public mutating func remove(path: String, includingDescendants: Bool) {
        if includingDescendants { removeTree(path) }
        let before = dirs[PathNorm.parent(of: path)]?.kids.first { $0.name == PathNorm.lastComponent(of: path) }
        removeKid(path: path)
        revision += 1
        if before?.isFolder == true || includingDescendants { folderRevision += 1 }
    }

    /// Folders the user can see (the sidebar's listing) are searchable at
    /// once, before any walk reaches them. Adds missing folders; never removes.
    public mutating func mergeFolders(parent: String, folders: [(name: String, modified: TimeInterval)], volumeName: String) {
        guard !folders.isEmpty else { return }
        let root = Self.volumeRoot(of: parent)
        if volumes[root] == nil { volumes[root] = volumeName }
        ensureChain(parent, root: root)
        var changed = false
        var listing = dirs[parent] ?? Dir()
        var known = Set(listing.kids.map(\.name))
        for folder in folders where known.insert(folder.name).inserted {
            listing.kids.append(Kid(name: folder.name, isFolder: true, modified: folder.modified))
            changed = true
        }
        if changed {
            dirs[parent] = listing
            revision += 1
            folderRevision += 1
        }
    }

    /// Make sure `path` (a folder) is listed in its parent, up to the volume root.
    private mutating func ensureChain(_ path: String, root: String) {
        var current = path
        while current != root, current != "/", !current.isEmpty {
            let parent = PathNorm.parent(of: current)
            let name = PathNorm.lastComponent(of: current)
            var listing = dirs[parent] ?? Dir()
            if !listing.kids.contains(where: { $0.name == name }) {
                listing.kids.append(Kid(name: name, isFolder: true, modified: 0))
                dirs[parent] = listing
            }
            current = parent
        }
    }

    /// Move a folder (the app renamed or moved it itself).
    public mutating func rekey(from: String, to: String, volumeName: String, volumeRoot: String) {
        let moved = entries(under: from, includingSelf: true)
        guard !moved.isEmpty else { return }
        removeTree(from)
        removeKid(path: from)
        var rewritten: [VolumeNameEntry] = []
        rewritten.reserveCapacity(moved.count)
        for entry in moved {
            guard let path = SidebarRelocation.rekey(path: entry.path, from: from, to: to) else { continue }
            rewritten.append(VolumeNameEntry(
                path: path, isFolder: entry.isFolder,
                depth: VolumeNameQuery.depth(of: path, volumeRoot: volumeRoot),
                modified: entry.modified, volumeName: volumeName, volumeRoot: volumeRoot))
        }
        insert(rewritten)
    }

    private mutating func removeTree(_ path: String) {
        var stack = [path]
        while let current = stack.popLast() {
            guard let dir = dirs.removeValue(forKey: current) else { continue }
            for kid in dir.kids where kid.isFolder {
                stack.append(current == "/" ? "/" + kid.name : current + "/" + kid.name)
            }
        }
    }

    private mutating func removeKid(path: String) {
        let parent = PathNorm.parent(of: path)
        let name = PathNorm.lastComponent(of: path)
        guard var listing = dirs[parent], let at = listing.kids.firstIndex(where: { $0.name == name }) else { return }
        dirs[parent] = nil
        listing.kids.remove(at: at)
        dirs[parent] = listing
    }

    // MARK: - Reads

    public static func volumeRoot(of path: String) -> String { VolumeNameQuery.volumeRoot(of: path) }

    public func entries(under prefix: String? = nil, includingSelf: Bool = false) -> [VolumeNameEntry] {
        var out: [VolumeNameEntry] = []
        func emit(dir: String) {
            guard let listing = dirs[dir] else { return }
            let root = Self.volumeRoot(of: dir)
            let name = volumes[root] ?? PathNorm.lastComponent(of: root)
            for kid in listing.kids {
                let path = dir == "/" ? "/" + kid.name : dir + "/" + kid.name
                out.append(VolumeNameEntry(
                    path: path, name: kid.name, isFolder: kid.isFolder,
                    depth: VolumeNameQuery.depth(of: path, volumeRoot: root),
                    modified: kid.modified, volumeName: name, volumeRoot: root))
                if kid.isFolder { emit(dir: path) }
            }
        }
        if let prefix {
            if includingSelf {
                let parent = PathNorm.parent(of: prefix)
                let leaf = PathNorm.lastComponent(of: prefix)
                if let kid = dirs[parent]?.kids.first(where: { $0.name == leaf }) {
                    let root = Self.volumeRoot(of: prefix)
                    out.append(VolumeNameEntry(
                        path: prefix, name: leaf, isFolder: kid.isFolder,
                        depth: VolumeNameQuery.depth(of: prefix, volumeRoot: root),
                        modified: kid.modified, volumeName: volumes[root] ?? PathNorm.lastComponent(of: root),
                        volumeRoot: root))
                }
            }
            emit(dir: prefix)
        } else {
            for root in volumes.keys.sorted() { emit(dir: root) }
        }
        return out
    }

    public var entryCount: Int { dirs.values.reduce(0) { $0 + $1.kids.count } }
}
