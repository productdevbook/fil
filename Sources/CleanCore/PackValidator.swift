import Foundation
import ScanCore

/// One lint finding: where in the file (a JSON path such as `$.entries[0].paths[1]`), how bad, and what.
public struct PackFinding: Sendable, Equatable, CustomStringConvertible {
    public enum Severity: String, Sendable { case error, warning }
    public let severity: Severity
    public let path: String
    public let message: String

    public init(_ severity: Severity, _ path: String, _ message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    /// `<JSON path>: error: <message>` (chapter 11 §7.2 without the file name).
    public var description: String { "\(path): \(severity.rawValue): \(message)" }
}

public struct PackValidation: Sendable {
    /// The pack, only when there is no error.
    public let pack: RulePack?
    public let findings: [PackFinding]
    public init(pack: RulePack?, findings: [PackFinding]) {
        self.pack = pack
        self.findings = findings
    }

    public var errors: [PackFinding] { findings.filter { $0.severity == .error } }
    public var warnings: [PackFinding] { findings.filter { $0.severity == .warning } }
}

/// Decodes and validates rule packs (chapter 11 §8). One implementation for `fil rules lint`, `fil rules test`, the
/// loader and the tests.
public enum PackValidator {
    public static let maxFileBytes = 64 * 1024
    public static let maxEntries = 50
    public static let maxPaths = 16
    /// Process names too generic for the running check.
    static let genericAppNames: Set<String> = [
        "node", "java", "python", "python3", "ruby", "perl", "sh", "bash", "zsh", "electron", "helper",
    ]

