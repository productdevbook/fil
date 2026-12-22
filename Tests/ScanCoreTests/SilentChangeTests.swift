import Darwin
import Foundation
@testable import ScanCore
import Testing
import TestSupport

// #100: changes that macOS reports late or not at all. The tests replay an empty history (or only the events that do
// come), so they do not depend on fseventsd; the last suite does, with the real one.

private let mib = 1 << 20

private func smallTable() -> ScanOptions {
    var o = ScanOptions()
    o.largeFileMin = Int64(mib)
    return o
}

private func largeRecords(_ tree: DiskTree) -> [String] {
    tree.largeFiles.map {
        "\(tree.path(of: Int($0.dir)))/\($0.name) \($0.alloc) \($0.logical) \($0.links) \($0.sharesAllBlocks) \($0.modified)"
    }.sorted()
}

private func update(
    _ tree: DiskTree, events: [String] = [], in f: Fixture, options: ScanOptions = smallTable()
) -> (report: UpdateReport, failure: UpdateFailure?) {
    var report = UpdateReport()
    let failure = Incremental.applyTracked(
        events.map { EventHistory.Event(path: f.path($0), mustScanSubDirs: false) }, to: tree, options: options,
        report: &report)
    return (report, failure)
}

/// `tree` equals a full scan made now: totals, clone-aware size and large-file records.
private func expectCurrent(_ tree: DiskTree, _ f: Fixture, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let full = try Scanner.scan(f.root, options: smallTable())
    #expect(
        Totals(tree).sameRoot(as: Totals(full)), "update \(Totals(tree)) full \(Totals(full))",
        sourceLocation: sourceLocation)
    #expect(largeRecords(tree) == largeRecords(full), sourceLocation: sourceLocation)
}

