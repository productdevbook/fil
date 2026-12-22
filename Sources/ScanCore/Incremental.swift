import CoreServices
import Darwin
import Foundation
import Synchronization

public struct UpdateReport: Sendable {
    /// Events inside the tree delivered before the barrier (directory-level, so several changes may share one).
    public var events = 0
    public var dirsRead = 0  // directories re-read on their own (contents changed)
    public var subtreesScanned = 0  // new or flagged directories walked in full
    public var dirsRemoved = 0
    /// Of `dirsRead`: folders read again only because they hold a skipped mount point, in which nothing had changed.
    public internal(set) var dirsUnchanged = 0
    public var historyTime: Duration = .zero
    public var applyTime: Duration = .zero
    /// Tolerant mode: bytes this update added to `DiskTree.uncertainBytes`, and the first such files.
    public var uncertainBytes: Int64 = 0
    public var uncertainPaths: [String] = []
    /// Volumes found mounted on a folder of the tree, plus recorded mount points found unmounted (neither leaves an
    /// event in the history).
    public var mountChanges = 0
    /// What this update's re-reads and walks counted. `DiskTree.stats` keep the last full scan's counters.
    public var stats = ScanStats()

    /// The update read, walked or removed a directory: the tree may differ from the snapshot it was loaded from, so
    /// it must be saved (not `Snapshot.advance`d) and is not "up to date". False when every event fell outside the
    /// tree (the barrier's own folder, ...), or when only the folders of skipped mount points were read and none differed.
    public var treeChanged: Bool { dirsRead > dirsUnchanged || subtreesScanned > 0 || dirsRemoved > 0 }
}

/// Why an incremental update was not possible; the caller then does a full scan (except after `cancelled`).
/// After a failure the tree may be partly updated and must be discarded.
public enum UpdateFailure: Error, Sendable, CustomStringConvertible {
    /// The root cannot be examined (`lstat` failed) or, during the replay, listed.
    case rootUnreadable(errno: Int32)
    /// The root is now on another volume than the one the tree was scanned on.
    case volumeChanged(expected: String, found: String)
    /// Another folder is at the root's path now (its `st_ino` is not the scanned one's): a swap by rename is an event on
    /// the root's parent, which the history of the root does not hold.
    case rootReplaced
    /// FSEvents flagged the history as incomplete: names of the flags and the path they came with.
    case historyUntrusted(flags: [String], path: String)
    /// The history replay did not finish within its time limit.
    case historyTimeout(seconds: Int)
    /// The barrier event that closes the replay did not arrive in time.
    case barrierTimeout(seconds: Int)
    /// The barrier wait ended without the pre-marker's event: fseventsd's log missed changes numbered before the
    /// stream started, so the replay may be incomplete.
    case historyGap
    /// The FSEvents stream or its barrier directory could not be set up.
    case streamFailed(String)
    /// A file with several hard links, older than the tree, that the tree has no record of: it was counted
    /// somewhere as a single-link file. Paths of the first such files found.
    case unattributedHardLink(paths: [String])
    /// Files of the tree share all their blocks with one that no longer exists, and also with a file that this update
    /// did not see: a folder of lone clones was cloned at once (`clonefile`), which leaves no event on that folder. It
    /// may count the same blocks as a plain file. Paths of the first such new clones.
    case unresolvedClone(paths: [String])
    /// The firmlinks that decide which data-volume directories the tree skips differ from the snapshot's.
    case firmlinksChanged
    /// The root lies on the data volume and holds a firmlink's target below it (`/System/Volumes/Data` itself,
    /// `/System/Volumes/Data/usr`, ...). fseventsd reports changes there under the firmlink path (`/Users/...`,
    /// `/usr/local/...`), which is no spelling of the root, so an update would miss them and present stale sizes as
    /// current.
    case dataVolumeRoot
    /// The caller's `CancelToken` was set at a check point (chapter 03 §7.3). The user asked to stop: callers do not
    /// run a full scan after it.
    case cancelled

    public var description: String {
        switch self {
        case .rootUnreadable(let e): "root unreadable (\(String(cString: strerror(e))))"
        case .volumeChanged(let a, let b):
            "volume changed (\(a.isEmpty ? "unknown" : a) -> \(b.isEmpty ? "unknown" : b))"
        case .rootReplaced: "root replaced by another folder"
        case .historyUntrusted(let flags, let path): "history untrusted (\(flags.joined(separator: ", ")) at \(path))"
        case .historyTimeout(let s): "history replay timed out after \(s) s"
        case .barrierTimeout(let s): "barrier event timed out after \(s) s"
        case .historyGap: "history gap (pre-marker event not delivered)"
        case .streamFailed(let why): "FSEvents stream failed: \(why)"
        case .unattributedHardLink(let paths): "unattributed hard link: \(Self.first(paths))"
        case .unresolvedClone(let paths): "clone of a file not seen: \(Self.first(paths))"
        case .firmlinksChanged: "firmlinks changed"
        case .dataVolumeRoot:
            "incremental updates are not supported for a data-volume root that holds firmlinked folders"
        case .cancelled: "cancelled"
        }
    }

    private static func first(_ paths: [String]) -> String {
        paths.prefix(5).joined(separator: ", ") + (paths.count > 5 ? " (+\(paths.count - 5) more)" : "")
    }
}

/// Brings a saved `DiskTree` up to date by replaying FSEvents since its last scan,
/// re-reading only the directories that changed.
public enum Incremental {
    /// Fails when the history cannot be trusted (other volume, journal reset, dropped events, ...);
    /// the caller should then discard the tree and do a full scan.
    /// The tree is owned by this call until it returns (`DiskTree` concurrent access).
    /// With `cancel` set at a check point the call returns `.cancelled` and the tree is partly updated, as after any
    /// failure (chapter 03 §7.3).
    public static func update(
        _ tree: DiskTree, options: ScanOptions = ScanOptions(), cancel: CancelToken? = nil
    ) -> Result<UpdateReport, UpdateFailure> {
        tree.acquire("Incremental.update")
        defer { tree.release() }
        // Check point 1.
        if let cancel, cancel.isCancelled { return .failure(.cancelled) }
        guard !options.firmlinks.holdsFirmlinkTargets(tree.rootPath) else { return .failure(.dataVolumeRoot) }
        Scanner.preventCloudDownloads()
        var st = stat()
        guard lstat(tree.rootPath, &st) == 0 else { return .failure(.rootUnreadable(errno: errno)) }
        let volume = Scanner.volumeUUID(st.st_dev)
        guard !tree.volumeUUID.isEmpty, volume == tree.volumeUUID else {
            return .failure(.volumeChanged(expected: tree.volumeUUID, found: volume))
        }
        // Device numbers are assigned at mount time and may differ after a reboot.
        tree.rootDev = st.st_dev
        // 0: a snapshot written without identities.
        let rootID = tree.nodes[0].fileID
        guard rootID == 0 || st.st_ino == rootID else { return .failure(.rootReplaced) }
        guard options.firmlinks.aliases(for: tree.rootPath) == tree.aliases else { return .failure(.firmlinksChanged) }

        var report = UpdateReport()
        var t = Timings.Lap("update")
        let start = ContinuousClock.now
        let history: EventHistory
        #if DEBUG
            let fetched = EventHistory.fetch(
                root: tree.rootPath, since: tree.eventId, cancel: cancel, faults: options.faults.history)
        #else
            let fetched = EventHistory.fetch(root: tree.rootPath, since: tree.eventId, cancel: cancel)
        #endif
        switch fetched {
        case .failure(let why):
            if Timings.enabled { FileHandle.standardError.write(Data("[timing] update.failed \(why)\n".utf8)) }
            return .failure(why)
        case .success(let h): history = h
        }
        // After the barrier event, whose id the tree gets: the next update does not replay the creation of a file made
        // while this one waited, so such a file must be older than the cutoff (`HardlinkRegistry.vet`). A file born
        // between the barrier and this line costs at most a full scan.
        let cutoff = Scanner.nowNanoseconds()
        if Timings.enabled {
            FileHandle.standardError.write(
                Data(
                    ("[timing] update.premarker \(history.preMarkerLive ? "live" : "history")"
                        + ", \(history.confirmReplays) confirming replays\n").utf8))
            for e in history.events {
                FileHandle.standardError.write(
                    Data("[timing] update.event \(e.mustScanSubDirs ? "(subdirs) " : "")\(e.path)\n".utf8))
            }
        }
        // Only changes inside the tree count. The stream also watches the barrier directory, and the creation and
        // removal of the previous barrier directories are reported on their parent, the temporary folder: one event
        // on almost every run that is not a change of the tree (unless the tree holds that folder).
        let prefixes = rootPrefixes(tree.rootPath, firmlinks: options.firmlinks)
        let events = history.events.filter {
            relativeComponents($0.path, prefixes: prefixes, aliases: tree.aliases) != nil
        }
        report.events = events.count
        report.historyTime = ContinuousClock.now - start
        t.lap("history(\(history.events.count) events, \(events.count) inside the tree)")

        // Check point 3.
        if let cancel, cancel.isCancelled { return .failure(.cancelled) }
        let applyStart = ContinuousClock.now
        if let why = applyTracked(events, to: tree, options: options, report: &report, cancel: cancel) {
            return .failure(why)
        }
        t.lap("apply")
        // Folders were read by path: the root must still be the one the history is about.
        guard lstat(tree.rootPath, &st) == 0 else { return .failure(.rootUnreadable(errno: errno)) }
        guard st.st_dev == tree.rootDev, rootID == 0 || st.st_ino == rootID else { return .failure(.rootReplaced) }
        if report.treeChanged { tree.changedSinceSave = true }
        tree.eventId = history.barrierId
        tree.scanStart = cutoff
        tree.listedUntil = Scanner.nowNanoseconds()
        if tree.hardlinks.unattributed {
            report.uncertainBytes = tree.hardlinks.unattributedAlloc
            report.uncertainPaths = tree.hardlinks.unattributedPaths
            tree.uncertainBytes += report.uncertainBytes
        }
        report.applyTime = ContinuousClock.now - applyStart
        return .success(report)
    }

