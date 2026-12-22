import CleanCore
import Foundation

// The human output of `fil list`, `fil clean` and `fil dupes <id>...` as lines (chapter 05 §5.3, §6.2, §6.3). Nothing
// here prints or asks the system anything, so a test can pass any candidates and outcomes.

/// How a candidate goes: `trash`, the command's argv, or `info only`. The `removal` value of `--json`.
func removalText(_ r: Removal) -> String {
    switch r {
    case .trash: return "trash"
    case .command(let argv): return argv.joined(separator: " ")
    case .none: return "info only"
    }
}

/// A command as it would be typed: an argument with a space or a character the shell reads is quoted (chapter 04 §9).
/// Only for people; commands run from their argv, never through a shell.
func shownCommand(_ argv: [String]) -> String {
    argv.map { arg in
        let plain = !arg.isEmpty && !arg.contains { $0.isWhitespace || "'\"\\$`;&|<>()*?[]#~".contains($0) }
        return plain ? arg : shQuote(arg)
    }.joined(separator: " ")
}

/// The removal in a row of `fil list`: a command says that it is permanent.
private func listRemoval(_ r: Removal) -> String {
    if case .command(let argv) = r { return "runs: \(shownCommand(argv)) (permanent)" }
    return removalText(r)
}

/// The last line of `fil list`.
var listFooter: String {
    UI.dim("Preview with: fil clean <id|rule>   Clean with: fil clean <id|rule> --yes")
}

private func sum(_ items: [Candidate]) -> Int64 { items.reduce(0) { $0 + $1.bytes } }

/// One rule's section of `fil list`: the header with size, count, rule id and (for a pack) its maintainers, the
/// explanation, then each item and its id. Empty when the rule has no candidates.
func sectionLines(
    _ id: String, title: String, explanation: String, pack: RulePack?, _ candidates: [Candidate], expand: Bool
) -> [String] {
    let items = candidates.filter { $0.ruleId == id }
    guard !items.isEmpty else { return [] }
    let under = "  " + String(repeating: " ", count: 9) + "  "
    func rows(_ c: Candidate, indent: String) -> [String] {
        // A pack item shows its entry title unless a note applies (chapter 11 §7.1).
        let note = c.note.map { UI.dim("  (\($0))") } ?? c.pack.map { UI.dim("  \($0.title)") } ?? ""
        return [
            indent + "  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + UI.tilde(c.path) + note,
            UI.dim(indent + under + "id \(c.id) -> \(listRemoval(c.removal))"),
        ]
    }
    let entries = Cleanup.grouped(items)
    let folders = entries.contains { $0.group != nil } ? " · \(items.count) folders" : ""
    var out = [
        "",
        UI.bold(title) + "  " + UI.bold(human(sum(items)))
            + UI.dim(
                "  \(entries.count) item\(entries.count == 1 ? "" : "s")\(folders) · \(id)\(packAttribution(pack))"),
        UI.dim("  " + explanation),
    ]
    for entry in entries {
        if let g = entry.group {
            out.append(
                "  " + UI.lpad(human(sum(entry.members)), 9) + "  " + UI.safety(.review) + "  "
                    + g.title(folders: entry.members.count)
                    + UI.dim("  (project untouched \(g.daysSinceChange) days)"))
            out.append(UI.dim(under + "id \(g.id) -> trash"))
            if expand { for c in entry.members { out += rows(c, indent: "  ") } }
        } else if let c = entry.members.first {
            out += rows(c, indent: "")
        }
    }
    return out
}

/// `fil clean <id|rule>...` without `--yes` (chapter 05 §6.2).
func dryRunLines(_ chosen: [Candidate], leftOut: [Candidate], home: String) -> [String] {
    var out = [UI.bold("Would clean") + "  " + UI.tilde(home)]
    func row(_ c: Candidate, indent: String) -> String {
        let target: String
        switch c.removal {
        case .trash: target = "Trash"
        case .command(let argv): target = "would run: " + shownCommand(argv)
        case .none: target = "info only"
        }
        return indent + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + c.id
            + UI.dim("  -> \(target)")
    }
    // Members chosen through a group (its id or its rule) come under one line.
    for entry in Cleanup.grouped(chosen) {
        if let g = entry.group, entry.members.count >= 2 {
            out.append("  " + UI.bold(g.title(folders: entry.members.count)) + "  " + human(sum(entry.members)))
            out += entry.members.map { row($0, indent: "    ") }
        } else {
            out += entry.members.map { row($0, indent: "  ") }
        }
    }
    for c in leftOut where !chosen.contains(where: { $0.id == c.id }) {
        out.append(
            "  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + c.id
                + UI.dim("  not selected, name its id to remove"))
    }
    let trash = chosen.filter { $0.removal == .trash }
    let commands = chosen.filter { if case .command = $0.removal { true } else { false } }
    out.append("")
    if !trash.isEmpty {
        out.append(
            UI.bold("Would move \(human(sum(trash))) to the Trash") + "; space is freed once the Trash is emptied.")
    }
    if !commands.isEmpty {
        out.append(
            UI.yellow(
                "Would remove \(human(sum(commands))) permanently with the tools' own commands; this cannot be undone from the Trash."
            ))
    }
    if trash.isEmpty && commands.isEmpty { out.append("Nothing to clean among the selected items.") }
    out.append(UI.yellow("Dry run, nothing changed; add --yes to do it."))
    return out
}