private func expectWatched(
    _ tree: DiskTree, _ folder: String, _ f: Fixture, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let id = Int32(try #require(tree.node(at: f.path(folder)), sourceLocation: sourceLocation))
    #expect(tree.linkDirs[id]?.watched == true, sourceLocation: sourceLocation)
}

/// Saved and loaded again, as between two runs.
private func reload(_ tree: DiskTree, in dir: URL) throws -> DiskTree {
    try Snapshot.save(tree, in: dir)
    return try #require(Snapshot.load(rootPath: tree.rootPath, options: smallTable(), in: dir).tree)
}

@Suite("Changes without an event")
struct SilentChangeTests {
    @Test("the last link of a file that had two is removed: its folder is read again, also after a reload")
    func lastLinkRemoved() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("store/00/x", bytes: 300_000)
                try f.mk("store/keep/y", bytes: 1000)
                try f.link("store/00/x", to: "project/x")
                var tree = try reload(try Scanner.scan(f.root, options: smallTable()), in: dir)
                try f.remove("project")
                #expect(update(tree, events: [""], in: f).failure == nil)
                try expectCurrent(tree, f)
                // The file has one link now, and nothing changed since: nothing is read.
                tree = try reload(tree, in: dir)
                let idle = update(tree, in: f)
                #expect(idle.failure == nil && idle.report.dirsRead == 0 && !idle.report.treeChanged)

                try f.remove("store/00/x")
                let (report, failure) = update(tree, in: f)
                #expect(failure == nil && report.dirsRead == 1 && report.treeChanged)
                try expectCurrent(tree, f)
                // The folder stays watched, with its new time.
                let again = update(tree, in: f)
                #expect(again.failure == nil && again.report.dirsRead == 0)
            }
        }
    }

    @Test("every link removed between two updates, with no event for the last one")
    func allLinksRemoved() throws {
        try Fixture.with { f in
            for name in ["p/a", "p/keep", "q/keep"] { try f.mk(name, bytes: 300_000) }
            try f.link("p/a", to: "q/b")
            let tree = try Scanner.scan(f.root, options: smallTable())
            // Two folders of the tree hold the inode: its first removal is an event, so neither is watched.
            #expect(tree.linkDirs.count == 2 && tree.linkDirs.values.allSatisfy { !$0.watched && $0.modified != 0 })
            try f.remove("q/b")
            try f.remove("p/a")
            let (report, failure) = update(tree, events: ["q"], in: f)
            #expect(failure == nil && report.dirsRead == 2)
            try expectCurrent(tree, f)
        }
    }

    @Test("a file whose other link is outside the root, or that two names in one folder share, is watched")
    func soleHolderIsWatched() throws {
        try Fixture.with { other in
            try Fixture.with { f in
                try f.mk("p/a", bytes: 300_000)
                try #require(Darwin.link(f.path("p/a"), other.path("out")) == 0)
                try f.mk("same/a", bytes: 300_000)
                try f.link("same/a", to: "same/b")
                let tree = try Scanner.scan(f.root, options: smallTable())
                #expect(tree.linkDirs.count == 2 && tree.linkDirs.values.allSatisfy { $0.watched })
                try other.remove("out")
                for name in ["p/a", "same/a", "same/b"] { try f.remove(name) }
                #expect(update(tree, in: f).report.dirsRead == 2)
                try expectCurrent(tree, f)
            }
        }
    }

    @Test("a folder that held a second link is watched on under another name and after a rescan")
    func linkFolderMoved() throws {
        try Fixture.with { f in
            try f.mk("a/store/x", bytes: 300_000)
            try f.link("a/store/x", to: "p/x")
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.remove("p/x")
            #expect(update(tree, events: ["p"], in: f).failure == nil)
            try f.rename("a/store", to: "a/store2")
            #expect(update(tree, events: ["a"], in: f).failure == nil)
            try expectWatched(tree, "a/store2", f)
            var report = UpdateReport()
            let rescan = [EventHistory.Event(path: f.path("a"), mustScanSubDirs: true)]
            #expect(Incremental.applyTracked(rescan, to: tree, options: smallTable(), report: &report) == nil)
            try expectWatched(tree, "a/store2", f)

            try f.remove("a/store2/x")
            #expect(update(tree, in: f).failure == nil)
            try expectCurrent(tree, f)
            // Every entry names a live folder, also after `compact`.
            tree.compact()
            #expect(tree.linkDirs.keys.allSatisfy { Int($0) < tree.nodes.count })
            try expectWatched(tree, "a/store2", f)
        }
    }

    @Test("a large file that grows while it is held open is read again; an unchanged one is not")
    func growsWhileOpen() throws {
        try Fixture.with { f in
            try f.mk("vm/disk.img", bytes: 2 * mib)
            try f.mk("vm/small", bytes: 1000)
            let tree = try Scanner.scan(f.root, options: smallTable())
            #expect(update(tree, in: f).report.dirsRead == 0)

            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: f.path("vm/disk.img")))
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: Data(count: 3 * mib))
            #expect(fsync(h.fileDescriptor) == 0)
            let (report, failure) = update(tree, in: f)
            #expect(failure == nil && report.dirsRead == 1 && report.treeChanged)
            try expectCurrent(tree, f)
        }
    }

    @Test("a large file whose name is not found again costs a read, not a change of the tree")
    func unknownNameIsIdle() throws {
        try Fixture.with { f in
            try f.mk("d/a", bytes: 2 * mib)
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.rename("d/a", to: "d/b")
            tree.largeFiles[0].name = "b"
            #expect(update(tree, in: f).report.dirsRead == 0)
            tree.largeFiles[0].name = "\u{FFFD}"
            #expect(update(tree, in: f).report.treeChanged)
            try expectCurrent(tree, f)
        }
    }

    @Test("the clone left after its partner is deleted no longer shares its blocks")
    func survivingClone() throws {
        try Fixture.with { f in
            try f.mk("a/x", bytes: 2 * mib)
            try f.clone("a/x", to: "b/y")
            let tree = try Scanner.scan(f.root, options: smallTable())
            #expect(tree.largeFiles.allSatisfy { $0.sharesAllBlocks })
            try f.remove("a/x")
            #expect(update(tree, events: ["a"], in: f).failure == nil)
            #expect(tree.largeFiles.map { $0.sharesAllBlocks } == [false])
            try expectCurrent(tree, f)
        }
    }

    @Test(
        "a folder with many files that lost their other links is listed once: a single-link clone among them is found")
    func manyLastHolders() throws {
        try Fixture.with { f in
            try f.mk("o", bytes: 300_000)
            try f.mk("store/keep", bytes: 10)
            for k in 0..<20 {
                try f.mk("store/\(k)", bytes: 5000)
                try f.link("store/\(k)", to: "p/\(k)")
            }
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.remove("p")
            // Nothing changed in the store: its files keep their records, so new links to them need no full scan.
            #expect(update(tree, events: [""], in: f).report.dirsRead == 1)
            for k in 0..<20 { try f.link("store/\(k)", to: "p/\(k)") }
            #expect(update(tree, events: [""], in: f).failure == nil)
            try expectCurrent(tree, f)

            try f.clone("o", to: "store/c")
            try f.link("store/c", to: "p/c")
            let again = try Scanner.scan(f.root, options: smallTable())
            try f.remove("p")
            let (report, failure) = update(again, events: [""], in: f)
            #expect(failure == nil && report.dirsRead == 2)
            try expectCurrent(again, f)
        }
    }

    @Test("a hard-linked clone that loses its other link counts with its clone family again")
    func hardLinkedCloneLosesLink() throws {
        try Fixture.with { f in
            try f.mk("p/w", bytes: 300_000)
            try f.clone("p/w", to: "p/z")
            try f.link("p/z", to: "q/l")
            try f.mk("q/other", bytes: 10)
            let tree = try Scanner.scan(f.root, options: smallTable())
            let separate = tree.root.totalCloneAware
            try f.remove("q/l")
            let (report, failure) = update(tree, events: ["q"], in: f)
            #expect(failure == nil && report.dirsRead == 2)
            #expect(tree.root.totalCloneAware < separate)
            try expectCurrent(tree, f)
        }
    }

    @Test("a plain file that loses its other link keeps its record, so a new link to it needs no full scan")
    func lastHolderKeepsRecord() throws {
        try Fixture.with { f in
            try f.mk("store/x", bytes: 300_000)
            try f.link("store/x", to: "p/x")
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.remove("p/x")
            #expect(update(tree, events: ["p"], in: f).report.dirsRead == 1)
            try f.link("store/x", to: "p/again")
            #expect(update(tree, events: ["p"], in: f).failure == nil)
            try expectCurrent(tree, f)
        }
    }

    @Test("a file that left the folder of its last recorded link without an event there is not counted twice")
    func lastHolderMovedAway() throws {
        try Fixture.with { f in
            try f.mk("p/a", bytes: 300_000)
            try f.mk("p/keep", bytes: 10)
            try f.link("p/a", to: "q/b")
            try f.mk("r/keep", bytes: 10)
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.remove("q/b")
            try f.rename("p/a", to: "r/a")
            let (report, failure) = update(tree, events: ["q", "r"], in: f)
            #expect(failure == nil && report.dirsRead == 3)
            try expectCurrent(tree, f)
        }
    }

    @Test("a watched folder that can no longer be read costs one update, not every one")
    func watchedFolderUnreadable() throws {
        try Fixture.with { f in
            try f.mk("p/a", bytes: 300_000)
            try f.link("p/a", to: "p/b")
            let tree = try Scanner.scan(f.root, options: smallTable())
            try f.remove("p/b")
            try f.chmod("p", 0)
            defer { try? f.chmod("p", 0o755) }
            #expect(update(tree, events: ["", "p"], in: f).failure == nil)
            #expect(tree.nodes[try #require(tree.node(at: f.path("p")))].unreadable)
            let (report, failure) = update(tree, in: f)
            #expect(failure == nil && report.dirsRead == 0 && !report.treeChanged)
            // Still watched when it opens again.
            try f.chmod("p", 0o755)
            #expect(update(tree, in: f).report.dirsRead == 1)
            try expectCurrent(tree, f)
            try f.remove("p/a")
            #expect(update(tree, in: f).report.dirsRead == 1)
            try expectCurrent(tree, f)
        }
    }

    /// Runs `change` right before folder `q` is opened, after its parent was listed.
    private func changing(_ f: Fixture, _ change: @escaping @Sendable () -> Void) -> ScanOptions {
        var o = smallTable()
        o.threads = 1
        o.faults.beforeOpen[f.path("q")] = change
        return o
    }

    @Test("a hard link made during a scan, after its file was counted as a single-link one, is not counted twice")
    func linkedDuringScan() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a", bytes: 300_000)
                try f.mk("q/keep", bytes: 10)
                let (from, to) = (f.path("a"), f.path("q/b"))
                let racing = changing(f) { _ = Darwin.link(from, to) }
                let tree = try reload(try Scanner.scan(f.root, options: racing), in: dir)
                #expect(tree.root.totalFiles == 3, "the race did not happen")
                // Only the folder of the new link gets an event.
                guard case .unattributedHardLink(let paths)? = update(tree, events: ["q"], in: f).failure else {
                    Issue.record("expected unattributedHardLink")
                    return
                }
                #expect(paths == [f.path("q/b")])
                // The next scan knows both links: a change next to them asks for no other one.
                let full = try reload(try Scanner.scan(f.root, options: smallTable()), in: dir)
                try f.mk("q/new", bytes: 10)
                #expect(update(full, events: ["q"], in: f).failure == nil)
                try expectCurrent(full, f)
            }
        }
    }

    @Test("a link made outside the root after the scan, or several in one folder, ask for no full scan")
    func linkedAfterScan() throws {
        try Fixture.with { other in
            try Fixture.with { f in
                try f.mk("p/a", bytes: 300_000)
                try f.link("p/a", to: "p/b")
                let racing = changing(f) { [a = f.path("p/a"), b = f.path("p/c")] in _ = Darwin.link(a, b) }
                try f.mkdir("q")
                let tree = try Scanner.scan(f.root, options: racing)
                try f.mk("p/new", bytes: 10)
                #expect(update(tree, events: ["p"], in: f).failure == nil)
                try expectCurrent(tree, f)

                let later = try Scanner.scan(f.root, options: smallTable())
                try #require(Darwin.link(f.path("p/a"), other.path("out")) == 0)
                try f.link("p/a", to: "r/new")
                #expect(update(later, events: ["p", ""], in: f).failure == nil)
                try expectCurrent(later, f)
            }
        }
    }

    @Test("a hard link made during an update between the reads of two folders is not counted twice after the next one")
    func linkedDuringUpdate() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("q/keep", bytes: 10)
                let tree = try Scanner.scan(f.root, options: smallTable())
                try f.mk("a", bytes: 300_000)
                let (from, to) = (f.path("a"), f.path("q/b"))
                let racing = changing(f) { _ = Darwin.link(from, to) }
                // The real call sets the times of the run; without FSEvents the test does.
                let cutoff = Scanner.nowNanoseconds()
                #expect(update(tree, events: ["", "q"], in: f, options: racing).failure == nil)
                tree.scanStart = cutoff
                tree.listedUntil = Scanner.nowNanoseconds()
                #expect(tree.root.totalFiles == 3, "the race did not happen")
                let next = try reload(tree, in: dir)
                #expect(next.listedUntil == tree.listedUntil)
                guard case .unattributedHardLink? = update(next, events: ["q"], in: f).failure else {
                    Issue.record("expected unattributedHardLink")
                    return
                }
            }
        }
    }

    @Test("a clone made during a scan, after its original was counted as a plain file, is not counted twice")
    func clonedDuringScan() throws {
        try Fixture.with { f in
            try f.mk("a", bytes: 300_000)
            try f.mk("q/keep", bytes: 10)
            let (from, to) = (f.path("a"), f.path("q/b"))
            let tree = try Scanner.scan(f.root, options: changing(f) { _ = clonefile(from, to, 0) })
            let raced = tree.root.totalCloneAware
            #expect(update(tree, events: ["q"], in: f).failure == nil)
            #expect(tree.root.totalCloneAware < raced)
            try expectCurrent(tree, f)
        }
    }

    /// `a` holds clones whose original is gone: files with a foreign clone id and no clone flag.
    private func loneClones(_ f: Fixture) throws {
        for k in 0..<3 {
            try f.mk("o", bytes: 300_000)
            try f.clone("o", to: "a/f\(k)")
            try f.remove("o")
        }
        try f.mk("a/plain", bytes: 5000)
    }

    @Test("a folder of lone clones cloned at once: the update fails instead of counting the blocks twice")
    func folderOfLoneClones() throws {
        try Fixture.with { f in
            try loneClones(f)
            let tree = try Scanner.scan(f.root, options: smallTable())
            #expect(clonefile(f.path("a"), f.path("b"), 0) == 0)
            guard case .unresolvedClone(let paths)? = update(tree, events: [""], in: f).failure else {
                Issue.record("expected unresolvedClone")
                return
            }
            #expect(Set(paths) == Set((0..<3).map { f.path("b/f\($0)") }))
            #expect(UpdateFailure.unresolvedClone(paths: ["/x"]).description == "clone of a file not seen: /x")

            // Known after the full scan: a change next to the clones does not ask for another one.
            let full = try Scanner.scan(f.root, options: smallTable())
            try f.mk("b/new", bytes: 10)
            #expect(update(full, events: ["b"], in: f).failure == nil)
            try expectCurrent(full, f)
        }
    }

    @Test("a folder of lone clones cloned at once with its source read too: every member is seen, no full scan")
    func folderOfLoneClonesSeen() throws {
        try Fixture.with { f in
            try loneClones(f)
            let tree = try Scanner.scan(f.root, options: smallTable())
            #expect(clonefile(f.path("a"), f.path("b"), 0) == 0)
            #expect(update(tree, events: ["", "a"], in: f).failure == nil)
            try expectCurrent(tree, f)
        }
    }

    @Test("a folder of originals cloned at once is resolved without a full scan")
    func folderOfOriginals() throws {
        try Fixture.with { f in
            try f.mk("a/f", bytes: 300_000)
            try f.mk("a/sub/g", bytes: 2 * mib)
            let tree = try Scanner.scan(f.root, options: smallTable())
            #expect(clonefile(f.path("a"), f.path("b"), 0) == 0)
            #expect(update(tree, events: [""], in: f).failure == nil)
            try expectCurrent(tree, f)
        }
    }

    @Test("the snapshot keeps the link folders and their times; a damaged table is corrupt")
    func snapshot() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a/x", bytes: 1000)
                try f.link("a/x", to: "b/y")
                try f.mk("c/z", bytes: 1000)
                try f.mk("d/v", bytes: 1000)
                try f.link("d/v", to: "d/w")
                let tree = try Scanner.scan(f.root, options: smallTable())
                let loaded = try reload(tree, in: dir)
                #expect(loaded.linkDirs == tree.linkDirs)
                var want: [Int32: LinkFolder] = [:]
                for name in ["a", "b", "d"] {
                    var st = stat()
                    #expect(lstat(f.path(name), &st) == 0)
                    want[Int32(try #require(tree.node(at: f.path(name))))] = LinkFolder(
                        modified: Scanner.nanoseconds(st.st_mtimespec), watched: name == "d")
                }
                #expect(tree.linkDirs == want)
                for bad: Int32 in [-1, Int32(tree.nodes.count)] {
                    tree.linkDirs[bad] = LinkFolder(modified: 1)
                    try Snapshot.save(tree, in: dir)
                    guard
                        case .failure(.corrupt) = Snapshot.load(rootPath: f.root, options: smallTable(), in: dir)
                    else {
                        Issue.record("folder \(bad): loaded")
                        return
                    }
                    tree.linkDirs[bad] = nil
                }
            }
        }
    }
}

