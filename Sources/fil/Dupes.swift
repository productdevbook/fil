import CleanCore
import Foundation
import ScanCore

// fil dupes [<id>...] [--home DIR] [--yes] [--json] [--timings] [--no-color]
// Chapter 05 §11; the search itself is chapter 04 §12.10.

let dupesHelp = """
    Usage: fil dupes [<id>...] [--home DIR] [--yes] [--json] [--timings] [--no-color]

      --home DIR   use DIR instead of the home folder
      --yes        move the named copies to the Trash (default: dry run)
      --json       machine-readable output
      --timings    phase timings on stderr
      --no-color   plain output (also when NO_COLOR is set or stdout is not a terminal)

    Finds files of at least 50 MiB with the same content and reads them completely to compare them. Without an id it only
    lists. An id is a file id, a group id (every copy that is offered) or 'duplicates' (every copy offered in every group).
    One copy of each group always stays; name the kept one to keep another instead.

    Exit status: 0 success, 1 error (nothing matches, or no copy would stay), 2 usage error, 3 one or more items failed,
    130 interrupted.
    """

private let noDuplicates = "No duplicate files of 50 MB or more."

/// `duplicates`, a file id (`duplicates:<path>`) or a group id (`duplicates#<digest>`).
func isDuplicatesSelector(_ s: String) -> Bool {
    s == Duplicates.ruleId || duplicatePath(s) != nil || PathBytes.suffix(of: s, after: Duplicates.ruleId + "#") != nil
}

/// The path relative to home in a file id; nil for anything else.
private func duplicatePath(_ id: String) -> Substring? { PathBytes.suffix(of: id, after: Duplicates.ruleId + ":") }

func runDupes(_ arguments: [String]) async throws {
    var args = CommandLineWords(arguments)
    var givenHome = NSHomeDirectory()
    var yes = false, json = false, timings = false, noColor = false
    var selectors: [String] = []
    while let word = args.next() {
        switch word {
        case .option("--home"): givenHome = args.value(for: "--home")
        case .option("--yes"): yes = true
        case .option("--json"): json = true
        case .option("--timings"): timings = true
        case .option("--no-color"): noColor = true
        case .option(let o): unknownOption(o, "dupes")
        case .operand(let a): selectors.append(a)
        }
    }
    if yes && selectors.isEmpty { usageError("dupes --yes needs at least one id") }
    UI.setup(noColor: noColor)
    let home = try resolveDirectory(givenHome)
    // Known without reading anything.
    if let other = selectors.first(where: { !isDuplicatesSelector($0) }) { throw Cleanup.NoMatch(selector: other) }

    // A dry run writes nothing, as for `fil clean`; a listing saves the snapshot, as `fil list`.
    let loaded = try await loadHome(home, timings: timings, writes: selectors.isEmpty || yes)
    var t = loaded.clock.now
    let scan = await Cleanup.scan(home: home, tree: loaded.tree, simulators: loaded.tools)
    loaded.phase("rules total", t, "")

    let interrupt = ScanInterrupt()
    t = loaded.clock.now
    let onlyFiles = !selectors.isEmpty && selectors.allSatisfy { duplicatePath($0) != nil }
    let plan = Duplicates.plan(
        tree: loaded.tree, home: scan.home, listed: scan.candidates, onlySizesOf: onlyFiles ? Set(selectors) : nil)
    loaded.phase("plan", t, "  (\(plan.files) files, \(human(plan.bytes)))")
    t = loaded.clock.now
    let progress = DuplicateProgress()
    let spinner = Progress {
        let total = progress.totalFiles
        guard total > 0 else { return "Comparing" }
        return "Comparing \(progress.files) of \(total) files · \(humanPart(progress.bytes, of: progress.totalBytes))"
    }
    spinner.start()
    let result: Duplicates.Result
    do {
        result = try await compareOnThread(plan, progress: progress, cancel: interrupt.token)
    } catch is CancellationError {
        exitInterrupted(spinner, "interrupted while comparing; nothing was moved")
    }
    spinner.finish()
    #if DEBUG
        Sigint.sendTest("sigint-compared")
    #endif
    // A Ctrl-C after the last read still ends the run here: nothing may move after it.
    interrupt.finish()
    if interrupt.token.isCancelled { exitInterrupted(nil, "interrupted while comparing; nothing was moved") }
    loaded.phase("compare", t, "  (\(result.filesRead) files, \(human(result.bytesRead)) read in full)")
    loaded.phase("total", loaded.start, "")

    if !selectors.isEmpty {
        let chosen = try chosenDuplicates(selectors, in: result, home: scan.home)
        // Only 'duplicates' may choose nothing.
        if chosen.isEmpty && !json { print(noDuplicates); return }
        try await cleanChosen(chosen, leftOut: [], home: scan.home, yes: yes, json: json)
    } else if json {
        try printJSON(dupesJSON(result, plan: plan, home: scan.home))
    } else {
        for line in dupesLines(result, home: scan.home) { print(line) }
    }
}

/// `Duplicates.compare` blocks until the files are read, so it gets a thread of its own.
private func compareOnThread(
    _ plan: Duplicates.Plan, progress: DuplicateProgress, cancel: CancelToken
) async throws -> Duplicates.Result {
    try await withCheckedThrowingContinuation { continuation in
        Thread {
            continuation.resume(
                with: Result { try Duplicates.compare(plan, progress: progress, cancel: cancel) })
        }.start()
    }
}