/// What `fil clean --yes` did (chapter 05 §6.3); the caller adds the last line about an interrupt or failures.
func outcomeLines(
    _ executed: [(Candidate, Cleanup.Outcome)], chosen: [Candidate], leftOut: [Candidate]
) -> [String] {
    var out: [String] = []
    var moved: Int64 = 0
    var removed: Int64 = 0
    var movedCount = 0, removedCount = 0
    // Members chosen together through a group print one summary line, then only their failures.
    var chosenPerGroup: [String: Int] = [:]
    var movedPerGroup: [String: Int] = [:]
    for c in chosen { if let g = c.group { chosenPerGroup[g.id, default: 0] += 1 } }
    for (c, outcome) in executed {
        guard let g = c.group else { continue }
        switch outcome {
        case .trashed, .commandRan, .commandShared: movedPerGroup[g.id, default: 0] += 1
        default: break
        }
    }
    func done(_ c: Candidate, _ detail: String) -> String {
        "  " + UI.green("✓") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)" + UI.dim("  " + detail)
    }
    var summarized: Set<String> = []
    for (c, outcome) in executed {
        let grouped = c.group.map { (chosenPerGroup[$0.id] ?? 0) >= 2 } ?? false
        if grouped, let g = c.group, summarized.insert(g.id).inserted {
            let k = movedPerGroup[g.id] ?? 0
            let bytes = executed.filter { $0.0.group?.id == g.id }.reduce(Int64(0)) {
                if case .failed = $1.1 { return $0 }
                return $0 + $1.0.bytes
            }
            out.append(
                "  " + (k > 0 ? UI.green("✓") : UI.red("✗")) + " " + UI.lpad(human(bytes), 9) + "  \(g.label) · "
                    + "\(g.kind.displayName): moved \(k) of \(chosenPerGroup[g.id] ?? 0) folders")
        }
        switch outcome {
        case .trashed(let url):
            moved += c.bytes
            movedCount += 1
            if !grouped { out.append(done(c, "-> \(url.path)")) }
        case .commandRan:
            removed += c.bytes
            removedCount += 1
            let shown: String
            if case .command(let argv) = c.removal { shown = shownCommand(argv) } else { shown = "command" }
            out.append(done(c, "ran: \(shown) (permanent)"))
        case .commandShared:
            removed += c.bytes
            removedCount += 1
            out.append(done(c, "done by the same command"))
        case .nothingToDo:
            out.append(
                "  " + UI.dim("-") + " " + UI.lpad("", 9) + "  \(c.id)"
                    + UI.dim("  nothing to do\(c.note.map { " (\($0))" } ?? "")"))
        case .failed(let why):
            out.append(
                (grouped ? "    " : "  ") + UI.red("✗") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)"
                    + UI.red("  failed: \(why.description)"))
        }
    }
    if movedCount + removedCount == 0 {
        out.append(
            chosen.isEmpty ? "Nothing was cleaned: no safe or review items matched." : "Nothing was cleaned.")
    } else {
        out.append("")
        if movedCount > 0 {
            out.append(
                UI.bold("Moved \(human(moved)) to the Trash")
                    + " (\(movedCount) item\(movedCount == 1 ? "" : "s")). Space is freed when you empty the Trash.")
        }
        if removedCount > 0 {
            out.append(
                UI.bold("Removed \(human(removed)) permanently")
                    + " with the tools' own commands (\(removedCount) item\(removedCount == 1 ? "" : "s")).")
        }
    }
    let skippedCareful = leftOut.filter { c in !chosen.contains(where: { $0.id == c.id }) }
    if !skippedCareful.isEmpty {
        out.append("Left out \(skippedCareful.count) careful item(s); name a candidate id to remove it:")
        for c in skippedCareful {
            out.append("  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  \(c.id)")
        }
    }
    return out
}
