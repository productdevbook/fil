import Foundation
import ScanCore

/// The five ScanCore calls a session makes. The default calls ScanCore; tests inject failures (docs/design/09-app.md
/// §16.2).
public protocol ScanEngine: Sendable {
    func load(rootPath: String, options: ScanOptions) -> Result<DiskTree, Snapshot.LoadFailure>
    func update(_ tree: DiskTree, options: ScanOptions) -> Result<UpdateReport, UpdateFailure>
    func scan(rootPath: String, options: ScanOptions, progress: ScanProgress) throws -> DiskTree
    /// Moves a loaded, unchanged tree's event id and scan start in its snapshot; false when a full save is needed.
    func advance(_ tree: DiskTree) -> Bool
    func save(_ tree: DiskTree) throws
}

/// ScanCore as it is. `snapshotDirectory` nil means `FIL_SNAPSHOT_DIR` or the user's cache folder, as for the CLI.
public struct SystemEngine: ScanEngine {
    public var snapshotDirectory: URL?

    public init(snapshotDirectory: URL? = nil) { self.snapshotDirectory = snapshotDirectory }

    public func load(rootPath: String, options: ScanOptions) -> Result<DiskTree, Snapshot.LoadFailure> {
        Snapshot.load(rootPath: rootPath, options: options, in: snapshotDirectory)
    }

    public func update(_ tree: DiskTree, options: ScanOptions) -> Result<UpdateReport, UpdateFailure> {
        Incremental.update(tree, options: options)
    }

    public func scan(rootPath: String, options: ScanOptions, progress: ScanProgress) throws -> DiskTree {
        try Scanner.scan(rootPath, options: options, progress: progress)
    }

    public func advance(_ tree: DiskTree) -> Bool { Snapshot.advance(tree, in: snapshotDirectory) }

    public func save(_ tree: DiskTree) throws { try Snapshot.save(tree, in: snapshotDirectory) }
}

/// The text of an error as the CLI prints it: `strerror` for POSIX errors, the system's text otherwise.
public func errorText(_ error: Error) -> String {
    if let e = error as? POSIXError { return String(cString: strerror(e.code.rawValue)) }
    let ns = error as NSError
    if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain {
        return String(cString: strerror(Int32(under.code)))
    }
    let text = ns.localizedDescription
    return text.hasSuffix(".") ? String(text.dropLast()) : text
}