/// The candidates the selectors name, in their order. Throws when one matches nothing or names a file that cannot be
/// moved, and when a group would keep no copy; then nothing may be moved at all.
private func chosenDuplicates(
    _ selectors: [String], in result: Duplicates.Result, home: String
) throws -> [Candidate] {
    var ids: [String] = []
    for s in selectors {
        if s == Duplicates.ruleId {
            ids += result.groups.flatMap(\.offered).map(\.id)
        } else if let group = result.groups.first(where: { $0.id == s }) {
            ids += group.offered.map(\.id)
        } else {
            if let why = whyNotMovable(s, in: result, home: home) {
                throw CLIError(description: "\(s) cannot be moved: \(why)")
            }
            guard let file = result.groups.lazy.flatMap(\.files).first(where: { $0.id == s }) else {
                throw Cleanup.NoMatch(selector: s)
            }
            ids.append(file.id)
        }
    }
    let named = Set(ids)
    var byID: [String: Candidate] = [:]
    for group in result.groups {
        guard let candidates = group.candidates(moving: named) else {
            throw CLIError(description: "at least one copy has to stay: \(group.id)")
        }
        for c in candidates { byID[c.id] = c }
    }
    return ids.compactMap { byID.removeValue(forKey: $0) }
}

/// Why the file with this id cannot be moved; nil when it can, or when nothing is known about it.
private func whyNotMovable(_ id: String, in result: Duplicates.Result, home: String) -> String? {
    guard let relative = duplicatePath(id) else { return nil }
    let path = home + "/" + relative
    for f in result.groups.lazy.flatMap(\.files) {
        if f.id == id { return f.stays.map(staysText) }
        // Another hard link or a full clone of a file of the group.
        if f.alsoAt.contains(path) { return staysText(f.stays == .hardLink ? .hardLink : .sharesData) }
    }
    return result.skipped.first { $0.path == path }.map { "not compared (\(skippedText($0.why)))" }
}

private func staysText(_ s: DuplicateFile.Stays) -> String {
    switch s {
    case .sharesData: "shares its data"
    case .hardLink: "hard link"
    case .inRepository: "in a git repository"
    case .inUse: "in use"
    }
}

private func skippedText(_ r: Duplicates.Skipped.Reason) -> String {
    switch r {
    case .changed: "changed"
    case .unreadable: "unreadable"
    case .cloudOnly: "in the cloud only"
    }
}

/// The listing (chapter 05 §11.3).
private func dupesLines(_ result: Duplicates.Result, home: String) -> [String] {
    var out: [String] = []
    if result.groups.isEmpty {
        out.append(noDuplicates)
    } else {
        let bytes = result.groups.flatMap(\.offered).reduce(Int64(0)) { $0 + $1.bytes }
        let n = result.groups.count
        out.append(UI.bold("Duplicate files") + "  " + UI.tilde(home))
        out.append("  " + UI.bold("\(human(bytes)) can be freed") + UI.dim("  \(n) group\(n == 1 ? "" : "s")"))
        for g in result.groups {
            out.append("")
            out.append(
                "  " + UI.bold("\(human(g.size)) each") + "  \(g.files.count) copies" + UI.dim("  id \(g.id)"))
            let width = g.files.map { UI.tilde($0.path).count }.max() ?? 0
            for (i, f) in g.files.enumerated() {
                let path = UI.tilde(f.path)
                if let stays = f.stays {
                    out.append("      stays   " + UI.pad(path, width) + UI.dim("  \(staysText(stays))"))
                } else if i == 0 {
                    out.append("      kept    " + path)
                } else {
                    out.append("   " + UI.lpad(human(f.bytes), 9) + "  " + UI.pad(path, width) + UI.dim("  id \(f.id)"))
                }
            }
        }
        out.append("")
    }
    if !result.skipped.isEmpty {
        let n = result.skipped.count
        let found = Set(result.skipped.map { skippedText($0.why) })
        let reasons = ["changed", "unreadable", "in the cloud only"].filter(found.contains).joined(separator: " or ")
        out.append(UI.yellow("Not compared: \(n) file\(n == 1 ? "" : "s") (\(reasons)); see --json."))
    }
    if !result.groups.isEmpty { out.append(UI.dim("Move copies to the Trash with: fil dupes <id> --yes")) }
    return out
}

/// The `--json` document of a listing (chapter 05 §11.3). Keys are only ever added.
private func dupesJSON(_ result: Duplicates.Result, plan: Duplicates.Plan, home: String) -> [String: Any] {
    let groups: [[String: Any]] = result.groups.map { g in
        let files: [[String: Any]] = g.files.map { f in
            [
                "id": f.id, "path": f.path, "bytes": f.bytes, "added": f.added,
                "stays": f.stays?.rawValue as Any? ?? NSNull(), "alsoAt": f.alsoAt,
            ]
        }
        return [
            "id": g.id, "sha256": g.sha256, "size": g.size,
            "bytes": g.offered.reduce(Int64(0)) { $0 + $1.bytes }, "kept": g.files[0].id, "files": files,
        ]
    }
    let skipped: [[String: Any]] = result.skipped.map { s in
        let reason: String
        switch s.why {
        case .changed: reason = "changed"
        case .unreadable: reason = "unreadable"
        case .cloudOnly: reason = "cloudOnly"
        }
        return ["path": s.path, "reason": reason]
    }
    return [
        "home": home, "compared": ["files": plan.files, "bytes": plan.bytes], "groups": groups, "skipped": skipped,
    ]
}
