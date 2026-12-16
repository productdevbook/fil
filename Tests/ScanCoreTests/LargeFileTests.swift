import Darwin
import Foundation
@testable import ScanCore
import Testing
import TestSupport

private let mib = 1 << 20

/// Access and modification time with `utimes`, the date added with `setattrlist` (seconds since 1970).
private func setTimes(_ path: String, accessed: Int, modified: Int, added: Int) throws {
    let t = [timeval(tv_sec: accessed, tv_usec: 0), timeval(tv_sec: modified, tv_usec: 0)]
    guard utimes(path, t) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var al = attrlist()
    al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    al.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
    var ts = timespec(tv_sec: added, tv_nsec: 0)
    guard setattrlist(path, &al, &ts, MemoryLayout<timespec>.size, 0) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// The table by file path, `dir` cleared (ids differ between trees).
private func records(_ tree: DiskTree) -> [String: LargeFile] {
    var out: [String: LargeFile] = [:]
    for var f in tree.largeFiles {
        #expect(f.dir >= 0 && Int(f.dir) < tree.nodes.count && !tree.nodes[Int(f.dir)].isDead, "\(f.name)")
        let path = tree.path(of: Int(f.dir)) + "/" + f.name
        #expect(out[path] == nil, "recorded twice: \(path)")
        f.dir = 0
        out[path] = f
    }
    return out
}

private func options(min: Int64?) -> ScanOptions {
    var o = ScanOptions()
    o.largeFileMin = min
    return o
}

@Suite("Large-file table (F-071)")
struct LargeFileTests {
    @Test("49 and 51 MiB with the default 50 MiB: one record with name, sizes, identity and the three times")
    func thresholdAndFields() throws {
        try Fixture.with { f in
            try f.mk("d/small", bytes: 49 * mib)
            try f.mk("d/big", bytes: 51 * mib)
            try setTimes(f.path("d/big"), accessed: 1_500_000_000, modified: 1_600_000_000, added: 1_400_000_000)
            #expect(ScanOptions().largeFileMin == 50 << 20)
            let tree = try Scanner.scan(f.root)
            #expect(tree.largeFileMin == 50 << 20)
            #expect(tree.largeFiles.count == 1)
            let r = try #require(tree.largeFiles.first)
            var st = stat()
            #expect(lstat(f.path("d/big"), &st) == 0)
            #expect(tree.path(of: Int(r.dir)) == f.path("d"))
            #expect(r.name == "big")
            #expect(r.alloc == Int64(st.st_blocks) * 512)
            #expect(r.logical == Int64(51 * mib))
            #expect(r.fileID == st.st_ino)
            #expect(r.links == 1)
            #expect(!r.sharesAllBlocks)
            #expect(r.modified == 1_600_000_000)
            #expect(r.accessed == 1_500_000_000)
            #expect(r.added == 1_400_000_000)

            let off = try Scanner.scan(f.root, options: options(min: nil))
            #expect(off.largeFileMin == nil)
            #expect(off.largeFiles.isEmpty)
            // Sizes do not depend on the table.
            #expect(off.root.totalAlloc == tree.root.totalAlloc)
        }
    }

    @Test("a hard-linked file is recorded in each folder with its link count; clones share all blocks; no symlinks")
    func hardLinksAndClones() throws {
        try Fixture.with { f in
            try f.mk("h/a", bytes: 2 * mib)
            try f.link("h/a", to: "k/b")
            try f.mk("c/x", bytes: 2 * mib)
            try f.clone("c/x", to: "e/y")
            try f.mk("plain/p", bytes: 2 * mib)
            try f.mkdir("s")
            try f.symlink("../plain/p", at: "s/link")
            let tree = try Scanner.scan(f.root, options: options(min: Int64(mib)))
            let all = records(tree)
            #expect(Set(all.keys) == Set(["h/a", "k/b", "c/x", "e/y", "plain/p"].map { f.path($0) }))
            #expect(all[f.path("h/a")]?.links == 2)
            #expect(all[f.path("k/b")]?.links == 2)
            #expect(all[f.path("h/a")]?.fileID == all[f.path("k/b")]?.fileID)
            #expect(all[f.path("c/x")]?.sharesAllBlocks == true)
            #expect(all[f.path("e/y")]?.sharesAllBlocks == true)
            let cid = try #require(all[f.path("e/y")]?.cloneID)
            #expect(cid != 0 && all[f.path("c/x")]?.cloneID == cid)
            #expect(all[f.path("plain/p")]?.sharesAllBlocks == false)
            #expect(all[f.path("plain/p")]?.links == 1)
        }
    }

    @Test("an update replaces the records of re-read folders, drops removed ones; compact remaps; equals a full scan")
    func updateAndCompact() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                let o = options(min: Int64(mib))
                try f.mk("p/a", bytes: 2 * mib)
                try f.mk("p/keep", bytes: 3 * mib)
                try f.mk("q/sub/b", bytes: 2 * mib)
                try f.mk("q/sub/deeper/c", bytes: 2 * mib)
                try f.mk("r/c", bytes: 2 * mib)
                let tree = try Scanner.scan(f.root, options: o)
                #expect(tree.largeFiles.count == 5)

                try f.remove("p/a")
                try f.mk("p/n", bytes: 4 * mib)
                try f.append("p/keep", bytes: mib)
                try f.remove("q/sub")
                try f.mk("q/new/d", bytes: 2 * mib)
                var report = UpdateReport()
                let events = ["p", "q"].map { EventHistory.Event(path: f.path($0), mustScanSubDirs: false) }
                #expect(Incremental.applyTracked(events, to: tree, options: o, report: &report) == nil)
                let full = try Scanner.scan(f.root, options: o)
                #expect(records(tree) == records(full))
                #expect(Set(records(tree).keys) == Set(["p/keep", "p/n", "q/new/d", "r/c"].map { f.path($0) }))
                #expect(records(tree)[f.path("p/keep")]?.logical == Int64(4 * mib))

                // `q/sub` and `q/sub/deeper` are dead nodes now: compact drops them and renumbers the records.
                #expect(tree.nodes.contains { $0.isDead })
                tree.compact()
                #expect(!tree.nodes.contains { $0.isDead })
                #expect(records(tree) == records(full))

                // Round trip of the updated tree.
                try Snapshot.save(tree, in: dir)
                let loaded = try #require(
                    Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: Int64(mib), in: dir).tree)
                #expect(loaded.largeFileMin == Int64(mib))
                #expect(records(loaded) == records(full))
                #expect(loaded.largeFiles == tree.largeFiles)
            }
        }
    }

    @Test("the snapshot round-trips the table; another threshold or none is another mode; mode bit 3")
    func snapshotRoundTrip() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a/big", bytes: 2 * mib)
                try f.link("a/big", to: "b/big2")
                try f.mk("c/x", bytes: 2 * mib)
                try f.clone("c/x", to: "c/y")
                try f.mk("é/ünïcode name", bytes: 2 * mib)
                try setTimes(f.path("c/x"), accessed: 1_000_000_001, modified: 1_000_000_002, added: 1_000_000_003)
                let tree = try Scanner.scan(f.root, options: options(min: Int64(mib)))
                try Snapshot.save(tree, in: dir)
                let url = Snapshot.url(for: f.root, in: dir)
                let good = try Data(contentsOf: url)
                #expect(good[8] == 12)
                func load(_ min: Int64?) -> Result<DiskTree, Snapshot.LoadFailure> {
                    Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: min, in: dir)
                }
                let loaded = try #require(load(Int64(mib)).tree)
                #expect(loaded.largeFiles == tree.largeFiles)
                #expect(records(loaded).count == 5)
                #expect(records(loaded)[f.path("c/x")]?.added == 1_000_000_003)
                // Same mode bits, other threshold; and a reader that wants no table.
                guard case .failure(.otherMode) = load(nil), case .failure(.otherMode) = load(50 << 20) else {
                    Issue.record("expected otherMode")
                    return
                }
                // Written before F-071: bit 3 clear (and no section).
                var old = good
                old[8] = 4
                try old.write(to: url)
                guard case .failure(.otherMode) = load(Int64(mib)) else {
                    Issue.record("expected otherMode for a file without the large-file bit")
                    return
                }

                // A tree scanned without a table: bit 3 clear, no section, loaded only without one.
                let none = try Scanner.scan(f.root, options: options(min: nil))
                try Snapshot.save(none, in: dir)
                #expect(try Data(contentsOf: url)[8] == 4)
                let back = try #require(load(nil).tree)
                #expect(back.largeFileMin == nil && back.largeFiles.isEmpty)
                guard case .failure(.otherMode) = load(Int64(mib)) else {
                    Issue.record("expected otherMode for a file without a table")
                    return
                }
            }
        }
    }
}

