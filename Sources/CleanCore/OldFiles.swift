import Foundation
import ScanCore

extension Rules {
    static let installerSuffixes = [".dmg", ".pkg", ".zip", ".xip"]
    /// Virtual machine and disk-image files are never candidates of `large-old-files` (owner decision).
    static let vmSuffixes = [".qcow2", ".vmdk", ".vdi", ".vhd", ".vhdx", ".utm", ".hdd"]
    static let installerAgeDays = 30
    static let largeOldAgeDays = 180
    static let largeOldMinBytes: Int64 = 500 << 20
    static let largeOldLimit = 200

    /// Large-file records with their path relative to home, without anything under `Library`, outside home, or
    /// below (or named like) a hidden entry.
    static func visibleRecords(_ tree: DiskTree, home: String) -> [(file: LargeFile, relative: String)] {
        var dirs: [Int32: String?] = [:]
        var out: [(file: LargeFile, relative: String)] = []
        for f in tree.largeFiles {
            let dir: String?
            if let known = dirs[f.dir] {
                dir = known
            } else {
                let p = tree.path(of: Int(f.dir))
                dir = p == home ? "" : p.hasPrefix(home + "/") ? String(p.dropFirst(home.count + 1)) : nil
                dirs[f.dir] = .some(dir)
            }
            guard let dir else { continue }
            let rel = dir.isEmpty ? f.name : dir + "/" + f.name
            if rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            if rel.hasPrefix("Library/") { continue }
            out.append((f, rel))
        }
        return out
    }

    /// Whole days from `time` (seconds since 1970) to `now`, rounded down.
    private static func days(from time: Int64, to now: Date) -> Int {
        Int((now.timeIntervalSince1970 - Double(time)) / 86_400)
    }

    /// `old-installers` (chapter 04 §12.7): disk images, installer packages and archives in `~/Downloads` added
    /// more than 30 days ago. The age is the time the file arrived in its folder; reading never changes it.
    static func oldInstallers(_ ctx: RuleContext, now: Date = Date()) -> [Candidate] {
        let records = visibleRecords(ctx.tree, home: ctx.home).filter { f, rel in
            guard rel.hasPrefix("Downloads/"), f.added > 0 else { return false }
            let name = f.name.lowercased()
            return installerSuffixes.contains { name.hasSuffix($0) } && days(from: f.added, to: now) > installerAgeDays
        }
        return records.sorted { $0.file.alloc > $1.file.alloc }.compactMap { f, _ in
            ctx.makeFile(
                rule: "old-installers", largeFile: f, safety: .review,
                note: .installer(daysSinceAdded: days(from: f.added, to: now)))
        }
    }

    /// `large-old-files` (chapter 04 §12.7): files of at least `minBytes` that no timestamp shows as touched for
    /// more than 180 days. The age uses `max(modified, added, accessed)`. The access time is only a hint (macOS
    /// updates it lazily, and a read leaves no file-system event, so an incremental update can keep an older value
    /// than the real one), so the number is approximate and the rule is `review`.
    static func largeOldFiles(
        _ ctx: RuleContext, now: Date = Date(), minBytes: Int64 = largeOldMinBytes, limit: Int = largeOldLimit
    ) -> [Candidate] {
        func lastTouch(_ f: LargeFile) -> Int64 { max(f.modified, f.added, f.accessed) }
        let records = visibleRecords(ctx.tree, home: ctx.home).filter { f, _ in
            let name = f.name.lowercased()
            return f.alloc >= minBytes && lastTouch(f) > 0 && f.links == 1 && !f.sharesAllBlocks
                && !vmSuffixes.contains { name.hasSuffix($0) } && days(from: lastTouch(f), to: now) > largeOldAgeDays
        }
        var out: [Candidate] = []
        for (f, _) in records.sorted(by: { $0.file.alloc > $1.file.alloc }) {
            guard out.count < limit else { break }
            if let c = ctx.makeFile(
                rule: "large-old-files", largeFile: f, safety: .review,
                note: .largeOld(daysUntouched: days(from: lastTouch(f), to: now)))
            {
                out.append(c)
            }
        }
        return out
    }
}
