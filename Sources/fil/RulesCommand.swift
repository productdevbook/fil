import CleanCore
import Foundation

// fil rules list [--long] [--json] [--no-color]
// fil rules lint <file>...
// fil rules test <file> [--home DIR] [--json] [--no-color]
// fil rules schema
// Chapter 11 §7.2. Nothing here moves anything: `test` lists only and has no --yes (D44).

let rulesHelp = """
    Usage: fil rules list [--long] [--json] [--no-color]
           fil rules lint <file>...
           fil rules test <file> [--home DIR] [--json] [--no-color]
           fil rules schema

      list          every rule in run order: built-in rules and rule packs
        --long      also each pack entry with its kind, safety, description and paths
        --json      machine-readable output
        --no-color  plain output (also when NO_COLOR is set or stdout is not a terminal)
      lint          check rule pack files, each alone and all together (overlaps between packs)
      test          lint one pack file, then list what it finds in the home folder and why other matches
                    are not listed; it never moves anything
        --home DIR  use DIR instead of the home folder
        --json      machine-readable output
        --no-color  plain output
      schema        print the JSON Schema of rule packs (rules/rule-pack.schema.json)

    Rule packs are JSON files in rules/packs/ that are compiled into fil; only bundled packs run in
    'fil list' and 'fil clean'. How to write one: rules/README.md.

    Exit status: 0 success, 1 lint errors (or a file that cannot be read), 2 usage error, 130 interrupted.
    """

/// The subcommands of `fil rules`, in help order.
let rulesSubcommands = ["list", "lint", "test", "schema"]

func runRules(_ arguments: [String]) async throws {
    var args = arguments
    guard let sub = args.first else { usageError("rules needs one of: \(rulesSubcommands.joined(separator: ", "))") }
    args.removeFirst()
    switch sub {
    case "list": runRulesList(args)
    case "lint": runRulesLint(args)
    case "test": try await runRulesTest(args)
    case "schema":
        var words = CommandLineWords(args)
        while let word = words.next() {
            switch word {
            case .option(let o): unknownOption(o, "rules schema")
            case .operand(let a): usageError("unexpected argument '\(a)' for 'fil rules schema'")
            }
        }
        print(PackSchema.text, terminator: "")
    default:
        usageError("unknown subcommand '\(sub)' for 'fil rules'")
    }
}

// MARK: list

/// One line of `fil rules list`: a built-in rule, a bundled pack, or a bundled file that did not validate.
struct RuleListing {
    let id: String
    let isPack: Bool
    let name: String?
    let pack: RulePack?
    let error: String?
}

/// Every rule in run order (chapter 11 §6); a bundled pack that did not validate sits where its id would run.
func ruleListings() -> [RuleListing] {
    func builtin(_ r: Rule) -> RuleListing {
        RuleListing(id: r.id, isPack: false, name: r.title, pack: nil, error: nil)
    }
    let packs = RulePacks.bundledFiles.map { b in
        let id = b.pack?.id ?? (b.file.hasSuffix(".json") ? String(b.file.dropLast(5)) : b.file)
        return RuleListing(id: id, isPack: true, name: b.pack?.name, pack: b.pack, error: b.error)
    }.sorted { $0.id < $1.id }
    return Rules.builtin[..<Rules.packSlot].map(builtin) + packs + Rules.builtin[Rules.packSlot...].map(builtin)
}

func runRulesList(_ arguments: [String]) {
    var args = CommandLineWords(arguments)
    var long = false, json = false, noColor = false
    while let word = args.next() {
        switch word {
        case .option("--long"): long = true
        case .option("--json"): json = true
        case .option("--no-color"): noColor = true
        case .option(let o): unknownOption(o, "rules list")
        case .operand(let a): usageError("unexpected argument '\(a)' for 'fil rules list'")
        }
    }
    let listings = ruleListings()
    if json {
        let rules: [[String: Any]] = listings.map { l in
            let entries: [[String: Any]] = (l.pack?.entries ?? []).map { e in
                [
                    "id": e.id, "title": e.title.en, "kind": e.kind.rawValue, "safety": e.safety.rawValue,
                    "paths": e.paths, "description": e.description?.en as Any? ?? NSNull(),
                ]
            }
            return [
                "id": l.id, "kind": l.isPack ? "pack" : "built-in", "name": l.name as Any? ?? NSNull(),
                "entries": entries, "maintainers": l.pack?.maintainers ?? [], "error": l.error as Any? ?? NSNull(),
            ]
        }
        try? printJSON(["rules": rules])
        return
    }
    UI.setup(noColor: noColor)
    print(UI.bold("Rules in run order"))
    let width = listings.map(\.id.count).max() ?? 0
    for l in listings {
        let head = "  " + UI.pad(l.id, width) + "  " + UI.pad(l.isPack ? "pack" : "built-in", 8) + "  "
        if let error = l.error {
            print(head + UI.red("invalid: \(error)"))
            continue
        }
        guard let pack = l.pack else {
            print(head + (l.name ?? ""))
            continue
        }
        let n = pack.entries.count
        print(
            head + pack.name
                + UI.dim(
                    " · \(n) entr\(n == 1 ? "y" : "ies") · " + pack.maintainers.map { "@" + $0 }.joined(separator: ", ")
                ))
        guard long else { continue }
        let entryWidth = pack.entries.map(\.id.count).max() ?? 0
        let kindWidth = pack.entries.map(\.kind.rawValue.count).max() ?? 0
        for e in pack.entries {
            print(
                "      " + UI.pad(e.id, entryWidth) + "  " + UI.pad(e.kind.rawValue, kindWidth) + "  "
                    + UI.safety(e.safety) + "  " + e.title.en)
            if let description = e.description { print("        " + description.en) }
            for p in e.paths { print(UI.dim("        " + p)) }
        }
    }
}