/// Depends on the machine's fseventsd, hence the suite name (`swift test --skip FSEvents`, as the other update suites).
@Suite("Changes without an event, real history (FSEvents)", .serialized)
struct SilentChangeHistoryTests {
    @Test(
        "a store whose project was removed is pruned; the second link was outside the root", arguments: [false, true])
    func prune(outside: Bool) throws {
        try withSnapshotDir { dir in
            try Fixture.with { other in
                try Fixture.with { f in
                    for i in 0..<3 {
                        try f.mk("store/\(i)/x", bytes: 300_000)
                        let link = outside ? other.path("x\(i)") : f.path("project-x\(i)")
                        try #require(link.withCString { Darwin.link(f.path("store/\(i)/x"), $0) } == 0)
                    }
                    var tree = try reload(try Scanner.scan(f.root, options: smallTable()), in: dir)
                    for step in 0..<2 {
                        for i in 0..<3 {
                            let link = outside ? other.path("x\(i)") : f.path("project-x\(i)")
                            unlink(step == 0 ? link : f.path("store/\(i)/x"))
                        }
                        switch Incremental.update(tree, options: smallTable()) {
                        case .success: break
                        case .failure(.historyGap): return  // fseventsd lost part of its log (#51): nothing to compare
                        case .failure(let why): Issue.record("update failed: \(why)"); return
                        }
                        try expectCurrent(tree, f)
                        tree = try reload(tree, in: dir)
                    }
                    #expect(tree.root.totalFiles == 0)
                }
            }
        }
    }
}
