import Foundation

/// Path cleanup that never touches the disk.
///
/// `URL.standardizedFileURL` and `URL(fileURLWithPath:)` stat the path to see
/// whether it is a directory. On a USB exFAT drive that stat is a round trip
/// to a user-space filesystem daemon, so a hundred of them on the main thread
/// beachball the app whenever the drive is busy. Everything the search palette
/// and the sidebar compare by path goes through this instead.
public enum PathNorm {
    /// Collapses `//`, `.` and `..` and drops a trailing slash. Pure string work.
    public static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        let absolute = path.hasPrefix("/")
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." { parts.removeLast() }
                else if !absolute { parts.append(part) }
                continue
            }
            parts.append(part)
        }
        let joined = parts.joined(separator: "/")
        return absolute ? "/" + joined : joined
    }

    public static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        if slash == path.startIndex { return path == "/" ? "/" : "/" }
        return String(path[path.startIndex..<slash])
    }

    public static func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// Whether `path` lives on the volume rooted at `root`. Pure string work,
    /// so an eject never stats every queued thumbnail on a dying drive.
    /// The boot volume (`/`) is everything not under `/Volumes/`.
    public static func isOnVolume(_ path: String, root: String) -> Bool {
        if root == "/" { return !path.hasPrefix("/Volumes/") }
        return path == root || path.hasPrefix(root + "/")
    }
}

public extension URL {
    /// Same answer as `standardizedFileURL.path` for ordinary paths, with no stat.
    var funoStandardPath: String { PathNorm.normalize(path) }
}
