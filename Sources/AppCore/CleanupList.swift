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
