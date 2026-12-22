import CleanCore
import CoreGraphics
import Foundation
import MapCore
import Observation
import ScanCore

/// One row of the list beside the map.
public struct FolderRow: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case folder
        /// The files directly inside the shown folder.
        case files
    }
    public let id: Int32
    public let kind: Kind
    public let name: String
    public let bytes: Int64
    /// Share of the shown folder, 0 to 1.
    public let share: Double
    public let safety: Safety?
    /// Moved to the Trash or removed, until the update after it publishes a new view (09 §9.5).
    public let removed: Bool
}

/// The window's two tabs (09 §6).
public enum AppTab: Sendable, Equatable {
    case diskMap
    case cleanup
}

public enum CleanupPhase: Sendable, Equatable {
    /// No current home tree yet.
    case scanning
    case ready
    /// The home session has no current tree (its scan failed): nothing is listed, and Try Again is offered.
    case failed
}

/// A removal waiting for the user's "Move to Trash" or "Clean" (09 §8.3, §9.3).
public struct RemovalRequest: Sendable, Identifiable {
    public enum Origin: Sendable { case map, cleanup, duplicates }
    public let id = UUID()
    public let origin: Origin
    public let plan: RemovalPlan
}

/// A removal that runs or has run: one outcome per item, filled as `executeReporting` reports them.
public struct RemovalRun: Sendable, Identifiable {
    public let id = UUID()
    public let origin: RemovalRequest.Origin
    public let plan: RemovalPlan
    public var outcomes: [String: Cleanup.Outcome] = [:]
    public var isFinished = false
    /// Cancelled: the remaining items were not touched.
    public var stoppedEarly = false

    public init(origin: RemovalRequest.Origin, plan: RemovalPlan) {
        self.origin = origin
        self.plan = plan
    }

    /// What a finished run moved and removed (10 §4.4). The bytes are the candidates' `bytes`, the numbers the
    /// confirmation showed.
    public struct Summary: Sendable, Equatable {
        /// Moved to the Trash: the space comes back when the Trash is emptied.
        public var trashedBytes: Int64 = 0
        public var trashedItems = 0
        /// Removed for good by a tool's own command: freed at once.
        public var removedBytes: Int64 = 0
        public var removedItems = 0
    }

    /// Nil when nothing was removed.
    public var summary: Summary? {
        var out = Summary()
        for c in plan.items {
            switch outcomes[c.id] {
            case .trashed:
                out.trashedBytes += c.bytes
                out.trashedItems += 1
            case .commandRan, .commandShared:
                out.removedBytes += c.bytes
                out.removedItems += 1
            default: break
            }
        }
        return out.trashedItems + out.removedItems == 0 ? nil : out
    }
}

/// Why Move to Trash is not offered, in typed form so the app can translate it; `english` is the source text.
public enum TrashNotice: Sendable, Equatable {
    case selectFolder
    case waitForScan
    /// Stop was pressed and the run has not ended yet (10 §11).
    case waitForStop
    /// Files are being compared (09 §9.6).
    case waitForCompare
    /// Stop was pressed and the compare has not ended yet.
    case waitForCompareStop
    /// Finder empties the Trash (10 §5): what is moved there now could be deleted for good.
    case waitForEmptying
    /// `path` (with `~`) is set when several folders were selected, to name the one that was refused.
    case refused(TrashGuard.Refusal, path: String?)

    public var english: String {
        switch self {
        case .selectFolder: "Select a folder first."
        case .waitForScan:
            "Wait until the scan has finished; Fil never moves items on numbers that may be out of date."
        case .waitForStop: "Wait until the scan has stopped."
        case .waitForCompare: "Wait until the files have been compared."
        case .waitForCompareStop: "Wait until the comparison has stopped."
        case .waitForEmptying:
            "Wait until Finder has emptied the Trash; an item moved there now could be deleted for good."
        case .refused(let why, let path): path.map { "\($0): \(why.reason)" } ?? why.reason
        }
    }
}

/// Why Empty Trash did not happen or did not finish (10 §5.2, §5.3).
public enum EmptyTrashProblem: Sendable, Equatable {
    /// Fil is not allowed to ask Finder (Automation).
    case denied
    case finderNotRunning
    case couldNotAsk(Int32)
    /// Finder answered with an error.
    case finderFailed(String)
}

/// What the window shows and does. Views read it and call one method per user action (09 §3.1).
@MainActor @Observable
public final class AppModel {
    public private(set) var scope: Scope
    public private(set) var state = SessionState()
    public private(set) var progress = ProgressSnapshot()
    /// The folder whose content the map lays out.
    public private(set) var shown: Int32 = 0
    public var selection: Set<Int32> = []
    public private(set) var sizeMode: MapSizeMode
    public var tab: AppTab = .diskMap {
        didSet { if tab == .cleanup { loadCleanupIfNeeded() } }
    }

