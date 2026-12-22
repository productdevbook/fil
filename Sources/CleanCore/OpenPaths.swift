import Darwin
import Foundation
import ScanCore

/// The files of all processes we may inspect, read once (chapter 04 §12.2): each process's current and root
/// directory and its open vnode descriptors. Mapped files are not read: walking every process's regions
/// costs seconds (hundreds of thousands of kernel calls on a busy Mac) and an app that maps a file also
/// keeps its working directory or other files open. A folder is in use when any of these is the
/// folder itself or lies below it. `proc_listpidspath` is not used: it matches the exact path only, not
/// what is below it.
///
/// Processes of other users, and any process we are denied (EPERM), are skipped: an app of the same user is
/// what matters, and a denied process cannot be inspected at all. Fil's own process is skipped too: what it has
/// open are its own reads (the location E tool query scans a cache folder while the rules run), never a use
/// by the app that owns a candidate. When the process list itself cannot be read the snapshot is `unreadable`
/// and everything counts as in use (fail safe).
struct OpenPaths: Sendable {
    /// Sorted, deduplicated real paths.
    private(set) var paths: [String] = []
    /// The process list could not be read: answer "in use" for every path.
    private(set) var unreadable = false

    init(paths: [String], unreadable: Bool = false) {
        self.paths = Array(Set(paths)).sorted()
        self.unreadable = unreadable
    }

    /// Reads every inspectable process except `ownPid`. Costs one pass over the process table (a few hundred ms
    /// at most).
    static func snapshot(ownPid: pid_t = getpid()) -> OpenPaths {
        var pids = [pid_t](repeating: 0, count: 4096)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard n > 0 else { return OpenPaths(paths: [], unreadable: true) }
        var found = Set<String>()
        for pid in pids.prefix(Int(n)) where pid > 0 && pid != ownPid { collect(pid, into: &found) }
        return OpenPaths(paths: Array(found))
    }

    private static func collect(_ pid: pid_t, into found: inout Set<String>) {
        func add<T>(_ field: inout T) {
            withUnsafeBytes(of: &field) { raw in
                let s = String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                if PathBytes.isAbsolute(s) { found.insert(s) }
            }
        }
        var dirs = proc_vnodepathinfo()
        let dsize = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &dirs, dsize) == dsize {
            add(&dirs.pvi_cdir.vip_path)
            add(&dirs.pvi_rdir.vip_path)
        }
        let fsize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        if fsize > 0 {
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(fsize) / MemoryLayout<proc_fdinfo>.stride + 8)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
            for fd in fds.prefix(max(0, Int(got)) / MemoryLayout<proc_fdinfo>.stride)
            where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
                if proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size {
                    add(&info.pvip.vip_path)
                }
            }
        }
    }

    /// True when a process uses `path` itself or anything below it. The candidate's symlinks are resolved first
    /// because the kernel reports real paths.
    func contains(_ path: String) -> Bool {
        if unreadable { return true }
        let real: String = {
            guard let r = realpath(path, nil) else { return path }
            defer { free(r) }
            return String(cString: r)
        }()
        let below = real + "/"
        var lo = 0, hi = paths.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if paths[mid] < below { lo = mid + 1 } else { hi = mid }
        }
        if lo < paths.count, PathBytes.isInside(paths[lo], real == "/" ? "" : real) { return true }
        return paths.contains(real) && real != "/"
    }
}
