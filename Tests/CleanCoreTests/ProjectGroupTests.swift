@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-083 (chapter 04 §12.6.1-§12.6.4, §8.1, §12.9): artifact kinds, project groups, ranking, tool homes, the npx
// cache and the Gradle exclusions of `tagged-caches`. Fixtures only; git is a fake runner.

private final class FakeGit: CommandRunner, @unchecked Sendable {
    func run(_ argv: [String], timeout: Duration) async -> CommandResult { .success("") }
    func run(_ argv: [String], timeout: Duration, environment: [String: String?]) async -> CommandResult {
        .success("")
    }
}

private func gitEnvironment(_ f: Fixture) -> ToolEnvironment {
    ToolEnvironment(
        home: f.root, runner: FakeGit(), locate: { $0 == "git" ? "/fake/bin/git" : nil }, timeout: .seconds(3))
}

private func age(_ path: String, days: Int) {
    let t = Date().timeIntervalSince1970 - Double(days) * 86_400
    var times = [timeval(tv_sec: Int(t), tv_usec: 0), timeval(tv_sec: Int(t), tv_usec: 0)]
    utimes(path, &times)
}

private func artifacts(_ scan: Cleanup.Scan) -> [Candidate] {
    scan.candidates.filter { $0.ruleId == "project-artifacts" }
}

/// A Gradle build at `root` with `settings.gradle.kts`, a `.gradle` folder and `modules` modules, each with a 2 MiB
/// `build`.
private func gradleBuild(_ f: Fixture, _ root: String, modules: Int) throws {
    try f.mk("\(root)/settings.gradle.kts", bytes: 10)
    try f.mk("\(root)/.gradle/state", bytes: 2 << 20)
    for m in 0..<modules {
        try f.mk("\(root)/feature/m\(m)/impl/build.gradle.kts", bytes: 10)
        try f.mk("\(root)/feature/m\(m)/impl/build/out", bytes: 2 << 20)
    }
}