    // Cleanup tab (09 §9)
    public private(set) var candidates: [Candidate] = []
    public private(set) var skippedCommands: [String] = []
    public private(set) var cleanupPhase = CleanupPhase.scanning
    public var cleanupSelection = CleanupSelection()
    // Duplicate files (09 §9.6)
    public private(set) var duplicatesPhase = DuplicatesPhase.idle
    public private(set) var duplicateGroups: [DuplicateSet] = []
    /// Files the last compare could not take part of: changed, unreadable or only in the cloud.
    public private(set) var duplicatesSkipped = 0
    public private(set) var duplicateProgress = DuplicateProgressSnapshot()
    /// Ids of the files checked for moving; nothing is preselected.
    public private(set) var duplicateChoice: Set<String> = []
    // Removal (09 §8, §9)
    public internal(set) var removalRequest: RemovalRequest?
    public private(set) var removalRun: RemovalRun?
    /// Text for an alert: a refusal, or why nothing happened.
    public var notice: TrashNotice?
    /// Light mode (09 §11): the next scans run slowly in the background. Kept in `UserDefaults` key `lightMode`.
    public var lightMode: Bool {
        didSet { defaults.set(lightMode, forKey: "lightMode") }
    }
    /// The run in progress started with light mode on (the status line says so).
    public private(set) var runIsLight = false
    /// Full Disk Access of this app (09 §10); `unknown` shows no banner.
    public private(set) var fullDiskAccess = FullDiskAccess.Status.unknown
    /// Unreadable and incomplete folders of the current tree, privacy-protected first.
    public private(set) var unreadable: [UnreadableFolder] = []
    public var accessBannerDismissed = false
    public var unreadableBannerDismissed = false
    private var removedPaths: Set<String> = []
    private var removalBusy = false
    /// A scan or update runs in some session (the shown scope's or the home session's): Stop is offered (10 §2.4).
    public private(set) var canStop = false
    /// Stop was pressed and the run has not ended yet: the button reads "Stopping…" and is disabled.
    public private(set) var isStopping = false
    /// One token per running scan or update job (10 §2.5); each is used once.
    @ObservationIgnored private var runningTokens: [CancelToken] = []

    // Free space and the Trash (10 §3, §4)
    /// Free space of the shown scope's volume, as of the last refresh; nil when unknown.
    public private(set) var volumeSpace: VolumeSpace?
    /// The Trash as of `trashMeasuredAt`; nil until the first measurement ends.
    public private(set) var trashSize: TrashSize?
    public private(set) var trashMeasuredAt: Date?
    public private(set) var isMeasuringTrash = false
    @ObservationIgnored private let space: @Sendable (String) -> VolumeSpace?
    @ObservationIgnored private let trashRoots: @Sendable (String) -> [String]
    @ObservationIgnored private let trashMeasurer: @Sendable ([String]) -> TrashSize
    @ObservationIgnored private var trashTask: Task<Void, Never>?
    @ObservationIgnored private var trashRequested = false
    /// Modification times of the Trash folders right before the last measurement started.
    @ObservationIgnored private var trashTimes: [String: Int64] = [:]
    @ObservationIgnored private let now: @Sendable () -> Date
    /// A measurement younger than this is not repeated on activation while the Trash folders are unchanged (10 §11).
    private static let trashMaxAge: TimeInterval = 60
    /// Scans, updates and compares, each with the work that follows it, that have not ended. Until then the app counts as
    /// running, also between two steps: the Cleanup tab may still list what an older tree said.
    private var activeChains = 0

    // Empty Trash through Finder (10 §5)
    /// Empty Trash… was pressed and Fil's confirmation is showing; nothing has been sent.
    public private(set) var emptyTrashRequested = false
    /// From the confirmation until the reply has been handled: the button is off.
    public private(set) var isEmptyingTrash = false
    /// The event is sent and Finder has not replied: the status bar says Finder is emptying.
    public private(set) var finderIsEmptying = false
    /// Why emptying did not happen or did not finish; shown as an alert.
    public var emptyTrashProblem: EmptyTrashProblem?
    @ObservationIgnored private let emptier: any TrashEmptier
    @ObservationIgnored private let emptyingRefresh: Duration
    @ObservationIgnored private var emptyTask: Task<Void, Never>?
    /// Finder emptied the Trash while something ran or waited for a confirmation: the shown tree still holds it.
    @ObservationIgnored private var emptiedTrashIsShown = false

    /// `realpath` of the home folder: what removal is allowed inside.
    public let home: String
    @ObservationIgnored private let trasher: any Trasher
    /// Runs the tools' removal commands; nil means CleanCore's own runner.
    @ObservationIgnored private let runner: (any CommandRunner)?
    @ObservationIgnored private let probe: @Sendable () -> FullDiskAccess.Status
    /// Answers of the external tools; nil when they have to be asked again before the next cleanup scan.
    @ObservationIgnored private(set) var tools: ToolQueries?
    @ObservationIgnored private var removalTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var duplicatesTask: Task<Void, Never>?
    @ObservationIgnored private let duplicateFinder: any DuplicateFinder

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let engine: any ScanEngine
    @ObservationIgnored private var sessions: [String: ScanSession] = [:]
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var layoutKey: LayoutKey?
    @ObservationIgnored private var cachedLayout = MapLayout()

    private struct LayoutKey: Equatable {
        var view: UInt64
        var shown: Int32
        var width: Double
        var height: Double
        var mode: MapSizeMode
    }