// MARK: lint

/// Reads and validates one file the way `fil rules lint` does; the finding when it cannot be read.
func lintFile(_ path: String) -> PackValidation {
    guard let data = FileManager.default.contents(atPath: path) else {
        var isDir: ObjCBool = false
        let why = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) ? "cannot read it" : "no such file"
        return PackValidation(pack: nil, findings: [PackFinding(.error, "$", isDir.boolValue ? "is a directory" : why)])
    }
    return PackValidator.validate(data: data, fileName: (path as NSString).lastPathComponent)
}

/// `<n> errors, <m> warnings in <k> files`, singular where it is one.
func lintSummary(errors: Int, warnings: Int, files: Int) -> String {
    func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
    return "\(count(errors, "error")), \(count(warnings, "warning")) in \(count(files, "file"))"
}

func runRulesLint(_ arguments: [String]) -> Never {
    var args = CommandLineWords(arguments)
    var files: [String] = []
    while let word = args.next() {
        switch word {
        case .option(let o): unknownOption(o, "rules lint")
        case .operand(let a): files.append(a)
        }
    }
    if files.isEmpty { usageError("rules lint needs at least one file") }
    var errors = 0, warnings = 0
    var valid: [(file: String, pack: RulePack)] = []
    for file in files {
        let v = lintFile(file)
        for f in v.findings { print("\(file): \(f)") }
        errors += v.errors.count
        warnings += v.warnings.count
        if let pack = v.pack { valid.append((file, pack)) }
    }
    // Overlaps and duplicate ids between the files given (chapter 11 §8.2 7).
    for (file, f) in PackValidator.validateTogether(valid) {
        print("\(file): \(f)")
        if f.severity == .error { errors += 1 } else { warnings += 1 }
    }
    print(lintSummary(errors: errors, warnings: warnings, files: files.count))
    exit(errors == 0 ? 0 : 1)
}

// MARK: test

func runRulesTest(_ arguments: [String]) async throws {
    var args = CommandLineWords(arguments)
    var givenHome = NSHomeDirectory()
    var json = false, noColor = false
    var files: [String] = []
    while let word = args.next() {
        switch word {
        case .option("--home"): givenHome = args.value(for: "--home")
        case .option("--json"): json = true
        case .option("--no-color"): noColor = true
        case .option(let o): unknownOption(o, "rules test")
        case .operand(let a): files.append(a)
        }
    }
    guard files.count == 1, let file = files.first else {
        usageError(files.isEmpty ? "rules test needs one pack file" : "rules test takes one pack file")
    }
    UI.setup(noColor: noColor)
    let lint = lintFile(file)
    func findingsJSON() -> [[String: Any]] {
        lint.findings.map { ["severity": $0.severity.rawValue, "path": $0.path, "message": $0.message] }
    }
    guard let pack = lint.pack else {
        if json {
            try printJSON([
                "file": file, "findings": findingsJSON(), "home": NSNull(), "candidates": [Any](),
                "notListed": [Any](),
            ])
        } else {
            for f in lint.findings { print("\(file): \(f)") }
            print(lintSummary(errors: lint.errors.count, warnings: lint.warnings.count, files: 1))
        }
        exit(1)
    }
    let home = try resolveDirectory(givenHome)
    // A listing writes nothing: no snapshot, no tool-paths.json, as a dry run of 'fil clean'.
    let loaded = try await loadHome(home, timings: false, writes: false)
    let result = await Cleanup.testPack(pack, home: home, tree: loaded.tree, tools: loaded.tools)
    if json {
        let misses: [[String: Any]] = result.misses.map {
            ["entry": $0.entry, "path": $0.path, "reason": $0.reason.description]
        }
        try printJSON([
            "file": file, "findings": findingsJSON(), "home": result.home,
            "candidates": result.candidates.map(candidateJSON), "notListed": misses,
        ])
        return
    }
    for f in lint.findings { print("\(file): \(f)") }
    if !lint.findings.isEmpty { print("") }
    print(UI.bold("Rule pack test") + "  " + pack.id + "  " + UI.tilde(result.home))
    if result.candidates.isEmpty {
        print("\n" + UI.bold(pack.name) + UI.dim("  no candidates · \(pack.id)\(packAttribution(pack))"))
    } else {
        let lines = sectionLines(
            pack.id, title: pack.name, explanation: pack.summary.en, pack: pack, result.candidates, expand: true)
        for line in lines { print(line) }
    }
    if !result.misses.isEmpty {
        print("\n" + UI.bold("Not listed"))
        let width = result.misses.map(\.entry.count).max() ?? 0
        for m in result.misses {
            print("  " + UI.pad(m.entry, width) + "  " + UI.tilde(m.path) + UI.dim("  \(m.reason)"))
        }
    }
    print("\n" + UI.dim("Nothing was moved; 'fil rules test' only lists."))
}
