@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-072 (chapter 04 §12.2): file candidates, the in-use check and the excluded subtrees. Fixtures only; the
// Trash is a `FakeTrasher` and the in-use check is faked unless the test is about the real one.

@Suite("generic rule parts")
struct GenericRulesTests {
    func context(_ f: Fixture, inUse: @escaping @Sendable (String) -> Bool = { _ in false }) throws -> RuleContext {
        let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
        return RuleContext(
            home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
            tools: Cleanup.startToolQueries(home: f.root), isInUse: inUse)
    }

    func identity(_ path: String) -> FileID {
        var st = stat()
        lstat(path, &st)
        return FileID(dev: st.st_dev, ino: st.st_ino)
    }

    func file(_ ctx: RuleContext, _ rel: String, bytes: Int64 = 3 << 20) -> Candidate? {
        let p = ctx.home + "/" + rel
        return ctx.makeFile(rule: "r", path: p, bytes: bytes, fileID: identity(p), safety: .review)
    }

    @Test("makeFile: a regular file passes; symlink, folder, second link, other inode, small, claimed fail")
    func makeFileChecks() throws {
        try Fixture.with("home") { f in
            try f.mk("d/big.bin", bytes: 3 << 20)
            try f.mk("d/linked.bin", bytes: 3 << 20)
            try f.link("d/linked.bin", to: "d/second.bin")
            try f.mk("d/small.bin", bytes: 1000)
            try f.mk("d/real.bin", bytes: 3 << 20)
            try f.symlink(f.path("d/real.bin"), at: "d/sym.bin")
            try f.mkdir("d/folder")
            let ctx = try context(f)
            let c = try #require(file(ctx, "d/big.bin"))
            #expect(c.isFile && c.removal == .trash && c.id == "r:d/big.bin" && c.bytes == 3 << 20)
            #expect(c.fileID == identity(c.path))
            #expect(file(ctx, "d/big.bin") == nil)  // claimed
            #expect(file(ctx, "d/linked.bin") == nil)
            #expect(file(ctx, "d/second.bin") == nil)
            #expect(file(ctx, "d/small.bin", bytes: 1000) == nil)
            #expect(file(ctx, "d/sym.bin") == nil)
            #expect(file(ctx, "d/folder") == nil)
            let p = ctx.home + "/d/real.bin"
            let wrong = FileID(dev: identity(p).dev, ino: identity(p).ino &+ 1)
            #expect(ctx.makeFile(rule: "r", path: p, bytes: 3 << 20, fileID: wrong, safety: .review) == nil)
            #expect(ctx.makeFile(rule: "r", path: "/tmp/x", bytes: 3 << 20, fileID: wrong, safety: .review) == nil)
        }
    }

    @Test("a file or folder in use is not reported, and is not claimed")
    func inUseHidden() throws {
        try Fixture.with("home") { f in
            try f.mk("d/busy.bin", bytes: 3 << 20)
            try f.mk("d/idle.bin", bytes: 3 << 20)
            try f.mk("busydir/x", bytes: 3 << 20)
            let ctx = try context(f) { $0.hasSuffix("busy.bin") || $0.hasSuffix("busydir") }
            #expect(file(ctx, "d/busy.bin") == nil)
            #expect(file(ctx, "d/idle.bin") != nil)
            let dir = try #require(ctx.node("busydir"))
            #expect(ctx.make(rule: "r", node: dir, safety: .safe, generic: true) == nil)
            // Not generic: in-use is not asked, so existing rules behave as before.
            #expect(ctx.make(rule: "r", node: dir, safety: .safe) != nil)
        }
    }