    public init(
        scope: Scope = .home, engine: any ScanEngine = SystemEngine(), defaults: UserDefaults = .standard,
        home: String? = nil, trasher: any Trasher = SystemTrasher(), runner: (any CommandRunner)? = nil,
        probe: @escaping @Sendable () -> FullDiskAccess.Status = AppModel.systemProbe,
        space: @escaping @Sendable (String) -> VolumeSpace? = VolumeSpace.available(at:),
        trashRoots: (@Sendable (String) -> [String])? = nil,
        trashMeasurer: @escaping @Sendable ([String]) -> TrashSize = TrashMeasure.measure(roots:),
        emptier: any TrashEmptier = SystemTrashEmptier(), emptyingRefresh: Duration = .seconds(2),
        duplicateFinder: any DuplicateFinder = SystemDuplicateFinder(),
        now: @escaping @Sendable () -> Date = { Date() }, arguments: [String] = CommandLine.arguments
    ) {
        let homePath = home ?? Scope.homePath
        self.space = space
        self.trashRoots =
            trashRoots ?? {
                TrashLocations.roots(
                    home: homePath, scannedRoot: $0, uid: getuid(), volumeOf: TrashLocations.systemVolumeOf)
            }
        self.trashMeasurer = trashMeasurer
        self.emptier = emptier
        self.emptyingRefresh = emptyingRefresh
        self.now = now
        self.runner = runner
        self.duplicateFinder = duplicateFinder
        self.probe = probe
        self.lightMode = defaults.bool(forKey: "lightMode")
        self.home = homePath
        self.trasher = trasher
        self.scope = scope
        self.engine = engine
        self.defaults = defaults
        self.sizeMode = defaults.string(forKey: "sizeMode") == "allocated" ? .allocated : .cloneAware
        // `-FilTab cleanup` opens the Cleanup tab (a way to look at it without clicking, like `-FilHome`).
        // Launch arguments only, never the stored defaults.
        if LaunchArguments.value(for: "FilTab", in: arguments) == "cleanup" { self.tab = .cleanup }
    }

    /// The probe of 09 §10. It asks about this app, so it looks at the real home folder, not `-FilHome`.
    /// `-FilFullDiskAccess denied|granted` stands in for it, to look at the banner without taking the permission away.
    public static let systemProbe: @Sendable () -> FullDiskAccess.Status = {
        switch LaunchArguments.value(for: "FilFullDiskAccess") {
        case "denied": return .denied
        case "granted": return .granted
        default: return FullDiskAccess.probe()
        }
    }

    /// At launch and whenever the app becomes active (09 §10).
    public func checkAccess() {
        let status = probe()
        if status != fullDiskAccess { fullDiskAccess = status }
    }

    /// The app became active: free space and the Trash may have changed meanwhile (10 §3).
    public func appBecameActive() {
        checkAccess()
        refreshSpace()
        if trashMayHaveChanged { requestTrashMeasure() }
    }

    /// Whether an activation measures the Trash (10 §11): the last measurement is older than 60 s, or a Trash folder
    /// changed since it or cannot be looked at. A folder's time changes when something is moved in or out of it, so a
    /// Trash emptied in Finder never keeps its old size.
    private var trashMayHaveChanged: Bool {
        if !isMeasuringTrash {
            guard let last = trashMeasuredAt, (0...Self.trashMaxAge).contains(now().timeIntervalSince(last)) else {
                return true
            }
        }
        let roots = trashRoots(scope.root)
        let times = TrashLocations.modificationTimes(roots)
        return times.count < roots.count || times != trashTimes
    }

    // MARK: Free space and the Trash

    /// Free space of the shown scope's volume, now. One system call (10 §3).
    public func refreshSpace() {
        let next = space(scope.root)
        if next != volumeSpace { volumeSpace = next }
    }

    /// A scan or update is running, or the work that follows one: the Trash is not measured meanwhile (D18).
    private var scanBusy: Bool { activeChains > 0 || state.isRunning || !runningTokens.isEmpty }

    /// Measures the Trash off the main actor, one measurement at a time. A request while one runs, or while a scan
    /// or update runs, is remembered and served once when it can be (10 §4.2).
    public func requestTrashMeasure() {
        trashRequested = true
        startTrashMeasure()
    }

    private func startTrashMeasure() {
        guard trashRequested, !isMeasuringTrash, !scanBusy else { return }
        trashRequested = false
        isMeasuringTrash = true
        let roots = trashRoots(scope.root)
        trashTimes = TrashLocations.modificationTimes(roots)
        let measurer = trashMeasurer
        trashTask = Task { [weak self] in
            let size = await Task.detached { measurer(roots) }.value
            guard let self else { return }
            trashSize = size
            trashMeasuredAt = now()
            isMeasuringTrash = false
            startTrashMeasure()
        }
    }

    // MARK: Empty Trash through Finder (10 §5)

    /// Empty Trash… is offered: nothing runs, the Trash has been measured, no newer measurement is on its way (the
    /// confirmation names the size, 10 §11) and the Trash is not known to be empty.
    public var canEmptyTrash: Bool {
        guard !isRunning, !scanBusy, !isMeasuringTrash, !trashRequested, !isEmptyingTrash, !emptyTrashRequested,
            let size = trashSize
        else { return false }
        return size.display(allocated: sizeMode == .allocated) != .empty
    }

    /// The button: Fil's confirmation comes first and nothing is sent before it is confirmed.
    public func requestEmptyTrash() {
        guard canEmptyTrash else { return }
        emptyTrashRequested = true
    }

    public func cancelEmptyTrash() { emptyTrashRequested = false }

