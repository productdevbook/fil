import CleanCore
import Darwin
import Foundation
import MapCore
import ScanCore

/// A confirmed selection split into what goes to the Trash and what a tool's own command removes for good
/// (09 §9.3). Info-only candidates never enter a plan.
public struct RemovalPlan: Sendable {
    public struct Command: Sendable, Identifiable {
        public let candidate: Candidate
        /// The argv joined by spaces, as the dry run of `fil clean` prints it.
        public let line: String
        public var id: String { candidate.id }
    }

    /// Everything `Cleanup.executeReporting` is given, in list order.
    public let items: [Candidate]
    public let trash: [Candidate]
    public let commands: [Command]

    public init(selected: [Candidate]) {
        var items: [Candidate] = []
        var trash: [Candidate] = []
        var commands: [Command] = []
        for c in selected {
            switch c.removal {
            case .none: continue
            case .trash: trash.append(c)
            case .command(let argv): commands.append(Command(candidate: c, line: argv.joined(separator: " ")))
            }
            items.append(c)
        }
        self.items = items
        self.trash = trash
        self.commands = commands
    }

    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    public var trashBytes: Int64 { trash.reduce(0) { $0 + $1.bytes } }
    public var commandBytes: Int64 { commands.reduce(0) { $0 + $1.candidate.bytes } }
    public var isEmpty: Bool { items.isEmpty }
}

/// Folders picked on the map or in the list, as candidates for `Cleanup.execute` (09 §8.1).
public enum MapRemoval {
    /// The first refused folder of `ids`, with the path to name it by; nil when all may be moved.
    public static func refusal(
        of ids: some Sequence<Int32>, in view: TreeView, shown: Int32, home: String
    ) -> (path: String, refusal: TrashGuard.Refusal)? {
        let crumbs = view.ancestry(of: shown).map { view.path(of: $0) }
        for id in ids.sorted() {
            guard view.contains(id) else { return (view.path(of: 0), .unknownIdentity) }
            let path = view.path(of: id)
            if let why = TrashGuard.check(path: path, fileID: view.fileID(of: id), home: home, breadcrumb: crumbs) {
                return (path, why)
            }
        }
        return nil
    }

    /// Folders selected inside another selected folder are dropped; the rest become `ruleId: "map"` candidates,
    /// largest first. The device is the home folder's: `Cleanup.execute` compares it with what it finds, so a
    /// folder on another device fails there as `pathChanged`.
    public static func candidates(
        for ids: some Sequence<Int32>, in view: TreeView, home: String, mode: MapSizeMode
    ) -> [Candidate] {
        let set = Set(ids)
        var st = stat()
        let dev: dev_t = stat(home, &st) == 0 ? st.st_dev : view.rootDev
        let kept = set.filter { id in
            view.contains(id) && id != 0 && !view.ancestry(of: id).dropLast().contains(where: set.contains)
        }
        return kept.sorted { view.total(of: $0, mode: mode) > view.total(of: $1, mode: mode) }.map { id in
            let path = view.path(of: id)
            let rel = PathBytes.relative(path, to: home).map(String.init) ?? path
            return Candidate(
                id: "map:" + rel, ruleId: "map", path: path, bytes: view.total(of: id, mode: mode), safety: .review,
                removal: .trash, fileID: FileID(dev: dev, ino: ino_t(view.fileID(of: id))))
        }
    }
}