@Suite("project groups")
struct ProjectGroupTests {
    @Test("a Gradle build is one group of its .gradle and module builds; a second settings file is a second group")
    func gradleGroups() async throws {
        try await Fixture.withAsync("home") { f in
            try gradleBuild(f, "work/app/android", modules: 5)
            try gradleBuild(f, "work/other", modules: 2)
            let scan = try await scanCandidates(f)
            let list = artifacts(scan)
            #expect(list.count == 6 + 3)
            let a = list.filter { $0.group?.id == "project-artifacts:work/app/android#gradle" }
            #expect(a.count == 6)
            #expect(a.reduce(0) { $0 + $1.bytes } >= 6 * (2 << 20))
            let group = try #require(a.first?.group)
            #expect(group.kind == .gradle && group.root == f.path("work/app/android"))
            #expect(group.label == "app/android")
            #expect(group.title(folders: 6) == "app/android · Gradle · 6 folders")
            #expect(
                Set(a.map(\.id))
                    == Set(
                        ["project-artifacts:work/app/android/.gradle"]
                            + (0..<5).map { "project-artifacts:work/app/android/feature/m\($0)/impl/build" }))
            let b = list.filter { $0.group?.id == "project-artifacts:work/other#gradle" }
            #expect(b.count == 3)
            #expect(Set(artifacts(scan).compactMap(\.group?.id)).count == 2)
        }
    }

    @Test("a single match has no group")
    func singleMatch() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("solo/package.json", bytes: 10)
            try f.mk("solo/node_modules/f", bytes: 2 << 20)
            let list = artifacts(try await scanCandidates(f))
            #expect(list.count == 1 && list[0].group == nil)
        }
    }

    @Test("a repository groups its js folders; android/settings.gradle inside it is a separate gradle group")
    func repositoryGroups() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mkdir("work/mono/.git")
            try f.mk("work/mono/.git/HEAD", bytes: 10)
            try f.mk("work/mono/package.json", bytes: 10)
            try f.mk("work/mono/node_modules/f", bytes: 2 << 20)
            for p in ["a", "b"] {
                try f.mk("work/mono/packages/\(p)/package.json", bytes: 10)
                try f.mk("work/mono/packages/\(p)/node_modules/f", bytes: 2 << 20)
            }
            try gradleBuild(f, "work/mono/android", modules: 2)
            let scan = try await scanWithTools(f, gitEnvironment(f))
            let list = artifacts(scan)
            let js = list.filter { $0.group?.kind == .js }
            #expect(js.count == 3)
            #expect(Set(js.compactMap(\.group?.id)) == ["project-artifacts:work/mono#js"])
            #expect(js.first?.group?.label == "mono")
            let gradle = list.filter { $0.group?.kind == .gradle }
            #expect(gradle.count == 3)
            #expect(Set(gradle.compactMap(\.group?.id)) == ["project-artifacts:work/mono/android#gradle"])
            #expect(gradle.first?.group?.label == "mono/android")
        }
    }

    @Test("a repository at home groups nothing by the repository rule")
    func repositoryAtHome() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mkdir(".git")
            try f.mk(".git/HEAD", bytes: 10)
            for p in ["a", "b"] {
                try f.mk("\(p)/package.json", bytes: 10)
                try f.mk("\(p)/node_modules/f", bytes: 2 << 20)
            }
            let list = artifacts(try await scanWithTools(f, gitEnvironment(f)))
            #expect(list.count == 2 && list.allSatisfy { $0.group == nil })
        }
    }

    @Test("kinds: build is gradle, dart or xcode; target is cargo or maven")
    func kinds() {
        func kind(_ name: String, _ parent: DirMarker, siblings: [String] = []) -> ArtifactKind? {
            Rules.artifactKind(name: name, parent: parent, own: [], siblings: { siblings })
        }
        #expect(kind("build", [.buildGradle]) == .gradle)
        #expect(kind("build", [.pubspecYaml]) == .dart)
        #expect(kind("build", [], siblings: ["App.xcodeproj"]) == .xcode)
        #expect(kind("build", [.buildGradle, .pubspecYaml]) == .gradle)
        #expect(kind("build", []) == nil)
        #expect(kind("target", [.cargoToml, .pomXML]) == .cargo)
        #expect(kind("target", [.pomXML]) == .maven)
        #expect(kind("node_modules", [.packageJSON]) == .js)
        #expect(kind("Pods", [.podfile]) == .cocoapods && kind(".build", [.packageSwift]) == .swiftpm)
        #expect(kind("__pycache__", []) == .python && kind("DerivedData", [], siblings: ["a.xcworkspace"]) == .xcode)
    }

    @Test("a root file touched 2 days ago makes the group recent although its modules are 400 days old")
    func groupDays() async throws {
        try await Fixture.withAsync("home") { f in
            try gradleBuild(f, "work/app", modules: 2)
            for p in ["work/app/feature/m0/impl/build.gradle.kts", "work/app/feature/m1/impl/build.gradle.kts"] {
                age(f.path(p), days: 400)
            }
            for p in [
                "work/app/feature/m0/impl", "work/app/feature/m1/impl", "work/app/feature/m0",
                "work/app/feature/m1", "work/app/feature", "work/app", "work/app/.gradle",
            ] {
                age(f.path(p), days: 400)
            }
            age(f.path("work/app/settings.gradle.kts"), days: 2)
            let list = artifacts(try await scanCandidates(f))
            let group = try #require(list.first?.group)
            #expect(group.daysSinceChange == 2)
            #expect(list.allSatisfy { $0.group == group })
        }
    }

    @Test("ranking: stale first, then idle, then recent; largest first; group members follow their group")
    func ranking() {
        func make(_ id: String, _ mib: Int64, days: Int, group: CandidateGroup? = nil) -> Candidate {
            Candidate(
                id: "project-artifacts:\(id)", ruleId: "project-artifacts", path: "/h/\(id)", bytes: mib << 20,
                safety: .review, note: .projectArtifact(kind: "node_modules", daysSinceManifest: days), group: group)
        }
        let d = CandidateGroup(
            id: "project-artifacts:d#gradle", label: "d", kind: .gradle, root: "/h/d", daysSinceChange: 200)
        let all = [
            make("a", 2, days: 400), make("b", 5 << 10, days: 100), make("c", 3 << 10, days: 10),
            make("d/1", 512, days: 200, group: d), make("d/2", 256, days: 200, group: d),
            make("d/3", 256, days: 200, group: d),
            Candidate(id: "logs:x", ruleId: "logs", path: "/h/x", bytes: 1 << 30, safety: .safe),
        ]
        let order = Cleanup.orderForListing(all)
        let projects = order.filter { $0.ruleId == "project-artifacts" }.map(\.id)
        #expect(
            projects == [
                "project-artifacts:b", "project-artifacts:d/1", "project-artifacts:d/2", "project-artifacts:d/3",
                "project-artifacts:a", "project-artifacts:c",
            ])
        // Other rules keep the largest-first slots.
        let rest = order.filter { $0.ruleId != "project-artifacts" }
        #expect(rest.map(\.id) == ["logs:x"])
        #expect(order.map(\.bytes).first == 5 << 30)
    }

    @Test("a group id selects its members; a member id selects one; execute never moves the root")
    func resolveAndExecute() async throws {
        try await Fixture.withAsync("home") { f in
            try gradleBuild(f, "work/app", modules: 3)
            try f.mk("solo/package.json", bytes: 10)
            try f.mk("solo/node_modules/f", bytes: 2 << 20)
            let scan = try await scanCandidates(f)
            let gid = "project-artifacts:work/app#gradle"
            let all = try Cleanup.resolve([gid], in: scan.candidates)
            #expect(all.chosen.count == 4 && all.chosen.allSatisfy { $0.group?.id == gid })
            let one = try Cleanup.resolve(["project-artifacts:work/app/.gradle"], in: scan.candidates)
            #expect(one.chosen.map(\.id) == ["project-artifacts:work/app/.gradle"])
            #expect(throws: Cleanup.NoMatch.self) {
                try Cleanup.resolve(["project-artifacts:nope#gradle"], in: scan.candidates)
            }

            // A member swapped for a symlink fails with pathChanged; the others are trashed; the root stays.
            let swapped = f.path("work/app/feature/m1/impl/build")
            try f.remove("work/app/feature/m1/impl/build")
            try FileManager.default.createSymbolicLink(atPath: swapped, withDestinationPath: f.path("solo"))
            let trash = f.path("fake-trash")
            let results = await Cleanup.execute(all.chosen, home: f.root, trasher: FakeTrasher(trashDir: trash))
            var failed = 0, trashed = 0
            for (c, outcome) in results {
                switch outcome {
                case .failed(.pathChanged): failed += 1; #expect(c.path == swapped)
                case .trashed: trashed += 1
                default: Issue.record("unexpected outcome for \(c.id)")
                }
            }
            #expect(failed == 1 && trashed == 3)
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: f.path("work/app"), isDirectory: &isDir) && isDir.boolValue)
            #expect(FileManager.default.fileExists(atPath: f.path("work/app/settings.gradle.kts")))
            #expect(FileManager.default.fileExists(atPath: f.path("solo/node_modules/f")))
        }
    }

    @Test("grouped gathers members at the group's first member")
    func grouped() {
        let g = CandidateGroup(id: "g", label: "l", kind: .js, root: "/r", daysSinceChange: 1)
        func c(_ id: String, _ group: CandidateGroup?) -> Candidate {
            Candidate(id: id, ruleId: "project-artifacts", path: "/r/\(id)", bytes: 1, safety: .review, group: group)
        }
        let entries = Cleanup.grouped([c("a", g), c("x", nil), c("b", g)])
        #expect(entries.count == 2)
        #expect(entries[0].group == g && entries[0].members.map(\.id) == ["a", "b"])
        #expect(entries[1].group == nil && entries[1].members.map(\.id) == ["x"])
    }
}

