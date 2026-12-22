@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-085 (chapter 11 §2–§6, §8, §11): rule pack format, validation, run-time checks and order. Fixtures only: the
// home is a temporary folder, running apps and the in-use check are faked, nothing is moved.

@Suite("rule packs")
struct RulePackTests {
    static let mb = 1 << 20

    // MARK: Helpers

    /// A valid pack with one entry; `edit` changes the dictionaries before encoding.
    static func packJSON(
        id: String = "demo", entry: [String: Any] = [:], top: [String: Any] = [:], entries: [[String: Any]]? = nil
    ) -> [String: Any] {
        var e: [String: Any] = [
            "id": "cache",
            "title": ["en": "Web cache", "tr": "Web önbelleği"],
            "kind": "cache",
            "safety": "safe",
            "paths": ["Library/Application Support/Demo/Cache"],
            "regenerates": ["by": "app", "how": "The app rebuilds it on next launch."],
            "evidence": ["https://example.com/docs"],
            "examples": ["match": ["Library/Application Support/Demo/Cache"]],
        ]
        for (k, v) in entry { e[k] = v }
        var p: [String: Any] = [
            "schema": 1, "id": id, "name": "Demo", "bundleIds": ["com.example.demo"], "homepage": "https://example.com",
            "maintainers": ["octocat"],
            "summary": ["en": "Caches of the Demo app; it rebuilds them.", "tr": "Demo uygulamasının önbellekleri."],
            "entries": entries ?? [e],
        ]
        for (k, v) in top { p[k] = v }
        return p
    }

