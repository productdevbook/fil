import Foundation
import Testing

@testable import fil

/// F-083 (chapter 05 §5.3, §5.4, §6): project groups in `fil list` and `fil clean`, on a fixture home (no repository,
/// so no git runs).
@Suite struct GroupOutputTests {
    let cli = ErrorHandlingTests()
    let gid = "project-artifacts:work/app#gradle"

    /// A Gradle build with three 2 MB module builds and one separate `node_modules`.
    func makeHome(_ root: String) throws {
        let home = root + "/home"
        func file(_ rel: String, _ bytes: Int) throws {
            let url = URL(fileURLWithPath: home + "/" + rel)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: url)
        }
        try file("work/app/settings.gradle.kts", 10)
        for m in 0..<3 {
            try file("work/app/m\(m)/build.gradle.kts", 10)
            try file("work/app/m\(m)/build/out", 2_000_000)
        }
        try file("solo/package.json", 10)
        try file("solo/node_modules/f", 2_000_000)
    }

    @Test func listPrintsOneLinePerGroupAndExpandsMembers() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let args = ["list", "--home", root + "/home"]
        let plain = try cli.run(args, snapshotDir: root + "/snap")
        #expect(plain.status == 0, "\(plain.stderr)")
        #expect(plain.stdout.contains("work/app · Gradle · 3 folders"))
        #expect(plain.stdout.contains("(project untouched 0 days)"))
        #expect(plain.stdout.contains("id \(gid) -> trash"))
        #expect(plain.stdout.contains("2 items · 4 folders · project-artifacts"))
        #expect(!plain.stdout.contains("id project-artifacts:work/app/m0/build"))
        let expanded = try cli.run(args + ["--expand"], snapshotDir: root + "/snap")
        #expect(expanded.status == 0)
        for m in 0..<3 { #expect(expanded.stdout.contains("id project-artifacts:work/app/m\(m)/build -> trash")) }
    }

    @Test func listJSONHasGroupKeysAndAGroupsArray() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let r = try cli.run(["list", "--json", "--home", root + "/home"], snapshotDir: root + "/snap")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        let items = try #require(top["candidates"] as? [[String: Any]])
        let members = items.filter { $0["group"] as? String == gid }
        #expect(members.count == 3)
        let solo = try #require(items.first { $0["id"] as? String == "project-artifacts:solo/node_modules" })
        #expect(solo["group"] is NSNull)
        let groups = try #require(top["groups"] as? [[String: Any]])
        #expect(groups.count == 1)
        let g = groups[0]
        #expect(Set(g.keys) == ["id", "rule", "label", "kind", "root", "bytes", "count", "daysSinceChange"])
        #expect(g["id"] as? String == gid && g["kind"] as? String == "gradle" && g["label"] as? String == "work/app")
        #expect(g["rule"] as? String == "project-artifacts" && g["count"] as? Int == 3)
        #expect(g["root"] as? String == root + "/home/work/app")
        #expect((g["bytes"] as? Int ?? 0) >= 6_000_000)
    }

    @Test func cleanDryRunListsEveryMemberUnderTheGroup() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let r = try cli.run(["clean", gid, "--home", root + "/home"], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        #expect(r.stdout.contains("work/app · Gradle · 3 folders"))
        for m in 0..<3 { #expect(r.stdout.contains("project-artifacts:work/app/m\(m)/build  -> Trash")) }
        #expect(!r.stdout.contains("solo/node_modules"))
        #expect(r.stdout.contains("Dry run, nothing changed"))
        let json = try cli.run(["clean", gid, "--json", "--home", root + "/home"], snapshotDir: root + "/snap")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        let items = try #require(top["items"] as? [[String: Any]])
        #expect(items.count == 3 && items.allSatisfy { $0["group"] as? String == gid })
    }
}