    /// `apply` with the registries in update mode. Tests call it directly with chosen events.
    static func applyTracked(
        _ events: [EventHistory.Event], to tree: DiskTree, options: ScanOptions,
        report: inout UpdateReport, cancel: CancelToken? = nil
    ) -> UpdateFailure? {
        tree.hardlinks.beginUpdate(
            cutoff: tree.scanStart, listedUntil: tree.listedUntil, strict: options.strictHardlinks)
        tree.clones.beginUpdate()
        // The tree's counters stay those of the last full scan; what the re-reads count goes to the report.
        let fullScanStats = tree.stats
        tree.stats = ScanStats()
        defer {
            report.stats = tree.stats
            tree.stats = fullScanStats
            tree.hardlinks.endUpdate()
            _ = tree.hardlinks.takeDrift()
            tree.clones.endUpdate()
        }
        var settled = Set<Int32>()
        let firstNew = tree.nodes.count
        let watchedBefore = tree.linkDirs.filter(\.value.watched)
        if let why = apply(events, to: tree, options: options, report: &report, settled: &settled, cancel: cancel) {
            return why
        }
        // A file that lost its links in every other folder may be gone too, or be a single-link clone now, which counts
        // with its family: its folder, which got no event, is read again. Every round reads folders that this update has
        // not read: it ends.
        while true {
            let dirs = changedLastHolders(in: tree, options: options, settled: settled)
            if dirs.isEmpty { break }
            if let cancel, cancel.isCancelled { return .cancelled }
            let more = Folders(shallow: dirs, idle: dirs)
            if let why = reread(more, in: tree, options: options, report: &report, settled: &settled, cancel: cancel) {
                return why
            }
        }
        watchLinkFolders(tree, before: watchedBefore.keys, firstNew: firstNew)
        return nil
    }

    /// Marks the folders in which the last link of a file can go without an event from now on, and drops the records of
    /// removed folders. A removed one that is back under another name (`fileID`) is watched there.
    private static func watchLinkFolders(_ tree: DiskTree, before: some Sequence<Int32>, firstNew: Int) {
        var moved = Set<UInt64>()
        for id in tree.hardlinks.silentFolders().union(before) {
            if tree.nodes[Int(id)].isDead {
                moved.insert(tree.nodes[Int(id)].fileID)
            } else {
                tree.linkDirs[id, default: LinkFolder(modified: 0)].watched = true
            }
        }
        moved.remove(0)
        guard !moved.isEmpty else { return }
        for i in firstNew..<tree.nodes.count where moved.contains(tree.nodes[i].fileID) && !tree.nodes[i].isDead {
            tree.linkDirs[Int32(i), default: LinkFolder(modified: 0)].watched = true
        }
    }

    /// The folders one pass of an update reads.
    private struct Folders {
        /// Listed again on their own.
        var shallow: Set<Int32>
        /// Walked in full.
        var full: Set<Int32> = []
        /// Of `shallow`: nothing says that these changed. Their re-read counts as a change only if it finds one.
        var idle: Set<Int32>
    }

    /// Replays `events` on `tree`. Work is proportional to the changed directories and their ancestors, the watched
    /// link folders and the large files, not to the size of the tree: child lists are kept on the tree, totals are
    /// fixed up along ancestor chains. `settled` receives the ids of the folders read, walked or removed.
    private static func apply(
        _ events: [EventHistory.Event], to tree: DiskTree, options: ScanOptions,
        report: inout UpdateReport, settled: inout Set<Int32>, cancel: CancelToken?
    ) -> UpdateFailure? {
        let prefixes = rootPrefixes(tree.rootPath, firmlinks: options.firmlinks)
        let aliases = tree.aliases
        // FSEvents keeps no Mount or Unmount event in its history (they are delivered live only), so a volume mounted
        // on a directory of the tree since the snapshot, or unmounted from a recorded mount point, is found in the
        // mount table.
        let mounts =
            options.crossDevices
            ? MountChanges()
            : mountChanges(tree, prefixes: prefixes, aliases: aliases, firmlinks: options.firmlinks)
        // A folder read only in part is read again on every update until a read is complete: the error may be gone
        // without any event. Empty for almost every tree. Known from the previous update of this tree; after a load or a
        // full scan, one pass over the flags.
        let (retry, unreadableBefore) = flaggedFolders(tree)
        tree.incompleteDirs = retry
        tree.unreadableDirs = unreadableBefore
        // Likewise a folder that could not be opened: Full Disk Access granted since the snapshot changes no file, so no
        // event tells. One `open` per unreadable folder; the ones that open now are read again.
        let reopened = unreadableBefore.filter { id in
            let fd = DirReader.openDirectory(tree.path(of: Int(id)), tree.cPath(of: Int(id)), options: options)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }
        // A mount point left out of the scan counts the volume root's own blocks in its parent. No event reaches the parent
        // when the volume under it is swapped or its root grows, so the parents of the recorded mount points are read
        // again on every update (few mounts; none with `--cross-devices`, which enters them).
        let mountParents =
            options.crossDevices
            ? [] : Set(tree.mountPoints.map(\.parent).filter { !tree.nodes[Int($0)].isDead })
        var t = Timings.Lap("apply")
        // The last link of a file that once had several can be removed without an event; the folder's time tells.
        let unlinked = movedLinkDirs(tree, options: options, cancel: cancel)
        t.lap("link folders(\(unlinked.count) changed)")
        // A file that grows while it is open gives no event until it is closed, and a file whose clone or other link
        // goes away gives none at all.
        let largeDirs = changedLargeFileDirs(tree, options: options, cancel: cancel)
        t.lap("large files(\(largeDirs.count) folders of \(tree.largeFiles.count) files changed)")
        if let cancel, cancel.isCancelled { return .cancelled }
        guard
            !events.isEmpty || !mountParents.isEmpty || !mounts.mounted.isEmpty || !mounts.uncovered.isEmpty
                || !retry.isEmpty || !reopened.isEmpty || !unlinked.isEmpty || !largeDirs.isEmpty
        else {
            return nil
        }
        report.mountChanges = mounts.mounted.count + mounts.uncovered.count
        tree.syncLinks()
        t.lap("links")

        // 1. Map each event to the nearest directory we know; a new directory is found by re-reading its parent.
        var full = Set<Int32>()
        var shallow = Set<Int32>()
        for e in events {
            guard let comps = relativeComponents(e.path, prefixes: prefixes, aliases: aliases) else { continue }
            var id: Int32 = 0
            for c in comps {
                guard let child = tree.child(of: id, named: c) else { break }
                id = child
            }
            if e.mustScanSubDirs { full.insert(id) } else { shallow.insert(id) }
        }
        // Its old contents are hidden now; the rescan's own-device check finds the other volume and removes the node.
        full.formUnion(mounts.mounted)
        shallow.formUnion(reopened)
        // The parent's re-read counts the mount point's own space (the volume root's `st_blocks`, as `du -x` does).
        for id in mounts.mounted { shallow.insert(tree.nodes[Int(id)].parent) }
        // The folder under an unmounted volume is visible again: its parent's re-read finds it as a new directory.
        shallow.formUnion(mounts.uncovered)
        // A flagged folder whose own path is gone (renamed or removed) is dropped by its re-read; its parent is read
        // too, so that the folder under its new name is found.
        for id in retry + unlinked {
            shallow.insert(id)
            if id != 0 && !stillSameDirectory(id, in: tree) { shallow.insert(tree.nodes[Int(id)].parent) }
        }
        // Mount parents may be as they were; so may a large file whose name is not UTF-8, which is never found.
        let idle = mountParents.union(largeDirs).subtracting(shallow).subtracting(full)
        shallow.formUnion(idle)
        func underFull(_ id: Int32, includingSelf: Bool) -> Bool {
            var i = includingSelf ? id : tree.nodes[Int(id)].parent
            while i >= 0 {
                if full.contains(i) { return true }
                i = tree.nodes[Int(i)].parent
            }
            return false
        }
        shallow = shallow.filter { !underFull($0, includingSelf: true) }
        full = full.filter { $0 == 0 || !underFull($0, includingSelf: false) }
        t.lap("map(\(shallow.count) shallow, \(full.count) full)")
        let folders = Folders(shallow: shallow, full: full, idle: idle)
        return reread(folders, in: tree, options: options, report: &report, settled: &settled, cancel: cancel)
    }