    /// The confirmation was accepted: check the permission, send the event, handle the reply. Fil removes nothing
    /// itself; Finder does (10 §5.1). Not while a removal runs: what it is moving could be deleted for good.
    public func confirmEmptyTrash() {
        guard emptyTrashRequested, !isEmptyingTrash else { return }
        emptyTrashRequested = false
        guard !removalBusy else { return }
        isEmptyingTrash = true
        let emptier = emptier
        emptyTask = Task { [weak self] in
            let permission = await emptier.permission()
            guard let self else { return }
            switch permission {
            case .granted:
                finderIsEmptying = true
                let ticker = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: self?.emptyingRefresh ?? .seconds(2))
                        self?.refreshSpace()
                    }
                }
                let result = await emptier.empty()
                ticker.cancel()
                finderIsEmptying = false
                if case .failed(let why) = result { emptyTrashProblem = .finderFailed(why) }
                finishEmptying()
            case .denied:
                emptyTrashProblem = .denied
                isEmptyingTrash = false
            case .finderNotRunning:
                emptyTrashProblem = .finderNotRunning
                isEmptyingTrash = false
            case .failed(let code):
                emptyTrashProblem = .couldNotAsk(code)
                isEmptyingTrash = false
            }
        }
    }

    /// After the reply, whatever it was: free space and the Trash are read again, and the map is updated when it
    /// shows a current tree that holds a Trash folder (10 §5.2 step 5).
    private func finishEmptying() {
        isEmptyingTrash = false
        refreshSpace()
        emptiedTrashIsShown = true
        updateEmptiedTrash()
        requestTrashMeasure()
    }

    /// The update after emptying. It never overlaps another run or an open confirmation; it follows when they end.
    private func updateEmptiedTrash() {
        guard emptiedTrashIsShown, canScan, activeChains == 0 else { return }
        emptiedTrashIsShown = false
        if case .current = state.phase, state.view != nil,
            trashRoots(scope.root).contains(where: { Self.contains(scope.root, $0) })
        {
            run(session(for: scope.root), job: .afterRemoval)
        }
    }

    private static func contains(_ root: String, _ path: String) -> Bool {
        root == "/" || path == root || PathBytes.isInside(path, root)
    }

    public var showsAccessBanner: Bool { fullDiskAccess == .denied && !accessBannerDismissed }
    public var showsUnreadableBanner: Bool { !unreadable.isEmpty && !unreadableBannerDismissed && !isRunning }

    // MARK: State the views read

    public var view: TreeView? { state.view }
    /// A scan, an update, a cleanup scan, a compare or a removal is in progress: scopes, Refresh and removal are off.
    public var isRunning: Bool { activeChains > 0 || removalBusy }
    /// Refresh, Rescan and another scope are offered. Not while a removal waits for its confirmation: what it would
    /// remove is what the current numbers say (09 §9.7).
    public var canScan: Bool { !isRunning && removalRequest == nil }
    public var scopeTitle: String { scope.title }
    public var statusLine: StatusLine {
        StatusLine.make(state: state, progress: progress, allocated: sizeMode == .allocated)
    }
    /// The last-known label is showing: the map repeats it and removal is off (09 §5.3).
    public var isLastKnown: Bool { state.view.map { !$0.isCurrent } ?? false }
    public var lastKnownTime: String? {
        state.view.flatMap { $0.isCurrent ? nil : LastKnownTime.text(scanStart: $0.scanStart) }
    }

    /// Scope title, then the folders down to the shown one.
    public var breadcrumb: [Int32] { view?.ancestry(of: shown) ?? [] }

    public var canZoomOut: Bool { shown != 0 }

    // MARK: Scans

    @ObservationIgnored private var started = false

    /// The first open of a launch: always Home (09 D8). Later calls do nothing.
    public func start() {
        guard !started else { return }
        started = true
        checkAccess()
        refreshSpace()
        tools = Cleanup.startToolQueries(home: home)
        open(.home)
    }

    public func setSizeMode(_ mode: MapSizeMode) {
        sizeMode = mode
        defaults.set(mode == .allocated ? "allocated" : "onDisk", forKey: "sizeMode")
    }

    /// Opens a scope: load, update or scan (09 §5.1). Ignored while a scan runs (09 §5.4) or a removal waits for its
    /// confirmation (09 §9.7).
    public func open(_ newScope: Scope, forceFull: Bool = false) {
        guard canScan else { return }
        if newScope != scope || sessions[newScope.root] == nil {
            scope = newScope
            state = SessionState()
            progress = ProgressSnapshot()
            shown = 0
            selection = []
            layoutKey = nil
        }
        run(session(for: newScope.root), forceFull: forceFull)
    }

    /// Refresh (step 1 to 5 again) and Rescan (full scan only) of the current scope.
    public func refresh() { restartTools(); open(scope) }
    public func rescan() { restartTools(); open(scope, forceFull: true) }

    /// Tool queries start again on Refresh (09 §9.1).
    private func restartTools() {
        guard canScan else { return }
        tools = Cleanup.startToolQueries(home: home)
    }

    /// Stop (⌘.): cancels every running job's token directly. Never awaits a session: its queue is blocked inside the
    /// engine until the engine sees the token (10 §2.5).
    public func stop() {
        guard !runningTokens.isEmpty else { return }
        for token in runningTokens { token.cancel() }
        isStopping = true
    }

    /// A fresh token for a job that starts now; Stop reaches it until `endJob` is called.
    private func beginJob() -> CancelToken {
        let token = CancelToken()
        runningTokens.append(token)
        canStop = true
        return token
    }

    private func endJob(_ token: CancelToken) {
        runningTokens.removeAll { $0 === token }
        canStop = !runningTokens.isEmpty
        isStopping = runningTokens.contains { $0.isCancelled }
    }

    /// Waits for the running scan, cleanup scan, compare and removal to finish (tests).
    public func finished() async {
        await runTask?.value
        await cleanupTask?.value
        await duplicatesTask?.value
        await removalTask?.value
        await emptyTask?.value
        await runTask?.value
        await trashTask?.value
        await trashTask?.value
    }

    private enum Job: Equatable {
        case open(forceFull: Bool)
        case afterRemoval
    }

    private func session(for root: String) -> ScanSession {
        if let s = sessions[root] { return s }
        let s = ScanSession(rootPath: root, engine: engine)
        sessions[root] = s
        return s
    }

    private func run(_ session: ScanSession, forceFull: Bool) { run(session, job: .open(forceFull: forceFull)) }

    /// `keepsDuplicates`: this is the update after the duplicate section's own removal, the only run that does not
    /// drop its results (09 §9.6).
    private func run(_ session: ScanSession, job: Job, keepsDuplicates: Bool = false) {
        if !keepsDuplicates { dropDuplicates() }
        emptiedTrashIsShown = false
        let live = ScanProgress()
        let light = lightMode
        runIsLight = light
        let token = beginJob()
        activeChains += 1
        let (stream, continuation) = AsyncStream.makeStream(of: SessionState.self)
        // The first state is "running" at once, so Refresh and the scope menu are off before the session starts.
        state.phase = .scanning(reason: nil)
        if state.view != nil { state.phase = job == .afterRemoval ? .updatingAfterCleanup : .updating }
        runTask = Task { [weak self] in
            let worker = Task.detached {
                switch job {
                case .open(let forceFull):
                    await session.open(forceFull: forceFull, lightMode: light, progress: live, cancel: token) {
                        continuation.yield($0)
                    }
                case .afterRemoval:
                    await session.refreshAfterRemoval(lightMode: light, progress: live, cancel: token) {
                        continuation.yield($0)
                    }
                }
                continuation.finish()
            }
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.progress = ProgressSnapshot(live)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            for await next in stream { self?.apply(next) }
            ticker.cancel()
            await worker.value
            self?.progress = ProgressSnapshot(live)
            self?.endJob(token)
            await self?.finishJob(job, session: session, stopped: token.isCancelled)
            self?.chainEnded()
        }
    }

    /// The end of a chain that `run` or `startCleanup` counted. After the last one the free space and the Trash are read.
    private func chainEnded() {
        activeChains -= 1
        if activeChains == 0 {
            refreshSpace()
            requestTrashMeasure()
            updateEmptiedTrash()
        }
    }

    /// After a scan or an update: forget the removed marks once the run is over, then bring the Cleanup tab up to
    /// date, in whatever scope the run was (09 §9.5). The tab never keeps old candidates as current. A stopped run
    /// (`.stopped`) has no current result, like a failed one. `stopped` is also true for a Stop that came when the
    /// result was complete and only had to be saved: the result counts, but nothing more is started.
    private func finishJob(_ job: Job, session: ScanSession, stopped: Bool) async {
        guard case .current = state.phase else {
            // No new view: the removed folders are still in the last-known one, but the marks were for the update.
            if job == .afterRemoval { removedPaths = [] }
            // The home folder has no current tree now, or the tab still lists what was just removed: it has nothing it
            // may list. In another scope no scan of the home folder starts by itself; the user may just have pressed
            // Stop (09 §9.7).
            if job == .afterRemoval || session.rootPath == home { invalidateCleanup() }
            return
        }
        removedPaths = []
        unreadable = await session.unreadableFolders(home: home)
        unreadableBannerDismissed = false
        if job == .afterRemoval { tools = Cleanup.startToolQueries(home: home) }
        if session.rootPath == home {
            await refreshCleanup(homeJob: nil)
        } else if stopped {
            if job == .afterRemoval || cleanupPhase == .scanning { invalidateCleanup() }
        } else if cleanupPhase != .scanning || tab == .cleanup {
            // Another scope: the home session is brought up to date as well.
            switch job {
            case .open(let forceFull): await refreshCleanup(homeJob: .open(forceFull: forceFull))
            case .afterRemoval: await refreshCleanup(homeJob: .afterRemoval)
            }
        }
    }

    /// The Cleanup tab has no current home tree: it lists nothing and says so (it has no spinner to wait on).
    private func invalidateCleanup() {
        candidates = []
        skippedCommands = []
        dropDuplicates()
        cleanupSelection.update(candidates: [])
        cleanupPhase = .failed
    }

    /// Cleanup tab, Try Again: the home folder's scan runs again, and then the rules.
    public func retryCleanup() {
        guard canScan, cleanupPhase == .failed else { return }
        cleanupPhase = .scanning
        if scope.root != home {
            startCleanup(homeJob: .open(forceFull: false))
        } else if case .current = state.phase {
            startCleanup(homeJob: nil)
        } else {
            restartTools()
            open(scope)
        }
    }

    private func loadCleanupIfNeeded() {
        guard scope.root != home, cleanupPhase == .scanning, activeChains == 0, view != nil else { return }
        startCleanup(homeJob: .open(forceFull: false))
    }

    /// `refreshCleanup` as a chain of its own, counted before the task starts so that nothing else starts first.
    private func startCleanup(homeJob: Job?) {
        activeChains += 1
        cleanupTask = Task { [weak self] in
            await self?.refreshCleanup(homeJob: homeJob)
            self?.chainEnded()
        }
    }

    /// Runs `Cleanup.scan` on the home session, which has to hold a current tree: the map's own session in the
    /// Home scope, a second one otherwise (09 §9.1, D3). `homeJob` first brings that second session up to date.
    private func refreshCleanup(homeJob: Job?) async {
        let home = home
        let light = lightMode
        let hs = session(for: home)
        if scope.root != home, let homeJob {
            if homeJob != .afterRemoval { dropDuplicates() }
            let token = beginJob()
            await Task.detached {
                switch homeJob {
                case .open(let full): _ = await hs.open(forceFull: full, lightMode: light, cancel: token) { _ in }
                case .afterRemoval: _ = await hs.refreshAfterRemoval(lightMode: light, cancel: token) { _ in }
                }
            }.value
            endJob(token)
        }
        if tools == nil { tools = Cleanup.startToolQueries(home: home) }
        guard let tools, let scan = await hs.cleanupScan(home: home, tools: tools) else {
            invalidateCleanup()
            return
        }
        candidates = scan.candidates
        skippedCommands = scan.skippedCommands
        cleanupSelection.update(candidates: scan.candidates)
        cleanupPhase = .ready
        // The map colours its folders wherever a candidate's path is one of them.
        if let coloured = await session(for: scope.root).colour(scan.candidates) {
            apply(SessionState(view: coloured, phase: state.phase))
        }
    }

    private func apply(_ next: SessionState) {
        if let old = state.view, let new = next.view, old.id != new.id {
            // The same folders are shown and selected in the new tree, found again by path.
            let shownPath = old.path(of: shown)
            let selectedPaths = selection.map { old.path(of: $0) }
            shown = new.node(at: shownPath) ?? 0
            selection = Set(selectedPaths.compactMap { new.node(at: $0) })
        } else if state.view == nil, next.view != nil {
            shown = 0
            selection = []
        }
        state = next
    }

    // MARK: Navigation

    /// Zoom in (double-click, Return, the list's primary action). Only folders with something in them.
    public func zoom(into id: Int32) {
        guard let v = view, v.contains(id) else { return }
        shown = id
        selection = []
    }

    public func zoomOut() {
        guard let v = view, let p = v.parent(of: shown) else { return }
        shown = p
        selection = []
    }

    public func zoom(toBreadcrumb id: Int32) {
        guard let v = view, v.contains(id) else { return }
        shown = id
        selection = []
    }

    /// Return and Escape belong to the Disk Map; the Cleanup tab's list has its own keys.
    public func returnPressed() { if tab == .diskMap { zoomIntoSelection() } }
    public func escapePressed() { if tab == .diskMap { zoomOut() } }

    /// Return: zoom into the selected folder when exactly one is selected.
    public func zoomIntoSelection() {
        guard selection.count == 1, let id = selection.first else { return }
        zoom(into: id)
    }

    // MARK: Selection

    /// A click on a map tile: select it, or with `extend` (⌘) add or remove it. A nil folder clears.
    public func select(folder: Int32?, extend: Bool) {
        guard let folder else {
            if !extend { selection = [] }
            return
        }
        if extend {
            if selection.contains(folder) { selection.remove(folder) } else { selection.insert(folder) }
        } else {
            selection = [folder]
        }
    }

    // MARK: Layout and list

    /// The layout of the shown folder for a canvas size, cached per (view, folder, size, mode).
    public func layout(size: CGSize) -> MapLayout {
        guard let v = view else { return MapLayout() }
        let key = LayoutKey(
            view: v.id, shown: shown, width: Double(size.width), height: Double(size.height), mode: sizeMode)
        if key == layoutKey { return cachedLayout }
        cachedLayout = MapLayouter.build(v, node: shown, size: size, mode: sizeMode)
        layoutKey = key
        return cachedLayout
    }

    /// The shown folder's live children, largest first in the current mode, then its own files.
    public var rows: [FolderRow] {
        guard let v = view else { return [] }
        let total = max(v.total(of: shown, mode: sizeMode), 1)
        let gone = removedNodes
        var out: [FolderRow] = v.children(of: shown).map { c in
            let b = v.total(of: c, mode: sizeMode)
            return FolderRow(
                id: c, kind: .folder, name: v.name(of: c), bytes: b, share: Double(b) / Double(total),
                safety: v.safety(of: c), removed: gone.contains(c))
        }
        out.sort { $0.bytes > $1.bytes }
        let own = v.own(of: shown, mode: sizeMode)
        if own > 0 {
            out.append(
                FolderRow(
                    id: -1, kind: .files, name: "", bytes: own, share: Double(own) / Double(total), safety: nil,
                    removed: false))
        }
        return out
    }
}

