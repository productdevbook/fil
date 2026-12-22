import CleanCore

/// One line of a rule's list: a candidate, or a project group with its members (chapter 04 §12.12).
public enum CleanupRow: Sendable, Identifiable {
    case item(Candidate)
    case project(CandidateGroup, [Candidate])

    public var id: String {
        switch self {
        case .item(let c): c.id
        case .project(let g, _): g.id
        }
    }
}

/// The candidates of one rule inside one safety section (09 §9.2).
public struct CleanupGroup: Sendable, Identifiable {
    public let rule: Rule?
    public let ruleId: String
    public let items: [Candidate]
    public var id: String { "\(items.first?.safety.rawValue ?? "")/\(ruleId)" }
    /// `items` in their order, each project group's members gathered into one `.project` row.
    public var rows: [CleanupRow] {
        Cleanup.grouped(items).map { entry in
            if let g = entry.group { return .project(g, entry.members) }
            return .item(entry.members[0])
        }
    }
    public var title: String { rule?.title ?? ruleId }
    public var explanation: String { rule?.explanation ?? "" }
    public var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

public struct CleanupSection: Sendable, Identifiable {
    public let safety: Safety
    public let groups: [CleanupGroup]
    public var id: Safety { safety }
    public var bytes: Int64 { groups.reduce(0) { $0 + $1.bytes } }
}

public enum CleanupList {
    /// Sections in `Safety` order, groups in `Rules.all` order, items as given (largest first from `Cleanup.scan`).
    /// Candidates of unknown rules (the map's own) never belong here.
    public static func sections(_ candidates: [Candidate]) -> [CleanupSection] {
        [Safety.safe, .review, .careful].compactMap { safety in
            let groups: [CleanupGroup] = Rules.all.compactMap { rule in
                let items = candidates.filter { $0.safety == safety && $0.ruleId == rule.id }
                return items.isEmpty ? nil : CleanupGroup(rule: rule, ruleId: rule.id, items: items)
            }
            return groups.isEmpty ? nil : CleanupSection(safety: safety, groups: groups)
        }
    }
}

extension CleanupGroup {
    /// The rule pack whose rule this group is (chapter 11 §10); nil for a built-in rule.
    public var pack: RulePack? { rule?.pack }
}

/// Text of rule packs in the app's language (chapter 11 §10, D48). A pack brings its own English and, optionally,
/// Turkish text; kind labels and the caption come from the String Catalog by the keys given here.
public enum PackWords {
    /// Turkish when the app runs in Turkish and the pack has it, else English. `language` is the app's language
    /// (`Bundle.preferredLocalizations.first`), e.g. `tr` or `en`.
    public static func text(_ t: PackText, language: String) -> String {
        language.lowercased().hasPrefix("tr") ? (t.tr ?? t.en) : t.en
    }

    /// `@a, @b`: the maintainers for the caption "Rule pack by %@".
    public static func maintainers(_ pack: RulePack) -> String {
        pack.maintainers.map { "@" + $0 }.joined(separator: ", ")
    }

    /// The pack's summary for a group header; nil for a built-in rule.
    public static func summary(_ group: CleanupGroup, language: String) -> String? {
        group.pack.map { text($0.summary, language: language) }
    }

    /// The entry a pack candidate comes from, among the bundled packs; nil for a built-in rule's candidate.
    public static func entry(of c: Candidate) -> PackEntry? {
        guard let source = c.pack else { return nil }
        return Rules.all.first { $0.id == source.id }?.pack?.entries.first { $0.id == source.entry }
    }

    /// The localized title of a pack candidate's entry; nil for a built-in rule's candidate. Falls back to the
    /// English title the candidate carries.
    public static func entryTitle(_ c: Candidate, language: String) -> String? {
        guard let source = c.pack else { return nil }
        return entry(of: c).map { text($0.title, language: language) } ?? source.title
    }

    /// The entry's description, for the row's help (chapter 11 §2.4): what to know before cleaning it. Nil when the
    /// entry has none and for a built-in rule's candidate.
    public static func entryDescription(_ c: Candidate, language: String) -> String? {
        entry(of: c)?.description.map { text($0, language: language) }
    }

    /// The first caption line of a pack candidate's row: the note when one applies (`app is running` replaces the
    /// title), else the entry title. Nil for a built-in rule's candidate, whose note is shown as before.
    public static func rowLabel(_ c: Candidate, note: (CandidateNote) -> String, language: String) -> String? {
        guard c.pack != nil else { return nil }
        return c.note.map(note) ?? entryTitle(c, language: language)
    }

    /// The String Catalog key of a kind's label; `PackKind.label` is its English.
    public static func kindKey(_ kind: PackKind) -> String { "pack.kind.\(kind.rawValue)" }
}
