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
        scope: Scope = .home, engine: any ScanEngine = SystemEngine(), defaults: UserDefaults = .standard
    ) {
        self.scope = scope
        self.engine = engine
        self.defaults = defaults
        self.sizeMode = defaults.string(forKey: "sizeMode") == "allocated" ? .allocated : .cloneAware
    }

    // MARK: State the views read

    public var view: TreeView? { state.view }
    public var isRunning: Bool { state.isRunning }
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
        open(.home)
    }

    public func setSizeMode(_ mode: MapSizeMode) {
        sizeMode = mode
        defaults.set(mode == .allocated ? "allocated" : "onDisk", forKey: "sizeMode")
    }

    /// Opens a scope: load, update or scan (09 §5.1). Ignored while a scan runs (09 §5.4).
    public func open(_ newScope: Scope, forceFull: Bool = false) {
        guard !isRunning else { return }
        if newScope != scope || sessions[newScope.root] == nil {
            scope = newScope
            state = SessionState()
            progress = ProgressSnapshot()
            shown = 0
            selection = []
            layoutKey = nil
        }
        let session =
            sessions[newScope.root]
            ?? {
                let s = ScanSession(rootPath: newScope.root, engine: engine)
                sessions[newScope.root] = s
                return s
            }()
        run(session, forceFull: forceFull)
    }

    /// Refresh (step 1 to 5 again) and Rescan (full scan only) of the current scope.
    public func refresh() { open(scope) }
    public func rescan() { open(scope, forceFull: true) }

    /// Waits for the running scan to finish (tests).
    public func finished() async { await runTask?.value }

    private func run(_ session: ScanSession, forceFull: Bool) {
        let live = ScanProgress()
        let (stream, continuation) = AsyncStream.makeStream(of: SessionState.self)
        // The first state is "running" at once, so Refresh and the scope menu are off before the session starts.
        state.phase = .scanning(reason: nil)
        if state.view != nil { state.phase = .updating }
        runTask = Task { [weak self] in
            let worker = Task.detached {
                await session.open(forceFull: forceFull, progress: live) { continuation.yield($0) }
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
        var out: [FolderRow] = v.children(of: shown).map { c in
            let b = v.total(of: c, mode: sizeMode)
            return FolderRow(
                id: c, kind: .folder, name: v.name(of: c), bytes: b, share: Double(b) / Double(total),
                safety: v.safety(of: c))
        }
        out.sort { $0.bytes > $1.bytes }
        let own = v.own(of: shown, mode: sizeMode)
        if own > 0 {
            out.append(
                FolderRow(id: -1, kind: .files, name: "", bytes: own, share: Double(own) / Double(total), safety: nil))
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