extension ProgressSnapshot {
    init(_ p: ScanProgress) {
        self.init()
        dirs = p.dirs.load(ordering: .relaxed)
        files = p.files.load(ordering: .relaxed)
        bytes = p.bytes.load(ordering: .relaxed)
    }
}

// MARK: Removal (09 §8, §9)

extension AppModel {
    /// Folders of the shown tree whose removal went through and whose update has not been published yet.
    public var removedNodes: Set<Int32> {
        guard !removedPaths.isEmpty, let v = view else { return [] }
        return Set(removedPaths.compactMap { v.node(at: $0) })
    }

    /// Why the selected folders cannot go to the Trash; nil when they can. An empty selection is refused too.
    public func trashNotice(for ids: Set<Int32>) -> TrashNotice? {
        let ids = ids.filter { $0 >= 0 }
        guard let v = view, !ids.isEmpty else { return .selectFolder }
        if let busy = busyNotice { return busy }
        guard let (path, why) = MapRemoval.refusal(of: ids, in: v, shown: shown, home: home) else { return nil }
        return .refused(why, path: ids.count > 1 ? Scope.tilde(path, home: home) : nil)
    }

    /// Nothing is removed while Finder empties the Trash (from the confirmation on, as the event may be sent at any
    /// moment), while a run is going or on last-known numbers; nil when none is so.
    public var busyNotice: TrashNotice? {
        if isEmptyingTrash { return .waitForEmptying }
        if duplicatesPhase == .comparing { return isStopping ? .waitForCompareStop : .waitForCompare }
        if isStopping { return .waitForStop }
        return isRunning || isLastKnown ? .waitForScan : nil
    }

