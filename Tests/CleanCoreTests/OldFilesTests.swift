@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-077 (chapter 04 §12.7): `old-installers` and `large-old-files`. Fixtures only. Ages are made by moving `now`
// forward, and by setting the modification and access times with `utimes`.

private func context(_ f: Fixture) throws -> RuleContext {
    var options = ScanOptions(strictHardlinks: false)
    options.largeFileMin = 2 << 20
    let tree = try Scanner.scan(f.root, options: options)
    return RuleContext(
        home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
        tools: Cleanup.startToolQueries(home: f.root), isInUse: { _ in false })
}

private func days(_ n: Double, after now: Date = Date()) -> Date { now.addingTimeInterval(n * 86_400) }

/// Sets the access and modification time of a fixture file.
private func touch(_ f: Fixture, _ rel: String, access: Date, modify: Date) {
    var times = [
        timeval(tv_sec: Int(access.timeIntervalSince1970), tv_usec: 0),
        timeval(tv_sec: Int(modify.timeIntervalSince1970), tv_usec: 0),
    ]
    utimes(f.path(rel), &times)
}

@Suite("old-installers and large-old-files")
struct OldFilesTests {
    @Test("old-installers: age over 30 days, any case, any depth, never inside an app, hidden folder or Library")
    func installers() throws {
        try Fixture.with("home") { f in
            for rel in [
                "Downloads/a.dmg", "Downloads/B.DMG", "Downloads/sub/deep/c.pkg", "Downloads/d.zip", "Downloads/e.xip",
                "Downloads/Foo.app/Contents/x.dmg", "Downloads/.hidden/y.dmg", "Downloads/notes.bin",
                "Documents/z.dmg", "Library/Downloads/w.dmg",
            ] {
                try f.mk(rel, bytes: 3 << 20)
            }
            let ctx = try context(f)
            #expect(Rules.oldInstallers(ctx, now: days(10)).isEmpty)  // added 10 days ago
            let list = Rules.oldInstallers(ctx, now: days(40))
            #expect(
                Set(list.map(\.id)) == [
                    "old-installers:Downloads/a.dmg", "old-installers:Downloads/B.DMG",
                    "old-installers:Downloads/sub/deep/c.pkg", "old-installers:Downloads/d.zip",
                    "old-installers:Downloads/e.xip",
                ])
            #expect(list.allSatisfy { $0.safety == .review && $0.isFile && $0.removal == .trash })
            if case .installer(let n)? = list.first?.note {
                #expect((39...40).contains(n))
            } else {
                Issue.record("no note")
            }
            #expect(CandidateNote.installer(daysSinceAdded: 40).description == "downloaded 40 days ago")
        }
    }

    @Test("large-old-files: untouched 200 days is a candidate; accessed 10 days ago is not")
    func untouched() throws {
        try Fixture.with("home") { f in
            try f.mk("Movies/old.mov", bytes: 3 << 20)
            try f.mk("Movies/read.mov", bytes: 3 << 20)
            try f.mk("Movies/small.mov", bytes: 100)
            let now = days(200)
            touch(f, "Movies/old.mov", access: days(1), modify: days(1))
            touch(f, "Movies/read.mov", access: days(190), modify: days(1))  // read 10 days before `now`
            let ctx = try context(f)
            let list = Rules.largeOldFiles(ctx, now: now, minBytes: 2 << 20)
            #expect(list.map(\.id) == ["large-old-files:Movies/old.mov"])
            #expect(list.first?.safety == .review)
            if case .largeOld(let n)? = list.first?.note {
                #expect((198...200).contains(n))
            } else {
                Issue.record("no note")
            }
            // `added` counts too: a file that arrived yesterday is not old, whatever its other times say.
            #expect(Rules.largeOldFiles(try context(f), now: days(100), minBytes: 2 << 20).isEmpty)
        }
    }

    @Test("large-old-files: hidden path, Library, VM extensions, hard link, packages, installers claimed first")
    func filters() throws {
        try Fixture.with("home") { f in
            for rel in [
                "Docs/.secret/a.bin", "Library/Application Support/b.bin", "Docs/disk.qcow2", "Docs/d.VMDK",
                "Docs/e.vdi", "Docs/f.vhdx", "Docs/g.utm", "Docs/h.hdd", "Docs/i.vhd", "Docs/linked.bin",
                "Docs/Foo.app/Contents/j.bin", "Docs/Notes.rtfd/deep/k.bin", "Docs/ok.bin", ".hiddenfile.bin",
            ] {
                try f.mk(rel, bytes: 3 << 20)
            }
            try f.link("Docs/linked.bin", to: "Docs/second.bin")
            let ctx = try context(f)
            let list = Rules.largeOldFiles(ctx, now: days(400), minBytes: 2 << 20)
            #expect(list.map(\.id) == ["large-old-files:Docs/ok.bin"])
        }
    }

    @Test("large-old-files: a clone frees nothing, so it is skipped")
    func clones() throws {
        try Fixture.with("home") { f in
            try f.mk("Docs/orig.bin", bytes: 3 << 20)
            #expect(clonefile(f.path("Docs/orig.bin"), f.path("Docs/clone.bin"), 0) == 0)
            let ctx = try context(f)
            let list = Rules.largeOldFiles(ctx, now: days(400), minBytes: 2 << 20)
            #expect(list.isEmpty)
        }
    }

    @Test("large-old-files: at most 200, the largest ones; an installer claimed earlier is left out")
    func limit() throws {
        try Fixture.with("home") { f in
            for i in 0..<201 { try f.mk("Docs/f\(String(format: "%03d", i)).bin", bytes: (2 << 20) + i * 4096) }
            let ctx = try context(f)
            let list = Rules.largeOldFiles(ctx, now: days(400), minBytes: 2 << 20)
            #expect(list.count == 200)
            #expect(!list.contains { $0.id.hasSuffix("f000.bin") })  // the smallest is dropped
            #expect(list.first?.id == "large-old-files:Docs/f200.bin")
        }
        try Fixture.with("home") { f in
            try f.mk("Downloads/big.zip", bytes: 3 << 20)
            let ctx = try context(f)
            #expect(Rules.oldInstallers(ctx, now: days(400)).count == 1)
            #expect(Rules.largeOldFiles(ctx, now: days(400), minBytes: 2 << 20).isEmpty)  // claimed
        }
    }

    @Test("neither rule is preselected")
    func notPreselected() throws {
        try Fixture.with("home") { f in
            try f.mk("Downloads/a.dmg", bytes: 3 << 20)
            try f.mk("Docs/big.bin", bytes: 3 << 20)
            let ctx = try context(f)
            let all =
                Rules.oldInstallers(ctx, now: days(400)) + Rules.largeOldFiles(ctx, now: days(400), minBytes: 2 << 20)
            #expect(all.count == 2)
            var selection = CleanupSelection()
            selection.update(candidates: all)
            #expect(selection.ids.isEmpty)
            #expect(Rules.all.map(\.id).suffix(3) == ["old-installers", "large-old-files", "trash"])
        }
    }
}
