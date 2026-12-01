import AppKit
import CoreServices
import QuickCullCore

/// Filename and folder-name index for every mounted local volume.
///
/// Spotlight is not the source of truth: on Marco's Mac `mdfind -name ashley`
/// returned nothing while the folders were on disk. This walks with
/// FileManager (the same keep/skip rules as `VolumeIndexBuild`) into a
/// directory-keyed `NameStore`, publishes an immutable `NameSnapshot` that a
/// keystroke can search with no lock held and no disk touched, and writes a
/// cache so the next launch answers before the first walk finishes.
///
/// Threading rules, learned from a beachball:
///  - The main thread never stats, lists or searches here. `search` reads a
///    finished snapshot, so it can run on any queue.
///  - Search never shares a serial queue with index mutation.
///  - FSEvents touch one directory's listing, not the whole index, and pure
///    content writes (our own XMP sidecars) are ignored.
final class VolumeIndexService {
    static let shared = VolumeIndexService()
    static let didUpdate = Notification.Name("QuickCullVolumeIndexUpdated")

    /// Read on the main thread. Set once the boot volume's name is known.
    private(set) var bootVolumeName = "Macintosh HD"
    /// Read on the main thread. True while a volume walk is still running.
    private(set) var isScanning = false

    /// Owns `store`, the bookkeeping sets and the FSEvents stream.
    private let indexQueue = DispatchQueue(label: "funo.volume-index", qos: .utility)
    /// One walk at a time. A sleeping card must not fan out into a thread per directory.
    private let scanQueue = DispatchQueue(label: "funo.volume-scan", qos: .utility)
    private let snapshotQueue = DispatchQueue(label: "funo.volume-snapshot", qos: .userInitiated)
    private let cacheQueue = DispatchQueue(label: "funo.volume-cache", qos: .utility)

    private var store = NameStore()
    private let snapshotLock = NSLock()
    private var snapshot = NameSnapshot.empty

    private var volumeNames: [String: String] = [:]
    /// Volumes walked this session. The disk cache fills `volumeNames` too,
    /// and that must not skip the refresh.
    private var scanned: Set<String> = []
    private var walkGeneration = 0
    private var stream: FSEventStreamRef?
    private var saveWork: DispatchWorkItem?
    private var rescanWork: DispatchWorkItem?
    private var pendingListings: Set<String> = []
    private var pendingTrees: Set<String> = []
    private var snapshotScheduled = false
    private var snapshotBuilding = false
    private var snapshotDirty = false
    private var updateNotifyPending = false
    private var scansInFlight = 0
    private var started = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let suppressLock = NSLock()
    private var suppression = SelfCausedMoves()

