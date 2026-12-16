@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-074 (chapter 04 §12.3 location E, §12.4). A fixture stands in for the per-user cache folder `C`; the real one
// is never read, and the Trash is a fake.

@Suite("app-data-caches in the per-user cache folder")
struct UserCachesTests {
    static let mb = 1 << 20

    /// `home`, `cache/C` (with its siblings `cache/T`, `cache/X`) and `trash` inside one fixture.
    struct Layout {
        let f: Fixture
        var home: String { f.path("home") }
        var c: String { f.path("cache/C") }
    }

    func layout(_ f: Fixture) throws -> Layout {
        try f.mkdir("home/Library")
        try f.mkdir("cache/C")
        try f.mk("cache/T/x/f", bytes: 60 * Self.mb)
        try f.mk("cache/X/y/f", bytes: 60 * Self.mb)
        return Layout(f: f)
    }

    /// Sets the modification time of every file below `relative` to `days` days ago.
    func age(_ f: Fixture, _ relative: String, days: Double) throws {
        let t = Date().timeIntervalSince1970 - days * 86_400
        let e = FileManager.default.enumerator(atPath: f.path(relative))
        while let name = e?.nextObject() as? String {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: t)], ofItemAtPath: f.path(relative) + "/" + name)
        }
    }

    func run(
        _ l: Layout, root: String?, running: Set<String> = [], processIds: Set<String> = [],
        inUse: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async throws -> [String: Candidate] {
        let env = ToolEnvironment(
            home: l.home, runner: FakeRunner([:]), locate: { _ in nil }, userCacheRoot: root,
            processBundleIds: { processIds })
        let tree = try Scanner.scan(l.home, options: ScanOptions(strictHardlinks: false))
        let ctx = RuleContext(
            home: l.home, tree: tree, runningBundleIds: running, isRealHome: false,
            tools: Cleanup.startToolQueries(home: l.home, environment: env), isInUse: inUse)
        let rule = try #require(Rules.all.first { $0.id == "app-data-caches" })
        let list = await rule.candidates(ctx)
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    /// #74: the location E query scans a cache while the rules run, so Fil's own process may hold descriptors
    /// below it when the in-use snapshot is read. Those are Fil's reads, not a use by the owning app: the cache
    /// is reported whatever the timing.
    @Test("E: Fil's own open descriptors below a cache do not make it in use")
    func ownDescriptorsDoNotCount() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.example.app/com.apple.gpuarchiver/a/f", bytes: 60 * Self.mb)
            try age(f, "cache/C", days: 30)
            let gpu = l.c + "/org.example.app/com.apple.gpuarchiver"
            // This process holds a folder and a file below the cache open, as the query's scan does.
            // O_CLOEXEC: a child that another test spawns at the same time must not inherit them, or its pid
            // would hold the cache open and count as a real use.
            let dir = open(gpu + "/a", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            let file = open(gpu + "/a/f", O_RDONLY | O_CLOEXEC)
            try #require(dir >= 0 && file >= 0)
            defer {
                close(dir)
                close(file)
            }
            // The descriptors are visible when this process is read: the check below is not vacuous.
            #expect(OpenPaths.snapshot(ownPid: -1).contains(gpu))
            #expect(!OpenPaths.snapshot().contains(gpu))
            let got = try await run(l, root: l.c, inUse: RuleContext.defaultInUse())
            #expect(got["app-data-caches:C/org.example.app/com.apple.gpuarchiver"]?.safety == .safe)
        }
    }

    @Test("E: Metal caches of C/<id> are candidates; other folders of <id>, T and X never")
    func metalCaches() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.example.app/com.apple.gpuarchiver/a/f", bytes: 40 * Self.mb)
            try f.mk("cache/C/org.example.app/com.apple.metal/f", bytes: 20 * Self.mb)
            try f.mk("cache/C/org.example.app/other/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/com.apple.thing/com.apple.metalfe/f", bytes: 60 * Self.mb)
            try age(f, "cache/C", days: 30)
            let got = try await run(l, root: l.c)
            let gpu = try #require(got["app-data-caches:C/org.example.app/com.apple.gpuarchiver"])
            #expect(gpu.safety == .safe && gpu.note == .appData(app: "org.example.app") && gpu.removal == .trash)
            #expect(gpu.path == l.c + "/org.example.app/com.apple.gpuarchiver")
            #expect(gpu.bytes == f.duBytes("cache/C/org.example.app/com.apple.gpuarchiver"))
            #expect(gpu.fileID != nil)
            #expect(got["app-data-caches:C/org.example.app/com.apple.metal"]?.safety == .safe)
            let apple = try #require(got["app-data-caches:C/com.apple.thing/com.apple.metalfe"])
            #expect(apple.safety == .review && apple.note == .macOSComponent)
            #expect(got.count == 3)
            #expect(
                !got.values.contains {
                    $0.path.contains("/other") || $0.path.contains("/cache/T") || $0.path.contains("/cache/X")
                })
        }
    }

    @Test("E: a running app hides its own and its helpers' caches; under 50 MiB or in use nothing")
    func runningThresholdInUse() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.example.app/com.apple.metal/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/org.example.app.helper/com.apple.metal/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/org.other/com.apple.metal/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/org.small/com.apple.metal/f", bytes: 10 * Self.mb)
            try f.mk("cache/C/org.busy/com.apple.metal/f", bytes: 60 * Self.mb)
            let busy = l.c + "/org.busy/com.apple.metal"
            let got = try await run(l, root: l.c, running: ["org.example.app"], inUse: { $0 == busy })
            #expect(got.keys.sorted() == ["app-data-caches:C/org.other/com.apple.metal"])
        }
    }

    @Test("E: a cache changed within 7 days is review; a process running from a helper app of that id hides it")
    func recentAndProcesses() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.old/com.apple.metal/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/org.recent/com.apple.metal/a/f", bytes: 60 * Self.mb)
            try f.mk("cache/C/org.recent/com.apple.metal/b", bytes: Self.mb)
            try f.mk("cache/C/com.vendor.Electron.helper/com.apple.metal/f", bytes: 60 * Self.mb)
            try age(f, "cache/C", days: 30)
            try age(f, "cache/C/org.recent/com.apple.metal/a", days: 6)  // one file 6 days old, deep down
            let got = try await run(l, root: l.c, processIds: ["com.vendor.Electron.helper"])
            #expect(got["app-data-caches:C/org.old/com.apple.metal"]?.safety == .safe)
            #expect(got["app-data-caches:C/org.recent/com.apple.metal"]?.safety == .review)
            #expect(got["app-data-caches:C/org.recent/com.apple.metal"]?.note == .appData(app: "org.recent"))
            #expect(got.count == 2)
        }
    }

    @Test("E: no root, a root that is a symlink, or a root owned by someone else reports nothing")
    func unusableRoot() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.example.app/com.apple.metal/f", bytes: 60 * Self.mb)
            try f.symlink(l.c, at: "cache/Clink")
            #expect(try await run(l, root: nil).isEmpty)
            #expect(try await run(l, root: f.path("cache/Clink")).isEmpty)
            #expect(UserCaches.isUsableRoot(l.c, home: l.home))
            #expect(!UserCaches.isUsableRoot(l.c, home: l.home, uid: getuid() + 1))
            #expect(UserCaches.query(root: l.c, home: l.home, uid: getuid() + 1).value.isEmpty)
            #expect(UserCaches.query(root: l.c, home: l.home).value.count == 1)
        }
    }

    @Test("the layout of C is checked exactly: <x>/<y>/C below the system folder of per-user folders")
    func layoutCheck() {
        let base = "/private/var/" + "folders"
        #expect(UserCaches.hasUserCacheLayout(base + "/ab/cd/C"))
        #expect(!UserCaches.hasUserCacheLayout(base + "/ab/cd/T"))
        #expect(!UserCaches.hasUserCacheLayout(base + "/ab/cd/C/x"))
        #expect(!UserCaches.hasUserCacheLayout(base + "/ab/C"))
        #expect(!UserCaches.hasUserCacheLayout(base + "/../cd/C"))
        #expect(!UserCaches.hasUserCacheLayout("/tmp/ab/cd/ef/gh/C"))
    }

    func candidate(_ path: String, id: String = "app-data-caches:C/x") throws -> Candidate {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw POSIXError(.ENOENT) }
        return Candidate(
            id: id, ruleId: "app-data-caches", path: path, bytes: 1, safety: .safe,
            fileID: FileID(dev: st.st_dev, ino: st.st_ino))
    }

    @Test("execute moves a C item; refuses C itself, other folders of C, paths outside home and C, swapped ancestors")
    func execute() async throws {
        try await Fixture.withAsync("usercache") { f in
            let l = try layout(f)
            try f.mk("cache/C/org.a/com.apple.gpuarchiver/f", bytes: Self.mb)
            try f.mk("cache/C/org.b/com.apple.metal/f", bytes: Self.mb)
            try f.mk("cache/C/org.c/other/f", bytes: Self.mb)
            try f.mk("cache/C/org.d/com.apple.metal/f", bytes: Self.mb)
            try f.mk("elsewhere/org.e/com.apple.metal/f", bytes: Self.mb)
            let moved = try candidate(l.c + "/org.a/com.apple.gpuarchiver", id: "a")
            let swapped = try candidate(l.c + "/org.b/com.apple.metal", id: "b")
            let other = try candidate(l.c + "/org.c/other", id: "c")
            let root = try candidate(l.c, id: "root")
            let outside = try candidate(f.path("elsewhere/org.e/com.apple.metal"), id: "e")
            let noRoot = try candidate(l.c + "/org.d/com.apple.metal", id: "d")
            // The ancestor `org.b` is replaced by a symlink to the same folder: the last component keeps its inode.
            try f.move("cache/C/org.b", to: "elsewhere/org.b")
            try f.symlink(f.path("elsewhere/org.b"), at: "cache/C/org.b")

            let trash = FakeTrasher(trashDir: f.path("trash"))
            let results = await Cleanup.execute(
                [moved, swapped, other, root, outside], home: l.home, trasher: trash, userCacheRoot: l.c)
            let byId = Dictionary(uniqueKeysWithValues: results.map { ($0.0.id, $0.1) })
            if case .trashed = byId["a"] {} else { Issue.record("C item not moved: \(String(describing: byId["a"]))") }
            for id in ["b", "c", "root", "e"] {
                if case .failed(.pathChanged) = byId[id] {} else { Issue.record("\(id) not refused") }
            }
            #expect(trash.movedItems.count == 1)
            #expect(!f.exists("cache/C/org.a/com.apple.gpuarchiver"))
            #expect(f.exists("elsewhere/org.b/com.apple.metal") && f.exists("cache/C/org.c/other"))

            // Without a root, nothing outside home moves.
            let none = await Cleanup.execute([noRoot], home: l.home, trasher: trash, userCacheRoot: nil)
            if case .failed(.pathChanged) = none.first?.1 {} else { Issue.record("moved without a root") }
            #expect(f.exists("cache/C/org.d/com.apple.metal"))
        }
    }
}
