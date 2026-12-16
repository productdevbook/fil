import Darwin
import Foundation
@testable import ScanCore
import Testing
import TestSupport

/// Sets a file's access and modification time to `seconds` since 1970.
private func setTime(_ path: String, _ seconds: Int) throws {
    let t = [timeval(tv_sec: seconds, tv_usec: 0), timeval(tv_sec: seconds, tv_usec: 0)]
    guard utimes(path, t) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func facts(_ tree: DiskTree) -> [String: [UInt32]] {
    var out: [String: [UInt32]] = [:]
    for i in tree.nodes.indices where !tree.nodes[i].isDead {
        out[tree.path(of: i)] = [tree.nodes[i].markers, tree.nodes[i].newestModified]
    }
    return out
}

/// Every marker name of chapter 04 §12.1 with its bit, in bit order.
private let markerNames: [(String, DirMarker)] = [
    ("package.json", .packageJSON), ("Cargo.toml", .cargoToml), ("Package.swift", .packageSwift),
    ("Podfile", .podfile), ("pyvenv.cfg", .pyvenvCfg), ("build.gradle", .buildGradle),
    ("build.gradle.kts", .buildGradleKts), ("settings.gradle", .settingsGradle),
    ("settings.gradle.kts", .settingsGradleKts), ("pubspec.yaml", .pubspecYaml), ("pom.xml", .pomXML),
    ("CACHEDIR.TAG", .cachedirTag), (".git", .gitFile), ("next.config.mjs", .nextConfig),
    ("nuxt.config.ts", .nuxtConfig), ("svelte.config.js", .svelteConfig), ("angular.json", .angularJSON),
    ("turbo.json", .turboJSON),
]

@Suite("Folder facts: marker files and newest modification time (F-070)")
struct FolderFactsTests {
    @Test("the 18 marker bits are distinct and in the order of chapter 04 §12.1")
    func markerTable() {
        #expect(markerNames.count == 18)
        for (k, (name, bit)) in markerNames.enumerated() {
            #expect(bit.rawValue == 1 << UInt32(k), "\(name)")
            #expect(DirMarker.of(name: name) == bit, "\(name)")
        }
        // Near misses: other case, a bare prefix, a longer or shorter name, a prefix without its dot.
        for name in [
            "Package.json", "package.jsonx", "package.jso", "next.config.", "next.config", "nuxt.config.",
            "svelte.config.", "svelte.configx", ".gitignore", ".git2", "podfile", "Podfile.lock", "cargo.toml",
            "settings.gradle.kt", "build.gradle.kt", "turbo.jsonc", "nextXconfig.js", "", "a",
        ] {
            #expect(DirMarker.of(name: name) == [], "\(name)")
        }
        #expect(DirMarker.of(name: "next.config.js") == .nextConfig)
        #expect(DirMarker.of(name: "svelte.config.mjs") == .svelteConfig)
    }

    @Test("a scan sets exactly the expected bits; only non-directory entries count")
    func scanBits() throws {
        try Fixture.with { f in
            for (name, _) in markerNames { try f.mk("all/\(name)", bytes: 10) }
            try f.mk("all/other.txt", bytes: 10)
            // A folder named like a marker sets nothing; a `.git` folder is not a worktree file.
            try f.mk("dirs/package.json/inner", bytes: 10)
            try f.mk("dirs/.git/HEAD", bytes: 10)
            try f.mk("dirs/readme", bytes: 10)
            try f.mk("worktree/.git", bytes: 10)
            try f.mk("worktree/next.config.mjs", bytes: 10)
            try f.mk("worktree/src/main.c", bytes: 10)
            // A symlink is a non-directory entry: its name counts.
            try f.mkdir("linked")
            try f.symlink("../all/Cargo.toml", at: "linked/Cargo.toml")
            try f.mk("near/Package.json", bytes: 10)
            try f.mk("near/next.config.", bytes: 10)
            let tree = try Scanner.scan(f.root)
            func bits(_ rel: String) throws -> DirMarker {
                let id = try #require(tree.nodes.indices.first { tree.path(of: $0) == f.path(rel) })
                return DirMarker(rawValue: tree.nodes[id].markers)
            }
            let every = markerNames.reduce(DirMarker()) { $0.union($1.1) }
            #expect(try bits("all") == every)
            #expect(try bits("dirs") == [])
            #expect(try bits("dirs/package.json") == [])
            #expect(try bits("dirs/.git") == [])
            #expect(try bits("worktree") == [.gitFile, .nextConfig])
            #expect(try bits("worktree/src") == [])
            #expect(try bits("linked") == .cargoToml)
            #expect(try bits("near") == [])
            #expect(try bits("") == [])
        }
    }

    @Test("newestModified is the newest file mtime (set with utimes); directories and their times do not count")
    func newestModified() throws {
        try Fixture.with { f in
            try f.mk("d/old", bytes: 10)
            try f.mk("d/new", bytes: 10)
            try f.mk("d/mid", bytes: 10)
            try f.mk("d/sub/inner", bytes: 10)
            try f.mkdir("onlydirs/x")
            try f.mkdir("empty")
            try setTime(f.path("d/old"), 1_000_000_000)
            try setTime(f.path("d/new"), 1_700_000_123)
            try setTime(f.path("d/mid"), 1_500_000_000)
            try setTime(f.path("d/sub/inner"), 1_200_000_000)
            // A newer folder does not count in its parent.
            try setTime(f.path("d/sub"), 1_800_000_000)
            try setTime(f.path("onlydirs/x"), 1_800_000_000)
            let tree = try Scanner.scan(f.root)
            let all = facts(tree)
            #expect(all[f.path("d")]?[1] == 1_700_000_123)
            #expect(all[f.path("d/sub")]?[1] == 1_200_000_000)
            #expect(all[f.path("onlydirs")]?[1] == 0)
            #expect(all[f.path("onlydirs/x")]?[1] == 0)
            #expect(all[f.path("empty")]?[1] == 0)
            #expect(all[f.path("")]?[1] == 0)
        }
    }


    @Test("the snapshot round-trips both facts; one without the folder-facts mode bit is rejected")
    func snapshotRoundTrip() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a/package.json", bytes: 10)
                try f.mk("a/b/.git", bytes: 10)
                try f.mk("c/x", bytes: 10)
                try setTime(f.path("a/package.json"), 1_234_567_890)
                try setTime(f.path("c/x"), Int(UInt32.max) - 1)
                let tree = try Scanner.scan(f.root)
                try Snapshot.save(tree, in: dir)
                let loaded = try #require(Snapshot.load(rootPath: f.root, privateSize: false, in: dir).tree)
                #expect(facts(loaded) == facts(tree))
                #expect(facts(loaded)[f.path("a")] == [DirMarker.packageJSON.rawValue, 1_234_567_890])
                #expect(facts(loaded)[f.path("c")]?[1] == UInt32.max - 1)

                // Written before M10: the same file name, mode bit 2 clear.
                let url = Snapshot.url(for: f.root, in: dir)
                var old = try Data(contentsOf: url)
                #expect(old[8] == 12)
                old[8] = 8  // bit 3 kept: only the folder-facts bit is missing
                try old.write(to: url)
                let rejected = Snapshot.load(rootPath: f.root, privateSize: false, in: dir)
                guard case .failure(.otherMode) = rejected else {
                    Issue.record("expected otherMode, got \(rejected)")
                    return
                }
            }
        }
    }
}