    /// Steps 2 to 7: reads `folders`, applies the differences, then the registries and the totals. Needs
    /// `tree.incompleteDirs`, `tree.unreadableDirs` and the child links to be current.
    private static func reread(
        _ folders: Folders, in tree: DiskTree, options: ScanOptions, report: inout UpdateReport,
        settled: inout Set<Int32>, cancel: CancelToken?
    ) -> UpdateFailure? {
        func unattributed() -> UpdateFailure { .unattributedHardLink(paths: tree.hardlinks.unattributedPaths) }
        var t = Timings.Lap("apply")
        let (shallow, full, idle) = (folders.shallow, folders.full, folders.idle)
        let (retry, unreadableBefore) = flaggedFolders(tree)
        let firstNew = tree.nodes.count
        tree.hardlinks.trackDrift()

        // 2. Re-read changed directories in parallel, then apply the results in id order.
        // Hard links are claimed only after their old records are dropped.
        let idleBefore = listedFacts(of: idle, in: tree)
        let reread = shallow.sorted()
        let outcomes = readDirectories(
            reread.map { tree.path(of: Int($0)) }, cPaths: reread.map { tree.cPath(of: Int($0)) },
            tree: tree, options: options, cancel: cancel)
        // Check point 4, before any outcome is applied: the outcome of a directory never read is an empty
        // `DirOutcome()`, which would zero that folder.
        if let cancel, cancel.isCancelled { return .cancelled }
        report.dirsRead += reread.count
        t.lap("reread(\(reread.count))")
        if options.strictHardlinks && tree.hardlinks.unattributed { return unattributed() }

        var changed: [Int32] = []  // own sizes or children changed; totals are fixed up from here
        var killRoots: [Int32] = []
        var unreadable: [Int32] = []  // kept, but a full scan would not know what is inside
        var newDirs: [Int32] = []
        var pendingLinks: [(dir: Int32, inode: UInt64, alloc: Int64, logical: Int64, cloneAware: Int64)] = []
        var pendingClones: [(dir: Int32, members: [CloneMember])] = []
        var newMounts: [MountPoint] = []
        var newLargeFiles: [LargeFile] = []
        for (id, out) in zip(reread, outcomes) {
            guard out.opened else {
                if id == 0 { return .rootUnreadable(errno: out.openError) }
                // A raw name that does not open by its bytes may still exist: kept unreadable, like a full scan keeps it.
                if out.isGone && !(out.openError != EXDEV && tree.rawNames[id] != nil) {
                    if out.openError == EXDEV {
                        newMounts.append(MountPoint(parent: tree.nodes[Int(id)].parent, name: tree.nodes[Int(id)].name))
                    }
                    killRoots.append(id)
                } else {
                    // Unreadable (permissions): keep it as a full scan does, empty and counted in openErrors.
                    tree.nodes[Int(id)].ownAlloc = 0
                    tree.nodes[Int(id)].ownLogical = 0
                    tree.nodes[Int(id)].ownFiles = 0
                    tree.nodes[Int(id)].ownCloneAware = 0
                    tree.nodes[Int(id)].unreadable = true
                    tree.nodes[Int(id)].incomplete = false
                    tree.nodes[Int(id)].markers = 0
                    tree.nodes[Int(id)].newestModified = 0
                    tree.stats.openErrors += 1
                    changed.append(id)
                    unreadable.append(id)
                }
                continue
            }
            // The folder's own clusters (`fstat` of the read, which the device check makes anyway) count in the folder.
            tree.nodes[Int(id)].ownAlloc = out.alloc + out.selfAlloc
            tree.nodes[Int(id)].ownLogical = out.logical
            tree.nodes[Int(id)].ownFiles = out.files
            tree.nodes[Int(id)].ownCloneAware = out.cloneAware + out.selfAlloc
            tree.nodes[Int(id)].unreadable = false
            tree.nodes[Int(id)].incomplete = out.incomplete
            // Folder facts from the new listing, as a full scan sets them (chapter 03 §5.2).
            tree.nodes[Int(id)].markers = out.markers
            tree.nodes[Int(id)].newestModified = out.newestModified
            // Sticky (`DiskTree.linkDirs`). The time is from before the listing: a later change is found next time.
            if !out.deferredLinks.isEmpty || tree.linkDirs[id] != nil {
                tree.linkDirs[id, default: LinkFolder(modified: 0)].modified = out.selfModified
            }
            changed.append(id)
            // Children are matched by their bytes: display forms of names that are not UTF-8 can collide.
            let rawAt = Dictionary(out.rawChildDirs.map { ($0.index, $0.bytes) }, uniquingKeysWith: { a, _ in a })
            let listed = out.childDirs.indices.map { ChildKey(name: out.childDirs[$0], raw: rawAt[$0]) }
            var known = Set<ChildKey>()
            // Listed name -> its `ATTR_CMN_FILEID` (0 when not returned).
            let onDisk = Dictionary(zip(listed, out.childIDs), uniquingKeysWith: { a, _ in a })
            let denied = Set(out.deniedChildDirs.map { listed[$0] })
            // Unlisted children of an incomplete read that are another folder now: (old node, its `st_ino`).
            var recreated: [(old: Int32, fileID: UInt64)] = []
            tree.forEachChild(of: id) { c in
                let n = tree.nodes[Int(c)]
                let key = ChildKey(name: n.name, raw: tree.rawNames.isEmpty ? nil : tree.rawNames[c])
                guard let listedID = onDisk[key] else {
                    known.insert(key)
                    // An incomplete listing proves nothing about what it did not list: the child keeps its last result
                    // if it is still there as the same directory of this volume. A rename shows up only as an event on
                    // the parent, so a child that is gone must go now, or it would be counted next to its new name.
                    // A folder deleted and recreated under the name is a new one (chapter 03 §5.2): walked as new.
                    // One `lstat` per unlisted child, only on this error path.
                    guard out.incomplete, let now = directoryID(c, in: tree) else {
                        killRoots.append(c)
                        return
                    }
                    if n.fileID != 0 && now != n.fileID {
                        killRoots.append(c)
                        recreated.append((c, now))
                    }
                    return
                }
                // Another folder under the same name (deleted and recreated since): the old node goes, and the name is
                // handled below as a new child, walked in full. 0 on either side is unknown: no check.
                if n.fileID != 0 && listedID != 0 && listedID != n.fileID {
                    killRoots.append(c)
                    return
                }
                // Unknown so far (a snapshot written without identities): learned from this listing.
                if n.fileID == 0 { tree.nodes[Int(c)].fileID = listedID }
                known.insert(key)
                // A permission change shows up only as an event on the parent. A child we can no longer list is
                // emptied like a full scan leaves it.
                // A child re-read or rescanned on its own is settled there.
                if shallow.contains(c) || full.contains(c) { return }
                let denied = denied.contains(key)
                if denied && !n.unreadable {
                    tree.nodes[Int(c)].ownAlloc = 0
                    tree.nodes[Int(c)].ownLogical = 0
                    tree.nodes[Int(c)].ownFiles = 0
                    tree.nodes[Int(c)].ownCloneAware = 0
                    tree.nodes[Int(c)].unreadable = true
                    tree.nodes[Int(c)].incomplete = false
                    tree.nodes[Int(c)].markers = 0
                    tree.nodes[Int(c)].newestModified = 0
                    changed.append(c)
                    unreadable.append(c)
                }
                // An unreadable child that can be opened again is in `shallow` (`reopened`): permissions alone do not
                // tell, a privacy (TCC) denial leaves them as they are.
            }
            for (k, name) in out.childDirs.enumerated() where !known.contains(listed[k]) {
                newDirs.append(Int32(tree.nodes.count))
                if let r = rawAt[k] { tree.rawNames[Int32(tree.nodes.count)] = r }
                tree.nodes.append(DirNode(parent: id, name: name, fileID: out.childIDs[k]))
            }
            for r in recreated {
                newDirs.append(Int32(tree.nodes.count))
                if let raw = tree.rawNames[r.old] { tree.rawNames[Int32(tree.nodes.count)] = raw }
                tree.nodes.append(DirNode(parent: id, name: tree.nodes[Int(r.old)].name, fileID: r.fileID))
            }
            for name in out.mountPoints { newMounts.append(MountPoint(parent: id, name: name)) }
            // `accessed` of a folder's records is only as new as its last listing: reading a file makes no FSEvents
            // event, so an update does not re-read its folder. Cleanup (F-077) must treat it as a lower bound.
            for var f in out.largeFiles {
                f.dir = id
                newLargeFiles.append(f)
            }
            for l in out.deferredLinks { pendingLinks.append((id, l.inode, l.alloc, l.logical, l.cloneAware)) }
            if !out.cloneMembers.isEmpty { pendingClones.append((id, out.cloneMembers)) }
        }
        t.lap("diff")

        // 3. Mark removed directories and the old contents of fully rescanned ones, walking only those subtrees.
        tree.syncLinks()
        // Sparse: proportional to the changed directories, not to the tree.
        var affected = shallow.union(full)
        affected.formUnion(unreadable)
        var stack: [Int32] = []
        func kill(_ root: Int32) {
            stack.append(root)
            while let i = stack.popLast() {
                guard !tree.nodes[Int(i)].isDead else { continue }
                tree.forEachChild(of: i) { stack.append($0) }
                tree.nodes[Int(i)].parent = DirNode.dead
                tree.linkDirs[i] = nil
                affected.insert(i)
                report.dirsRemoved += 1
            }
        }
        for id in killRoots where !tree.nodes[Int(id)].isDead {
            changed.append(tree.nodes[Int(id)].parent)
            kill(id)
        }
        for id in full.sorted() + unreadable {
            changed.append(id)
            var kids: [Int32] = []
            tree.forEachChild(of: id) { kids.append($0) }
            kids.forEach(kill)
        }
        // A rescanned folder may be another one under the same name (deleted and recreated, with no event on the
        // parent): its identity is unknown until the parent's next listing sets it, so that listing does not walk it
        // again. The root keeps its `st_ino`.
        for id in full where id != 0 { tree.nodes[Int(id)].fileID = 0 }
        // The walk sets the time of a folder in which it finds links; of the others it is not known.
        for id in full { tree.linkDirs[id]?.modified = 0 }
        t.lap("dead")
        // Every record of a re-read, rescanned or removed directory is dropped; the re-read puts back what is still there.
        tree.hardlinks.forget(affected)
        tree.clones.forget(affected)
        // Likewise the mount points listed by those directories; the re-reads and rescans record the current ones.
        tree.mountPoints.removeAll { affected.contains($0.parent) }
        tree.mountPoints += newMounts
        // Likewise the large-file records (chapter 03 §5.2): a re-read replaces its directory's; a rescan below adds
        // the records of its subtree. A re-read folder removed meanwhile (its parent's listing lost it) keeps none.
        if !tree.largeFiles.isEmpty { tree.largeFiles.removeAll { affected.contains($0.dir) } }
        tree.largeFiles += newLargeFiles.lazy.filter { !tree.nodes[Int($0.dir)].isDead }
        t.lap("forget")

        // One registry lock for every deferred link of the re-reads.
        let liveLinks = pendingLinks.filter { !tree.nodes[Int($0.dir)].isDead }
        for (l, counted) in zip(liveLinks, tree.hardlinks.claim(liveLinks)) where counted {
            tree.nodes[Int(l.dir)].ownAlloc += l.alloc
            tree.nodes[Int(l.dir)].ownLogical += l.logical
            tree.nodes[Int(l.dir)].ownCloneAware += l.cloneAware
            tree.nodes[Int(l.dir)].ownFiles += 1
        }
        for c in pendingClones where !tree.nodes[Int(c.dir)].isDead {
            tree.nodes[Int(c.dir)].ownCloneAware += tree.clones.claim(c.members, by: c.dir).bytes
        }

        // 4. Walk new directories and flagged subtrees in one parallel pass.
        // A flagged directory may have been removed by its parent's re-read (deleted, or now a mount point); a dead
        // node has no path of its own.
        let targets = (full.sorted() + newDirs).filter { !tree.nodes[Int($0)].isDead }
        report.subtreesScanned = targets.count
        let gone = Scanner.rescanSubtrees(targets, in: tree, options: options, checkRootDevice: true, cancel: cancel)
        // Check point 5: the walk may have stopped early, leaving queued folders empty.
        if let cancel, cancel.isCancelled { return .cancelled }
        if let e = gone[0] { return .rootUnreadable(errno: e) }
        for (id, e) in gone where e == EXDEV || tree.rawNames[id] == nil {
            if e == EXDEV {
                tree.mountPoints.append(MountPoint(parent: tree.nodes[Int(id)].parent, name: tree.nodes[Int(id)].name))
            }
            changed.append(tree.nodes[Int(id)].parent)
            tree.nodes[Int(id)].parent = DirNode.dead
            tree.linkDirs[id] = nil
            report.dirsRemoved += 1
        }
        t.lap("rescan(\(targets.count))")
        tree.hardlinks.vetRelinked()
        if options.strictHardlinks && tree.hardlinks.unattributed { return unattributed() }

        // 5. A file changed through a link in a directory that does not own it: if only that directory got an
        // event, the owner was not re-read and still counts the old size.
        for (dir, d) in tree.hardlinks.takeDrift() where !tree.nodes[Int(dir)].isDead {
            tree.nodes[Int(dir)].ownAlloc += d.alloc
            tree.nodes[Int(dir)].ownLogical += d.logical
            tree.nodes[Int(dir)].ownCloneAware += d.cloneAware
            changed.append(dir)
        }

        // 6. An inode whose owner lost its link while another directory still has one moves to that directory;
        // likewise a clone family whose owner lost its member.
        for m in tree.hardlinks.resolveOrphans() {
            tree.nodes[Int(m.dir)].ownAlloc += m.alloc
            tree.nodes[Int(m.dir)].ownLogical += m.logical
            tree.nodes[Int(m.dir)].ownCloneAware += m.cloneAware
            tree.nodes[Int(m.dir)].ownFiles += 1
            changed.append(m.dir)
        }
        for m in tree.clones.resolveOrphans() {
            tree.nodes[Int(m.dir)].ownCloneAware += m.alloc
            changed.append(m.dir)
        }
        // 7. A family that is new to the tree although its original was already there: the original was cloned
        // after the snapshot and its directory, not re-read, still counts it as a plain file. That directory
        // becomes the owner; the member's directory stops counting it. Costs two syscalls per such family.
        tree.syncLinks()
        let adopted: [Int32]
        switch adoptOriginals(
            tree.clones.takeCreated(), in: tree, prefixes: rootPrefixes(tree.rootPath, firmlinks: options.firmlinks),
            settled: { Int($0) < firstNew && !affected.contains($0) })
        {
        case .success(let dirs): adopted = dirs
        case .failure(let why): return why
        }
        changed += adopted
        changed += Scanner.applyPreferredOriginals(tree)
        t.lap("links+orphans(\(adopted.count) clone originals adopted)")

        // A record whose directory was removed after it was made (its parent re-read as gone), or made twice.
        var seen = Set<MountPoint>()
        tree.mountPoints.removeAll { tree.nodes[Int($0.parent)].isDead || !seen.insert($0).inserted }
        tree.largeFiles.removeAll { tree.nodes[Int($0.dir)].isDead }

        tree.updateTotals(changed: changed, firstNew: firstNew)
        t.lap("totals")
        // Only folders read in this update can have become incomplete.
        var flagged = Set(retry)
        flagged.formUnion(reread)
        flagged.formUnion(targets)
        for i in firstNew..<tree.nodes.count where tree.nodes[i].incomplete { flagged.insert(Int32(i)) }
        tree.incompleteDirs = flagged.filter { tree.nodes[Int($0)].incomplete && !tree.nodes[Int($0)].isDead }.sorted()
        // Likewise unreadable, plus the children a listing showed as denied.
        flagged.formUnion(unreadableBefore)
        flagged.formUnion(unreadable)
        for i in firstNew..<tree.nodes.count where tree.nodes[i].unreadable { flagged.insert(Int32(i)) }
        tree.unreadableDirs = flagged.filter { tree.nodes[Int($0)].unreadable && !tree.nodes[Int($0)].isDead }.sorted()

        // What a re-read changed in another folder (a size or an owner that moved) is a change too.
        if !changed.contains(where: { !idle.contains($0) }) {
            let after = listedFacts(of: idle, in: tree)
            report.dirsUnchanged += idle.count { idleBefore[$0] == after[$0] && shallow.contains($0) }
        }
        settled.formUnion(affected)
        return nil
    }