    /// `trashNotice` in English.
    public func trashRefusal(for ids: Set<Int32>) -> String? { trashNotice(for: ids)?.english }

    /// Move to Trash… for the selection (⌘⌫, the menus): the confirmation sheet, or the reason as a notice.
    public func requestTrash(_ ids: Set<Int32>) {
        let ids = ids.filter { $0 >= 0 }
        if let why = trashNotice(for: ids) {
            notice = why
            return
        }
        guard let v = view else { return }
        let items = MapRemoval.candidates(for: ids, in: v, home: home, mode: sizeMode)
        removalRequest = RemovalRequest(origin: .map, plan: RemovalPlan(selected: items))
    }

    /// Clean… is offered: something is checked, nothing runs, the numbers are current (09 §5.3) and Finder is not
    /// emptying the Trash.
    public var canClean: Bool { busyNotice == nil && selectedCount > 0 }

    /// Clean… for the Cleanup tab's checked rows.
    public func requestCleanup() {
        guard busyNotice == nil else { return }
        let plan = RemovalPlan(selected: cleanupSelection.selected(in: candidates))
        guard !plan.isEmpty else { return }
        removalRequest = RemovalRequest(origin: .cleanup, plan: plan)
    }

    public func cancelRequest() {
        removalRequest = nil
        updateEmptiedTrash()
    }

