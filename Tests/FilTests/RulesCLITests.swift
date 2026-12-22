import CleanCore
import Foundation
import Testing

@testable import fil

/// `fil rules list|lint|test|schema` and the pack attribution of `fil list` and `fil clean` (chapter 11 §7). Only
/// fixture homes are used, with `FIL_SNAPSHOT_DIR` set; nothing runs with `--yes`.
@Suite struct RulesCLITests {
    let cli = ErrorHandlingTests()

    static var repoRoot: String {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.path
    }

    static var discord: String { repoRoot + "/rules/packs/discord.json" }

    /// A folder with a file of `bytes` in it.
    static func folder(_ path: String, bytes: Int = 3 << 20) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: URL(fileURLWithPath: path + "/f"))
    }

    /// Discord's layout in `home`: a web cache, a downloaded update, a code cache under 1 MiB, a GPU cache that
    /// holds a `.git` folder, and Local Storage (never taken), plus a log folder of a built-in rule.
    static func discordHome(_ home: String) throws {
        let support = home + "/Library/Application Support/discord"
        try folder(support + "/Cache/Cache_Data")
        try folder(home + "/Library/Caches/com.hnc.Discord.ShipIt")
        try folder(support + "/Code Cache", bytes: 4096)
        try folder(support + "/GPUCache")
        try folder(support + "/GPUCache/.git", bytes: 4096)
        try folder(support + "/Local Storage")
        try folder(home + "/Library/Logs/foo")
    }

    /// Every file below `root`, relative, sorted: to show that nothing moved.
    static func files(_ root: String) -> [String] {
        (FileManager.default.subpaths(atPath: root) ?? []).sorted()
    }

    static func write(_ json: String, _ path: String) throws {
        try Data(json.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// A small valid pack `id` with one entry on `path`.
    static func pack(_ id: String, path: String) -> String {
        """
        {
          "schema": 1, "id": "\(id)", "name": "Demo", "homepage": "https://example.com", "maintainers": ["someone"],
          "summary": { "en": "Caches of the demo app; it rebuilds them." },
          "entries": [{
            "id": "cache", "title": { "en": "Cache" }, "kind": "cache", "safety": "safe", "paths": ["\(path)"],
            "regenerates": { "by": "app", "how": "The app rebuilds it on launch." },
            "evidence": ["https://example.com/docs"], "examples": { "match": ["\(path)"] }
          }]
        }
        """
    }

    // MARK: lint

    @Test func lintOfTheBundledPacksPasses() throws {
        let snap = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: snap) }
        let packs = try FileManager.default.contentsOfDirectory(atPath: Self.repoRoot + "/rules/packs")
            .filter { $0.hasSuffix(".json") }.sorted().map { Self.repoRoot + "/rules/packs/" + $0 }
        let r = try cli.run(["rules", "lint"] + packs, snapshotDir: snap)
        #expect(r.status == 0, "\(r.stdout)")
        #expect(r.stdout.hasSuffix(" in \(packs.count) file\(packs.count == 1 ? "" : "s")\n"))
        #expect(r.stdout.split(separator: "\n").last?.hasPrefix("0 errors, ") == true)
        #expect(r.stderr.isEmpty)
    }

    @Test func lintReportsEachFindingWithItsFileAndJSONPath() throws {
        let dir = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bad = dir + "/bad.json"
        try Self.write(
            Self.pack("other", path: "Documents/cache").replacingOccurrences(of: "\"safe\"", with: "\"safty\""), bad)
        let r = try cli.run(["rules", "lint", bad], snapshotDir: dir + "/snap")
        #expect(r.status == 1)
        let lines = r.stdout.split(separator: "\n").map(String.init)
        #expect(
            lines.contains("\(bad): $.id: error: 'other' must equal the file name without .json ('bad')"), "\(lines)")
        #expect(lines.contains { $0.hasPrefix("\(bad): $.entries[0].safety: error: 'safty' is not one of") })
        #expect(lines.contains { $0.hasPrefix("\(bad): $.entries[0].paths[0]: error: ") })
        #expect(lines.contains { $0.hasPrefix("\(bad): $.summary: warning: no Turkish text") })
        let last = try #require(lines.last)
        #expect(last.hasSuffix(" in 1 file") && !last.hasPrefix("0 errors"), "\(last)")
        for line in lines.dropLast() {
            #expect(line.contains(": error: ") || line.contains(": warning: "), "\(line)")
        }
    }

    @Test func lintFindsOverlapsBetweenTheFilesGiven() throws {
        let dir = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Self.write(Self.pack("alpha", path: "Library/Caches/com.example.demo"), dir + "/alpha.json")
        try Self.write(Self.pack("beta", path: "Library/Caches/com.example.demo"), dir + "/beta.json")
        let alone = try cli.run(["rules", "lint", dir + "/alpha.json"], snapshotDir: dir + "/snap")
        #expect(alone.status == 0, "\(alone.stdout)")
        let both = try cli.run(["rules", "lint", dir + "/alpha.json", dir + "/beta.json"], snapshotDir: dir + "/snap")
        #expect(both.status == 1)
        #expect(both.stdout.contains("\(dir)/alpha.json: $.entries[0].paths[0]: error: overlaps "), "\(both.stdout)")
        #expect(both.stdout.contains("pack 'beta'"))
        #expect(both.stdout.hasSuffix("in 2 files\n"))
    }

    @Test func lintUsageAndUnreadableFiles() throws {
        let dir = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let none = try cli.run(["rules", "lint"], snapshotDir: dir)
        #expect(none.status == 2 && none.stdout.isEmpty)
        #expect(none.stderr.hasPrefix("fil: rules lint needs at least one file\n"))
        let option = try cli.run(["rules", "lint", "--yes", Self.discord], snapshotDir: dir)
        #expect(option.status == 2 && option.stderr.hasPrefix("fil: unknown option --yes for 'fil rules lint'"))
        let missing = try cli.run(["rules", "lint", dir + "/nope.json"], snapshotDir: dir)
        #expect(missing.status == 1)
        #expect(missing.stdout.hasPrefix("\(dir)/nope.json: $: error: no such file\n"))
        for args in [["rules"], ["rules", "remove"], ["rules", "schema", "x"], ["rules", "test"]] {
            let r = try cli.run(args, snapshotDir: dir)
            #expect(r.status == 2, "\(args)")
            #expect(r.stdout.isEmpty, "\(args)")
        }
        let help = try cli.run(["help", "rules"], snapshotDir: dir)
        #expect(help.status == 0 && help.stdout.hasPrefix("Usage: fil rules list"))
        let subHelp = try cli.run(["rules", "test", "--help"], snapshotDir: dir)
        #expect(subHelp.stdout == help.stdout)
    }

    // MARK: test

    @Test func testListsCandidatesAndWhyOthersAreNotListedAndMovesNothing() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        try Self.discordHome(home)
        let before = Self.files(home)
        let r = try cli.run(["rules", "test", Self.discord, "--home", home], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        #expect(r.stdout.contains("Rule pack test  discord  \(home)\n"))
        #expect(r.stdout.contains("Discord  "))
        #expect(r.stdout.contains(" · discord · rule pack by @"))
        #expect(r.stdout.contains("id discord:Library/Application Support/discord/Cache -> trash"))
        #expect(r.stdout.contains("id discord:Library/Caches/com.hnc.Discord.ShipIt -> trash"))
        #expect(r.stdout.contains("discord/Cache  Web cache\n"))
        let notListed = try #require(r.stdout.components(separatedBy: "Not listed\n").last)
        #expect(
            notListed.contains("web-cache  \(home)/Library/Application Support/discord/Code Cache  under 1048576 bytes")
        )
        #expect(
            notListed.contains(
                "web-cache  \(home)/Library/Application Support/discord/GPUCache  inside a git repository"))
        #expect(!r.stdout.contains("Library/Logs/foo"), "only the pack's candidates")
        #expect(r.stdout.hasSuffix("Nothing was moved; 'fil rules test' only lists.\n"))
        #expect(Self.files(home) == before)
        #expect(Self.files(root + "/snap").isEmpty, "a listing writes no snapshot")
    }

    @Test func testJSONAndLintErrors() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        try Self.discordHome(home)
        let r = try cli.run(["rules", "test", Self.discord, "--home", home, "--json"], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        #expect(Set(top.keys) == ["file", "findings", "home", "candidates", "notListed"])
        #expect(top["home"] as? String == home)
        let candidates = try #require(top["candidates"] as? [[String: Any]])
        #expect(candidates.count == 2)
        #expect(candidates.allSatisfy { ($0["pack"] as? [String: Any])?["id"] as? String == "discord" })
        let misses = try #require(top["notListed"] as? [[String: Any]])
        #expect(misses.allSatisfy { Set($0.keys) == ["entry", "path", "reason"] })
        #expect(misses.contains { $0["reason"] as? String == "inside a git repository" })

        let bad = root + "/bad.json"
        try Self.write(Self.pack("bad", path: "Library/Caches/*"), bad)
        let text = try cli.run(["rules", "test", bad, "--home", home], snapshotDir: root + "/snap")
        #expect(text.status == 1)
        #expect(text.stdout.contains("\(bad): $.entries[0].paths[0]: error: "))
        #expect(!text.stdout.contains("Rule pack test"))
        let json = try cli.run(["rules", "test", bad, "--home", home, "--json"], snapshotDir: root + "/snap")
        #expect(json.status == 1)
        let doc = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        #expect((doc["findings"] as? [[String: Any]])?.contains { $0["severity"] as? String == "error" } == true)
        #expect(doc["home"] is NSNull)
    }

    // MARK: list, schema

    @Test func listJSONMatchesTheSchemaOfTheChapter() throws {
        let snap = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: snap) }
        let r = try cli.run(["rules", "list", "--json"], snapshotDir: snap)
        #expect(r.status == 0)
        let top = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        let rules = try #require(top["rules"] as? [[String: Any]])
        #expect(rules.map { $0["id"] as? String ?? "" } == Rules.all.map(\.id), "every rule in run order")
        for rule in rules {
            #expect(Set(rule.keys) == ["id", "kind", "name", "entries", "maintainers", "error"], "\(rule)")
            #expect(["built-in", "pack"].contains(rule["kind"] as? String ?? ""))
            #expect(rule["error"] is NSNull)
            for e in rule["entries"] as? [[String: Any]] ?? [] {
                #expect(Set(e.keys) == ["id", "title", "kind", "safety", "paths", "description"])
            }
        }
        let discord = try #require(rules.first { $0["id"] as? String == "discord" })
        #expect(discord["kind"] as? String == "pack" && discord["name"] as? String == "Discord")
        #expect((discord["entries"] as? [Any])?.count == 2)
        #expect((discord["maintainers"] as? [String])?.isEmpty == false)

        let text = try cli.run(["rules", "list", "--long"], snapshotDir: snap)
        #expect(text.stdout.hasPrefix("Rules in run order\n"))
        #expect(text.stdout.contains("discord"))
        #expect(text.stdout.contains("      web-cache"))
        // An entry's description, for people and for scripts (chapter 11 §2.4).
        #expect(text.stdout.contains("mvn install"))
        let maven = try #require(rules.first { $0["id"] as? String == "maven" }?["entries"] as? [[String: Any]])
        #expect(maven.contains { ($0["description"] as? String)?.contains("mvn install") == true })
        #expect((discord["entries"] as? [[String: Any]])?.first?["description"] is NSNull)
        #expect(text.stdout.contains("        Library/Caches/com.hnc.Discord.ShipIt\n"))
    }

    @Test func schemaEqualsTheFileInTheRepository() throws {
        let snap = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: snap) }
        let r = try cli.run(["rules", "schema"], snapshotDir: snap)
        #expect(r.status == 0)
        let file = try String(contentsOfFile: Self.repoRoot + "/rules/rule-pack.schema.json", encoding: .utf8)
        #expect(r.stdout == file, "run `fil rules schema > rules/rule-pack.schema.json`")
        #expect(r.stdout == PackSchema.text)
    }

    // MARK: list and clean

    @Test func listShowsPackAttributionAndJSONHasPack() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        try Self.discordHome(home)
        let r = try cli.run(["list", "--home", home], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        let header = try #require(r.stdout.split(separator: "\n").first { $0.hasPrefix("Discord  ") })
        #expect(header.hasSuffix("2 items · discord · rule pack by @productdevbook"), "\(header)")
        #expect(r.stdout.contains("com.hnc.Discord.ShipIt  Downloaded updates\n"))

        let json = try cli.run(["list", "--home", home, "--json"], snapshotDir: root + "/snap")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        let items = try #require(top["candidates"] as? [[String: Any]])
        #expect(items.allSatisfy { $0.keys.contains("pack") })
        let logs = try #require(items.first { $0["rule"] as? String == "logs" })
        #expect(logs["pack"] is NSNull)
        let update = try #require(
            items.first { $0["id"] as? String == "discord:Library/Caches/com.hnc.Discord.ShipIt" })
        let pack = try #require(update["pack"] as? [String: Any])
        #expect(pack["id"] as? String == "discord" && pack["entry"] as? String == "update-downloads")
        #expect(pack["name"] as? String == "Discord" && pack["kind"] as? String == "update-downloads")
        #expect(pack["title"] as? String == "Downloaded updates")
    }

    @Test func cleanSelectsOnePackEntry() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        try Self.discordHome(home)
        let r = try cli.run(
            ["clean", "discord/update-downloads", "--home", home, "--json"], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        let items = try #require(top["items"] as? [[String: Any]])
        #expect(items.map { $0["id"] as? String ?? "" } == ["discord:Library/Caches/com.hnc.Discord.ShipIt"])
        #expect((items.first?["pack"] as? [String: Any])?["entry"] as? String == "update-downloads")
        let whole = try cli.run(["clean", "discord", "--home", home], snapshotDir: root + "/snap")
        #expect(whole.stdout.contains("discord:Library/Application Support/discord/Cache"))
        #expect(whole.stdout.contains("discord:Library/Caches/com.hnc.Discord.ShipIt"))
        let unknown = try cli.run(["clean", "discord/nope", "--home", home], snapshotDir: root + "/snap")
        #expect(unknown.status == 1 && unknown.stderr.hasPrefix("fil: nothing matches 'discord/nope'"))
    }
}