    func start() {
        guard !started else { return }
        started = true
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.indexQueue.async { self?.refreshVolumes() }
            }
            workspaceObservers.append(token)
        }
        indexQueue.async { [weak self] in
            guard let self else { return }
            self.loadCache()
            self.refreshVolumes()
        }
    }

    /// The sidebar is about to move this folder itself. Events for either
    /// path are ignored until `endSelfMove`, so a rescan cannot resurrect
    /// the old row or insert a second copy of the new one.
    func beginSelfMove(from: String, to: String) {
        suppressLock.lock()
        suppression.begin(SelfCausedMove(from: from, to: to))
        suppressLock.unlock()
    }

    func endSelfMove(from: String) {
        suppressLock.lock()
        suppression.end(from: from)
        suppressLock.unlock()
    }

    func hidesStalePath(_ path: String) -> Bool {
        suppressLock.lock()
        defer { suppressLock.unlock() }
        return suppression.isStaleSource(path)
    }

    func rekey(from: String, to: String) {
        let boot = bootVolumeName
        indexQueue.async { [weak self] in
            guard let self else { return }
            let root = VolumeNameQuery.volumeRoot(of: to)
            let name = VolumeNameQuery.volumeName(of: to, boot: boot)
            self.store.rekey(from: from, to: to, volumeName: name, volumeRoot: root)
            self.storeChanged()
        }
    }

    /// Folders the sidebar just listed are searchable immediately, before
    /// any walk reaches them. Called from the sidebar's own background read.
    func noteFolders(parent: String, folders: [(name: String, modified: TimeInterval)]) {
        guard !folders.isEmpty else { return }
        let boot = bootVolumeName
        indexQueue.async { [weak self] in
            guard let self else { return }
            let name = self.volumeNames[VolumeNameQuery.volumeRoot(of: parent)]
                ?? VolumeNameQuery.volumeName(of: parent, boot: boot)
            self.store.mergeFolders(parent: parent, folders: folders, volumeName: name)
            self.storeChanged(save: false)
        }
    }

    // MARK: - Search

    /// Latest finished snapshot. Never blocks on a rebuild or a walk.
    var currentSnapshot: NameSnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshot
    }

    /// Synchronous and fast; call it from a background queue and pass a
    /// cancel check so a newer keystroke can abandon an older query.
    func search(query: String, folderLimit: Int = 24, fileLimit: Int = 24,
                isCancelled: () -> Bool = { false }) -> NameSnapshot.Hits {
        currentSnapshot.search(query: query, folderLimit: folderLimit, fileLimit: fileLimit, isCancelled: isCancelled)
    }

    // MARK: - Snapshot publishing (indexQueue)

    private func storeChanged(save: Bool = true) {
        if save { scheduleSave() }
        markSnapshotDirty()
    }

    private func markSnapshotDirty() {
        if snapshotBuilding { snapshotDirty = true; return }
        guard !snapshotScheduled else { return }
        snapshotScheduled = true
        // While a walk streams batches in, rebuild at most about twice a
        // second; otherwise rebuild almost at once.
        let delay = scansInFlight > 0 ? 0.6 : 0.1
        indexQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.snapshotScheduled = false
            self.snapshotBuilding = true
            self.snapshotDirty = false
            let copy = self.store
            self.snapshotQueue.async {
                let built = NameSnapshot(store: copy)
                self.snapshotLock.lock()
                self.snapshot = built
                self.snapshotLock.unlock()
                self.indexQueue.async {
                    self.snapshotBuilding = false
                    if self.snapshotDirty { self.markSnapshotDirty() }
                }
                self.notifyUpdate()
            }
        }
    }

    private func notifyUpdate() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: VolumeIndexService.didUpdate, object: nil)
        }
    }

    // MARK: - Volumes (indexQueue)

    private struct Volume {
        var path: String
        var name: String
        var removable: Bool
    }

    private func refreshVolumes() {
        let found = localVolumes()
        if let boot = found.first(where: { $0.path == "/" }) {
            let name = boot.name
            DispatchQueue.main.async { self.bootVolumeName = name }
        }
        let live = Set(found.map(\.path))
        var dropped = false
        for gone in volumeNames.keys where !live.contains(gone) {
            volumeNames.removeValue(forKey: gone)
            scanned.remove(gone)
            store.removeVolume(root: gone)
            dropped = true
        }
        for volume in found {
            volumeNames[volume.path] = volume.name
            store.registerVolume(root: volume.path, name: volume.name)
            guard scanned.insert(volume.path).inserted else { continue }
            beginScan()
            walkGeneration += 1
            let generation = walkGeneration
            let path = volume.path
            let name = volume.name
            scanQueue.async { [weak self] in
                guard let self else { return }
                self.walk(root: path, volumeName: name, volumeRoot: path, recursive: true) { batch in
                    self.indexQueue.async {
                        guard self.volumeNames[path] != nil else { return }
                        self.store.insert(batch, generation: generation)
                        self.storeChanged(save: false)
                    }
                }
                self.indexQueue.async {
                    if self.volumeNames[path] != nil {
                        self.store.purgeVolume(root: path, olderThan: generation)
                    }
                    self.endScan()
                    self.storeChanged()
                }
            }
        }
        rewatch(Array(volumeNames.keys))
        if dropped { storeChanged() }
        storeChanged(save: false)
    }

    private func localVolumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeIsRemovableKey
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]
        ) ?? []
        var volumes: [Volume] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            if values?.volumeIsLocal == false || values?.volumeIsBrowsable == false { continue }
            let path = url.funoStandardPath
            let name = values?.volumeName ?? PathNorm.lastComponent(of: path)
            volumes.append(Volume(
                path: path,
                name: name.isEmpty ? "Macintosh HD" : name,
                removable: values?.volumeIsRemovable ?? false
            ))
        }
        volumes.sort { lhs, rhs in
            if lhs.removable != rhs.removable { return !lhs.removable }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return volumes
    }

    // MARK: - Walking (scanQueue)

    /// One directory's names with the same keep/skip decisions as
    /// `VolumeIndexBuild`. No `standardizedFileURL`, no per-item stat: the
    /// listing carries type and date from one bulk read.
    private func list(directory: String, volumeName: String, volumeRoot: String,
                      descend: inout [String]) -> [VolumeNameEntry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [VolumeNameEntry] = []
        out.reserveCapacity(contents.count)
        for item in contents {
            let name = item.lastPathComponent
            let values = try? item.resourceValues(forKeys: keySet)
            if values?.isSymbolicLink == true { continue }
            let isFolder = values?.isDirectory == true
            let path = directory == "/" ? "/" + name : directory + "/" + name
            let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            switch VolumeIndexRules.visit(name: name, path: path, isFolder: isFolder, volumeRoot: volumeRoot) {
            case .skip:
                continue
            case .indexOnly:
                out.append(VolumeNameEntry(
                    path: path, name: name, isFolder: isFolder,
                    depth: VolumeNameQuery.depth(of: path, volumeRoot: volumeRoot),
                    modified: modified, volumeName: volumeName, volumeRoot: volumeRoot))
            case .indexAndDescend:
                out.append(VolumeNameEntry(
                    path: path, name: name, isFolder: true,
                    depth: VolumeNameQuery.depth(of: path, volumeRoot: volumeRoot),
                    modified: modified, volumeName: volumeName, volumeRoot: volumeRoot))
                descend.append(path)
            }
        }
        return out
    }

    /// Walks `root` (not including itself) and reports whole directory
    /// listings in batches, so the index grows while the walk runs. Yields to
    /// card reads between directories.
    private func walk(root: String, volumeName: String, volumeRoot: String, recursive: Bool,
                      emit: ([VolumeNameEntry]) -> Void) {
        var stack = [root]
        var batch: [VolumeNameEntry] = []
        var lastEmit = Date()
        while let directory = stack.popLast() {
            while WorkRunner.shared.scheduler.backgroundShouldYield {
                Thread.sleep(forTimeInterval: 0.05)
            }
            var descend: [String] = []
            batch.append(contentsOf: list(directory: directory, volumeName: volumeName,
                                          volumeRoot: volumeRoot, descend: &descend))
            if recursive { stack.append(contentsOf: descend.reversed()) }
            if batch.count >= 2000 || (!batch.isEmpty && Date().timeIntervalSince(lastEmit) >= 0.4) {
                emit(batch)
                batch.removeAll(keepingCapacity: true)
                lastEmit = Date()
            }
        }
        if !batch.isEmpty { emit(batch) }
    }

    // MARK: - FSEvents

    private func rewatch(_ roots: [String]) {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        let paths = roots.filter { !$0.isEmpty }
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let service = Unmanaged<VolumeIndexService>.fromOpaque(info).takeUnretainedValue()
            // useCFTypes hands the callback a CFArray of paths. That pointer is
            // not an UnsafeRawPointer, so the cast is a bitcast, not fromOpaque.
            let array = unsafeBitCast(eventPaths, to: NSArray.self)
            guard let paths = array as? [String] else { return }
            let flags = UnsafeBufferPointer(start: eventFlags, count: numEvents)
            service.ingest(paths: paths, flags: Array(flags))
        }
        guard let created = FSEventStreamCreate(
            nil,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(created, indexQueue)
        FSEventStreamStart(created)
        stream = created
    }

    /// Only events that can change a NAME matter: created, removed, renamed.
    /// A modified file (an XMP sidecar being rewritten, a card still
    /// copying) changes no name and must cost nothing.
    private func ingest(paths: [String], flags: [FSEventStreamEventFlags]) {
        var touched = false
        for (rawPath, rawFlag) in zip(paths, flags) {
            let flag = FSFlag(rawValue: UInt32(rawFlag))
            if flag.contains(.itemIsSymlink) { continue }
            let path = PathNorm.normalize(rawPath)
            if involvesSelfMove(path) { continue }
            let leaf = PathNorm.lastComponent(of: path)
            if leaf.hasPrefix(".") { continue }
            let isDir = flag.contains(.itemIsDir)
            if !isDir, leaf.lowercased().hasSuffix(".xmp") { continue }
            if flag.contains(.mustScanSubDirs) {
                pendingTrees.insert(path)
                touched = true
            } else if flag.contains(.itemRemoved) {
                store.remove(path: path, includingDescendants: isDir)
                touched = true
            } else if flag.contains(.itemCreated) || flag.contains(.itemRenamed) {
                if isDir { pendingTrees.insert(path) } else { pendingListings.insert(PathNorm.parent(of: path)) }
                touched = true
            }
        }
        guard touched else { return }
        scheduleRescans()
        storeChanged()
    }

    /// A fixed trailing delay, not a debounce that every event resets: a
    /// long copy would otherwise starve the rescan until it ended.
    private func scheduleRescans() {
        guard rescanWork == nil, !pendingListings.isEmpty || !pendingTrees.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rescanWork = nil
            let trees = self.coarsen(Array(self.pendingTrees))
            let treeSet = Set(trees)
            let listings = self.pendingListings.filter { !self.isCovered($0, by: treeSet) && !treeSet.contains($0) }
            self.pendingTrees.removeAll()
            self.pendingListings.removeAll()
            for path in trees { self.rescan(path: path, recursive: true) }
            for path in listings { self.rescan(path: path, recursive: false) }
        }
        rescanWork = work
        indexQueue.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func rescan(path: String, recursive: Bool) {
        let root = VolumeNameQuery.volumeRoot(of: path)
        let name = volumeNames[root] ?? VolumeNameQuery.volumeName(of: path, boot: bootVolumeName)
        scanQueue.async { [weak self] in
            guard let self else { return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                // Gone (renamed away, deleted, drive pulled): drop it, never re-add it.
                self.indexQueue.async {
                    self.store.remove(path: path, includingDescendants: true)
                    self.storeChanged()
                }
                return
            }
            var entries: [VolumeNameEntry] = []
            self.walk(root: path, volumeName: name, volumeRoot: root, recursive: recursive) { entries.append(contentsOf: $0) }
            // The folder itself: the walk lists what is inside it, not it.
            // A missing folder is gone; a listing with no folder entry means
            // its parent no longer holds it.
            self.indexQueue.async {
                if recursive {
                    let selfEntry = self.entryForFolderItself(path: path, name: name, root: root)
                    self.store.replaceSubtree(prefix: path, entries: entries, selfEntry: selfEntry)
                } else {
                    self.store.replaceListing(dir: path, kids: entries)
                }
                self.storeChanged()
            }
        }
    }

    /// Looked up on the scan queue's result path via the parent listing:
    /// one cheap `contentsOfDirectory` on the parent would be a second walk,
    /// so use the existing store entry when there is one, else a bare entry.
    private func entryForFolderItself(path: String, name: String, root: String) -> VolumeNameEntry? {
        let parent = PathNorm.parent(of: path)
        let leaf = PathNorm.lastComponent(of: path)
        if let kid = store.dirs[parent]?.kids.first(where: { $0.name == leaf }) {
            return VolumeNameEntry(path: path, name: leaf, isFolder: true,
                                   depth: VolumeNameQuery.depth(of: path, volumeRoot: root),
                                   modified: kid.modified, volumeName: name, volumeRoot: root)
        }
        guard path != root else { return nil }
        return VolumeNameEntry(path: path, name: leaf, isFolder: true,
                               depth: VolumeNameQuery.depth(of: path, volumeRoot: root),
                               modified: Date().timeIntervalSince1970, volumeName: name, volumeRoot: root)
    }

    private func isCovered(_ path: String, by roots: Set<String>) -> Bool {
        var current = path
        while true {
            let parent = PathNorm.parent(of: current)
            if parent == current || parent.isEmpty { return false }
            if roots.contains(parent) { return true }
            current = parent
        }
    }

    private func coarsen(_ paths: [String]) -> [String] {
        var kept: [String] = []
        var keptSet = Set<String>()
        for path in paths.sorted() {
            if isCovered(path, by: keptSet) { continue }
            kept.append(path)
            keptSet.insert(path)
        }
        return kept
    }

    // MARK: - Cache

    private func cacheURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("QuickCull", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("volume-index.v1")
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL()),
              let entries = VolumeIndexCodec.decode(data) else { return }
        store.insert(entries, generation: 0)
        for entry in entries where volumeNames[entry.volumeRoot] == nil {
            volumeNames[entry.volumeRoot] = entry.volumeName
        }
        markSnapshotDirty()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let copy = self.store   // copy-on-write: free until the next change
            let url = self.cacheURL()
            self.cacheQueue.async {
                try? VolumeIndexCodec.encode(copy.entries()).write(to: url, options: .atomic)
            }
        }
        saveWork = work
        indexQueue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func beginScan() {
        scansInFlight += 1
        DispatchQueue.main.async { self.isScanning = true }
    }

    private func endScan() {
        scansInFlight = max(0, scansInFlight - 1)
        if scansInFlight == 0 {
            DispatchQueue.main.async { self.isScanning = false }
        }
    }

    private func involvesSelfMove(_ path: String) -> Bool {
        suppressLock.lock()
        defer { suppressLock.unlock() }
        return suppression.involves(path)
    }
}

/// FSEvents flags arrive as a bare UInt32 on macOS; wrap them so call sites read as a set.
private struct FSFlag: OptionSet {
    let rawValue: UInt32
    static let mustScanSubDirs = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
    static let itemCreated = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagItemCreated))
    static let itemRemoved = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagItemRemoved))
    static let itemRenamed = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagItemRenamed))
    static let itemIsDir = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagItemIsDir))
    static let itemIsSymlink = FSFlag(rawValue: UInt32(kFSEventStreamEventFlagItemIsSymlink))
}
