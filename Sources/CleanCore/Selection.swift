import Foundation

/// What the group checkbox of a rule shows.
public enum GroupSelectionState: Sendable, Equatable {
    case on, off, mixed
    /// A click could change nothing: only info-only items, or only careful items and none of them checked.
    case unavailable
}

/// The Cleanup screen's selection rules, free of any UI:
///
/// - a candidate the user never touched is checked while it is `safe`, and only then: it clears itself when its app
///   starts and it becomes `review`;
/// - the user's own choice wins and is remembered, also while the candidate is missing from the list (a stopped
///   refresh); a choice "on" made below `careful` ends when the candidate becomes `careful`;
/// - info-only candidates (the Trash) can never be selected;
/// - a `careful` candidate is never selected in bulk, and selecting it on its own needs explicit confirmation;
/// - the group checkbox selects the group's actionable, non-careful items, or clears the whole group.
public struct CleanupSelection: Sendable, Equatable {
    public private(set) var ids: Set<String> = []
    /// What the user decided, by candidate id, with the safety the candidate had when it was last seen.
    private var choices: [String: Choice] = [:]

    private struct Choice: Sendable, Equatable {
        var on: Bool
        var safety: Safety
    }

    public init() {}

    /// Result of asking to select a candidate.
    public enum Request: Sendable, Equatable {
        /// The change was made.
        case applied
        /// A careful candidate: nothing changed; call again with `confirmed: true` after the user agreed.
        case needsConfirmation
        /// The candidate cannot be acted on; nothing changed.
        case ignored
    }

    public func isSelected(_ id: String) -> Bool { ids.contains(id) }

    /// Brings the selection in line with a new candidate list: for every actionable candidate the user's choice if
    /// there is one, otherwise checked when `safe`. Ids that are not in the list are not selected.
    public mutating func update(candidates: [Candidate]) {
        ids = []
        for c in candidates where c.isActionable {
            if var choice = choices[c.id] {
                // Careful data is only taken after a confirmation given for careful data.
                let needsConfirmation = choice.on && c.safety == .careful && choice.safety < .careful
                choice.safety = c.safety
                choices[c.id] = needsConfirmation ? nil : choice
            }
            if choices[c.id]?.on ?? (c.safety == .safe) { ids.insert(c.id) }
        }
    }

    /// Forgets the user's choice for an item that was cleaned: what a tool creates there later is new data, checked
    /// only when it is `safe`. The current selection does not change.
    public mutating func forgetChoice(_ id: String) { choices[id] = nil }

    private mutating func choose(_ c: Candidate, _ on: Bool) {
        choices[c.id] = Choice(on: on, safety: c.safety)
        if on { ids.insert(c.id) } else { ids.remove(c.id) }
    }

    /// Checks or unchecks one candidate. Unchecking always works; checking a careful one needs `confirmed`.
    @discardableResult
    public mutating func set(_ c: Candidate, to on: Bool, confirmed: Bool = false) -> Request {
        guard on else {
            choose(c, false)
            return .applied
        }
        guard c.isActionable else { return .ignored }
        if c.safety == .careful && !confirmed { return .needsConfirmation }
        choose(c, true)
        return .applied
    }

    // MARK: Groups

    /// The items the group checkbox controls: careful ones are only ever checked one by one.
    static func bulk(_ group: [Candidate]) -> [Candidate] {
        group.filter { $0.isActionable && $0.safety != .careful }
    }

    public func state(of group: [Candidate]) -> GroupSelectionState {
        let items = group.filter(\.isActionable)
        guard !items.isEmpty else { return .unavailable }
        let n = items.filter { ids.contains($0.id) }.count
        if n == 0 { return Self.bulk(group).isEmpty ? .unavailable : .off }
        return n == items.count ? .on : .mixed
    }

    /// Group checkbox click: when every bulk item is checked, clear the whole group (careful items too);
    /// otherwise check the bulk items. Careful items are never checked this way, so a group of only careful items can
    /// only be cleared.
    public mutating func toggleGroup(_ group: [Candidate]) {
        let items = Self.bulk(group)
        if items.allSatisfy({ ids.contains($0.id) }) {
            for c in group where ids.contains(c.id) { choose(c, false) }
        } else {
            for c in items where !ids.contains(c.id) { choose(c, true) }
        }
    }

    // MARK: Totals

    /// The selected candidates of `candidates`, in their order.
    public func selected(in candidates: [Candidate]) -> [Candidate] {
        candidates.filter { ids.contains($0.id) }
    }

    public func totalBytes(in candidates: [Candidate]) -> Int64 {
        selected(in: candidates).reduce(0) { $0 + $1.bytes }
    }
}