    @Test("the default in-use check sees a file this process holds open")
    func realInUse() throws {
        try Fixture.with("home") { f in
            try f.mk("held.bin", bytes: 4096)
            try f.mk("free.bin", bytes: 4096)
            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: f.path("held.bin")))
            defer { try? h.close() }
            #expect(RuleContext.processHasOpen(f.path("held.bin")))
            #expect(!RuleContext.processHasOpen(f.path("free.bin")))
        }
    }

    @Test("generic rules never report anything in an excluded subtree or package")
    func excluded() throws {
        try Fixture.with("home") { f in
            let rels = [
                ".Trash/a", ".android/avd/x", "x.utm/Data", "Foo.app/Contents",
                "Library/Developer/CoreSimulator/Devices/D", "Library/Containers/com.utmapp.UTM/Data",
                "Library/Group Containers/ABC.com.utmapp.UTM/x", "Library/Application Support/Claude/vm_bundles/b",
                "Parallels/win", "a/b.xcarchive/c", ".docker/d",
            ]
            for r in rels { try f.mk(r + "/f", bytes: 3 << 20) }
            try f.mk("Library/Caches/ok/f", bytes: 3 << 20)
            let ctx = try context(f)
            for r in rels {
                let id = try #require(ctx.node(r), "no node \(r)")
                #expect(ctx.make(rule: "r", node: id, safety: .safe, generic: true) == nil, "\(r)")
                #expect(Rules.isExcluded(relative: r), "\(r)")
                // A rule that is not generic is unchanged: it still sees the folder.
                #expect(ctx.make(rule: "old", node: id, safety: .safe) != nil, "\(r)")
            }
            let ok = try #require(ctx.node("Library/Caches/ok"))
            #expect(ctx.make(rule: "r", node: ok, safety: .safe, generic: true) != nil)
            try f.mk(".Trash/a/f2", bytes: 3 << 20)
            #expect(file(ctx, ".Trash/a/f2") == nil)
            #expect(file(ctx, "Foo.app/Contents/f") == nil)
            #expect(Rules.isExcluded(relative: "Foo.APP/Contents"))
            #expect(!Rules.isExcluded(relative: "Library/Containers/com.example.tool/Data"))
            #expect(!Rules.isExcluded(relative: "Library/Group Containers/ABC.other/x"))
        }
    }

    @Test("appData note prints the owner")
    func note() {
        #expect(CandidateNote.appData(app: "Slack").description == "Slack")
    }

    @Test("re-check: a file candidate passes; replaced, a folder, or a second link -> pathChanged")
    func fileRecheck() async throws {
        let f = try Fixture(label: "home"), trash = try Fixture(label: "trash")
        defer { f.remove(); trash.remove() }
        for n in ["ok", "replaced", "folder", "linked"] { try f.mk("d/\(n).bin", bytes: 3 << 20) }
        let ctx = try context(f)
        let cands = ["ok", "replaced", "folder", "linked"].map { file(ctx, "d/\($0).bin")! }
        try f.remove("d/replaced.bin")
        try f.mk("d/replaced.bin", bytes: 3 << 20)  // new inode
        try f.remove("d/folder.bin")
        try f.mkdir("d/folder.bin")
        try f.link("d/linked.bin", to: "d/other-name.bin")
        let results = await Cleanup.execute(cands, home: ctx.home, trasher: FakeTrasher(trashDir: trash.path("t")))
        #expect(results.count == 4)
        guard case .trashed = results[0].1 else { Issue.record("ok: \(results[0].1)"); return }
        for i in 1...3 {
            guard case .failed(.pathChanged) = results[i].1 else { Issue.record("\(i): \(results[i].1)"); continue }
        }
        #expect(!f.exists("d/ok.bin"))
        #expect(f.exists("d/linked.bin") && f.exists("d/replaced.bin") && f.exists("d/folder.bin"))
    }

    @Test("a folder candidate that became a file is refused too")
    func folderBecameFile() async throws {
        let f = try Fixture(label: "home"), trash = try Fixture(label: "trash")
        defer { f.remove(); trash.remove() }
        try f.mk("c/x/f", bytes: 3 << 20)
        let ctx = try context(f)
        let node = try #require(ctx.node("c/x"))
        let c = try #require(ctx.make(rule: "r", node: node, safety: .safe))
        #expect(!c.isFile)
        let as_file = Candidate(
            id: c.id, ruleId: "r", path: c.path, bytes: c.bytes, safety: .safe, fileID: c.fileID, isFile: true)
        let r = await Cleanup.execute([as_file], home: ctx.home, trasher: FakeTrasher(trashDir: trash.path("t")))
        guard case .failed(.pathChanged) = r[0].1 else { Issue.record("\(r[0].1)"); return }
    }
}