    // MARK: Changes without an event

    /// The indices in `0..<count` for which `test` is true, in order, tested on up to `threads` threads. `test` makes a
    /// syscall or two. After a cancel the rest are not tested: the caller checks the token.
    private static func indices(
        _ count: Int, threads: Int, cancel: CancelToken?, where test: @Sendable (Int) -> Bool
    ) -> [Int] {
        let chunk = 32
        guard count > chunk else { return (0..<count).filter(test) }
        var hits = [Bool](repeating: false, count: count)
        let next = Atomic<Int>(0)
        hits.withUnsafeMutableBufferPointer { buf in
            // Each index is written by exactly one worker; `concurrentPerform` returns after all of them finish.
            nonisolated(unsafe) let out = buf
            DispatchQueue.concurrentPerform(iterations: min(threads, (count + chunk - 1) / chunk)) { _ in
                while cancel?.isCancelled != true {
                    let start = next.wrappingAdd(chunk, ordering: .relaxed).oldValue
                    guard start < count else { break }
                    for i in start..<min(start + chunk, count) { out[i] = test(i) }
                }
            }
        }
        return hits.indices.filter { hits[$0] }
    }

    /// The watched folders of `DiskTree.linkDirs` that changed since their last listing, by their modification time, or
    /// that can no longer be examined. One `lstat` per watched folder.
    private static func movedLinkDirs(_ tree: DiskTree, options: ScanOptions, cancel: CancelToken?) -> [Int32] {
        // In id order: neighbours in the tree share most of their path in the kernel's name cache.
        // An unreadable one is empty in the tree and is read when it opens again (`reopened`).
        let dirs = tree.linkDirs.filter { $0.value.watched && !tree.nodes[Int($0.key)].unreadable }
            .sorted { $0.key < $1.key }
            .map { (id: $0.key, modified: $0.value.modified) }
        return indices(dirs.count, threads: options.threads, cancel: cancel) { k in
            hasMoved(dirs[k].id, since: dirs[k].modified, in: tree)
        }.map { dirs[$0].id }
    }

