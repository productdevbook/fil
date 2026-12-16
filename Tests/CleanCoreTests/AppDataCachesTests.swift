@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-073 (chapter 04 §12.3, locations A-D). Fixtures only; running apps and the in-use check are faked.

@Suite("app-data-caches")
struct AppDataCachesTests {
    static let mb = 1 << 20

    func run(
        _ f: Fixture, running: Set<String> = [], apps: [RunningApp] = [],
        inUse: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async throws -> [String: Candidate] {
        let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
        let ctx = RuleContext(
            home: f.root, tree: tree, runningBundleIds: running, isRealHome: false,
            tools: Cleanup.startToolQueries(home: f.root), runningApps: apps, isInUse: inUse)
        let rule = try #require(Rules.all.first { $0.id == "app-data-caches" })
        let list = await rule.candidates(ctx)
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    func chromium(_ f: Fixture, _ base: String, mb size: Int = 20) throws {
        for d in [
            "Code Cache/js", "GPUCache", "Cache/Cache_Data", "Service Worker/CacheStorage",
            "Service Worker/ScriptCache",
        ] {
            try f.mk("\(base)/\(d)/f", bytes: size * Self.mb)
        }
        for d in ["Local Storage", "IndexedDB", "Session Storage"] { try f.mk("\(base)/\(d)/f", bytes: Self.mb) }
        try f.mk("\(base)/Cookies", bytes: 4096)
    }

    @Test("A: Chromium caches are candidates with the right safety; site data never")
    func chromiumFolder() async throws {
        try await Fixture.withAsync("home") { f in
            try chromium(f, "Library/Application Support/Google/Chrome/Default")
            let got = try await run(f)
            let p = "app-data-caches:Library/Application Support/Google/Chrome/Default/"
            #expect(got[p + "Code Cache"]?.safety == .safe)
            #expect(got[p + "GPUCache"]?.safety == .safe)
            #expect(got[p + "Cache"]?.safety == .safe)
            #expect(got[p + "Service Worker/CacheStorage"]?.safety == .review)
            #expect(got[p + "Service Worker/ScriptCache"]?.safety == .review)
            #expect(got.count == 5)
            #expect(got.values.allSatisfy { $0.note == .appData(app: "Google") && $0.removal == .trash })
            #expect(!got.keys.contains { $0.contains("Local Storage") || $0.contains("IndexedDB") })
        }
    }

    @Test("A: a lone Cache without Chromium siblings, or a Cache without Cache_Data, is not matched")
    func notChromium() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Application Support/Lone/Cache/x", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Lone/GPUCache/x", bytes: 60 * Self.mb)  // one marker only
            try f.mk("Library/Application Support/Odd/GPUCache/x", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Odd/Code Cache/x", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Odd/Cache/other/x", bytes: 60 * Self.mb)
            let got = try await run(f)
            #expect(
                got.keys.sorted() == [
                    "app-data-caches:Library/Application Support/Odd/Code Cache",
                    "app-data-caches:Library/Application Support/Odd/GPUCache",
                ])
        }
    }

    @Test("threshold is per owner: under 50 MiB nothing, over it every folder of 1 MiB or more")
    func threshold() async throws {
        try await Fixture.withAsync("home") { f in
            try chromium(f, "Library/Application Support/Small/Default", mb: 5)  // 25 MiB
            try chromium(f, "Library/Application Support/Big/Default", mb: 11)  // 55 MiB
            try f.mk("Library/Application Support/Big/Default/ShaderCache/f", bytes: 4096)  // under 1 MiB
            let got = try await run(f)
            #expect(got.keys.allSatisfy { $0.contains("/Big/") })
            #expect(got.count == 5)
        }
    }

    @Test("B: Crashpad completed is a candidate, pending is not; deep Crashpad is not found")
    func crashpad() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Application Support/Zed/Crashpad/completed/r", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Zed/Crashpad/pending/r", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Other/a/b/c/d/Crashpad/completed/r", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Other/a/b/c/d/Crashpad/pending/r", bytes: 60 * Self.mb)
            let got = try await run(f)
            #expect(got.keys.sorted() == ["app-data-caches:Library/Application Support/Zed/Crashpad/completed"])
            #expect(got.values.first?.safety == .safe)
        }
    }

    @Test("C and D: container caches, Apple ones review with macOSComponent, group containers review")
    func containers() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Containers/com.example.tool/Data/Library/Caches/x", bytes: 60 * Self.mb)
            try f.mk("Library/Containers/com.apple.thing/Data/Library/Caches/x", bytes: 60 * Self.mb)
            try f.mk("Library/Containers/com.example.tool/Data/Documents/x", bytes: 60 * Self.mb)
            try f.mk("Library/Containers/com.small/Data/Library/Caches/x", bytes: 10 * Self.mb)
            try f.mk("Library/Group Containers/ABC.com.example.grp/Library/Caches/x", bytes: 60 * Self.mb)
            let got = try await run(f)
            let c = "app-data-caches:Library/"
            let app = try #require(got[c + "Containers/com.example.tool/Data/Library/Caches"])
            #expect(app.safety == .safe && app.note == .appData(app: "com.example.tool"))
            let apple = try #require(got[c + "Containers/com.apple.thing/Data/Library/Caches"])
            #expect(apple.safety == .review && apple.note == .macOSComponent)
            let grp = try #require(got[c + "Group Containers/ABC.com.example.grp/Library/Caches"])
            #expect(grp.safety == .review)
            #expect(got.count == 3)
        }
    }

    @Test("a running app hides its items: by bundle id, helper id, group suffix, folder name")
    func runningApps() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Containers/com.example.tool/Data/Library/Caches/x", bytes: 60 * Self.mb)
            try f.mk("Library/Containers/com.example.other/Data/Library/Caches/x", bytes: 60 * Self.mb)
            try f.mk("Library/Group Containers/ABC.com.example.grp/Library/Caches/x", bytes: 60 * Self.mb)
            try chromium(f, "Library/Application Support/Google/Chrome/Default")
            try chromium(f, "Library/Application Support/Slack")
            try chromium(f, "Library/Application Support/Quiet")
            let all = try await run(f)
            #expect(all.count == 2 + 1 + 15)
            let got = try await run(
                f, running: ["com.example.tool", "com.example.grp"],
                apps: [
                    RunningApp(bundleId: "com.google.Chrome", names: ["Google Chrome"]),
                    RunningApp(bundleId: "com.tinyspeck.slackmacgap", names: ["Slack"]),
                ])
            #expect(got.count == 6)
            #expect(got.keys.contains("app-data-caches:Library/Containers/com.example.other/Data/Library/Caches"))
            #expect(got.keys.filter { $0.contains("/Quiet/") }.count == 5)
            #expect(!got.keys.contains { $0.contains("Google") || $0.contains("Slack") || $0.contains("grp") })
        }
    }

    @Test("an item in use is not reported; excluded subtrees and packages are never searched")
    func inUseAndExcluded() async throws {
        try await Fixture.withAsync("home") { f in
            try chromium(f, "Library/Application Support/Busy/Default")
            try f.mk("Library/Containers/com.utmapp.UTM/Data/Library/Caches/x", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Claude/vm_bundles/x/Crashpad/completed/r", bytes: 60 * Self.mb)
            try f.mk("Library/Application Support/Claude/vm_bundles/x/Crashpad/pending/r", bytes: 60 * Self.mb)
            try chromium(f, "Library/Application Support/Foo.app/Default")
            try f.mk("Library/Containers/com.docker.docker/Data/Library/Caches/x", bytes: 60 * Self.mb)
            let got = try await run(f) { $0.hasSuffix("/Default/GPUCache") }
            #expect(got.keys.allSatisfy { $0.contains("/Busy/") })
            #expect(!got.keys.contains { $0.hasSuffix("GPUCache") })
            #expect(got.count == 4)
        }
    }
}
