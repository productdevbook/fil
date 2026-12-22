import Dispatch
import Foundation
import CleanCore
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

/// Why a full scan runs although there was a snapshot. The app translates the cases; the descriptions of ScanCore's
/// failures stay English (09 D7).
public enum ScanReason: Sendable, Equatable {
    /// The snapshot was refused; `why` is `Snapshot.LoadFailure`'s description.
    case snapshotNotUsed(String)
    case uncertainBytes
    /// The update was refused; `why` is `UpdateFailure`'s description.
    case updateRefused(String)
}

/// What a session is doing, as the status line needs it.
public enum SessionPhase: Sendable, Equatable {
    case idle
    /// A loaded snapshot is shown as last-known while the update runs.
    case updating
    /// The update after a removal: the last numbers are shown as last-known while it runs (09 §5.3, §9.5).
    case updatingAfterCleanup
    /// A full scan runs. `reason` says why, when a snapshot or update was refused.
    case scanning(reason: ScanReason?)
    case current(ScanSummary)
    /// The scan or update failed; `view` (if any) stays on screen as last-known.
    case failed(message: String)
    /// The user stopped the scan or update (10 §2.4); `view` (if any) is the last-known one. Nothing was saved.
    case stopped
}

/// An unreadable or incomplete folder of the current tree, for the banner (09 §6, §10).
public struct UnreadableFolder: Sendable, Equatable, Identifiable {
    public let path: String
    public let kind: UnreadableKind
    public var id: String { path }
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
        case .updating, .updatingAfterCleanup, .scanning: true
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
    private let baseOptions: ScanOptions
    /// Options of the run in progress: light mode lowers the workers' priority (09 §11).
    private var options: ScanOptions
    /// What is on screen; kept between opens so a failed rescan can label it.
    private var displayed: TreeView?
    /// The tree behind a current `displayed`; nil while an update or scan runs or after one failed (09 §3.1).
    private var current: DiskTree?
    /// What the last cleanup scan found; colours every current view the session makes.
    private var candidates: [Candidate] = []

    public init(rootPath: String, engine: any ScanEngine = SystemEngine(), options: ScanOptions = ScanOptions()) {
        self.rootPath = rootPath
        self.engine = engine
        self.baseOptions = options
        self.options = options
    }

    /// Light mode for one run: background workers and a throttled disk policy, restored when the run ends.
    private func begin(light: Bool) -> IOPolicy? {
        options = baseOptions
        guard light else { return nil }
        options.workerQoS = .background
        return IOPolicy.begin()
    }

    /// The unreadable and incomplete folders of the current tree (09 §10); empty while there is none.
    public func unreadableFolders(home: String) -> [UnreadableFolder] {
        guard let tree = current else { return [] }
        return Permissions.unreadable(in: tree, home: home).map { UnreadableFolder(path: $0.path, kind: $0.kind) }
    }

    /// Steps 1 to 4 of 09 §5.1; `forceFull` is Rescan (step 4 only). Every change of what to show is passed to
    /// `onChange`, in order, from this session's queue; the last one is also returned. When `cancel` is set the job
    /// ends with `.stopped`: no further engine call starts, nothing is saved and no full scan follows (10 §2.5).
    @discardableResult
    public func open(
        forceFull: Bool = false, lightMode: Bool = false, progress: ScanProgress = ScanProgress(),
        cancel: CancelToken = CancelToken(), onChange: @Sendable (SessionState) -> Void
    ) -> SessionState {
        let policy = begin(light: lightMode)
        defer { policy?.end() }
        let clock = ContinuousClock()
        let start = clock.now
        current = nil
        var state = SessionState(view: displayed)
        func publish(_ view: TreeView?, _ phase: SessionPhase) {
            state = SessionState(view: view, phase: phase)
            displayed = view
            onChange(state)
        }
        /// The tree is dropped; `view` (the one on screen, labelled) stays.
        func stopped(_ view: TreeView?) -> SessionState {
            current = nil
            publish(view, .stopped)
            return state
        }
        var reason: ScanReason?
        var announcedScan = false

        if cancel.isCancelled { return stopped(displayed?.with(currency: .lastKnown)) }
        if !forceFull {
            var loaded: DiskTree?
            switch engine.load(rootPath: rootPath, options: options) {
            case .success(let t): loaded = t
            case .failure(let why):
                // A missing snapshot is the normal first run; anything else is worth saying.
                if why != .missing { reason = .snapshotNotUsed("\(why)") }
            }
            // A strict client never presents bytes that may be counted twice as exact.
            if let t = loaded, t.uncertainBytes > 0 {
                reason = .uncertainBytes
                loaded = nil
            }
            if let tree = loaded {
                // The copy the UI keeps is made before the update starts; a failed update leaves the tree partly
                // changed, and nothing made from it is ever shown.
                let lastKnown = TreeView(tree: tree, currency: .lastKnown)
                publish(lastKnown, .updating)
                if cancel.isCancelled { return stopped(lastKnown) }
                switch engine.update(tree, options: options, cancel: cancel) {
                case .success(let report):
                    let unchanged = !report.treeChanged
                    var saveFailed = false
                    if !(unchanged && engine.advance(tree)) { saveFailed = !save(tree) }
                    let changes = report.events + report.mountChanges
                    current = tree
                    publish(
                        TreeView(tree: tree, currency: .current).colouring(candidates),
                        .current(
                            ScanSummary(
                                kind: unchanged ? .upToDate : .updated(changes: changes),
                                duration: clock.now - start, saveFailed: saveFailed)))
                    return state
                case .failure(.cancelled):
                    // The tree is partly changed (chapter 03 §9 rule 1); the copy made before the update is shown.
                    return stopped(lastKnown)
                case .failure(let why):
                    publish(lastKnown, .scanning(reason: .updateRefused("\(why)")))
                    announcedScan = true
                }
            }
        }

        // A view from an earlier open stays on screen, labelled, while the full scan runs.
        if !announcedScan { publish(displayed?.with(currency: .lastKnown), .scanning(reason: reason)) }
        if cancel.isCancelled { return stopped(displayed) }
        do {
            let tree = try engine.scan(rootPath: rootPath, options: options, progress: progress, cancel: cancel)
            let saveFailed = !save(tree)
            current = tree
            publish(
                TreeView(tree: tree, currency: .current).colouring(candidates),
                .current(ScanSummary(kind: .fullScan, duration: clock.now - start, saveFailed: saveFailed)))
        } catch is CancellationError {
            return stopped(displayed)
        } catch {
            publish(displayed, .failed(message: errorText(error)))
        }
        return state
    }

