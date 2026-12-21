import Darwin
import Foundation

/// Why a folder could not be read.
public enum UnreadableKind: Equatable, Sendable {
    /// Protected by macOS privacy (TCC): Full Disk Access of the terminal app lifts it.
    case privacyProtected
    /// Owned by another user (or root) with POSIX permissions that exclude us; Full Disk Access does not help.
    case otherUser
    /// Our own folder with permissions that exclude us (for example mode 000).
    case noPermission
    /// Listed only in part (a read error); its size is a lower bound.
    case incomplete
}

public enum Permissions {
    /// Paths (relative to the home folder) that macOS protects with TCC, besides the system ones below.
    public static let protectedHomeFolders = [
        "Library", "Pictures", "Desktop", "Documents", "Downloads", "Movies", "Music",
    ]
    public static let protectedSystemPrefixes = [
        "/private/var/db", "/var/db", "/Library/Application Support/com.apple.TCC",
    ]

    /// `ownerUID` is the folder's owner when known. A folder in a TCC-protected place counts as privacy-protected
    /// whoever owns it, except another user's home, which never matches `home`.
    public static func classify(
        _ path: String, ownerUID: uid_t?, home: String = NSHomeDirectory(),
        myUID: uid_t = getuid()
    ) -> UnreadableKind {
        func under(_ prefix: String) -> Bool { path == prefix || PathBytes.isInside(path, prefix) }
        if protectedSystemPrefixes.contains(where: under) { return .privacyProtected }
        if protectedHomeFolders.contains(where: { under(home + "/" + $0) }) { return .privacyProtected }
        if let owner = ownerUID, owner != myUID { return .otherUser }
        return .noPermission
    }

    /// The unreadable and incomplete folders of a scan with their kind, privacy-protected first, incomplete last, then
    /// shallow before deep.
    public static func unreadable(in tree: DiskTree, home: String = NSHomeDirectory()) -> [(
        path: String, kind: UnreadableKind
    )] {
        var out: [(path: String, kind: UnreadableKind)] = []
        for i in tree.nodes.indices
        where (tree.nodes[i].unreadable || tree.nodes[i].incomplete) && !tree.nodes[i].isDead {
            let path = tree.path(of: i)
            if !tree.nodes[i].unreadable {
                out.append((path, .incomplete))
                continue
            }
            var st = stat()
            let owner: uid_t? = stat(path, &st) == 0 ? st.st_uid : nil
            out.append((path, classify(path, ownerUID: owner, home: home)))
        }
        func rank(_ k: UnreadableKind) -> Int {
            switch k {
            case .privacyProtected: 0
            case .otherUser: 1
            case .noPermission: 2
            case .incomplete: 3
            }
        }
        return out.sorted {
            let (a, b) = (rank($0.kind), rank($1.kind))
            if a != b { return a < b }
            let (da, db) = (PathBytes.components($0.path).count, PathBytes.components($1.path).count)
            return da != db ? da < db : $0.path < $1.path
        }
    }
}

/// Full Disk Access probe. Only a process with Full Disk Access can open the user TCC database or list
/// ~/Library/Safari; everyone else gets EPERM (or EACCES). ENOENT means the probe file is absent (inconclusive).
public enum FullDiskAccess {
    public enum Status: Equatable, Sendable { case granted, denied, unknown }

    public static func probe(home: String = NSHomeDirectory()) -> Status {
        let tcc = home + "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = open(tcc, O_RDONLY)
        if fd >= 0 { close(fd); return .granted }
        if errno == EPERM || errno == EACCES { return .denied }
        if let dir = opendir(home + "/Library/Safari") { closedir(dir); return .granted }
        if errno == EPERM || errno == EACCES { return .denied }
        return .unknown
    }
}

extension FullDiskAccess {
    /// The Privacy & Security pane that lists Full Disk Access.
    public static let settingsURL =
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
}
