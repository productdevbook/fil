import Foundation

/// What the data of a rule pack entry is (chapter 11 §2.6). Its floor is the least strict safety a pack may give it.
public enum PackKind: String, Sendable, CaseIterable {
    case cache
    case logs
    case crashReports = "crash-reports"
    case temp
    case updateDownloads = "update-downloads"
    case webOfflineData = "web-offline-data"
    case packageCache = "package-cache"
    case buildOutput = "build-output"
    case oldVersions = "old-versions"
    case models
    case offlineMedia = "offline-media"
    case installers

    public var floor: Safety {
        switch self {
        case .cache, .logs, .crashReports, .temp, .updateDownloads: .safe
        case .webOfflineData, .packageCache, .buildOutput, .oldVersions, .models, .offlineMedia, .installers: .review
        }
    }

    /// English label; the app takes `pack.kind.<raw value>` from its String Catalog.
    public var label: String {
        switch self {
        case .cache: "Cache"
        case .logs: "Logs"
        case .crashReports: "Crash reports"
        case .temp: "Temporary files"
        case .updateDownloads: "Downloaded updates"
        case .webOfflineData: "Offline web data"
        case .packageCache: "Package cache"
        case .buildOutput: "Build output"
        case .oldVersions: "Old versions"
        case .models: "Downloaded models"
        case .offlineMedia: "Offline media"
        case .installers: "Installers"
        }
    }

    /// Whether a denied folder name (`Rules.deniedComponentNames`) below a matched folder refuses it (chapter 11
    /// §4.2 2). Package and model caches hold third-party files under names their authors chose (an npm package
    /// `cookies`, a crate's `extensions` folder); sign-ins and profile data do not hide in them, so only the matched
    /// path itself and the pattern are held to the names. `.git`, `.ssh`, `.gnupg` and packages below refuse every
    /// kind.
    var refusesDeniedNamesBelow: Bool { self != .packageCache && self != .models }

    /// Kinds whose pattern may end in a component that is only `*` (chapter 11 §3.1).
    var allowsBareStar: Bool { self == .logs || self == .crashReports || self == .oldVersions }
    /// Kinds an entry with `match: file` may have (chapter 11 §2.4).
    var allowsFileMatch: Bool { self == .installers || self == .models || self == .offlineMedia }
}

/// Folder (default) or a file of the large-file table.
public enum PackMatch: String, Sendable, CaseIterable {
    case folder, file
}

/// Who makes the data again (chapter 11 §2.4). `download` caps safety at `review`.
public enum PackRegenerator: String, Sendable, CaseIterable {
    case app, tool, download
}

/// What happens while the pack's app runs (chapter 11 §2.5).
public enum PackAppRunning: String, Sendable, CaseIterable {
    case review, skip
}

/// English text, Turkish optional; the app falls back to English.
public struct PackText: Sendable, Equatable {
    public let en: String
    public let tr: String?

    public init(en: String, tr: String? = nil) {
        self.en = en
        self.tr = tr
    }
}

public struct PackConditions: Sendable, Equatable {
    public static let defaultMinBytes: Int64 = 1 << 20
    public var minBytes: Int64 = PackConditions.defaultMinBytes
    public var minAgeDays: Int = 0
    public var requireChildren: [String] = []
    public var appRunning: PackAppRunning = .review

    public init() {}
}

public struct PackEntry: Sendable, Equatable {
    public let id: String
    public let title: PackText
    public let description: PackText?
    public let kind: PackKind
    public let safety: Safety
    public let match: PackMatch
    public let paths: [String]
    public let when: PackConditions
    public let keepNewest: Int?
    public let regeneratedBy: PackRegenerator
    public let regeneratesHow: String
    public let evidence: [String]
    public let matchExamples: [String]
    public let noMatchExamples: [String]

    /// The least strict safety this entry may have: the kind's floor, raised to `review` by `regenerates.by:
    /// download` and by an Apple component in any pattern (D41, D52).
    public var floor: Safety {
        if kind.floor == .review || regeneratedBy == .download { return .review }
        return paths.contains(where: PackPattern.hasAppleComponent) ? .review : .safe
    }

    /// The safety candidates get: never below the floor, even if a bug let a lower one through validation.
    public var effectiveSafety: Safety { max(safety, floor) }
}

/// A rule pack (chapter 11 §2): one app or tool, its entries, Trash only. Built by `PackValidator` only.
public struct RulePack: Sendable, Equatable {
    public let id: String
    public let name: String
    public let bundleIds: [String]
    public let appNames: [String]
    public let homepage: String
    public let maintainers: [String]
    public let summary: PackText
    public let entries: [PackEntry]
}

/// Whose rule pack entry a candidate comes from (chapter 11 §7.1); nil on candidates of built-in rules.
public struct PackSource: Sendable, Equatable, Hashable {
    /// Pack id, which is also the candidate's rule id.
    public let id: String
    /// Entry id; `<id>/<entry>` selects the entry's candidates.
    public let entry: String
    /// The pack's `name` (the app or tool).
    public let name: String
    public let kind: PackKind
    /// The entry's title in English.
    public let title: String
    /// The pack's maintainers (GitHub handles), for attribution.
    public let maintainers: [String]

    public init(id: String, entry: String, name: String, kind: PackKind, title: String, maintainers: [String] = []) {
        self.id = id
        self.entry = entry
        self.name = name
        self.kind = kind
        self.title = title
        self.maintainers = maintainers
    }

    /// `<pack id>/<entry id>`.
    public var selector: String { "\(id)/\(entry)" }
}