    /// `^[a-z0-9]+(-[a-z0-9]+)*$`.
    static func isID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        return parts.allSatisfy { p in
            !p.isEmpty && p.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) }
        }
    }

    /// `^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$`: a GitHub handle.
    static func isHandle(_ s: String) -> Bool {
        let b = Array(s.utf8)
        func alnum(_ c: UInt8) -> Bool {
            (0x61...0x7A).contains(c) || (0x41...0x5A).contains(c) || (0x30...0x39).contains(c)
        }
        guard (1...39).contains(b.count), let first = b.first, let last = b.last, alnum(first), alnum(last) else {
            return false
        }
        return zip(b, b.dropFirst()).allSatisfy { a, c in
            (alnum(a) || a == 0x2D) && (alnum(c) || c == 0x2D) && !(a == 0x2D && c == 0x2D)
        }
    }

    /// Validates one pack file (§8.2 1–6, 8 and the built-in claims of 7). `checkExamples: false` skips the fixture.
    public static func validate(
        data: Data, fileName: String, builtinRuleIds: [String]? = nil, checkExamples: Bool = true
    ) -> PackValidation {
        let r = Reader()
        let pack = decode(data, fileName: fileName, builtinRuleIds: builtinRuleIds ?? Rules.builtin.map(\.id), r)
        if let pack, r.errorCount == 0 {
            warnings(pack, r)
            if checkExamples { checkExamplesOnFixture(pack, r) }
        }
        return PackValidation(pack: r.errorCount == 0 ? pack : nil, findings: r.findings)
    }

    /// The loader's validation of a bundled pack (§5.3): every error check that decides what the pack may match and
    /// how safe its candidates are (§8.2 1–7: structure, ids, patterns and roots, exclusions both ways, denied names,
    /// shared locations, built-in claims, floors), without what only a reviewer reads: no warnings, and the example
    /// paths are not checked, since examples are used by the fixture check alone. `fil rules lint` and
    /// `RulePackTests.bundledPacksAreValid` run the full `validate`, so a bundled pack never differs between the two.
    public static func validateForLoading(data: Data, fileName: String, builtinRuleIds: [String]) -> PackValidation {
        let r = Reader()
        r.loading = true
        let pack = decode(data, fileName: fileName, builtinRuleIds: builtinRuleIds, r)
        return PackValidation(pack: r.errorCount == 0 ? pack : nil, findings: r.findings)
    }

    /// §8.2 7 across files: no two packs' patterns can match the same path or one inside the other, and ids are
    /// unique. Each finding names the other pack.
    public static func validateTogether(_ packs: [(file: String, pack: RulePack)]) -> [(
        file: String, finding: PackFinding
    )] {
        var out: [(String, PackFinding)] = []
        var ids: [String: String] = [:]
        for (file, pack) in packs {
            if let other = ids[pack.id] {
                out.append((file, PackFinding(.error, "$.id", "pack id '\(pack.id)' is also used by \(other)")))
            } else {
                ids[pack.id] = file
            }
        }
        for (i, a) in packs.enumerated() {
            for b in packs[(i + 1)...] where a.pack.id != b.pack.id {
                for (ea, x) in a.pack.entries.enumerated() {
                    for (pa, pattern) in x.paths.enumerated() {
                        for y in b.pack.entries {
                            for other in y.paths
                            where PackPattern.overlap(PackPattern.globs(pattern), PackPattern.globs(other)) {
                                out.append(
                                    (
                                        a.file,
                                        PackFinding(
                                            .error, "$.entries[\(ea)].paths[\(pa)]",
                                            "overlaps '\(other)' of pack '\(b.pack.id)' (\(b.file)) and pack '\(a.pack.id)'"
                                        )
                                    ))
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: Decoding

    final class Reader {
        var findings: [PackFinding] = []
        /// The loader's reading (`validateForLoading`): no warnings, example paths not checked.
        var loading = false
        private(set) var errorCount = 0
        func error(_ path: String, _ message: String) {
            findings.append(PackFinding(.error, path, message))
            errorCount += 1
        }
        func warning(_ path: String, _ message: String) {
            if !loading { findings.append(PackFinding(.warning, path, message)) }
        }

        /// The members of an object; unknown keys and missing required keys are errors.
        func object(_ v: PackJSON?, _ path: String, keys: Set<String>, required: Set<String>, ignored: Set<String> = [])
            -> [String: PackJSON]?
        {
            guard let v else { return nil }
            guard case .object(let members) = v else {
                error(path, "expected an object, found \(v.typeName)")
                return nil
            }
            var out: [String: PackJSON] = [:]
            for m in members {
                if ignored.contains(m.key) { continue }
                if keys.contains(m.key) {
                    out[m.key] = m.value
                } else {
                    error(PackJSON.childPath(path, m.key), "unknown key \"\(m.key)\"")
                }
            }
            for k in required.sorted() where out[k] == nil { error(path, "missing required key \"\(k)\"") }
            return out
        }

        func string(_ v: PackJSON?, _ path: String, length: ClosedRange<Int>) -> String? {
            guard let v else { return nil }
            guard case .string(let s) = v else {
                error(path, "expected a string, found \(v.typeName)")
                return nil
            }
            if !length.contains(s.count) {
                error(path, "length \(s.count) is outside \(length.lowerBound)–\(length.upperBound) characters")
            }
            if PackPattern.hasControlCharacter(s) { error(path, "control character") }
            return s
        }

        func integer(_ v: PackJSON?, _ path: String, range: ClosedRange<Int64>) -> Int64? {
            guard let v else { return nil }
            guard case .integer(let n) = v else {
                error(path, "expected an integer, found \(v.typeName)")
                return nil
            }
            guard range.contains(n) else {
                error(path, "\(n) is outside \(range.lowerBound)–\(range.upperBound)")
                return nil
            }
            return n
        }

        func array(_ v: PackJSON?, _ path: String, count: ClosedRange<Int>) -> [PackJSON]? {
            guard let v else { return nil }
            guard case .array(let items) = v else {
                error(path, "expected an array, found \(v.typeName)")
                return nil
            }
            if !count.contains(items.count) {
                error(path, "\(items.count) items; allowed \(count.lowerBound)–\(count.upperBound)")
            }
            return items
        }

        func strings(_ v: PackJSON?, _ path: String, count: ClosedRange<Int>, length: ClosedRange<Int>) -> [String]? {
            guard let items = array(v, path, count: count) else { return nil }
            return items.enumerated().compactMap { string($1, "\(path)[\($0)]", length: length) }
        }

        func choice<E: RawRepresentable & CaseIterable>(_ v: PackJSON?, _ path: String, _: E.Type) -> E?
        where E.RawValue == String {
            guard let s = string(v, path, length: 1...64) else { return nil }
            guard let e = E(rawValue: s) else {
                error(path, "'\(s)' is not one of \(E.allCases.map(\.rawValue).joined(separator: ", "))")
                return nil
            }
            return e
        }

        func text(_ v: PackJSON?, _ path: String, length: ClosedRange<Int>) -> PackText? {
            guard let o = object(v, path, keys: ["en", "tr"], required: ["en"]) else { return nil }
            let en = string(o["en"], path + ".en", length: length)
            let tr = string(o["tr"], path + ".tr", length: length)
            if o["tr"] == nil { warning(path, "no Turkish text (tr); the app shows English") }
            return en.map { PackText(en: $0, tr: tr) }
        }
    }

    static func decode(_ data: Data, fileName: String, builtinRuleIds: [String], _ r: Reader) -> RulePack? {
        let bytes = [UInt8](data)
        guard bytes.count <= maxFileBytes else {
            r.error("$", "file is \(bytes.count) bytes; at most \(maxFileBytes)")
            return nil
        }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            r.error("$", "byte-order mark; save as UTF-8 without one")
            return nil
        }
        guard String(validating: bytes, as: UTF8.self) != nil else {
            r.error("$", "not valid UTF-8")
            return nil
        }
        let json: PackJSON
        do { json = try PackJSON.parse(bytes) } catch {
            r.error(error.path, "invalid JSON: \(error.message)")
            return nil
        }
        guard
            let top = r.object(
                json, "$",
                keys: [
                    "schema", "id", "name", "bundleIds", "appNames", "homepage", "maintainers", "summary", "entries",
                ],
                required: ["schema", "id", "name", "homepage", "maintainers", "summary", "entries"],
                ignored: ["$schema"])
        else { return nil }

        if let schema = r.integer(top["schema"], "$.schema", range: Int64.min...Int64.max), schema != 1 {
            r.error("$.schema", "schema \(schema) is not known to this version of fil (expected 1)")
            return nil
        }
        let id = r.string(top["id"], "$.id", length: 2...40)
        if let id {
            if !isID(id) { r.error("$.id", "'\(id)' must match ^[a-z0-9]+(-[a-z0-9]+)*$") }
            let base = fileName.hasSuffix(".json") ? String(fileName.dropLast(5)) : fileName
            if base != id { r.error("$.id", "'\(id)' must equal the file name without .json ('\(base)')") }
            if builtinRuleIds.contains(id) { r.error("$.id", "'\(id)' is a built-in rule id") }
            if Rules.reservedPackIds.contains(id) { r.error("$.id", "'\(id)' is reserved") }
        }
        let name = r.string(top["name"], "$.name", length: 1...60)
        let bundleIds = r.strings(top["bundleIds"], "$.bundleIds", count: 0...16, length: 1...255) ?? []
        for (i, b) in bundleIds.enumerated()
        where PackPattern.hasWhitespace(b) || b.contains("/") || b.hasPrefix(".") || b.hasSuffix(".") {
            r.error("$.bundleIds[\(i)]", "'\(b)' is not a bundle id")
        }
        let appNames = r.strings(top["appNames"], "$.appNames", count: 0...16, length: 1...60) ?? []
        for (i, n) in appNames.enumerated() where genericAppNames.contains(PackPattern.foldKey(n)) {
            r.error("$.appNames[\(i)]", "'\(n)' is too generic for the running check")
        }
        let homepage = r.string(top["homepage"], "$.homepage", length: 9...500)
        if let homepage, !isHTTPS(homepage) { r.error("$.homepage", "must be an https:// URL") }
        let maintainers = r.strings(top["maintainers"], "$.maintainers", count: 1...20, length: 1...39) ?? []
        for (i, m) in maintainers.enumerated() where !isHandle(m) {
            r.error("$.maintainers[\(i)]", "'\(m)' is not a GitHub handle (without @)")
        }
        let summary = r.text(top["summary"], "$.summary", length: 10...200)
        var entries: [PackEntry] = []
        if let items = r.array(top["entries"], "$.entries", count: 1...maxEntries) {
            var seen: Set<String> = []
            for (i, item) in items.enumerated() {
                let path = "$.entries[\(i)]"
                guard let e = entry(item, path, r) else { continue }
                if !seen.insert(e.id).inserted { r.error(path + ".id", "duplicate entry id '\(e.id)'") }
                entries.append(e)
            }
        }
        guard r.errorCount == 0, let id, let name, let homepage, let summary else { return nil }
        return RulePack(
            id: id, name: name, bundleIds: bundleIds, appNames: appNames, homepage: homepage, maintainers: maintainers,
            summary: summary, entries: entries)
    }

    static func isHTTPS(_ s: String) -> Bool {
        guard s.hasPrefix("https://"), !PackPattern.hasWhitespace(s), let url = URL(string: s),
            url.scheme == "https", let host = url.host(), !host.isEmpty
        else { return false }
        return true
    }

    static func entry(_ v: PackJSON, _ path: String, _ r: Reader) -> PackEntry? {
        let before = r.errorCount
        guard
            let o = r.object(
                v, path,
                keys: [
                    "id", "title", "description", "kind", "safety", "match", "paths", "when", "keepNewest",
                    "regenerates", "evidence", "examples",
                ],
                required: ["id", "title", "kind", "safety", "paths", "regenerates", "evidence", "examples"])
        else { return nil }
        let id = r.string(o["id"], path + ".id", length: 2...40)
        if let id, !isID(id) {
            r.error(path + ".id", "'\(id)' must match ^[a-z0-9]+(-[a-z0-9]+)*$")
        }
        let title = r.text(o["title"], path + ".title", length: 2...60)
        let description = r.text(o["description"], path + ".description", length: 1...300)
        let kind = r.choice(o["kind"], path + ".kind", PackKind.self)
        let safety = r.choice(o["safety"], path + ".safety", Safety.self)
        let match = o["match"] == nil ? .folder : r.choice(o["match"], path + ".match", PackMatch.self)
        let paths = r.strings(o["paths"], path + ".paths", count: 1...maxPaths, length: 1...255) ?? []

        var when = PackConditions()
        if let w = r.object(
            o["when"], path + ".when", keys: ["minBytes", "minAgeDays", "requireChildren", "appRunning"], required: [])
        {
            if let n = r.integer(
                w["minBytes"], path + ".when.minBytes", range: PackConditions.defaultMinBytes...(1 << 50))
            {
                when.minBytes = n
            }
            if let n = r.integer(w["minAgeDays"], path + ".when.minAgeDays", range: 0...3650) {
                when.minAgeDays = Int(n)
            }
            let children = r.strings(
                w["requireChildren"], path + ".when.requireChildren", count: 0...8, length: 1...255)
            for (i, c) in (children ?? []).enumerated() {
                let p = "\(path).when.requireChildren[\(i)]"
                if c.contains("/") || c.contains("*") || c == "." || c == ".."
                    || !PackPattern.pathSyntaxErrors(c).isEmpty
                {
                    r.error(p, "'\(c)' must be one folder name, no '/' or '*'")
                }
            }
            when.requireChildren = children ?? []
            if let a = r.choice(w["appRunning"], path + ".when.appRunning", PackAppRunning.self) { when.appRunning = a }
        }
        let keepNewest = r.integer(o["keepNewest"], path + ".keepNewest", range: 1...5).map(Int.init)
        var regeneratedBy: PackRegenerator?
        var how: String?
        if let g = r.object(o["regenerates"], path + ".regenerates", keys: ["by", "how"], required: ["by", "how"]) {
            regeneratedBy = r.choice(g["by"], path + ".regenerates.by", PackRegenerator.self)
            how = r.string(g["how"], path + ".regenerates.how", length: 10...200)
        }
        let evidence = r.strings(o["evidence"], path + ".evidence", count: 1...5, length: 1...300) ?? []
        for (i, e) in evidence.enumerated() where !isHTTPS(e) && !(20...300).contains(e.count) {
            r.error("\(path).evidence[\(i)]", "must be an https:// URL or a sentence of 20–300 characters")
        }
        var matchExamples: [String] = []
        var noMatchExamples: [String] = []
        if let x = r.object(o["examples"], path + ".examples", keys: ["match", "noMatch"], required: ["match"]) {
            matchExamples = r.strings(x["match"], path + ".examples.match", count: 1...32, length: 1...255) ?? []
            noMatchExamples = r.strings(x["noMatch"], path + ".examples.noMatch", count: 0...32, length: 1...255) ?? []
            for (i, e) in matchExamples.enumerated() where !r.loading {
                exampleErrors(e, "\(path).examples.match[\(i)]", mustBeAllowed: true, r)
            }
            for (i, e) in noMatchExamples.enumerated() where !r.loading {
                exampleErrors(e, "\(path).examples.noMatch[\(i)]", mustBeAllowed: false, r)
            }
        }

        // Rules that need several fields (§8.2 3, 5, 6).
        if let kind, let match {
            for (i, p) in paths.enumerated() {
                let pp = "\(path).paths[\(i)]"
                let syntax = PackPattern.pathSyntaxErrors(p)
                let found =
                    syntax.isEmpty ? PackPattern.errors(p, kind: kind, match: match, syntaxChecked: true) : syntax
                for e in found { r.error(pp, "'\(p)': \(e)") }
                if syntax.isEmpty {
                    for e in PackPattern.exclusionErrors(p) { r.error(pp, "'\(p)': \(e)") }
                }
            }
            if match == .file, !kind.allowsFileMatch {
                r.error(path + ".match", "match: file is only for kinds installers, models, offline-media")
            }
            if match == .file, !when.requireChildren.isEmpty {
                r.error(path + ".when.requireChildren", "requireChildren is for folders only")
            }
            if keepNewest != nil, kind != .oldVersions {
                r.error(path + ".keepNewest", "keepNewest is only for kind old-versions")
            }
            if kind == .oldVersions, keepNewest == nil {
                r.error(path, "kind old-versions needs keepNewest")
            }
            if let safety, let regeneratedBy {
                if safety < kind.floor {
                    r.error(
                        path + ".safety",
                        "'\(safety.rawValue)' is below the floor of kind \(kind.rawValue) (\(kind.floor.rawValue))")
                }
                if regeneratedBy == .download, safety < .review {
                    r.error(path + ".safety", "regenerates.by download is never safe; use review or careful")
                }
                if safety < .review, paths.contains(where: PackPattern.hasAppleComponent) {
                    r.error(path + ".safety", "an Apple component (com.apple.*) has the floor review")
                }
            }
        }
        guard r.errorCount == before, let id, let title, let kind, let safety, let match, let regeneratedBy, let how
        else { return nil }
        return PackEntry(
            id: id, title: title, description: description, kind: kind, safety: safety, match: match, paths: paths,
            when: when, keepNewest: keepNewest, regeneratedBy: regeneratedBy, regeneratesHow: how, evidence: evidence,
            matchExamples: matchExamples, noMatchExamples: noMatchExamples)
    }

    /// An example is a plain path relative to home: no wildcard; a `match` example must also pass §4.2.
    static func exampleErrors(_ e: String, _ path: String, mustBeAllowed: Bool, _ r: Reader) {
        let syntax = PackPattern.pathSyntaxErrors(e)
        for x in syntax { r.error(path, "'\(e)': \(x)") }
        if e.contains("*") { r.error(path, "'\(e)': examples have no wildcards") }
        if mustBeAllowed, syntax.isEmpty,
            let why = Rules.packExclusion(relative: e.split(separator: "/").map(String.init))
        {
            r.error(path, "'\(e)': excluded (\(why)); a match example must be a path a pack may take")
        }
    }

    // MARK: Warnings

    static func warnings(_ pack: RulePack, _ r: Reader) {
        for (i, e) in pack.entries.enumerated() {
            let path = "$.entries[\(i)]"
            if !e.evidence.contains(where: isHTTPS) {
                r.warning(path + ".evidence", "no URL; a link to documentation or source helps the review")
            }
            for (j, p) in e.paths.enumerated() {
                if let rule = genericRuleThatFinds(p, safety: e.safety) {
                    r.warning(
                        "\(path).paths[\(j)]",
                        "'\(p)' is already found by the generic rule \(rule) with the same safety; the pack adds attribution"
                    )
                }
            }
        }
    }

    /// A generic rule that already offers the folder with this safety: `app-caches` for `Library/Caches/<x>`,
    /// `app-data-caches` for a Chromium cache folder name.
    static func genericRuleThatFinds(_ pattern: String, safety: Safety) -> String? {
        let c = pattern.split(separator: "/").map(String.init)
        if c.count == 3, PackPattern.foldKey(c[0]) == "library", PackPattern.foldKey(c[1]) == "caches",
            !c[2].contains("*")
        {
            return safety == (PackPattern.isApple(c[2]) ? .review : .safe) ? "app-caches" : nil
        }
        guard let last = c.last else { return nil }
        if Rules.chromiumCaches.contains(last) || last == "Cache" { return safety == .safe ? "app-data-caches" : nil }
        if Rules.chromiumOfflineCopies.contains(last) { return safety == .review ? "app-data-caches" : nil }
        return nil
    }

    // MARK: Examples on a fixture (§8.2 8)

    /// Builds a temporary home with one folder (or file) per example, scans it and runs the pack with size, age,
    /// running, in-use and the keep-newest count off. Every `match` example must be a candidate of its entry; no
    /// `noMatch` example may be a candidate of any entry. The temporary folder is ours and is deleted afterwards.
    static func checkExamplesOnFixture(_ pack: RulePack, _ r: Reader) {
        var template = Array((NSTemporaryDirectory() + "fil-pack-lint-XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil, let real = realpath(template, nil) else {
            r.error("$", "could not create a temporary folder for the examples")
            return
        }
        let root = String(cString: real)
        free(real)
        defer { try? FileManager.default.removeItem(atPath: root) }

        let fm = FileManager.default
        let mib = Data(count: 1 << 20)
        func make(_ rel: String, file: Bool) -> Bool {
            let p = root + "/" + rel
            do {
                if file {
                    try fm.createDirectory(
                        atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: p) { try mib.write(to: URL(fileURLWithPath: p)) }
                } else {
                    try fm.createDirectory(atPath: p, withIntermediateDirectories: true)
                    let filler = p + "/.fil-example"
                    if !fm.fileExists(atPath: filler) { try mib.write(to: URL(fileURLWithPath: filler)) }
                }
                return true
            } catch {
                return false
            }
        }
        for (i, e) in pack.entries.enumerated() {
            let file = e.match == .file
            for (j, x) in e.matchExamples.enumerated() {
                guard make(x, file: file) else {
                    r.error("$.entries[\(i)].examples.match[\(j)]", "could not create '\(x)' in a temporary folder")
                    return
                }
                for child in e.when.requireChildren where !file { _ = make(x + "/" + child, file: false) }
            }
            for x in e.noMatchExamples { _ = make(x, file: file) }
        }
        var options = ScanOptions(strictHardlinks: false)
        options.largeFileMin = 1 << 20
        guard let tree = try? Scanner.scan(root, options: options) else {
            r.error("$", "could not scan the temporary folder of the examples")
            return
        }
        let ctx = RuleContext(
            home: root, tree: tree, runningBundleIds: [], isRealHome: false, tools: .start(nil), isInUse: { _ in false }
        )
        let found = RulePacks.run(pack, ctx, options: .examples).candidates
        func rel(_ c: Candidate) -> String { String(c.path.dropFirst(root.count + 1)) }
        for (i, e) in pack.entries.enumerated() {
            for (j, x) in e.matchExamples.enumerated()
            where !found.contains(where: {
                $0.pack?.entry == e.id && PackPattern.foldKey(rel($0)) == PackPattern.foldKey(x)
            }) {
                r.error("$.entries[\(i)].examples.match[\(j)]", "'\(x)' is not matched by the entry's paths")
            }
            for (j, x) in e.noMatchExamples.enumerated() {
                if let c = found.first(where: { PackPattern.foldKey(rel($0)) == PackPattern.foldKey(x) }) {
                    r.error(
                        "$.entries[\(i)].examples.noMatch[\(j)]",
                        "'\(x)' is matched by entry '\(c.pack?.entry ?? "")'")
                }
            }
        }
    }
}