    /// After a removal: the same tree is brought up to date from FSEvents (the moves are events like any other),
    /// the old numbers shown as last-known meanwhile (09 §9.5). When the update is refused, a full scan follows;
    /// when it was stopped (`cancel`), the job ends with `.stopped` and no full scan (10 §2.5).
    @discardableResult
    public func refreshAfterRemoval(
        lightMode: Bool = false, progress: ScanProgress = ScanProgress(), cancel: CancelToken = CancelToken(),
        onChange: @Sendable (SessionState) -> Void
    ) -> SessionState {
        guard let tree = current, let shown = displayed else {
            return open(forceFull: false, lightMode: lightMode, progress: progress, cancel: cancel, onChange: onChange)
        }
        let policy = begin(light: lightMode)
        defer { policy?.end() }
        let clock = ContinuousClock()
        let start = clock.now
        current = nil
        let lastKnown = shown.with(currency: .lastKnown)
        displayed = lastKnown
        onChange(SessionState(view: lastKnown, phase: .updatingAfterCleanup))
        func stopped() -> SessionState {
            let state = SessionState(view: lastKnown, phase: .stopped)
            onChange(state)
            return state
        }
        if cancel.isCancelled { return stopped() }
        switch engine.update(tree, options: options, cancel: cancel) {
        case .success(let report):
            let unchanged = !report.treeChanged
            var saveFailed = false
            if !(unchanged && engine.advance(tree)) { saveFailed = !save(tree) }
            current = tree
            let view = TreeView(tree: tree, currency: .current).colouring(candidates)
            displayed = view
            let state = SessionState(
                view: view,
                phase: .current(
                    ScanSummary(
                        kind: unchanged ? .upToDate : .updated(changes: report.events + report.mountChanges),
                        duration: clock.now - start, saveFailed: saveFailed)))
            onChange(state)
            return state
        case .failure(.cancelled):
            // The tree is partly changed and stays dropped (`current` is nil); no full scan, no save.
            return stopped()
        case .failure:
            // The policy is restored first; `open` sets its own.
            policy?.end()
            return open(forceFull: true, lightMode: lightMode, progress: progress, cancel: cancel, onChange: onChange)
        }
    }

    /// The cleanup rules over the current tree; nil while there is none. Colours the session's views afterwards.
    public func cleanupScan(home: String, tools: ToolQueries) async -> Cleanup.Scan? {
        guard let tree = current else { return nil }
        let scan = await Cleanup.scan(home: home, tree: tree, tools: tools)
        candidates = scan.candidates
        return scan
    }

    /// The files of the current tree worth comparing (09 §9.6), from their attributes only; nil while there is no
    /// current tree. `listed` is what the last cleanup scan found.
    public func duplicatePlan(listed: [Candidate], finder: any DuplicateFinder = SystemDuplicateFinder())
        -> Duplicates.Plan?
    {
        current.map { finder.plan(tree: $0, home: rootPath, listed: listed) }
    }

    /// The displayed view coloured by `candidates` (a new view of the same nodes); nil when nothing is displayed.
    public func colour(_ found: [Candidate]) -> TreeView? {
        candidates = found
        guard let view = displayed else { return nil }
        let coloured = view.colouring(found)
        displayed = coloured
        return coloured
    }

    private func save(_ tree: DiskTree) -> Bool {
        do {
            try engine.save(tree)
            return true
        } catch { return false }
    }
}