@Suite("tool homes and the npx cache")
struct ToolHomeTests {
    @Test("tool homes are never projects; hidden folders deeper down and ordinary projects still are")
    func toolHomes() async throws {
        try await Fixture.withAsync("home") { f in
            let mb = 2 << 20
            try f.mk(".npm/_npx/abc/package.json", bytes: 10)
            try f.mk(".npm/_npx/abc/node_modules/f", bytes: mb)
            try f.mk(".config/gcloud/virtenv/lib/x/__pycache__/f", bytes: mb)
            try f.mk(".local/pipx/venvs/y/lib/z/__pycache__/f", bytes: mb)
            try f.mk(".nvm/versions/node/v22/lib/node_modules/npm/package.json", bytes: 10)
            try f.mk(".nvm/versions/node/v22/lib/node_modules/npm/node_modules/f", bytes: mb)
            try f.mk(".vscode/extensions/e/package.json", bytes: 10)
            try f.mk(".vscode/extensions/e/node_modules/f", bytes: mb)
            try f.mk("go/pkg/mod/m/package.json", bytes: 10)
            try f.mk("go/pkg/mod/m/node_modules/f", bytes: mb)
            try f.mk("miniconda3/lib/__pycache__/f", bytes: mb)
            try f.mk("work/.exp/app/package.json", bytes: 10)
            try f.mk("work/.exp/app/node_modules/f", bytes: mb)
            try f.mk("work/app/.venv/pyvenv.cfg", bytes: 10)
            try f.mk("work/app/.venv/lib/f", bytes: mb)
            let ids = Set(artifacts(try await scanCandidates(f)).map(\.id))
            #expect(ids == ["project-artifacts:work/.exp/app/node_modules", "project-artifacts:work/app/.venv"])
        }
    }