extension LargeFileTests {
    @Test("a record name with a `/`, or `.` or `..`, makes the snapshot corrupt")
    func corruptNames() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("d/QZ", bytes: 2 * mib)
                try Snapshot.save(try Scanner.scan(f.root, options: options(min: Int64(mib))), in: dir)
                let url = Snapshot.url(for: f.root, in: dir)
                let good = try Data(contentsOf: url)
                // The record's name: length 2 (u32) then the bytes "QZ"; no other string of the file is that.
                let needle = Data([2, 0, 0, 0, UInt8(ascii: "Q"), UInt8(ascii: "Z")])
                let at = try #require(good.range(of: needle)).lowerBound + 4
                #expect(
                    Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: Int64(mib), in: dir).tree != nil)
                for bad in ["Q/", "/Z", ".."] {
                    var d = good
                    d.replaceSubrange(at..<at + 2, with: Array(bad.utf8))
                    try d.write(to: url)
                    let r = Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: Int64(mib), in: dir)
                    let failure: Snapshot.LoadFailure? = if case .failure(let why) = r { why } else { nil }
                    #expect(failure == .corrupt, "\(bad)")
                }
            }
        }
    }

    @Test("a one-byte name `.` makes the snapshot corrupt")
    func corruptDotName() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("d/Q", bytes: 2 * mib)
                try Snapshot.save(try Scanner.scan(f.root, options: options(min: Int64(mib))), in: dir)
                let url = Snapshot.url(for: f.root, in: dir)
                var d = try Data(contentsOf: url)
                let needle = Data([1, 0, 0, 0, UInt8(ascii: "Q")])
                let at = try #require(d.range(of: needle)).lowerBound + 4
                d[at] = UInt8(ascii: ".")
                try d.write(to: url)
                let r = Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: Int64(mib), in: dir)
                let failure: Snapshot.LoadFailure? = if case .failure(let why) = r { why } else { nil }
                #expect(failure == .corrupt)
            }
        }
    }
}