/// Depends on the machine's fseventsd, hence the suite name (`swift test --skip FSEvents`, as the other update suites).
@Suite("Folder facts after an update (FSEvents)", .serialized)
struct FolderFactsUpdateTests {
    @Test("an update after touching, adding and removing files leaves the same facts as a full scan")
    func updateEqualsFullScan() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("p/package.json", bytes: 10)
                try f.mk("p/src/a", bytes: 10)
                try f.mk("q/Cargo.toml", bytes: 10)
                try f.mk("r/file", bytes: 10)
                try f.mk("s/locked/turbo.json", bytes: 10)
                for p in ["p/package.json", "p/src/a", "q/Cargo.toml", "r/file", "s/locked/turbo.json"] {
                    try setTime(f.path(p), 1_000_000_000)
                }
                try Snapshot.save(try Scanner.scan(f.root), in: dir)

                try setTime(f.path("p/src/a"), 1_600_000_000)  // touched: newer
                try f.remove("q/Cargo.toml")  // marker and only file gone
                try f.mk("q/pom.xml", bytes: 10)  // another marker
                try setTime(f.path("q/pom.xml"), 1_100_000_000)
                try f.mk("r/new/CACHEDIR.TAG", bytes: 10)  // a new folder
                try f.chmod("s/locked", 0o000)  // now unreadable: no facts, as a full scan
                defer { try? f.chmod("s/locked", 0o755) }

                let loaded = try #require(Snapshot.load(rootPath: f.root, privateSize: false, in: dir).tree)
                switch Incremental.update(loaded) {
                case .success: break
                case .failure(.historyGap): return  // fseventsd lost part of its log (#51): nothing to compare
                case .failure(let why): Issue.record("update failed: \(why)"); return
                }
                let full = try Scanner.scan(f.root)
                #expect(facts(loaded) == facts(full))
                #expect(facts(loaded)[f.path("p/src")] == [0, 1_600_000_000])
                #expect(facts(loaded)[f.path("q")] == [DirMarker.pomXML.rawValue, 1_100_000_000])
                #expect(facts(loaded)[f.path("r/new")]?[0] == DirMarker.cachedirTag.rawValue)
                #expect(facts(loaded)[f.path("s/locked")] == [0, 0])
            }
        }
    }
}