    /// The folder's modification time is not `modified`, or it cannot be examined. One `lstat`.
    private static func hasMoved(_ id: Int32, since modified: Int64, in tree: DiskTree) -> Bool {
        var st = stat()
        let found = tree.cPath(of: Int(id)).map { lstat($0, &st) } ?? lstat(tree.path(of: Int(id)), &st)
        return found != 0 || Scanner.nanoseconds(st.st_mtimespec) != modified
    }

    /// The folders of the large files that are no longer as recorded. One `getattrlist` per record.
    private static func changedLargeFileDirs(
        _ tree: DiskTree, options: ScanOptions, cancel: CancelToken?
    ) -> Set<Int32> {
        let files = tree.largeFiles
        let changed = indices(files.count, threads: options.threads, cancel: cancel) { k in
            let dir = Int(files[k].dir)
            var path = tree.cPath(of: dir).map { Array($0.dropLast()) } ?? tree.path(of: dir).utf8CString.dropLast()
            path.append(CChar(UInt8(ascii: "/")))
            path += files[k].name.utf8CString
            return FileFacts.read(path)?.matches(files[k]) != true
        }
        return Set(changed.map { files[$0].dir })
    }

    /// The folders, `settled` left out, with a file that lost its links in every other folder of the tree and is gone too,
    /// or is a single-link full clone now. Costs one `lstat` per folder, and then two syscalls per file, or one listing of
    /// a folder with many such files (the store of a removed project).
    private static func changedLastHolders(
        in tree: DiskTree, options: ScanOptions, settled: Set<Int32>
    ) -> Set<Int32> {
        var held: [Int32: Set<UInt64>] = [:]
        for h in tree.hardlinks.takeLastHolders() where !settled.contains(h.dir) {
            held[h.dir, default: []].insert(h.inode)
        }
        var fs = statfs()
        guard !held.isEmpty, statfs(tree.rootPath, &fs) == 0 else { return [] }
        let fsid = fs.f_fsid
        let folders = held.sorted { $0.key < $1.key }
        let config = DirReader.Config(rootDev: tree.rootDev, options: options)
        let changed = indices(folders.count, threads: options.threads, cancel: nil) { k in
            let (dir, inodes) = folders[k]
            // A file that is gone, or only elsewhere now, changed the folder, though it may have made no event.
            if hasMoved(dir, since: tree.linkDirs[dir]?.modified ?? 0, in: tree) { return true }
            if inodes.count > 16 {
                let reader = DirReader(config)
                defer { reader.deallocate() }
                var links = LinkBatch(keepNames: false)
                let out = reader.read(tree.path(of: Int(dir)), cPath: tree.cPath(of: Int(dir)), links: &links)
                return !out.opened || out.incomplete || out.cloneMembers.contains { inodes.contains($0.fileID) }
            }
            return inodes.contains { inode in
                guard let f = FileFacts.read(fileID: inode, on: fsid)?.facts else { return true }
                return f.isRegular && f.links == 1 && f.sharesAllBlocks && f.cloneID != 0
            }
        }
        return Set(changed.map { folders[$0].key })
    }

    /// The live `incomplete` and `unreadable` folders: as the previous update of this tree left them, or after a load or
    /// a full scan by one pass over the flags.
    private static func flaggedFolders(_ tree: DiskTree) -> (incomplete: [Int32], unreadable: [Int32]) {
        if let incomplete = tree.incompleteDirs, let unreadable = tree.unreadableDirs {
            return (
                incomplete.filter { tree.nodes[Int($0)].incomplete && !tree.nodes[Int($0)].isDead },
                unreadable.filter { tree.nodes[Int($0)].unreadable && !tree.nodes[Int($0)].isDead }
            )
        }
        return tree.nodes.withUnsafeBufferPointer { nodes in
            var incomplete: [Int32] = [], unreadable: [Int32] = []
            for i in nodes.indices where (nodes[i].incomplete || nodes[i].unreadable) && !nodes[i].isDead {
                if nodes[i].incomplete { incomplete.append(Int32(i)) }
                if nodes[i].unreadable { unreadable.append(Int32(i)) }
            }
            return (incomplete, unreadable)
        }
    }

    /// What the tree keeps of a folder's own listing. Access times are left out: reading a file is no change, and the
    /// recorded ones are only a lower bound anyway.
    private struct ListedFacts: Equatable {
        var sizes: [Int64]
        var unreadable: Bool, incomplete: Bool
        var markers: UInt32, newestModified: UInt32
        var mountPoints: Set<String> = []
        var largeFiles: [LargeFile] = []
    }

