import Darwin
import Foundation

/// Which folders Move to Trash from the map refuses, and why (09 §8.2). The check runs before anything is built.
public enum TrashGuard {
    public enum Refusal: Sendable, Equatable {
        /// Not strictly inside the home folder.
        case outsideHome
        /// The home folder itself, one of its standard folders, or a direct child of `~/Library`.
        case systemFolder
        /// Already in the Trash.
        case insideTrash
        /// A cloud-sync root (`~/Library/CloudStorage`, `~/Library/Mobile Documents` and what is directly inside) or
        /// the folder of app containers: trashing it deletes from the cloud and other devices, or breaks apps.
        case syncsOrHoldsAppData
        /// The scan root or a folder on the breadcrumb.
        case onBreadcrumb
        /// `DirNode.fileID == 0`: mount points, firmlink sources, folders rescanned in full.
        case unknownIdentity

        /// English source text; the app localizes by this string.
        public var reason: String {
            switch self {
            case .outsideHome:
                "Fil moves items to the Trash only inside your home folder. Use Finder for other places."
            case .systemFolder: "This is a system or user folder that macOS and apps expect to exist."
            case .insideTrash: "This is already in the Trash. Empty the Trash in Finder to free the space."
            case .syncsOrHoldsAppData:
                "This folder syncs to the cloud or holds app data; moving it to the Trash can also delete it from the cloud and your other devices, or break apps."
            case .onBreadcrumb: "Go up a level to move the folder you are in."
            case .unknownIdentity: "Fil does not know this folder's identity; Refresh and try again."
            }
        }
    }

    /// Folders of the home folder that stay, exact paths relative to home.
    static let protectedChildren: Set<String> = [
        "Applications", "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public",
        ".Trash",
    ]

    /// Folders below `~/Library` (relative to it) that sync to the cloud: the folder and its immediate children.
    static let cloudRoots: Set<String> = ["CloudStorage", "Mobile Documents"]
    /// Folders below `~/Library` that hold the data of apps: refused as such, not what is inside.
    static let appDataFolders: Set<String> = ["Containers", "Group Containers"]

    /// nil when `path` may be moved. `home` is `realpath(NSHomeDirectory())`; `breadcrumb` the paths of the scan
    /// root down to the shown folder; `fileID` the node's identity (0 = unknown).
    public static func check(path: String, fileID: UInt64, home: String, breadcrumb: [String]) -> Refusal? {
        let homeParts = components(home)
        let parts = components(path)
        guard parts.count > homeParts.count, Array(parts.prefix(homeParts.count)) == homeParts else {
            return parts == homeParts ? .systemFolder : .outsideHome
        }
        let rel = Array(parts.dropFirst(homeParts.count))
        if rel.count == 1, protectedChildren.contains(rel[0]) { return .systemFolder }
        if rel[0] == ".Trash" { return .insideTrash }
        if rel[0] == "Library" {
            if rel.count == 2, appDataFolders.contains(rel[1]) { return .syncsOrHoldsAppData }
            if (2...3).contains(rel.count), cloudRoots.contains(rel[1]) { return .syncsOrHoldsAppData }
            if rel.count == 2 { return .systemFolder }
        }
        if breadcrumb.contains(where: { components($0) == parts }) { return .onBreadcrumb }
        if fileID == 0 { return .unknownIdentity }
        return nil
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }
}
