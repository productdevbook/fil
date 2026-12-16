import Foundation
import ScanCore

/// One Metal shader cache folder in the per-user cache folder `C` (chapter 04 §12.3 location E, §12.4).
public struct UserCacheItem: Sendable, Equatable {
    /// `<id>/<cache>` below `C`.
    public let relative: String
    /// Absolute path: `C + "/" + relative`.
    public let path: String
    /// `totalAlloc` of a scan of `path`.
    public let bytes: Int64
    public let fileID: FileID
    /// The newest modification time (seconds since 1970) of a file anywhere in the folder; 0 when it has none.
    public let newestModified: UInt32

    public init(relative: String, path: String, bytes: Int64, fileID: FileID, newestModified: UInt32 = 0) {
        self.relative = relative
        self.path = path
        self.bytes = bytes
        self.fileID = fileID
        self.newestModified = newestModified
    }
}

enum UserCaches {
    /// The cache folders location E matches inside `C/<id>/`.
    static let metalCaches: Set<String> = ["com.apple.gpuarchiver", "com.apple.metal", "com.apple.metalfe"]

    /// Whether `root` may serve as `C`: a directory (not a symlink) owned by `uid`, on home's volume.
    static func isUsableRoot(_ root: String, home: String, uid: uid_t = getuid()) -> Bool {
        var st = stat(), hs = stat()
        guard lstat(root, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid,
            stat(home, &hs) == 0, st.st_dev == hs.st_dev
        else { return false }
        return true
    }

    /// Whether `path` has the form `/private/var/folders/<x>/<y>/C`.
    static func hasUserCacheLayout(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 7, parts[0].isEmpty, parts[1] == "private", parts[2] == "var", parts[3] == "folders",
            !parts[4].isEmpty, !parts[5].isEmpty, parts[6] == "C"
        else { return false }
        return !parts[4].hasPrefix(".") && !parts[5].hasPrefix(".")
    }

    /// Lists `root`'s children and measures each Metal cache folder with `Scanner.scan`. Nothing else below
    /// `root` is read. Empty when `root` is not usable (§12.4: silently).
    static func query(root: String, home: String, uid: uid_t = getuid()) -> ToolAnswer<[UserCacheItem]> {
        guard isUsableRoot(root, home: home, uid: uid),
            let ids = try? FileManager.default.contentsOfDirectory(atPath: root)
        else { return ToolAnswer(value: [], notes: []) }
        var rootSt = stat()
        guard lstat(root, &rootSt) == 0 else { return ToolAnswer(value: [], notes: []) }
        var items: [UserCacheItem] = []
        for id in ids.sorted() where !id.hasPrefix(".") {
            var st = stat()
            let owner = root + "/" + id
            guard lstat(owner, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == rootSt.st_dev else {
                continue
            }
            for cache in metalCaches.sorted() {
                let path = owner + "/" + cache
                guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == rootSt.st_dev,
                    let tree = try? Scanner.scan(path, options: ScanOptions(strictHardlinks: false))
                else { continue }
                let newest = tree.nodes.lazy.filter { !$0.isDead }.map(\.newestModified).max() ?? 0
                items.append(
                    UserCacheItem(
                        relative: id + "/" + cache, path: path, bytes: tree.root.totalAlloc,
                        fileID: FileID(dev: st.st_dev, ino: st.st_ino), newestModified: newest))
            }
        }
        return ToolAnswer(value: items, notes: [])
    }
}

extension UserCaches {
    /// Bundle ids of the apps running processes come from (chapter 04 §12.3 E): for every process, read once,
    /// the `CFBundleIdentifier` of each `.app` folder on its executable's path (an app and the helper app it runs
    /// from), and of each helper app directly in the outermost app's `Contents/Frameworks`. Catches a helper whose
    /// id is not the main app's id plus a suffix (Electron's `com.<vendor>.Electron.helper`).
    static func processBundleIds() -> Set<String> {
        var pids = [pid_t](repeating: 0, count: 4096)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard n > 0 else { return [] }
        var apps = Set<String>()  // every `.app` path on an executable path
        var outer = Set<String>()
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(n)) where pid > 0 {
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            var first = true
            for i in parts.indices where parts[i].hasSuffix(".app") {
                let app = parts[...i].joined(separator: "/")
                apps.insert(app)
                if first { outer.insert(app); first = false }
            }
        }
        for app in outer {
            let frameworks = app + "/Contents/Frameworks"
            for name in (try? FileManager.default.contentsOfDirectory(atPath: frameworks)) ?? []
            where name.hasSuffix(".app") {
                apps.insert(frameworks + "/" + name)
            }
        }
        var ids = Set<String>()
        for app in apps {
            if let plist = NSDictionary(contentsOfFile: app + "/Contents/Info.plist"),
                let id = plist["CFBundleIdentifier"] as? String
            {
                ids.insert(id)
            }
        }
        return ids
    }
}

extension Cleanup {
    /// The per-user cache folder `C` (`confstr(_CS_DARWIN_USER_CACHE_DIR)`, resolved, no trailing `/`), or nil
    /// unless it is `/private/var/folders/<x>/<y>/C`, a directory (not a symlink) owned by this user on the home
    /// folder's volume (chapter 04 §12.4).
    public static func userCacheDirectory() -> String? {
        let len = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard len > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: len)
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buf, len) == len else { return nil }
        guard let r = Darwin.realpath(buf, nil) else { return nil }
        defer { free(r) }
        var path = String(cString: r)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard UserCaches.hasUserCacheLayout(path),
            UserCaches.isUsableRoot(path, home: NSHomeDirectory())
        else { return nil }
        return path
    }
}