    private static func listedFacts(of ids: Set<Int32>, in tree: DiskTree) -> [Int32: ListedFacts] {
        guard !ids.isEmpty else { return [:] }
        var out: [Int32: ListedFacts] = [:]
        for id in ids where !tree.nodes[Int(id)].isDead {
            let n = tree.nodes[Int(id)]
            out[id] = ListedFacts(
                sizes: [n.ownAlloc, n.ownLogical, n.ownFiles, n.ownCloneAware], unreadable: n.unreadable,
                incomplete: n.incomplete, markers: n.markers, newestModified: n.newestModified)
        }
        for m in tree.mountPoints where ids.contains(m.parent) { out[m.parent]?.mountPoints.insert(m.name) }
        for var f in tree.largeFiles where ids.contains(f.dir) {
            f.accessed = 0
            out[f.dir]?.largeFiles.append(f)
        }
        for id in out.keys { out[id]!.largeFiles.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) } }
        return out
    }

    struct MountChanges {
        /// Live directories of the tree on which another volume is mounted now.
        var mounted: [Int32] = []
        /// Directories listing a recorded mount point that is no longer one.
        var uncovered: [Int32] = []
    }

    /// Compares the mount table with the tree. `mounted`: live directories of the tree on which another volume is
    /// mounted now; a full scan never has a node for a mount point, so each one was mounted after the snapshot.
    /// `uncovered`: parents of recorded mount points (`DiskTree.mountPoints`) that are no longer in the mount table.
    /// One `getfsstat` per update; the child links are synced and `lstat` called only for mount points inside the root,
    /// the tree lookup first (no `lstat` of an unrelated, perhaps slow, network volume). A volume on our own device
    /// (the data volume of the boot volume group) is part of the tree. If the table cannot be read, every recorded
    /// mount point's parent is re-read: a few directory listings, never a stale folder.
    /// The mount table names a mount point by its firmlink path (`/private/tmp/t/mnt`); for a root given by its
    /// data-volume path (`/System/Volumes/Data/private/tmp/t`, or the data volume itself) such a name is rewritten to
    /// the data-volume form before it is matched. A recorded mount point not found in the table is checked with one
    /// `lstat` before it is called gone: the table keeps the old name after a parent is renamed.
    static func mountChanges(
        _ tree: DiskTree, prefixes: [String], aliases: [FirmlinkTable.Alias],
        firmlinks: FirmlinkTable
    ) -> MountChanges {
        var out = MountChanges()
        let onDataVolume =
            !firmlinks.dataRoot.isEmpty
            && FirmlinkTable.isInside(tree.rootPath, firmlinks.dataRoot, orEqual: true)
        let recordedParents = { Array(Set(tree.mountPoints.map(\.parent))) }
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else {
            out.uncovered = recordedParents()
            return out
        }
        // Room for a few mounts made between the two calls. Plain C structs: the kernel fills the first `got`.
        let capacity = Int(count) + 8
        let mounts = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { mounts.deallocate() }
        let got = getfsstat(mounts, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard got > 0 else {
            out.uncovered = recordedParents()
            return out
        }
        var synced = false
        var current = Set<MountPoint>()
        for i in 0..<Int(got) {
            let path = withUnsafeBytes(of: mounts[i].f_mntonname) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            var comps = relativeComponents(path, prefixes: prefixes, aliases: aliases)
            if comps == nil && onDataVolume, let dataPath = firmlinks.dataVolumePath(path) {
                comps = relativeComponents(dataPath, prefixes: prefixes, aliases: aliases)
            }
            guard let comps, let last = comps.last else { continue }
            if !synced {
                tree.syncLinks()
                synced = true
            }
            var parent: Int32 = 0
            var found = true
            for c in comps.dropLast() {
                guard let child = tree.child(of: parent, named: c) else {
                    found = false
                    break
                }
                parent = child
            }
            guard found else { continue }
            let name = String(last)
            current.insert(MountPoint(parent: parent, name: name))
            guard let id = tree.child(of: parent, named: last) else { continue }
            var st = stat()
            if lstat(path, &st) == 0 && st.st_dev == tree.rootDev { continue }
            out.mounted.append(id)
        }
        var parents = Set<Int32>()
        for m in tree.mountPoints where !current.contains(m) && !tree.nodes[Int(m.parent)].isDead {
            // Still another volume's root under the tree's name for it: not gone.
            let base = tree.path(of: Int(m.parent))
            var st = stat()
            if lstat((base == "/" ? "" : base) + "/" + m.name, &st) == 0 && st.st_dev != tree.rootDev { continue }
            if parents.insert(m.parent).inserted { out.uncovered.append(m.parent) }
        }
        return out
    }

    /// `st_ino` of the directory at `c`'s path, or nil when there is none on the tree's volume (one `lstat`, by bytes
    /// when it has a raw name).
    private static func directoryID(_ c: Int32, in tree: DiskTree) -> UInt64? {
        var st = stat()
        let found = tree.cPath(of: Int(c)).map { lstat($0, &st) } ?? lstat(tree.path(of: Int(c)), &st)
        return found == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_dev == tree.rootDev ? st.st_ino : nil
    }

    /// `c`'s path still holds a directory on the tree's volume, and the same one when its identity is known.
    private static func stillSameDirectory(_ c: Int32, in tree: DiskTree) -> Bool {
        guard let now = directoryID(c, in: tree) else { return false }
        let id = tree.nodes[Int(c)].fileID
        return id == 0 || now == id
    }

    /// Reads each directory once with up to `options.threads` workers; results are in input order.
    /// Invariant: nothing mutates the hard-link table while this runs. Workers only call `vet`, once per directory,
    /// which reads the table under its lock; every claim is deferred (`DirOutcome.deferredLinks`) and made after
    /// `forget`, on one thread.
    /// `cPaths[k]`, when set, is what is opened for `paths[k]` (`DiskTree.cPath(of:)`).
    static func readDirectories(
        _ paths: [String], cPaths: [[CChar]?], tree: DiskTree,
        options: ScanOptions, cancel: CancelToken? = nil
    ) -> [DirOutcome] {
        guard !paths.isEmpty else { return [] }
        // The tree's own large-file threshold, as `Scanner.rescanSubtrees` uses.
        var readOptions = options
        readOptions.largeFileMin = tree.largeFileMin
        let config = DirReader.Config(
            rootDev: tree.rootDev, options: readOptions, isReread: true,
            exclusions: tree.exclusions, checkOwnDevice: true, allocUnit: Scanner.allocationUnit(of: tree.rootPath))
        let hardlinks = tree.hardlinks
        var results = [DirOutcome](repeating: DirOutcome(), count: paths.count)
        let nextIndex = Atomic<Int>(0)
        let workers = min(options.threads, paths.count)
        #if DEBUG
            let debugDirs = Atomic<Int>(0)
        #endif
        results.withUnsafeMutableBufferPointer { buf in
            // Each index is written by exactly one worker; `concurrentPerform` returns after all of them finish.
            nonisolated(unsafe) let out = buf
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                let reader = DirReader(config)
                defer { reader.deallocate() }
                var links = LinkBatch(keepNames: true)
                while true {
                    // Stopped: no new index is taken; the caller checks the token before using any outcome.
                    if let cancel, cancel.isCancelled { break }
                    let k = nextIndex.wrappingAdd(1, ordering: .relaxed).oldValue
                    guard k < paths.count else { break }
                    let dirPath = paths[k]
                    var t0 = Timings.enabled ? Timings.Lap("apply") : nil
                    out[k] = reader.read(dirPath, cPath: cPaths[k], statSelf: true, links: &links)
                    if !links.links.isEmpty {
                        // One registry lock for the directory's links (chapter 01 §4.4); their claims are deferred.
                        hardlinks.vet(&links, dirPath: dirPath)
                        out[k].deferredLinks = links.links.map { ($0.inode, $0.alloc, $0.logical, $0.cloneAware) }
                    }
                    #if DEBUG
                        if options.faults.cancelAfterDirs != nil || options.faults.sigintAfterDirs != nil {
                            let n = debugDirs.wrappingAdd(1, ordering: .relaxed).newValue
                            if n == options.faults.cancelAfterDirs { cancel?.cancel() }
                            if n == options.faults.sigintAfterDirs { DirFaults.sendSIGINT(cancel: cancel) }
                        }
                    #endif
                    if let mark = t0?.mark, ContinuousClock.now - mark > .milliseconds(20) {
                        t0?.lap("  slow read: \(out[k].files) files, \(dirPath)")
                    }
                }
            }
        }
        return results
    }

    /// For each family in `created` whose original file was not seen by this update: if the original is a single-link
    /// full clone of the family in a listed (not unreadable) directory that `settled` says was not re-read, that directory
    /// becomes the owner (it counts the file already) and the previous owner stops counting it.
    /// Fails for a new family without an original that has more members than this update saw: a lone clone (which has no
    /// clone flag and no record) may be counted as a plain file in a folder that got no event, and nothing names it.
    private static func adoptOriginals(
        _ created: [(cloneID: UInt64, family: CloneRegistry.Created)], in tree: DiskTree, prefixes: [String],
        settled: (Int32) -> Bool
    ) -> Result<[Int32], UpdateFailure> {
        guard !created.isEmpty else { return .success([]) }
        var fs = statfs()
        guard statfs(tree.rootPath, &fs) == 0 else { return .success([]) }
        var changed: [Int32] = []
        var unresolved: [String] = []
        for (cid, family) in created {
            guard let e = tree.clones.entry(cid), e.original < 0, e.owner >= 0 else { continue }
            guard let (original, path) = FileFacts.read(fileID: cid, on: fs.f_fsid), original.isRegular,
                original.cloneID == cid, original.sharesAllBlocks
            else {
                if family.wasRecorded { continue }  // the scan or update that recorded it looked, or read everything
                // While the original shares its blocks, every other member has the flag, and so a record.
                if let (member, path) = FileFacts.read(fileID: family.member, on: fs.f_fsid), member.cloneID == cid,
                    member.sharesAllBlocks, member.cloneRefs > family.claimed
                {
                    unresolved.append(path)
                }
                continue
            }
            guard original.links == 1,
                let comps = relativeComponents(path, prefixes: prefixes, aliases: tree.aliases), !comps.isEmpty
            else { continue }
            var dir: Int32 = 0
            var found = true
            for c in comps.dropLast() {
                guard let child = tree.child(of: dir, named: c) else { found = false; break }
                dir = child
            }
            guard found, !tree.nodes[Int(dir)].isDead, !tree.nodes[Int(dir)].unreadable, settled(dir) else { continue }
            // Its directory's listing predates the clone: the large-file record learns that it shares all its blocks
            // now, as a full scan would see it.
            if let k = tree.largeFiles.firstIndex(where: { $0.dir == dir && $0.fileID == cid }) {
                tree.largeFiles[k].sharesAllBlocks = true
            }
            guard let moved = tree.clones.adopt(cid, by: dir) else { continue }
            tree.nodes[Int(moved.previous)].ownCloneAware -= moved.alloc
            changed.append(moved.previous)
        }
        return unresolved.isEmpty ? .success(changed) : .failure(.unresolvedClone(paths: unresolved))
    }

    /// FSEvents may report a path through the Data volume's firmlink rather than the path we scanned, and the mount
    /// table names mount points that way: a root given by its data-volume path
    /// (`/System/Volumes/Data/private/tmp/t`) is also matched under its firmlink spelling (`/private/tmp/t`).
    static func rootPrefixes(_ root: String, firmlinks: FirmlinkTable = .system) -> [String] {
        var out = [root]
        if let real = realpath(root, nil) {
            out.append(String(cString: real))
            free(real)
        }
        // Never inside the tree: a firmlink source lies on the system volume, outside /System/Volumes/Data.
        if let linked = firmlinks.firmlinkPath(root) { out.append(linked) }
        // Only a twin outside the tree: for "/" or "/System" this path is a real directory of the tree itself
        // (events there must keep their own path), not another view of the root.
        let twin = "/System/Volumes/Data" + (root == "/" ? "" : root)
        if !FirmlinkTable.isInside(twin, root, orEqual: true) { out.append(twin) }
        return Array(Set(out.map { $0 == "/" ? "" : $0 }))
    }

    /// Components of `path` below the tree's root, or nil when it is outside. A data-volume path the tree reaches
    /// through a firmlink is first rewritten to the firmlink path.
    static func relativeComponents(
        _ path: String, prefixes: [String],
        aliases: [FirmlinkTable.Alias] = []
    ) -> [Substring]? {
        var p = PathBytes.trimmed(Substring(path))
        if !aliases.isEmpty { p = aliases.translate(p) }
        for prefix in prefixes {
            if let below = PathBytes.rest(of: p, after: Substring(prefix)) { return PathBytes.components(below) }
        }
        return nil
    }
}