    /// Cleanup tab: the bytes of the checked rows.
    public var selectedBytes: Int64 { cleanupSelection.totalBytes(in: candidates) }
    public var selectedCount: Int { cleanupSelection.selected(in: candidates).count }
    /// Everything the tab could clean, for its label.
    public var cleanupTotal: Int64? {
        cleanupPhase == .ready ? candidates.filter(\.isActionable).reduce(0) { $0 + $1.bytes } : nil
    }

    /// Clean or Move to Trash was pressed: only `Cleanup.executeReporting` removes anything (09 §9.4). Refused when a
    /// run started under the confirmation or left last-known numbers (09 §9.7), and while Finder empties the Trash.
    public func confirmRemoval() {
        guard let request = removalRequest, !removalBusy else { return }
        removalRequest = nil
        if let busy = busyNotice {
            notice = busy
            return
        }
        removalRun = RemovalRun(origin: request.origin, plan: request.plan)
        removalBusy = true
        let (items, home, trasher, runner) = (request.plan.items, home, trasher, runner)
        removalTask = Task { [weak self] in
            let (arrived, continuation) = AsyncStream.makeStream(of: (id: String, outcome: Cleanup.Outcome).self)
            // A task of its own: Stop cancels the removal, not the rows of what was done until then.
            let rows = Task { [weak self] in
                for await item in arrived { self?.removalRun?.outcomes[item.id] = item.outcome }
            }
            let report = await Cleanup.executeReporting(items, home: home, trasher: trasher, runner: runner) {
                continuation.yield(($0.id, $1))
            }
            continuation.finish()
            await rows.value
            self?.finishRemoval(report.results, stoppedEarly: report.stoppedEarly)
        }
    }

    /// Stop: the running command is stopped and nothing further is touched.
    public func stopRemoval() { removalTask?.cancel() }

    public func dismissRun() {
        guard removalRun?.isFinished == true else { return }
        removalRun = nil
    }