    static func data(_ json: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    static func validate(_ json: [String: Any], file: String? = nil, examples: Bool = true) -> PackValidation {
        let id = json["id"] as? String ?? "demo"
        return PackValidator.validate(data: data(json), fileName: file ?? "\(id).json", checkExamples: examples)
    }

    static func pack(_ json: [String: Any]) throws -> RulePack {
        let v = validate(json, examples: false)
        guard let p = v.pack else { throw Failure(v.errors.map(\.description).joined(separator: "; ")) }
        return p
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// Errors of a pack whose only entry has `paths`.
    static func patternErrors(_ paths: [String], kind: String = "cache", safety: String = "safe") -> [PackFinding] {
        validate(
            packJSON(entry: ["paths": paths, "kind": kind, "safety": safety, "examples": ["match": ["x/y"]]]),
            examples: false
        ).errors.filter { $0.path.contains(".paths[") }
    }

    static var repoRoot: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
    }

    static func discordData() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: repoRoot + "/rules/packs/discord.json"))
    }

    /// Runs the built-in rules with `packs` in their places, as `Cleanup.scan` does.
    static func run(
        _ f: Fixture, packs: [RulePack], apps: [RunningApp] = [],
        inUse: @escaping @Sendable (String) -> Bool = { _ in false }, largeFileMin: Int64? = nil
    ) async throws -> [Candidate] {
        var options = ScanOptions(strictHardlinks: false)
        if let largeFileMin { options.largeFileMin = largeFileMin }
        let tree = try Scanner.scan(f.root, options: options)
        let ctx = RuleContext(
            home: f.root, tree: tree, runningBundleIds: Set(apps.map(\.bundleId)), isRealHome: false,
            tools: Cleanup.startToolQueries(home: f.root), runningApps: apps, isInUse: inUse)
        var all: [Candidate] = []
        for rule in Rules.ordered(packs: packs) { all += await rule.candidates(ctx) }
        return all
    }

    /// One pack alone, with its misses.
    static func runPack(
        _ f: Fixture, _ pack: RulePack, apps: [RunningApp] = [],
        inUse: @escaping @Sendable (String) -> Bool = { _ in false }
    ) throws -> (candidates: [Candidate], misses: [PackMiss]) {
        let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
        let ctx = RuleContext(
            home: f.root, tree: tree, runningBundleIds: Set(apps.map(\.bundleId)), isRealHome: false,
            tools: Cleanup.startToolQueries(home: f.root), runningApps: apps, isInUse: inUse)
        return RulePacks.run(pack, ctx)
    }

    static func rel(_ f: Fixture, _ c: Candidate) -> String { String(c.path.dropFirst(f.root.count + 1)) }

    static func touch(_ f: Fixture, _ rel: String, daysAgo: Double) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 86_400)], ofItemAtPath: f.path(rel))
    }

    // MARK: Decoding (§2.3, §8.2 1–2)

    @Test("the example of §2.2 (rules/packs/discord.json) validates with its examples, and decodes as written")
    func discordExample() throws {
        let v = PackValidator.validate(data: try Self.discordData(), fileName: "discord.json")
        #expect(v.errors.isEmpty, "\(v.errors)")
        let p = try #require(v.pack)
        #expect(p.id == "discord" && p.name == "Discord" && p.bundleIds == ["com.hnc.Discord"])
        #expect(p.maintainers == ["productdevbook"] && p.summary.tr != nil)
        #expect(p.entries.map(\.id) == ["web-cache", "update-downloads"])
        #expect(p.entries[0].paths.count == 3 && p.entries[0].kind == .cache && p.entries[0].safety == .safe)
        #expect(p.entries[1].kind == .updateDownloads && p.entries[0].when.appRunning == .review)
    }

    @Test("decoding errors carry their JSON path")
    func decodingErrors() {
        func errors(_ j: [String: Any], file: String? = nil) -> [String] {
            Self.validate(j, file: file, examples: false).errors.map(\.description)
        }
        #expect(errors(Self.packJSON(top: ["colour": "red"])).contains(#"$.colour: error: unknown key "colour""#))
        #expect(
            errors(Self.packJSON(entry: ["safty": "safe"])).contains(
                #"$.entries[0].safty: error: unknown key "safty""#))
        #expect(errors(Self.packJSON(top: ["schema": 2])).first?.hasPrefix("$.schema: error: schema 2") == true)
        #expect(errors(Self.packJSON(), file: "other.json").contains { $0.hasPrefix("$.id: error:") })
        #expect(errors(Self.packJSON(id: "logs")).contains("$.id: error: 'logs' is a built-in rule id"))
        #expect(errors(Self.packJSON(id: "all")).contains("$.id: error: 'all' is reserved"))
        #expect(errors(Self.packJSON(id: "Bad_Id")).contains { $0.hasPrefix("$.id: error:") })
        let e = Self.packJSON()["entries"] as! [[String: Any]]
        #expect(
            errors(Self.packJSON(entries: [e[0], e[0]])).contains(
                "$.entries[1].id: error: duplicate entry id 'cache'"))
        #expect(errors(Self.packJSON(entry: ["safety": "very"])).contains { $0.hasPrefix("$.entries[0].safety:") })
        #expect(
            errors(Self.packJSON(top: ["schema": "1"])).contains {
                $0.hasPrefix("$.schema: error: expected an integer")
            })
        #expect(errors(Self.packJSON(top: ["homepage": "http://x.org"])).contains { $0.hasPrefix("$.homepage:") })
        #expect(
            errors(Self.packJSON(top: ["maintainers": ["@octocat"]])).contains { $0.hasPrefix("$.maintainers[0]:") })
        #expect(errors(Self.packJSON(top: ["appNames": ["node"]])).contains { $0.hasPrefix("$.appNames[0]:") })
        #expect(errors(Self.packJSON(top: ["entries": []])).contains { $0.hasPrefix("$.entries:") })
        // `$schema` is the one key accepted and ignored.
        #expect(errors(Self.packJSON(top: ["$schema": "../rule-pack.schema.json"])).isEmpty)
    }

    @Test("raw file checks: a duplicate key, a byte-order mark, invalid UTF-8, trailing text, more than 64 KiB")
    func rawFileChecks() throws {
        func errors(_ text: [UInt8]) -> [String] {
            PackValidator.validate(data: Data(text), fileName: "demo.json", checkExamples: false).errors.map(
                \.description)
        }
        let good = Array(Self.data(Self.packJSON()))
        #expect(errors(good).isEmpty)
        // The reviewer would read "careful", the loader would take "safe": refused.
        let twice = String(decoding: good, as: UTF8.self).replacingOccurrences(
            of: #""safety":"safe""#, with: #""safety":"careful","safety":"safe""#)
        #expect(errors(Array(twice.utf8)).contains { $0.contains("duplicate key \"safety\"") })
        #expect(errors([0xEF, 0xBB, 0xBF] + good).contains { $0.contains("byte-order mark") })
        #expect(errors(good.dropLast() + [0xFF, 0x7D]).contains { $0.contains("not valid UTF-8") })
        #expect(errors(good + Array(" {}".utf8)).contains { $0.contains("unexpected text") })
        #expect(errors(good + [UInt8](repeating: 0x20, count: 64 * 1024)).contains { $0.contains("at most 65536") })
        #expect(errors(Array("[1,2]".utf8)).contains { $0.contains("expected an object") })
    }

    @Test("the strict JSON parser: escapes, surrogate pairs, integers apart from other numbers")
    func parser() throws {
        let v = try PackJSON.parse(Array(#"{"a":"é😀\n","b":-12,"c":1.5,"d":[true,null]}"#.utf8))
        #expect(
            v
                == .object([
                    ("a", .string("é😀\n")), ("b", .integer(-12)), ("c", .number("1.5")),
                    ("d", .array([.bool(true), .null])),
                ]))
        #expect(throws: PackJSON.ParseError.self) { try PackJSON.parse(Array(#"{"a":"\ud800"}"#.utf8)) }
        #expect(throws: PackJSON.ParseError.self) { try PackJSON.parse(Array(#"{"a":01}"#.utf8)) }
        #expect(throws: PackJSON.ParseError.self) { try PackJSON.parse(Array("{\"a\":\"x\ty\"}".utf8)) }
    }

    // MARK: Patterns (§3)

    @Test("patterns refused by §3.1 and §3.2")
    func patternsRefused() {
        let refused = [
            "/Library/Caches/x", "~/Library/Caches/x", "Library/Caches/x/../y", "Library/Caches//x",
            "Library/Caches/x/", "Library/Caches/x/./y", "Library/Caches/x/**", "Library/Caches/x?y",
            "Library/Caches/[ab]", "Library/Caches/{a,b}", "Library/Caches/a\\b",
            "Library/Caches/x/" + Array(repeating: "a", count: 10).joined(separator: "/"),  // 13 components
            "Library/Caches/x*", "Library/Caches/*/y", "Library/Application Support/Slack",
            "Library/Caches/*", "Documents/x/cache", "Library/Caches/x/*/a*/b*/c*", "Library/Caches/x\u{1}y",
            "Library/Caches/" + String(repeating: "a", count: 250), "Library/Logs/x/y",  // logs root, kind cache
            "Library/Containers/com.apple.Safari/Data/Library/Application Support/Safari/x",
            "Library/Group Containers/group.com.apple.notes2/Library/Application Support/x",
            "Library/iTunes/iPhone Software Updates", "Library/Containers/x/Data/tmp", "go", "Projects/x/cache",
            ".cache/huggingface", ".local/share/NuGet", "Library/Containers/x/Data/Documents",
        ]
        for p in refused { #expect(!Self.patternErrors([p]).isEmpty, "accepted: \(p)") }
    }

    @Test("every root of §3.2 at its minimum depth is accepted with a kind it allows")
    func rootsAccepted() {
        let accepted: [(String, String, String)] = [
            ("Library/Caches/com.example.demo", "cache", "safe"),
            ("Library/Logs/Demo", "logs", "safe"),
            ("Library/Logs/JetBrains/*", "logs", "safe"),
            ("Library/Application Support/Slack/Cache", "cache", "safe"),
            ("Library/Containers/com.microsoft.teams2/Data/Library/Caches", "cache", "safe"),
            ("Library/Containers/x.y/Data/Library/Application Support/X/Cache", "cache", "safe"),
            ("Library/Containers/x.y/Data/tmp", "temp", "safe"),
            ("Library/Group Containers/ABC.group.x/Caches", "cache", "safe"),
            ("Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Caches", "cache", "review"),
            ("Library/Containers/com.apple.Safari/Data/Library/Caches", "cache", "review"),
            ("Library/Containers/com.apple.mail/Data/Library/Mail Downloads", "temp", "review"),
            ("Library/Developer/Xcode/DocumentationCache", "cache", "safe"),
            ("Library/iTunes/iPhone Software Updates", "installers", "review"),
            (".bun/install/cache", "package-cache", "review"),
            (".bun/x", "package-cache", "review"),
            (".cache/huggingface/hub", "models", "review"),
            (".local/share/NuGet/http-cache", "package-cache", "review"),
            ("miniconda3/pkgs", "package-cache", "review"),
            ("Library/Caches/JetBrains/*", "old-versions", "review"),
        ]
        for (p, kind, safety) in accepted {
            var entry: [String: Any] = ["paths": [p], "kind": kind, "safety": safety]
            if kind == "old-versions" { entry["keepNewest"] = 1 }
            let errors = Self.validate(Self.packJSON(entry: entry), examples: false).errors
            #expect(errors.isEmpty, "\(p): \(errors)")
        }
    }

    @Test("glob matching and intersection are case- and normalization-insensitive")
    func globs() {
        let g = PackPattern.Glob("Profile *")
        #expect(g.matches("profile 1") && g.matches("PROFILE 22") && !g.matches("Profile") && !g.matches("xProfile 1"))
        #expect(PackPattern.Glob("Caf\u{E9}").matches("CAFE\u{301}"))  // NFC pattern, NFD name
        #expect(PackPattern.Glob("*\u{E9}").matches("caf\u{65}\u{301}"))
        #expect(PackPattern.Glob("a*b*c").matches("aXbYc") && !PackPattern.Glob("a*b*c").matches("acb"))
        #expect(PackPattern.Glob("ab*b").matches("abb") && !PackPattern.Glob("ab*b").matches("ab"))
        #expect(PackPattern.Glob("*Cache").intersects(PackPattern.Glob("GPU*")))
        #expect(!PackPattern.Glob("*.ipsw").intersects(PackPattern.Glob("*.app")))
        #expect(PackPattern.Glob("*DeviceSupport").intersects(PackPattern.Glob(literal: "iOS DeviceSupport")))
        #expect(PackPattern.Glob(literal: "a*b").matches("A*B") && !PackPattern.Glob(literal: "a*b").matches("axb"))
    }

    // MARK: Exclusions both ways (§4.1, §4.2)

    @Test("exclusions at lint time: inside, around, denied names, packages, shared folders, case variants")
    func exclusionsAtLint() {
        let refused: [(String, String)] = [
            (".ssh/x", "inside excluded ~/.ssh"),
            ("Library/Containers/com.utmapp.UTM/Data/Library/Caches", "inside excluded"),
            ("Library/Developer/*/Caches", "inside excluded ~/Library/Developer/CoreSimulator"),
            ("Library/Mail/x", "not under an allowed root"),
            ("Library/Application Support/MobileSync/Backup", "inside excluded"),
            ("Library/Application Support/Claude/vm_bundles", "inside excluded"),
            ("library/application support/mobilesync/x", "inside excluded"),
            ("Library/Application Support/Foo/LOCAL STORAGE", "denied folder 'Local Storage'"),
            ("Library/Application Support/Foo/Local*", "denied folder 'Local Storage'"),
            ("Library/Application Support/Foo/Bar.app", "package ('.app')"),
            ("Library/Application Support/Foo/*.App", "package ('.app')"),
            (".git/objects", "denied folder '.git'"),
            (".android/cache", "inside excluded ~/.android"),
            (".docker/x", "inside excluded"),
            ("go/pkg", "shared folder ~/go/pkg"),
            ("Library/Developer/CoreSimulator/Caches", "inside excluded"),
        ]
        for (p, message) in refused {
            let errors = Self.patternErrors([p]).map(\.message)
            #expect(errors.contains { $0.contains(message) }, "\(p): \(errors)")
        }
        #expect(Self.patternErrors(["Library/Caches/com.vendor.tool/Cache*"]).isEmpty)
        // Around: a pattern that would contain an excluded subtree.
        #expect(
            PackPattern.exclusionErrors("Library/Application Support/Google").contains { $0.contains("would contain") })
    }

    @Test("exclusions at run time: a folder holding site data or a package, case variants, inside a repository")
    func exclusionsAtRunTime() throws {
        try Fixture.with("home") { f in
            let base = "Library/Application Support/Google/Chrome"
            try f.mk("\(base)/Default/Local Storage/f", bytes: Self.mb)
            try f.mk("\(base)/Default/x", bytes: 2 * Self.mb)
            try f.mk("\(base)/Other/local storage/f", bytes: 2 * Self.mb)  // case variant
            try f.mk("\(base)/Pkg/Thing.APP/f", bytes: 2 * Self.mb)
            try f.mk("\(base)/Repo/.git/HEAD", bytes: 10)
            try f.mk("\(base)/Repo/Cache/f", bytes: 2 * Self.mb)
            try f.mk("\(base)/Fine/f", bytes: 2 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(entry: [
                    "paths": ["\(base)/Default", "\(base)/Other", "\(base)/Pkg", "\(base)/Repo/Cache", "\(base)/Fine"],
                    "examples": ["match": ["\(base)/Fine"]],
                ]))
            let r = try Self.runPack(f, p)
            #expect(r.candidates.map { Self.rel(f, $0) } == ["\(base)/Fine"])
            let reasons = Dictionary(
                uniqueKeysWithValues: r.misses.map { (String($0.path.dropFirst(f.root.count + 1)), $0.reason) })
            #expect(reasons["\(base)/Default"] == .excluded("Local Storage"))
            #expect(reasons["\(base)/Other"] == .excluded("local storage"))
            #expect(reasons["\(base)/Pkg"] == .excluded("Thing.APP"))
            #expect(reasons["\(base)/Repo/Cache"] == .insideGitRepository)
        }
    }

    @Test("a package or model cache lists with a package named like a denied folder inside; a browser cache does not")
    func deniedNamesBelowByKind() throws {
        try Fixture.with("home") { f in
            try f.mk(".demo/install/cache/cookies@1.0.0/index.js", bytes: 2 * Self.mb)
            try f.mk(".demo/registry/src/crate-1.0/Extensions/lib.rs", bytes: 2 * Self.mb)
            try f.mk(".demo/models/hub/Network/weights.bin", bytes: 2 * Self.mb)
            try f.mk(".demo/secret/cache/.ssh/id", bytes: 2 * Self.mb)
            try f.mk(".demo/repo/cache/.git/HEAD", bytes: 2 * Self.mb)
            try f.mk(".demo/bundle/cache/Thing.app/f", bytes: 2 * Self.mb)
            try f.mk("Library/Application Support/Demo/Cache/Cookies/f", bytes: 2 * Self.mb)
            try f.mk("Library/Application Support/Demo/Logs/Local Storage/f", bytes: 2 * Self.mb)
            func entry(_ id: String, _ kind: String, _ paths: [String]) -> [String: Any] {
                [
                    "id": id, "title": ["en": "Entry \(id)"], "kind": kind, "safety": "review", "paths": paths,
                    "regenerates": ["by": "tool", "how": "The tool fetches it again."],
                    "evidence": ["https://example.com/docs"], "examples": ["match": [paths[0]]],
                ]
            }
            let p = try Self.pack(
                Self.packJSON(entries: [
                    entry(
                        "packages", "package-cache",
                        [
                            ".demo/install/cache", ".demo/registry/src", ".demo/secret/cache", ".demo/repo/cache",
                            ".demo/bundle/cache",
                        ]),
                    entry("models", "models", [".demo/models/hub"]),
                    entry("cache", "cache", ["Library/Application Support/Demo/Cache"]),
                    entry("logs", "logs", ["Library/Application Support/Demo/Logs"]),
                ]))
            let r = try Self.runPack(f, p)
            #expect(
                Set(r.candidates.map { Self.rel(f, $0) }) == [
                    ".demo/install/cache", ".demo/registry/src", ".demo/models/hub",
                ])
            let reasons = Dictionary(
                uniqueKeysWithValues: r.misses.map { (String($0.path.dropFirst(f.root.count + 1)), $0.reason) })
            #expect(reasons[".demo/secret/cache"] == .excluded(".ssh"))
            #expect(reasons[".demo/repo/cache"] == .insideGitRepository)
            #expect(reasons[".demo/bundle/cache"] == .excluded("Thing.app"))
            #expect(reasons["Library/Application Support/Demo/Cache"] == .excluded("Cookies"))
            #expect(reasons["Library/Application Support/Demo/Logs"] == .excluded("Local Storage"))
        }
        // A denied name in the matched path or the pattern still refuses a package cache.
        #expect(!Self.patternErrors([".demo/Cookies/cache"], kind: "package-cache", safety: "review").isEmpty)
        #expect(Rules.packExclusion(relative: [".demo", "Extensions", "cache"]) == "Extensions")
    }

    @Test("a pack-excluded match is still claimed: no generic rule offers it instead")
    func excludedMatchIsReserved() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Caches/com.example.demo/IndexedDB/f", bytes: 3 * Self.mb)
            try f.mk("Library/Caches/com.example.demo/f", bytes: 3 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(entry: [
                    "paths": ["Library/Caches/com.example.demo"],
                    "examples": ["match": ["Library/Caches/com.example.demo"]],
                ]))
            let all = try await Self.run(f, packs: [p])
            #expect(!all.contains { $0.path.hasSuffix("com.example.demo") })
            // Without the pack, app-caches offers it as before.
            #expect(try await Self.run(f, packs: []).contains { $0.ruleId == "app-caches" })
        }
    }

    @Test("a folder replaced by a symlink after the scan is not reported")
    func symlinkAfterScan() throws {
        try Fixture.with("home") { f in
            try f.mk("Library/Application Support/Demo/Cache/f", bytes: 2 * Self.mb)
            try f.mk("elsewhere/f", bytes: 2 * Self.mb)
            let p = try Self.pack(Self.packJSON())
            let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
            try f.remove("Library/Application Support/Demo/Cache")
            try f.symlink(f.path("elsewhere"), at: "Library/Application Support/Demo/Cache")
            let ctx = RuleContext(
                home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
                tools: Cleanup.startToolQueries(home: f.root), isInUse: { _ in false })
            let r = RulePacks.run(p, ctx)
            #expect(r.candidates.isEmpty && r.misses.map(\.reason) == [.changed])
        }
    }

    // MARK: Floors (§2.6)

    @Test("safety floors: kind, download, Apple component; stricter is fine")
    func floors() {
        func safetyErrors(_ entry: [String: Any]) -> [String] {
            Self.validate(Self.packJSON(entry: entry), examples: false).errors.filter { $0.path.hasSuffix(".safety") }
                .map(\.message)
        }
        #expect(!safetyErrors(["kind": "package-cache", "safety": "safe"]).isEmpty)
        #expect(
            !safetyErrors(["regenerates": ["by": "download", "how": "Downloads it again."], "safety": "safe"]).isEmpty)
        #expect(
            !safetyErrors([
                "paths": ["Library/Caches/com.apple.foo"], "examples": ["match": ["Library/Caches/com.apple.foo"]],
            ]).isEmpty)
        #expect(safetyErrors(["safety": "careful"]).isEmpty)
        #expect(safetyErrors(["kind": "package-cache", "safety": "review"]).isEmpty)
        #expect(PackKind.allCases.count == 12)
        #expect(
            PackKind.allCases.filter { $0.floor == .safe }.map(\.rawValue).sorted() == [
                "cache", "crash-reports", "logs", "temp", "update-downloads",
            ])
    }

    @Test("field combinations: keepNewest, match file, requireChildren")
    func combinations() {
        func errors(_ entry: [String: Any]) -> [String] {
            Self.validate(Self.packJSON(entry: entry), examples: false).errors.map(\.description)
        }
        #expect(errors(["keepNewest": 1]).contains { $0.contains("keepNewest is only for kind old-versions") })
        #expect(
            errors(["kind": "old-versions", "safety": "review", "paths": ["Library/Caches/JetBrains/*"]]).contains {
                $0.contains("needs keepNewest")
            })
        #expect(errors(["match": "file"]).contains { $0.contains("match: file is only for kinds") })
        #expect(
            errors(["when": ["requireChildren": ["a/b"]]]).contains { $0.contains("must be one folder name") })
        #expect(errors(["when": ["minBytes": 1000]]).contains { $0.contains("minBytes") })
        #expect(errors(["evidence": ["too short"]]).contains { $0.contains("evidence[0]") })
        // A link may be longer than a sentence, as in the schema (§2.4).
        let url = "https://example.com/"
        func link(_ n: Int) -> String { url + String(repeating: "a", count: n - url.count) }
        #expect(errors(["evidence": [link(340), link(500), String(repeating: "a", count: 300)]]).isEmpty)
        #expect(errors(["evidence": [link(501)]]).contains { $0.contains("evidence[0]") })
        #expect(
            errors(["evidence": [String(repeating: "a", count: 301)]]).contains {
                $0.contains("a sentence of 20–300 characters")
            })
    }

    // MARK: Claims and overlaps (§6, §8.2 7)

    @Test("a pattern at or below a built-in claim is an error; overlapping packs name each other")
    func claimsAndOverlaps() throws {
        for p in ["Library/Caches/Homebrew/x", ".gradle/caches", "Library/Developer/Xcode/iOS DeviceSupport/x"] {
            let errors = Self.patternErrors([p], kind: "package-cache", safety: "review").map(\.message)
            #expect(errors.contains { $0.contains("claimed by built-in rule") }, "\(p): \(errors)")
        }
        let a = try Self.pack(Self.packJSON(id: "alpha", entry: ["paths": ["Library/Caches/com.example.x"]]))
        let b = try Self.pack(Self.packJSON(id: "beta", entry: ["paths": ["Library/Caches/com.example.x/Sub"]]))
        let c = try Self.pack(Self.packJSON(id: "gamma", entry: ["paths": ["Library/Caches/com.example.y"]]))
        let found = PackValidator.validateTogether([("alpha.json", a), ("beta.json", b), ("gamma.json", c)])
        #expect(found.count == 1)
        #expect(found.first?.file == "alpha.json")
        #expect(found.first?.finding.message.contains("'beta'") == true)
        #expect(found.first?.finding.message.contains("'alpha'") == true)
    }

    // MARK: Examples on a fixture (§8.2 8)

    @Test("examples: a match example the patterns miss, or a noMatch example they hit, is an error")
    func examples() {
        let miss = Self.validate(
            Self.packJSON(entry: ["examples": ["match": ["Library/Application Support/Demo/Other"]]]))
        #expect(
            miss.errors.map(\.description) == [
                "$.entries[0].examples.match[0]: error: 'Library/Application Support/Demo/Other' is not matched by the entry's paths"
            ])
        let hit = Self.validate(
            Self.packJSON(entry: [
                "paths": ["Library/Application Support/Demo/*Cache"],
                "examples": [
                    "match": ["Library/Application Support/Demo/GPUCache"],
                    "noMatch": [
                        "Library/Application Support/Demo/Code Cache", "Library/Application Support/Demo/Local Storage",
                    ],
                ],
            ]))
        #expect(hit.errors.count == 1 && hit.errors.first?.path == "$.entries[0].examples.noMatch[0]")
        #expect(
            Self.validate(
                Self.packJSON(entry: ["examples": ["match": ["Library/Application Support/Demo/Cache/*"]]]),
                examples: false
            ).errors.contains { $0.message.contains("no wildcards") })
        #expect(
            Self.validate(
                Self.packJSON(entry: ["examples": ["match": ["Library/Application Support/Demo/IndexedDB"]]]),
                examples: false
            ).errors.contains { $0.message.contains("excluded") })
    }

    @Test("warnings: no Turkish, no URL, a folder a generic rule already finds")
    func warnings() {
        var j = Self.packJSON(entry: [
            "title": ["en": "Cache"], "evidence": ["The app rebuilds this folder by itself on launch."],
            "paths": ["Library/Caches/com.example.demo"], "examples": ["match": ["Library/Caches/com.example.demo"]],
        ])
        j["summary"] = ["en": "Caches of the Demo app; it rebuilds them."]
        let v = Self.validate(j)
        #expect(v.errors.isEmpty && v.pack != nil)
        let w = v.warnings.map(\.description)
        #expect(w.contains { $0.hasPrefix("$.summary: warning: no Turkish") })
        #expect(w.contains { $0.hasPrefix("$.entries[0].title: warning: no Turkish") })
        #expect(w.contains { $0.hasPrefix("$.entries[0].evidence: warning: no URL") })
        #expect(w.contains { $0.contains("generic rule app-caches") })
    }

    // MARK: Run (§3.3, §6)

    func discordLayout(_ f: Fixture) throws {
        let base = "Library/Application Support/discord"
        try f.mk("\(base)/Cache/Cache_Data/f", bytes: 3 * Self.mb)
        try f.mk("\(base)/GPUCache/f", bytes: 2 * Self.mb)
        try f.mk("\(base)/Code Cache/js/f", bytes: 2 * Self.mb)
        try f.mk("\(base)/Local Storage/leveldb/f", bytes: 2 * Self.mb)
        try f.mk("\(base)/IndexedDB/f", bytes: 2 * Self.mb)
        try f.mk("Library/Caches/com.hnc.Discord.ShipIt/update.zip", bytes: 4 * Self.mb)
    }

    @Test("Discord's layout: both entries' candidates with their pack source; generic rules do not offer them again")
    func discordRun() async throws {
        try await Fixture.withAsync("home") { f in
            try discordLayout(f)
            let discord = try #require(
                PackValidator.validate(data: try Self.discordData(), fileName: "discord.json").pack)
            let all = try await Self.run(f, packs: [discord])
            let mine = all.filter { $0.ruleId == "discord" }
            #expect(
                Set(mine.map { Self.rel(f, $0) }) == [
                    "Library/Application Support/discord/Cache", "Library/Application Support/discord/GPUCache",
                    "Library/Application Support/discord/Code Cache", "Library/Caches/com.hnc.Discord.ShipIt",
                ])
            #expect(Set(mine.compactMap(\.pack?.entry)) == ["web-cache", "update-downloads"])
            for c in mine {
                #expect(c.removal == .trash && c.fileID != nil && c.safety == .safe && c.pack?.name == "Discord")
                #expect(c.id == "discord:" + Self.rel(f, c))
            }
            let ship = try #require(mine.first { $0.path.hasSuffix("ShipIt") })
            #expect(
                ship.pack
                    == PackSource(
                        id: "discord", entry: "update-downloads", name: "Discord", kind: .updateDownloads,
                        title: "Downloaded updates", maintainers: ["productdevbook"]))
            // Only the pack offers these; nothing else lists the same folders or site data.
            #expect(all.filter { $0.path.hasSuffix("ShipIt") }.count == 1)
            #expect(!all.contains { $0.ruleId == "app-data-caches" && $0.path.contains("/discord/") })
            #expect(!all.contains { $0.path.contains("Local Storage") || $0.path.contains("IndexedDB") })
            // Built-in candidates have no pack.
            #expect(all.filter { $0.ruleId != "discord" }.allSatisfy { $0.pack == nil })
        }
    }

    @Test("a pack claiming a child keeps app-caches from offering the parent as a whole")
    func parentNotWhole() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Caches/Google/Chrome/Default/Cache/f", bytes: 3 * Self.mb)
            try f.mk("Library/Caches/Google/Other/f", bytes: 3 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(
                    id: "chrome",
                    entry: [
                        "paths": ["Library/Caches/Google/Chrome/*/Cache"],
                        "examples": ["match": ["Library/Caches/Google/Chrome/Default/Cache"]],
                    ]))
            let with = try await Self.run(f, packs: [p])
            #expect(with.contains { $0.ruleId == "chrome" })
            #expect(!with.contains { $0.id == "app-caches:Library/Caches/Google" })
            #expect(try await Self.run(f, packs: []).contains { $0.id == "app-caches:Library/Caches/Google" })
        }
    }

    @Test("rule order: specific built-in rules, packs in id order, generic rules")
    func order() throws {
        let a = try Self.pack(Self.packJSON(id: "zeta", entry: ["paths": ["Library/Caches/com.example.z"]]))
        let b = try Self.pack(Self.packJSON(id: "alpha", entry: ["paths": ["Library/Caches/com.example.a"]]))
        let ids = Rules.ordered(packs: [a, b]).map(\.id)
        let i = try #require(ids.firstIndex(of: "project-artifacts"))
        #expect(Array(ids[(i + 1)...(i + 3)]) == ["alpha", "zeta", "tagged-caches"])
        #expect(Rules.ordered(packs: []).map(\.id) == Rules.builtin.map(\.id))
        let all = Rules.all.map(\.id)
        #expect(all.contains("discord") && all.firstIndex(of: "discord")! < all.firstIndex(of: "app-caches")!)
        #expect(Rules.all.first { $0.id == "discord" }?.pack?.name == "Discord")
        #expect(Rules.all.first { $0.id == "logs" }?.pack == nil)
    }

    @Test("a path matched by two packs is reported once, by the first in id order")
    func firstPackWins() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/Caches/com.example.x/f", bytes: 3 * Self.mb)
            let a = try Self.pack(Self.packJSON(id: "alpha", entry: ["paths": ["Library/Caches/com.example.x"]]))
            let b = try Self.pack(Self.packJSON(id: "beta", entry: ["paths": ["Library/Caches/com.example.x"]]))
            let all = try await Self.run(f, packs: [b, a]).filter { $0.path.hasSuffix("com.example.x") }
            #expect(all.map(\.ruleId) == ["alpha"])
        }
    }

    @Test("a match inside another match of the same pack is reported once, top-most")
    func topMost() throws {
        try Fixture.with("home") { f in
            try f.mk("Library/Application Support/Demo/Cache/Inner/f", bytes: 3 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(entry: [
                    "paths": ["Library/Application Support/Demo/Cache/Inner", "Library/Application Support/Demo/Cache"]
                ]))
            let r = try Self.runPack(f, p)
            #expect(r.candidates.map { Self.rel(f, $0) } == ["Library/Application Support/Demo/Cache"])
            #expect(r.misses.isEmpty)
            // Inside a folder the pack declined (too small for its entry), the inner match says why.
            let declined = try Self.pack(
                Self.packJSON(entries: [
                    Self.entry(id: "outer", path: "Library/Application Support/Demo/Cache", minBytes: 100 * Self.mb),
                    Self.entry(id: "inner", path: "Library/Application Support/Demo/Cache/Inner"),
                ]))
            let d = try Self.runPack(f, declined)
            #expect(d.candidates.isEmpty)
            #expect(d.misses.map(\.reason) == [.underMinBytes(Int64(100 * Self.mb)), .claimed(by: "demo")])
        }
    }

    static func entry(id: String, path: String, minBytes: Int? = nil) -> [String: Any] {
        var e = (packJSON()["entries"] as! [[String: Any]])[0]
        e["id"] = id
        e["paths"] = [path]
        e["examples"] = ["match": [path]]
        if let minBytes { e["when"] = ["minBytes": minBytes] }
        return e
    }

    // MARK: Run-time checks (§4.4, §2.5)

    @Test("running app: review with the note; appRunning skip: not reported; helper ids and app names count")
    func runningApp() throws {
        try Fixture.with("home") { f in
            try f.mk("Library/Application Support/Demo/Cache/f", bytes: 2 * Self.mb)
            let p = try Self.pack(Self.packJSON())
            let helper = [RunningApp(bundleId: "com.example.demo.helper", names: ["Demo Helper"])]
            let c = try #require(try Self.runPack(f, p, apps: helper).candidates.first)
            #expect(c.safety == .review && c.note == .appRunning)
            let other = [RunningApp(bundleId: "com.example.demonstration", names: ["X"])]
            #expect(try Self.runPack(f, p, apps: other).candidates.first?.safety == .safe)
            let skip = try Self.pack(Self.packJSON(entry: ["when": ["appRunning": "skip"]]))
            let r = try Self.runPack(f, skip, apps: [RunningApp(bundleId: "COM.EXAMPLE.DEMO", names: [])])
            #expect(r.candidates.isEmpty && r.misses.map(\.reason) == [.appRunning])
            let named = try Self.pack(
                Self.packJSON(
                    entry: ["when": ["appRunning": "skip"]], top: ["bundleIds": [], "appNames": ["Demo Tool"]]))
            #expect(
                try Self.runPack(f, named, apps: [RunningApp(bundleId: "a.b", names: ["demo tool"])]).candidates.isEmpty
            )
            #expect(try Self.runPack(f, named).candidates.count == 1)
        }
    }

    @Test("in use, inside a repository, minAgeDays, minBytes and requireChildren drop a match")
    func conditions() throws {
        try Fixture.with("home") { f in
            try f.mk("Library/Application Support/Demo/Cache/Cache_Data/f", bytes: 2 * Self.mb)
            let p = try Self.pack(Self.packJSON())
            #expect(try Self.runPack(f, p).candidates.count == 1)
            let busy = try Self.runPack(f, p) { $0.hasSuffix("/Demo/Cache") }
            #expect(busy.candidates.isEmpty && busy.misses.map(\.reason) == [.inUse])

            let aged = try Self.pack(Self.packJSON(entry: ["when": ["minAgeDays": 30]]))
            try Self.touch(f, "Library/Application Support/Demo/Cache/Cache_Data/f", daysAgo: 1)
            #expect(try Self.runPack(f, aged).misses.map(\.reason) == [.changedRecently(days: 1, minAgeDays: 30)])
            try Self.touch(f, "Library/Application Support/Demo/Cache/Cache_Data/f", daysAgo: 40)
            #expect(try Self.runPack(f, aged).candidates.count == 1)

            let big = try Self.pack(Self.packJSON(entry: ["when": ["minBytes": 10 * Self.mb]]))
            #expect(try Self.runPack(f, big).misses.map(\.reason) == [.underMinBytes(Int64(10 * Self.mb))])

            let layout = try Self.pack(Self.packJSON(entry: ["when": ["requireChildren": ["cache_data"]]]))
            #expect(try Self.runPack(f, layout).candidates.count == 1)
            let other = try Self.pack(Self.packJSON(entry: ["when": ["requireChildren": ["index"]]]))
            #expect(try Self.runPack(f, other).misses.map(\.reason) == [.missingChild("index")])

            try f.mk("Library/Application Support/Demo/.git", bytes: 10)  // a worktree's `.git` file
            #expect(try Self.runPack(f, p).misses.map(\.reason) == [.insideGitRepository])
        }
    }

    @Test("keepNewest 1: only the older version of a product is reported; a name without a version never")
    func keepNewest() throws {
        try Fixture.with("home") { f in
            let base = "Library/Caches/JetBrains"
            for (name, days) in [
                ("IntelliJIdea2025.2", 90.0), ("IntelliJIdea2025.3", 2), ("PyCharm2025.3", 5), ("Toolbox", 300),
            ] {
                try f.mk("\(base)/\(name)/f", bytes: 2 * Self.mb)
                try Self.touch(f, "\(base)/\(name)/f", daysAgo: days)
            }
            let p = try Self.pack(
                Self.packJSON(
                    id: "jetbrains",
                    entry: [
                        "kind": "old-versions", "safety": "review", "keepNewest": 1, "paths": ["\(base)/*"],
                        "examples": ["match": ["\(base)/IntelliJIdea2025.1"]],
                    ]))
            let r = try Self.runPack(f, p)
            #expect(r.candidates.map { Self.rel(f, $0) } == ["\(base)/IntelliJIdea2025.2"])
            let reasons = Dictionary(
                uniqueKeysWithValues: r.misses.map { (($0.path as NSString).lastPathComponent, $0.reason) })
            #expect(reasons["IntelliJIdea2025.3"] == .kept(product: "IntelliJIdea"))
            #expect(reasons["PyCharm2025.3"] == .kept(product: "PyCharm"))
            #expect(reasons["Toolbox"] == .noVersion)
        }
        #expect(RulePacks.productName("IntelliJIdea2025.2") == "IntelliJIdea")
        #expect(RulePacks.productName("Blender-4.2") == "Blender")
        #expect(RulePacks.productName("Xcode 16_1") == "Xcode")
        #expect(RulePacks.productName("Toolbox") == nil)
        #expect(RulePacks.productName("2025.2") == nil)
    }

    @Test("a '*' that matches an Apple component at run time gives review, whatever the entry says")
    func appleAtRunTime() throws {
        try Fixture.with("home") { f in
            try f.mk("Library/Logs/Demo/com.apple.thing/f", bytes: 2 * Self.mb)
            try f.mk("Library/Logs/Demo/plain/f", bytes: 2 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(entry: [
                    "kind": "logs", "paths": ["Library/Logs/Demo/*"],
                    "examples": ["match": ["Library/Logs/Demo/x"]],
                ]))
            let bySafety = Dictionary(
                uniqueKeysWithValues: try Self.runPack(f, p).candidates.map {
                    (($0.path as NSString).lastPathComponent, $0.safety)
                })
            #expect(bySafety == ["com.apple.thing": .review, "plain": .safe])
        }
    }

    @Test("match file: a large .ipsw in iTunes is a file candidate")
    func fileMatch() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("Library/iTunes/iPhone Software Updates/iPhone_27.0.ipsw", bytes: 60 * Self.mb)
            try f.mk("Library/iTunes/iPhone Software Updates/notes.txt", bytes: 60 * Self.mb)
            let p = try Self.pack(
                Self.packJSON(
                    id: "ios-updates",
                    entry: [
                        "kind": "installers", "safety": "review", "match": "file",
                        "paths": ["Library/iTunes/iPhone Software Updates/*.ipsw"],
                        "examples": ["match": ["Library/iTunes/iPhone Software Updates/x.ipsw"]],
                    ]))
            let mine = try await Self.run(f, packs: [p]).filter { $0.ruleId == "ios-updates" }
            #expect(mine.count == 1)
            let c = try #require(mine.first)
            #expect(c.isFile && c.path.hasSuffix(".ipsw") && c.safety == .review && c.pack?.kind == .installers)
        }
        // The examples of a file entry are files on the lint fixture.
        let v = Self.validate(
            Self.packJSON(
                id: "ios-updates",
                entry: [
                    "kind": "installers", "safety": "review", "match": "file",
                    "paths": ["Library/iTunes/iPhone Software Updates/*.ipsw"],
                    "examples": [
                        "match": ["Library/iTunes/iPhone Software Updates/x.ipsw"],
                        "noMatch": ["Library/iTunes/iPhone Software Updates/x.dmg"],
                    ],
                ]))
        #expect(v.errors.isEmpty, "\(v.errors)")
    }

    // MARK: Selectors (§7.1)

    @Test("resolve: a pack selects every entry, <pack>/<entry> one entry; careful items are left out")
    func resolve() throws {
        func c(_ path: String, _ entry: String, _ safety: Safety) -> Candidate {
            Candidate(
                id: "discord:\(path)", ruleId: "discord", path: "/h/\(path)", bytes: 1, safety: safety,
                pack: PackSource(id: "discord", entry: entry, name: "Discord", kind: .cache, title: entry))
        }
        let all = [
            c("a", "web-cache", .safe), c("b", "web-cache", .careful), c("d", "update-downloads", .safe),
        ]
        #expect(try Cleanup.resolve(["discord"], in: all).chosen.map(\.id) == ["discord:a", "discord:d"])
        let one = try Cleanup.resolve(["discord/web-cache"], in: all)
        #expect(one.chosen.map(\.id) == ["discord:a"] && one.leftOut.map(\.id) == ["discord:b"])
        #expect(try Cleanup.resolve(["discord:b"], in: all).chosen.map(\.id) == ["discord:b"])
        #expect(throws: Cleanup.NoMatch.self) { try Cleanup.resolve(["discord/nothing"], in: all) }
    }

    // MARK: Bundled packs (§5)

    @Test("bundled packs: the embedded files equal rules/packs, every pack validates with its examples, no overlaps")
    func bundledPacksAreValid() throws {
        let folder = Self.repoRoot + "/rules/packs"
        let files = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".json") }
            .sorted()
        #expect(BundledPacks.sources.map(\.file) == files)
        for s in BundledPacks.sources {
            let onDisk = try Data(contentsOf: URL(fileURLWithPath: folder + "/" + s.file))
            #expect(Data(base64Encoded: s.base64) == onDisk, "\(s.file) is stale; rebuild")
            let v = PackValidator.validate(data: onDisk, fileName: s.file)
            #expect(v.errors.isEmpty, "\(s.file): \(v.errors)")
        }
        #expect(RulePacks.bundledFiles.allSatisfy { $0.error == nil && $0.pack != nil })
        let packs = RulePacks.bundledFiles.compactMap { b in b.pack.map { (file: b.file, pack: $0) } }
        #expect(PackValidator.validateTogether(packs).isEmpty)
        #expect(Set(packs.map(\.pack.id)).count == packs.count)
        #expect(RulePacks.bundled.map(\.id).contains("discord"))
    }

    @Test(
        "bundled gradle-extras and unity: JDK archives and the package cache, nothing installed or bought")
    func gradleArchivesAndUnityCache() throws {
        let gradle = try #require(RulePacks.bundled.first { $0.id == "gradle-extras" })
        let unity = try #require(RulePacks.bundled.first { $0.id == "unity" })
        try Fixture.with("home") { f in
            try f.mk(".gradle/jdks/old-jdk.tar.gz", bytes: 51 * Self.mb)
            try f.mk(".gradle/jdks/new-jdk.zip", bytes: 51 * Self.mb)
            try f.mk(".gradle/jdks/adoptium-21/lib/modules.zip", bytes: 51 * Self.mb)
            for name in [".gradle/jdks/old-jdk.tar.gz", ".gradle/jdks/adoptium-21/lib/modules.zip"] {
                try Self.touch(f, name, daysAgo: 3)
            }
            try f.mk("Library/Caches/Unity/upm/packages/f", bytes: 2 * Self.mb)
            try f.mk("Library/Unity/Asset Store-5.x/f", bytes: 2 * Self.mb)
            let archives = try Self.runPack(f, gradle)
            #expect(archives.candidates.map(\.id) == ["gradle-extras:.gradle/jdks/old-jdk.tar.gz"])
            #expect(archives.candidates.allSatisfy { $0.isFile && $0.safety == .review })
            #expect(archives.misses.map(\.reason) == [.changedRecently(days: 0, minAgeDays: 1)])
            let cache = try Self.runPack(f, unity).candidates
            #expect(cache.map(\.id) == ["unity:Library/Caches/Unity/upm"])
            #expect(cache.first?.safety == .review)
        }
    }

    // MARK: Schema (§9.3)

    static func schema() throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: repoRoot + "/rules/rule-pack.schema.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("the schema file equals PackSchema; its enums equal the Swift enums; objects allow no other keys")
    func schemaEnums() throws {
        let text = try String(contentsOfFile: Self.repoRoot + "/rules/rule-pack.schema.json", encoding: .utf8)
        #expect(text == PackSchema.text, "run `fil rules schema > rules/rule-pack.schema.json`")
        let top = try Self.schema()
        #expect(top["$schema"] as? String == "https://json-schema.org/draft/2020-12/schema")
        #expect(top["additionalProperties"] as? Bool == false)
        let defs = try #require(top["$defs"] as? [String: Any])
        let entry = try #require(defs["entry"] as? [String: Any])
        #expect(entry["additionalProperties"] as? Bool == false)
        let props = try #require(entry["properties"] as? [String: Any])
        func values(_ object: Any?) -> [String]? { (object as? [String: Any])?["enum"] as? [String] }
        let when = (props["when"] as? [String: Any])?["properties"] as? [String: Any]
        let regenerates = (props["regenerates"] as? [String: Any])?["properties"] as? [String: Any]
        #expect(values(props["kind"]) == PackKind.allCases.map(\.rawValue))
        #expect(values(props["safety"]) == Safety.allCases.map(\.rawValue))
        #expect(values(props["match"]) == PackMatch.allCases.map(\.rawValue))
        #expect(values(when?["appRunning"]) == PackAppRunning.allCases.map(\.rawValue))
        #expect(values(regenerates?["by"]) == PackRegenerator.allCases.map(\.rawValue))
        // Every object in the schema is closed.
        func objects(_ v: Any, _ path: String) -> [String] {
            if let a = v as? [Any] { return a.enumerated().flatMap { objects($1, "\(path)[\($0)]") } }
            guard let d = v as? [String: Any] else { return [] }
            var open: [String] = []
            if d["type"] as? String == "object", d["additionalProperties"] as? Bool != false { open.append(path) }
            return open + d.flatMap { objects($1, path + "." + $0) }
        }
        #expect(objects(top, "$").isEmpty)
    }

    @Test("every key a bundled pack uses is a property of the schema")
    func packsUseSchemaKeys() throws {
        let top = try Self.schema()
        let defs = try #require(top["$defs"] as? [String: Any])
        func keys(_ def: Any?) -> Set<String> {
            Set(((def as? [String: Any])?["properties"] as? [String: Any])?.keys ?? [:].keys)
        }
        let topKeys = keys(top)
        let entryKeys = keys(defs["entry"])
        let folder = Self.repoRoot + "/rules/packs"
        for file in try FileManager.default.contentsOfDirectory(atPath: folder) where file.hasSuffix(".json") {
            let data = try Data(contentsOf: URL(fileURLWithPath: folder + "/" + file))
            let pack = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(pack["$schema"] as? String == "../rule-pack.schema.json", "\(file)")
            #expect(Set(pack.keys).isSubset(of: topKeys), "\(file)")
            for e in pack["entries"] as? [[String: Any]] ?? [] {
                #expect(Set(e.keys).isSubset(of: entryKeys), "\(file): \(e["id"] ?? "")")
            }
        }
    }

    @Test("the loader refuses every error that decides what a pack takes; only examples and warnings are left out")
    func loaderChecks() {
        func load(_ json: [String: Any]) -> PackValidation {
            PackValidator.validateForLoading(
                data: Self.data(json), fileName: "\(json["id"] as? String ?? "demo").json",
                builtinRuleIds: Rules.builtin.map(\.id))
        }
        let refused: [[String: Any]] = [
            ["paths": ["Library/Application Support/Google/Chrome/Default/Local Storage"]],  // denied name
            ["paths": ["Library/Application Support/Google"]],  // too shallow, holds DriveFS
            ["paths": [".ssh/x"]],  // excluded subtree
            ["paths": ["Library/Caches/Homebrew/x"]],  // built-in claim
            ["paths": ["Documents/x/cache"]],  // no allowed root
            ["kind": "package-cache"],  // below the floor
            ["regenerates": ["by": "download", "how": "The tool downloads it again."]],  // download is never safe
            ["paths": ["Library/Caches/com.apple.Foo"]],  // Apple component floor
        ]
        for edit in refused {
            let v = load(Self.packJSON(entry: edit))
            #expect(v.pack == nil && !v.errors.isEmpty, "\(edit)")
            let lint = Self.validate(Self.packJSON(entry: edit), examples: false)
            #expect(v.errors == lint.errors)
        }
        #expect(load(Self.packJSON(id: "app-caches")).pack == nil)  // a built-in rule id
        // A bad example path is a lint error only: the loader does not read examples.
        let example = Self.packJSON(entry: ["examples": ["match": ["Documents/x"]]])
        #expect(!Self.validate(example, examples: false).errors.isEmpty)
        #expect(load(example).pack != nil)
        // No warnings at load (no Turkish text here).
        let noTurkish = Self.packJSON(entry: ["title": ["en": "Web cache"]])
        #expect(!Self.validate(noTurkish, examples: false).warnings.isEmpty)
        #expect(load(noTurkish).findings.isEmpty)
    }

    @Test("loading every bundled pack is fast (chapter 11 §5.3: under 20 ms in a release build)")
    func bundledDecodingTime() {
        // CPU time of this thread, not wall time: under a parallel `swift test` the thread waits for a core, which
        // says nothing about the work. The best of three runs leaves out a cold first run and preemption noise.
        func threadCPU() -> Duration {
            var t = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
            return .seconds(t.tv_sec) + .nanoseconds(t.tv_nsec)
        }
        var best = Duration.seconds(60)
        for _ in 0..<3 {
            let start = threadCPU()
            let loaded = RulePacks.load(BundledPacks.sources)
            best = min(best, threadCPU() - start)
            #expect(loaded.count == BundledPacks.sources.count)
        }
        // The budget is the release one; an unoptimized build only guards against a gross regression.
        #if DEBUG
            #expect(best < .milliseconds(250), "\(best)")
        #else
            #expect(best < .milliseconds(20), "\(best)")
        #endif
    }
}
