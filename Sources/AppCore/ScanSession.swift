import Dispatch
import Foundation
import ScanCore

/// How a current result came about (the end of the status line, 09 §5.3).
public struct ScanSummary: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The snapshot was brought up to date from FSEvents; `changes` events and mount changes.
        case updated(changes: Int)
        /// The snapshot is still right.
        case upToDate
        case fullScan
    }
    public var kind: Kind
    public var duration: Duration
    /// The snapshot could not be written; the result is shown anyway (the next open scans again).
    public var saveFailed: Bool
}

/// What a session is doing, as the status line needs it.
public enum SessionPhase: Sendable, Equatable {
    case idle
    /// A loaded snapshot is shown as last-known while the update runs.
    case updating
    /// A full scan runs. `reason` says why, when a snapshot or update was refused ("snapshot has uncertain bytes").
    case scanning(reason: String?)
    case current(ScanSummary)
    /// The scan or update failed; `view` (if any) stays on screen as last-known.
    case failed(message: String)
}

/// A snapshot of the session for the model: what to draw and what to say about it. Never holds a tree.
public struct SessionState: Sendable {
    public var view: TreeView?
    public var phase: SessionPhase = .idle

    public init(view: TreeView? = nil, phase: SessionPhase = .idle) {
        self.view = view
        self.phase = phase
    }

    public var isRunning: Bool {
        switch phase {
        case .updating, .scanning: true
        default: false
        }
    }
}

/// Owns the `DiskTree` of one root and is the only code that touches it: load, update, scan and save run one after
/// another here (09 §3.1). Runs on its own serial queue, since a scan blocks its thread for as long as it lasts.
public actor ScanSession {
    private let queue = DispatchSerialQueue(label: "fil.scan-session", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public nonisolated let rootPath: String
    private let engine: any ScanEngine
    private let options: ScanOptions
    /// What is on screen; kept between opens so a failed rescan can label it.
    private var displayed: TreeView?

    public init(rootPath: String, engine: any ScanEngine = SystemEngine(), options: ScanOptions = ScanOptions()) {
        self.rootPath = rootPath
        self.engine = engine
        self.options = options
    }

    /// Steps 1 to 4 of 09 §5.1; `forceFull` is Rescan (step 4 only). Every change of what to show is passed to
    /// `onChange`, in order, from this session's queue; the last one is also returned.
    @discardableResult
    public func open(
        forceFull: Bool = false, progress: ScanProgress = ScanProgress(),
        onChange: @Sendable (SessionState) -> Void
    ) -> SessionState {
        let clock = ContinuousClock()
        let start = clock.now
        var state = SessionState(view: displayed)
        func publish(_ view: TreeView?, _ phase: SessionPhase) {
            state = SessionState(view: view, phase: phase)
            displayed = view
            onChange(state)
        }
        var reason: String?
        var announcedScan = false

        if !forceFull {
            var loaded: DiskTree?
            switch engine.load(rootPath: rootPath, options: options) {
            case .success(let t): loaded = t
            case .failure(let why):
                // A missing snapshot is the normal first run; anything else is worth saying.
                if why != .missing { reason = "snapshot not used: \(why)" }
            }
            // A strict client never presents bytes that may be counted twice as exact.
            if let t = loaded, t.uncertainBytes > 0 {
                reason = "snapshot has uncertain bytes"
                loaded = nil
            }
            if let tree = loaded {
                // The copy the UI keeps is made before the update starts; a failed update leaves the tree partly
                // changed, and nothing made from it is ever shown.
                let lastKnown = TreeView(tree: tree, currency: .lastKnown)
                publish(lastKnown, .updating)
                switch engine.update(tree, options: options) {
                case .success(let report):
                    let unchanged = !report.treeChanged
                    var saveFailed = false
                    if !(unchanged && engine.advance(tree)) { saveFailed = !save(tree) }
                    let changes = report.events + report.mountChanges
                    publish(
                        TreeView(tree: tree, currency: .current),
                        .current(
                            ScanSummary(
                                kind: unchanged ? .upToDate : .updated(changes: changes),
                                duration: clock.now - start, saveFailed: saveFailed)))
                    return state
                case .failure(let why):
                    publish(lastKnown, .scanning(reason: "\(why)"))
                    announcedScan = true
                }
            }
        }

        // A view from an earlier open stays on screen, labelled, while the full scan runs.
        if !announcedScan { publish(displayed?.with(currency: .lastKnown), .scanning(reason: reason)) }
        do {
            let tree = try engine.scan(rootPath: rootPath, options: options, progress: progress)
            let saveFailed = !save(tree)
            publish(
                TreeView(tree: tree, currency: .current),
                .current(ScanSummary(kind: .fullScan, duration: clock.now - start, saveFailed: saveFailed)))
        } catch {
            publish(displayed, .failed(message: errorText(error)))
        }
        return state
    }

    private func save(_ tree: DiskTree) -> Bool {
        do {
            try engine.save(tree)
            return true
        } catch { return false }
    }
}