    private func finishRemoval(_ results: [(Candidate, Cleanup.Outcome)], stoppedEarly: Bool) {
        removalRun?.outcomes = Dictionary(results.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        removalRun?.stoppedEarly = stoppedEarly
        removalRun?.isFinished = true
        removalBusy = false
        refreshSpace()
        let ofDuplicates = removalRun?.origin == .duplicates
        if ofDuplicates { updateDuplicates(after: results) }
        var changed = false
        for (c, outcome) in results {
            switch outcome {
            case .trashed:
                removedPaths.insert(c.path)
                cleanupSelection.forgetChoice(c.id)
                changed = true
            case .commandRan, .commandShared:
                cleanupSelection.forgetChoice(c.id)
                // A tool changed what is on disk; the folder was not moved, so the update shows the new sizes.
                changed = true
            case .failed(let why):
                if why != .pathChanged { changed = true }
            case .nothingToDo: break
            }
        }
        selection = []
        // The update comes next; until it publishes a new view the removed folders are drawn as removed.
        if changed {
            // What the tools said is old now, also when the update does not finish and the user tries again later.
            tools = nil
            run(session(for: scope.root), job: .afterRemoval, keepsDuplicates: ofDuplicates)
        } else {
            updateEmptiedTrash()
        }
        // The Trash grew by what moved; while the update runs the request waits for it (10 §4.4).
        requestTrashMeasure()
    }

    /// Show in Disk Map: the node's parent is shown, the node selected. The scanned folder itself is just shown.
    public func showInDiskMap(path: String) {
        guard let v = view, let node = v.node(at: path) else { return }
        let parent = v.parent(of: node)
        tab = .diskMap
        shown = parent ?? node
        selection = parent == nil ? [] : [node]
    }
}

// MARK: Duplicate files (09 §9.6)

extension AppModel {
    /// Find Duplicates is offered: the home folder has a current tree and its cleanup list, and nothing runs. Not while
    /// Finder empties the Trash either: the update after it would drop the result.
    public var canFindDuplicates: Bool { cleanupPhase == .ready && canScan && !isLastKnown && !isEmptyingTrash }

    /// Find Duplicates: picks the files on the home session, which owns the tree, then reads them on a queue of their
    /// own. A job like a scan: Stop reaches it, and the Trash is not measured meanwhile.
    public func findDuplicates() {
        guard canFindDuplicates else { return }
        dropDuplicates()
        duplicatesPhase = .comparing
        let live = DuplicateProgress()
        let light = lightMode
        let token = beginJob()
        activeChains += 1
        let (session, finder, listed) = (session(for: home), duplicateFinder, candidates)
        duplicatesTask = Task { [weak self] in
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.duplicateProgress = DuplicateProgressSnapshot(live)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            var found: Duplicates.Result?
            if let plan = await session.duplicatePlan(listed: listed, finder: finder), !token.isCancelled {
                found = await finder.compareOnQueue(plan, light: light, progress: live, cancel: token)
            }
            ticker.cancel()
            guard let self else { return }
            // A Stop that came after the last read counts too: the user has given the result up.
            if let found, !token.isCancelled {
                duplicateGroups = found.groups.map { DuplicateSet($0) }
                duplicatesSkipped = found.skipped.count
                duplicatesPhase = .ready
            } else {
                duplicatesPhase = .stopped
            }
            endJob(token)
            // Nothing on disk changed; only what was asked for meanwhile is measured.
            activeChains -= 1
            startTrashMeasure()
        }
    }

    /// Checks or unchecks a file. The last unchecked file of a group stays unchecked.
    public func toggleDuplicate(_ id: String) {
        for group in duplicateGroups {
            guard let file = group.files.first(where: { $0.id == id }) else { continue }
            guard group.canToggle(file, choice: duplicateChoice) else { return }
            if duplicateChoice.remove(id) == nil { duplicateChoice.insert(id) }
            return
        }
    }

    /// What moving the checked files frees, once the Trash is emptied.
    public var duplicateBytes: Int64 {
        duplicateGroups.reduce(0) { sum, group in
            sum + group.files.reduce(0) { duplicateChoice.contains($1.id) ? $0 + $1.bytes : $0 }
        }
    }

    /// The section's own Move to Trash… is offered.
    public var canMoveDuplicates: Bool { busyNotice == nil && removalRequest == nil && !duplicateChoice.isEmpty }

    /// Move to Trash… of the section: the checked files only, never together with the tab's other items, so a folder
    /// that holds a kept copy cannot go in the same run.
    public func requestDuplicateRemoval() {
        guard canMoveDuplicates else { return }
        var items: [Candidate] = []
        for group in duplicateGroups {
            guard let chosen = group.candidates(choice: duplicateChoice) else { return }
            items += chosen
        }
        let plan = RemovalPlan(selected: items)
        guard !plan.isEmpty else { return }
        removalRequest = RemovalRequest(origin: .duplicates, plan: plan)
    }

    /// After the section's own removal: what moved leaves its group, and so does a file that is no longer known to be
    /// a copy, the kept one included. Files the system could not move stay.
    func updateDuplicates(after results: [(Candidate, Cleanup.Outcome)]) {
        var gone: Set<String> = []
        for (c, outcome) in results {
            switch outcome {
            case .failed(.keptCopyChanged):
                let kept = duplicateGroups.lazy.flatMap(\.files).first { $0.path == c.duplicate?.keptPath }
                if let kept { gone.insert(kept.id) }
            // Nothing was found out about the file: it stays in its group.
            case .failed(.system), .failed(.duplicatesBusy), .failed(.mixedRun): break
            default: gone.insert(c.id)
            }
        }
        duplicateGroups = duplicateGroups.compactMap { $0.without(gone) }
        let left = Set(duplicateGroups.lazy.flatMap(\.files).map(\.id))
        duplicateChoice.formIntersection(left)
        // Without the copy that was to stay every file of a group could be checked.
        for group in duplicateGroups where group.kept(choice: duplicateChoice) == nil {
            duplicateChoice.subtract(group.files.map(\.id))
        }
    }

    private func dropDuplicates() {
        guard duplicatesPhase != .idle else { return }
        duplicatesPhase = .idle
        duplicateGroups = []
        duplicateChoice = []
        duplicatesSkipped = 0
        duplicateProgress = DuplicateProgressSnapshot()
    }
}