    @Test("pkg-caches reports <npm cache>/_npx as one review item; absent _npx gives none")
    func npx() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk(".npm/_npx/abc/node_modules/f", bytes: 2 << 20)
            try f.mk(".npm/_cacache/f", bytes: 2 << 20)
            let scan = try await scanCandidates(f)
            let npx = scan.candidates.filter { $0.id == "pkg-caches:.npm/_npx" }
            #expect(npx.count == 1 && npx[0].safety == .review && npx[0].removal == .trash)
            #expect(scan.candidates.contains { $0.id == "pkg-caches:.npm/_cacache" })
            #expect(!scan.candidates.contains { $0.ruleId == "project-artifacts" })
        }
        try await Fixture.withAsync("home") { f in
            try f.mk(".npm/_cacache/f", bytes: 2 << 20)
            let scan = try await scanCandidates(f)
            #expect(!scan.candidates.contains { $0.id.hasSuffix("_npx") })
        }
    }

    @Test("a custom npm cache folder gives <it>/_npx")
    func npxCustom() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("npmcache/_cacache/f", bytes: 2 << 20)
            try f.mk("npmcache/_npx/h/node_modules/f", bytes: 2 << 20)
            let (env, _) = fakeEnvironment(
                f, tools: ["npm"],
                answers: ["/fake/bin/npm config get cache": .success(f.path("npmcache") + "\n")])
            let scan = try await scanWithTools(f, env)
            #expect(scan.candidates.contains { $0.id == "pkg-caches:npmcache/_npx" })
            #expect(scan.candidates.contains { $0.id == "pkg-caches:npmcache/_cacache" })
            #expect(!scan.candidates.contains { $0.ruleId == "project-artifacts" })
        }
    }

    @Test("tagged-caches leaves Gradle's jdks, daemon and wrapper alone (04 §12.9)")
    func gradleTagged() async throws {
        let sig = "Signature: 8a477f597d28d172789f06886806bc55\n"
        try await Fixture.withAsync("home") { f in
            for d in [".gradle/jdks/x", ".gradle/daemon/8.5", ".gradle/wrapper/dists", ".cache/tool"] {
                try f.mk("\(d)/data", bytes: 2 << 20)
                try sig.write(toFile: f.path("\(d)/CACHEDIR.TAG"), atomically: true, encoding: .utf8)
            }
            let ids = Set(try await scanCandidates(f).candidates.filter { $0.ruleId == "tagged-caches" }.map(\.id))
            #expect(ids == ["tagged-caches:.cache/tool"])
        }
    }
}