/// Depends on the machine's fseventsd, hence the suite name (`swift test --skip FSEvents`, as the other update suites).
@Suite("Large-file table after an update (FSEvents)", .serialized)
struct LargeFileUpdateTests {
    @Test("an update after deleting a large file drops its record; adding and growing one records it as a scan does")
    func updateAfterDelete() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                let o = options(min: Int64(mib))
                try f.mk("a/gone", bytes: 2 * mib)
                try f.mk("a/stays", bytes: 2 * mib)
                try f.mk("b/grows", bytes: mib / 2)
                try f.mk("c/deep/file", bytes: 2 * mib)
                try Snapshot.save(try Scanner.scan(f.root, options: o), in: dir)

                try f.remove("a/gone")
                try f.append("b/grows", bytes: mib)
                try f.mk("d/new", bytes: 3 * mib)
                try f.remove("c/deep")

                let loaded = try #require(
                    Snapshot.load(rootPath: f.root, privateSize: false, largeFileMin: Int64(mib), in: dir).tree)
                switch Incremental.update(loaded, options: o) {
                case .success: break
                case .failure(.historyGap): return  // fseventsd lost part of its log (#51): nothing to compare
                case .failure(let why): Issue.record("update failed: \(why)"); return
                }
                let full = try Scanner.scan(f.root, options: o)
                #expect(records(loaded) == records(full))
                #expect(Set(records(loaded).keys) == Set(["a/stays", "b/grows", "d/new"].map { f.path($0) }))
            }
        }
    }
}