// MARK: - FSEvents history replay

final class EventHistory: @unchecked Sendable {
    struct Event {
        let path: String
        let mustScanSubDirs: Bool
    }

    private enum Phase { case history, live, finished }

    var events: [Event] = []
    /// Set when FSEvents reports lost history: the flag names and the event path.
    var untrusted: (flags: [String], path: String)?
    /// Id of the barrier event: every change made before `fetch` was called has an id at or below it.
    private(set) var barrierId: FSEventStreamEventId = 0
    /// The pre-marker's event was delivered, and whether its first delivery came in the live phase.
    private(set) var preMarkerSeen = false
    private(set) var preMarkerLive = false
    /// A replay delivered the pre-marker from fseventsd's log (in its history phase).
    private(set) var preMarkerInHistory = false
    /// Replays run after the main stream because the pre-marker came only live.
    private(set) var confirmReplays = 0
    private var preMarkerId: FSEventStreamEventId = 0
    /// Highest live barrier-path event seen before the pre-marker.
    private var pendingBarrierId: FSEventStreamEventId = 0
    /// The stream ends at HistoryDone: no barrier, no live phase.
    private var replayOnly = false
    private var phase = Phase.history
    private var barrierPaths: Set<String> = []
    private var preMarkerPaths: Set<String> = []
    private let historyDone = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)

    /// Replays every directory-level event under `root` since `since`, up to a barrier event made by this call.
    ///
    /// HistoryDone alone is not enough: fseventsd assigns event ids when it reads the kernel queue, so a change
    /// finished just before this call may still be unnumbered (its id will be above `FSEventsGetCurrentEventId()`)
    /// and is delivered as a live event after HistoryDone. `FSEventStreamFlushSync` does not wait for it either.
    /// So after HistoryDone we create a file in a private directory that the same stream watches: the kernel
    /// queues that event after every earlier change, and the stream delivers in id order, so once it arrives
    /// every earlier change under `root` has been delivered.
    ///
    /// That covers only the live part. A change numbered at or below the stream's start id comes only from the
    /// replay of fseventsd's log, which fseventsd writes late under load. So before the stream is created we make a
    /// pre-marker file in the same private directory: it is made after every change the update must see, so its id is
    /// above theirs, and the log is written in id order. A replay that delivers the pre-marker from the log (in its
    /// history phase) has therefore delivered every change below it. A pre-marker that comes only live proves nothing
    /// about the log: then the history is replayed again, from the same id and without a barrier, until a replay
    /// delivers the pre-marker from the log (its events are added), or `historyGap` after the confirm limit.
    ///
    /// The pre-marker lives on the volume of the temporary folder: it vouches for fseventsd's log of that volume
    /// only. For a root on another volume it gives no guarantee about that volume's log.
    /// With `cancel` set while it waits, the stream is stopped and released, the barrier directory removed, and the
    /// result is `.cancelled` (chapter 03 §7.3, check point 2).
    static func fetch(root: String, since: FSEventStreamEventId, cancel: CancelToken? = nil) -> Result<
        EventHistory, UpdateFailure
    > {
        fetch(root: root, since: since, cancel: cancel, into: EventHistory())
    }

    #if DEBUG
        static func fetch(
            root: String, since: FSEventStreamEventId, cancel: CancelToken? = nil, faults: HistoryFaults
        ) -> Result<EventHistory, UpdateFailure> {
            let history = EventHistory()
            history.faults = faults
            return fetch(root: root, since: since, cancel: cancel, into: history)
        }

        var faults = HistoryFaults()
        /// Index of this stream in one `fetch`: 0 for the main stream, 1... for the confirming replays.
        private var streamIndex = 0
        private var droppedPreMarkerId: FSEventStreamEventId?
        private var heldPreMarker: (id: FSEventStreamEventId, live: Bool)?
    #endif

    private static func fetch(
        root: String, since: FSEventStreamEventId, cancel: CancelToken?, into history: EventHistory
    ) -> Result<EventHistory, UpdateFailure> {
        var tempRoot = NSTemporaryDirectory()
        #if DEBUG
            if let root = history.faults.barrierRoot { tempRoot = root }
        #endif
        guard let barrierDir = makeBarrierDir(in: tempRoot) else {
            return .failure(.streamFailed("barrier directory: \(String(cString: strerror(errno)))"))
        }
        let marker = barrierDir + "/barrier"
        let preDir = barrierDir + "/pre", preMarker = preDir + "/marker"
        defer {
            unlink(preMarker)
            rmdir(preDir)
            unlink(marker)
            rmdir(barrierDir)
        }
        let barrierPaths = Set(Incremental.rootPrefixes(barrierDir))
        let preMarkerPaths = Set(Incremental.rootPrefixes(preDir))
        history.barrierPaths = barrierPaths
        history.preMarkerPaths = preMarkerPaths
        // After every change the update must see, before the stream starts.
        guard mkdir(preDir, 0o700) == 0 else {
            return .failure(.streamFailed("pre-marker: \(String(cString: strerror(errno)))"))
        }
        let preFd = open(preMarker, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard preFd >= 0 else { return .failure(.streamFailed("pre-marker: \(String(cString: strerror(errno)))")) }
        close(preFd)

        // 30 s for the history replay; the barrier event, made after it, gets its own short timeout.
        #if DEBUG
            let historyLimit = history.faults.historyLimit ?? 30, barrierLimit = history.faults.barrierLimit ?? 2
            let confirmLimit = history.faults.confirmLimit ?? .seconds(2)
        #else
            let historyLimit = 30, barrierLimit = 2
            let confirmLimit = Duration.seconds(2)
        #endif
        var failure = history.run(
            paths: [root, barrierDir], since: since, historyLimit: historyLimit, barrier: (marker, barrierLimit),
            cancel: cancel)
        if history.untrusted == nil && failure == nil && !history.preMarkerInHistory {
            // The pre-marker came only live: replay the log again until it holds the pre-marker.
            let deadline = ContinuousClock.now + confirmLimit
            var confirmed = false
            repeat {
                if let cancel, cancel.isCancelled {
                    failure = .cancelled
                    break
                }
                history.confirmReplays += 1
                let replay = EventHistory()
                replay.barrierPaths = barrierPaths
                replay.preMarkerPaths = preMarkerPaths
                #if DEBUG
                    replay.faults = history.faults
                    replay.streamIndex = history.confirmReplays
                #endif
                // A replay waits at most the confirm time left (whole seconds, at least 1), not the full history limit.
                let left = Int((deadline - ContinuousClock.now).components.seconds) + 1
                failure = replay.run(
                    paths: [root, barrierDir], since: since, historyLimit: min(historyLimit, max(1, left)),
                    barrier: nil, cancel: cancel)
                if let lost = replay.untrusted { history.untrusted = lost }
                if history.untrusted != nil || failure != nil { break }
                confirmed = replay.preMarkerInHistory
                // Only the replay that holds the pre-marker adds events; the ones before it are partial copies of it.
                if confirmed { history.events += replay.events }
                if !confirmed { usleep(50_000) }
            } while !confirmed && ContinuousClock.now < deadline
            if failure == nil && !confirmed { failure = .historyGap }
        }
        // The user asked to stop: no other outcome matters, and none would lead to a full scan.
        if case .cancelled? = failure { return .failure(.cancelled) }
        if let lost = history.untrusted { return .failure(.historyUntrusted(flags: lost.flags, path: lost.path)) }
        // A barrier wait that ended without the pre-marker: part of the history below the stream start is missing.
        if case .barrierTimeout? = failure, !history.preMarkerSeen { return .failure(.historyGap) }
        if let failure { return .failure(failure) }
        return .success(history)
    }

    /// Runs one stream over `paths` from `since`. With `barrier`, after HistoryDone the barrier file is made and the
    /// stream runs until its event (or the limit); without, the stream ends at HistoryDone (a replay of the log only).
    private func run(
        paths: [String], since: FSEventStreamEventId, historyLimit: Int, barrier: (path: String, limit: Int)?,
        cancel: CancelToken?
    ) -> UpdateFailure? {
        replayOnly = barrier == nil
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot)
        guard
            let stream = FSEventStreamCreate(
                kCFAllocatorDefault, EventHistory.callback, &context, paths as CFArray, since, 0, flags)
        else {
            return .streamFailed("FSEventStreamCreate")
        }
        let queue = DispatchQueue(label: "Fil.fsevents")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return .streamFailed("FSEventStreamStart")
        }
        var failure: UpdateFailure?
        #if DEBUG
            if faults.cancelOnHistoryWait { cancel?.cancel() }
        #endif
        switch Self.wait(historyDone, seconds: historyLimit, cancel: cancel) {
        case .timedOut: failure = .historyTimeout(seconds: historyLimit)
        case .cancelled: failure = .cancelled
        case .signalled:
            guard let barrier else { break }
            #if DEBUG
                faults.beforeBarrier?()
            #endif
            let fd = open(barrier.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 {
                close(fd)
                switch Self.wait(done, seconds: barrier.limit, cancel: cancel) {
                case .timedOut: failure = .barrierTimeout(seconds: barrier.limit)
                case .cancelled: failure = .cancelled
                case .signalled: break
                }
            } else {
                failure = .streamFailed("barrier file: \(String(cString: strerror(errno)))")
            }
        }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        queue.sync {}  // the callback runs on `queue`; drain it before reading `events`
        return failure
    }

    private enum WaitResult { case signalled, timedOut, cancelled }

    /// Waits up to `seconds` for `semaphore`. With a token, in slices of at most 100 ms with the token checked between
    /// them, so the limit still holds and a cancel is seen within 100 ms. Without one, a single wait as before.
    private static func wait(_ semaphore: DispatchSemaphore, seconds: Int, cancel: CancelToken?) -> WaitResult {
        let deadline = DispatchTime.now() + .seconds(seconds)
        guard let cancel else { return semaphore.wait(timeout: deadline) == .success ? .signalled : .timedOut }
        while true {
            if cancel.isCancelled { return .cancelled }
            let slice = min(deadline, DispatchTime.now() + .milliseconds(100))
            if semaphore.wait(timeout: slice) == .success { return .signalled }
            if DispatchTime.now() >= deadline { return .timedOut }
        }
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
        let h = Unmanaged<EventHistory>.fromOpaque(info!).takeUnretainedValue()
        guard h.phase != .finished else { return }
        let paths = unsafeBitCast(paths, to: NSArray.self)
        for i in 0..<count {
            #if DEBUG
                let f = flags[i] | h.faults.extraFlags
            #else
                let f = flags[i]
            #endif
            // Split and compared by its bytes later: native UTF-8 once, instead of a bridged string.
            var path = paths[i] as! String
            path.makeContiguousUTF8()
            if f & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 {
                #if DEBUG
                    if h.faults.dropHistoryDone { continue }
                #endif
                if h.phase == .history {
                    h.phase = h.replayOnly ? .finished : .live
                    h.historyDone.signal()
                    if h.replayOnly { return }
                }
                continue
            }
            #if DEBUG
                // A log that misses everything numbered up to the pre-marker. By id, not by arrival: fseventsd may
                // deliver the replay out of id order and deliver an event again in the live phase.
                let liveOnly = h.streamIndex < h.faults.preMarkerOnlyLive
                if h.faults.dropThroughPreMarker || liveOnly {
                    if h.isPreMarker(path) {
                        h.droppedPreMarkerId = max(h.droppedPreMarkerId ?? 0, ids[i])
                        // The main stream still gets the pre-marker, live (numbered after the stream started); a
                        // replay of the log does not get it.
                        if liveOnly && h.streamIndex == 0 && h.markPreMarker(id: ids[i], live: true) { return }
                        continue
                    }
                    guard let dropped = h.droppedPreMarkerId, ids[i] > dropped else { continue }
                }
            #endif
            let lost = FSEventStreamEventFlags(
                kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                    | kFSEventStreamEventFlagRootChanged)
            // Untrusted history means a full scan anyway, so there is no barrier to wait for.
            if f & lost != 0 {
                h.untrusted = (EventHistory.lostFlagNames(f), path)
                h.finish()
                return
            }
            if h.isPreMarker(path) {
                #if DEBUG
                    if h.faults.holdPreMarker && h.streamIndex == 0 {
                        h.heldPreMarker = (ids[i], h.phase == .live)
                        continue
                    }
                #endif
                if h.markPreMarker(id: ids[i], live: h.phase == .live) { return }
                continue
            }
            if h.isBarrier(path) {
                var candidate = h.phase == .live
                #if DEBUG
                    candidate = candidate && !h.faults.dropBarrier
                #endif
                guard candidate else { continue }
                #if DEBUG
                    if let held = h.heldPreMarker, ids[i] > held.id {
                        // The barrier came first: note it, then hand over the pre-marker.
                        h.heldPreMarker = nil
                        h.pendingBarrierId = max(h.pendingBarrierId, ids[i])
                        if h.markPreMarker(id: held.id, live: held.live) { return }
                        continue
                    }
                #endif
                // Before the pre-marker, an event here may be the `mkdir` of `pre` or the barrier itself: its id is
                // kept until the pre-marker's tells which. One numbered below the pre-marker is never the barrier
                // (fseventsd may deliver an event of the replay again in the live phase).
                if h.preMarkerSeen && ids[i] > h.preMarkerId {
                    h.barrierId = ids[i]
                    h.finish()
                    return
                }
                if !h.preMarkerSeen { h.pendingBarrierId = max(h.pendingBarrierId, ids[i]) }
                continue
            }
            let must = f & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
            h.events.append(Event(path: path, mustScanSubDirs: must))
        }
    }

    /// Records the pre-marker's event. True when a barrier-path event that came before it is numbered above it: that
    /// event is the barrier, and the stream is finished.
    private func markPreMarker(id: FSEventStreamEventId, live: Bool) -> Bool {
        if !preMarkerSeen { preMarkerLive = live }
        preMarkerSeen = true
        if !live { preMarkerInHistory = true }
        preMarkerId = max(preMarkerId, id)
        guard phase == .live, pendingBarrierId > preMarkerId else { return false }
        barrierId = pendingBarrierId
        finish()
        return true
    }

    private func finish() {
        if phase == .history { historyDone.signal() }
        phase = .finished
        done.signal()
    }

    private static func lostFlagNames(_ f: FSEventStreamEventFlags) -> [String] {
        let names: [(Int, String)] = [
            (kFSEventStreamEventFlagUserDropped, "UserDropped"),
            (kFSEventStreamEventFlagKernelDropped, "KernelDropped"),
            (kFSEventStreamEventFlagEventIdsWrapped, "EventIdsWrapped"),
            (kFSEventStreamEventFlagRootChanged, "RootChanged"),
        ]
        return names.filter { f & FSEventStreamEventFlags($0.0) != 0 }.map(\.1)
    }

    private func isBarrier(_ path: String) -> Bool { barrierPaths.contains(Self.trimmed(path)) }

    private func isPreMarker(_ path: String) -> Bool { preMarkerPaths.contains(Self.trimmed(path)) }

    private static func trimmed(_ path: String) -> String {
        String(PathBytes.trimmed(Substring(path)))
    }

    /// A fresh directory of our own, resolved through symlinks (/var -> /private/var) as FSEvents reports it.
    private static func makeBarrierDir(in tempRoot: String) -> String? {
        var template = Array((tempRoot + "Fil-fsevents.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { return nil }
        guard let real = realpath(made, nil) else {
            rmdir(made)
            return nil
        }
        defer { free(real) }
        return String(cString: real)
    }
}

/// A child directory as the update diff matches it: by the bytes of its name, never by `String` equality, which treats
/// canonically equivalent names (NFC and NFD `é`) as one; both can exist side by side on some volumes (SMB, NFS).
/// A valid name keeps its `String` (no copy); a name that is not UTF-8 is its raw bytes.
private struct ChildKey: Hashable {
    let name: String
    let raw: [UInt8]?

    static func == (a: ChildKey, b: ChildKey) -> Bool {
        switch (a.raw, b.raw) {
        case let (x?, y?): x == y
        case let (x?, nil): x.elementsEqual(b.name.utf8)
        case let (nil, y?): a.name.utf8.elementsEqual(y)
        case (nil, nil): a.name.utf8.elementsEqual(b.name.utf8)
        }
    }

    func hash(into h: inout Hasher) {
        if let raw {
            raw.withUnsafeBytes { h.combine(bytes: $0) }
        } else if name.utf8.withContiguousStorageIfAvailable({ h.combine(bytes: UnsafeRawBufferPointer($0)) }) == nil {
            Array(name.utf8).withUnsafeBytes { h.combine(bytes: $0) }
        }
    }
}
