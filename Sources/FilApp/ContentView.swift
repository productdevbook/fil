import AppCore
import AppKit
import SwiftUI

/// The window: toolbar, status line, then the Disk Map with its list. The Cleanup tab and the banners of 09 §6 slot
/// in between the status line and the content.
struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            StatusBar(model: model)
            Divider()
            Banners(model: model)
            content
        }
        .sheet(item: Binding(get: { model.removalRequest }, set: { if $0 == nil { model.cancelRequest() } })) {
            ConfirmSheet(model: model, request: $0)
        }
        .sheet(item: Binding(get: { model.removalRun }, set: { if $0 == nil { model.dismissRun() } })) {
            RunSheet(model: model, run: $0)
        }
        .modifier(EmptyTrashAlerts(model: model))
        .alert(
            Text("Cannot move to the Trash", bundle: .module),
            isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
        ) {
            Button {
            } label: {
                Text("OK", bundle: .module)
            }
        } message: {
            Text(model.notice.map(Words.text) ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .navigation) { ScopeMenu(model: model) }
            ToolbarItem(placement: .principal) {
                Picker(selection: $model.tab) {
                    Text("Disk Map", bundle: .module).tag(AppTab.diskMap)
                    Text(cleanupLabel).tag(AppTab.cleanup)
                } label: {
                    Text("View", bundle: .module)
                }
                .pickerStyle(.segmented)
            }
            ToolbarItemGroup {
                Button {
                    model.refresh()
                } label: {
                    Label {
                        Text("Refresh", bundle: .module)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .help(Text("Look for changes since the last scan", bundle: .module))
                .disabled(!model.canScan)
                Button {
                    model.rescan()
                } label: {
                    Label {
                        Text("Rescan", bundle: .module)
                    } icon: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                }
                .help(Text("Scan everything again", bundle: .module))
                .disabled(!model.canScan)
                Picker(selection: sizeMode) {
                    Text("On Disk", bundle: .module).tag(SizeChoice.onDisk)
                    Text("Allocated", bundle: .module).tag(SizeChoice.allocated)
                } label: {
                    Text("Size", bundle: .module)
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $model.lightMode) {
                    Label {
                        Text("Light Mode", bundle: .module)
                    } icon: {
                        Image(systemName: "leaf")
                    }
                }
                .toggleStyle(.button)
                .help(Text("Scan slower in the background so other apps stay fast", bundle: .module))
            }
        }
        .background { KeyShortcuts(model: model) }
    }

    private var cleanupLabel: String {
        guard let total = model.cleanupTotal, total > 0 else { return String(localized: "Cleanup", bundle: .module) }
        return String(localized: "Cleanup · \(Format.bytes(total))", bundle: .module)
    }

    private var sizeMode: Binding<SizeChoice> {
        Binding(get: { SizeChoice(model.sizeMode) }, set: { model.setSizeMode($0.mode) })
    }

    @ViewBuilder private var content: some View {
        if model.tab == .cleanup {
            CleanupView(model: model)
        } else if model.view != nil {
            HSplitView {
                DiskMapView(model: model)
                    .frame(minWidth: 420)
                FolderList(model: model)
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 420)
            }
        } else if model.state.phase == .stopped {
            VStack(spacing: 12) {
                Text("The scan was stopped. Nothing was saved.", bundle: .module).foregroundStyle(.secondary)
                HStack {
                    Button {
                        model.refresh()
                    } label: {
                        Text("Scan Again", bundle: .module)
                    }
                    Button {
                        chooseFolder(model)
                    } label: {
                        Text("Choose Folder…", bundle: .module)
                    }
                }
                .disabled(!model.canScan)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if case .failed(let message) = model.state.phase {
            VStack(spacing: 12) {
                Text(message).foregroundStyle(.secondary)
                Button {
                    chooseFolder(model)
                } label: {
                    Text("Choose Folder…", bundle: .module)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text(model.statusLine.text).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Return zooms into the selected folder, Escape out of the shown one (09 §7.3).
private struct KeyShortcuts: View {
    let model: AppModel

    var body: some View {
        ZStack {
            Button("") { model.returnPressed() }.keyboardShortcut(.return, modifiers: [])
            Button("") { model.escapePressed() }.keyboardShortcut(.escape, modifiers: [])
            Button("") { if model.tab == .diskMap { model.requestTrash(model.selection) } }
                .keyboardShortcut(.delete, modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

struct StatusBar: View {
    let model: AppModel

    var body: some View {
        let line = model.statusLine
        HStack(spacing: 8) {
            if model.isRunning { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                Text(statusText(line)).monospacedDigit().lineLimit(1).truncationMode(.middle)
                if let shared = line.sharedText { Text(shared).foregroundStyle(.secondary).font(.caption) }
            }
            if model.canStop { StopButton(model: model) }
            Spacer()
            SpaceItems(model: model)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// While a run started in light mode is going, the line says so (09 §11).
    private func statusText(_ line: StatusLine) -> String {
        guard model.runIsLight, model.state.isRunning else { return line.text }
        return String(localized: "\(line.text) · light mode", bundle: .module)
    }
}

/// Free space and the Trash, right-aligned (10 §3, §4.3, §6). Each shows once it is known.
private struct SpaceItems: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if let space = model.volumeSpace {
                Text("\(Format.bytes(space.bytes)) free", bundle: .module)
                    .monospacedDigit()
                    .help(
                        space.volumeName.isEmpty
                            ? Text("Available, including space macOS can free up by itself", bundle: .module)
                            : Text(
                                "Available on \(space.volumeName), including space macOS can free up by itself",
                                bundle: .module))
            }
            if model.finderIsEmptying {
                Text("Finder is emptying the Trash…", bundle: .module)
            }
            if let line = model.trashLine {
                Label {
                    Text(line.text).monospacedDigit()
                } icon: {
                    Image(systemName: "trash")
                }
                .help(line.help)
                EmptyTrashButton(model: model)
            }
        }
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
    }
}

extension AppModel {
    /// The Trash item of the status bar (10 §4.3); nil until the first measurement starts, `Trash …` before the first
    /// one ends.
    fileprivate var trashLine: (text: String, help: String)? {
        guard let size = trashSize else {
            return isMeasuringTrash ? (String(localized: "Trash …", bundle: .module), "") : nil
        }
        let time = trashMeasuredAt?.formatted(date: .omitted, time: .shortened) ?? ""
        let measured = String(localized: "Measured at \(time)", bundle: .module)
        switch size.display(allocated: sizeMode == .allocated) {
        case .empty:
            return (String(localized: "Trash empty", bundle: .module), measured)
        case .size(let n):
            let why = String(
                localized: "Moved to the Trash but not yet freed. Empty the Trash to get this space back.",
                bundle: .module)
            return (String(localized: "Trash \(Format.bytes(n))", bundle: .module), why + " " + measured)
        case .atLeast(let n):
            let why = String(localized: "Some folders in the Trash could not be read.", bundle: .module)
            return (String(localized: "Trash at least \(Format.bytes(n))", bundle: .module), why + " " + measured)
        case .unknown:
            return (
                String(localized: "Trash: size unknown", bundle: .module),
                String(localized: "Fil needs Full Disk Access to see inside the Trash.", bundle: .module)
            )
        }
    }
}

/// Stop for a running scan, update or compare of files (10 §2.4, 09 §9.6), ⌘. as everywhere on macOS. Shown only while one runs, so it is
/// never offered during a removal or while only the cleanup rules run.
private struct StopButton: View {
    let model: AppModel

    var body: some View {
        Button {
            model.stop()
        } label: {
            if model.isStopping {
                Text("Stopping…", bundle: .module)
            } else {
                Text("Stop", bundle: .module)
            }
        }
        .controlSize(.small)
        .keyboardShortcut(".", modifiers: .command)
        .disabled(model.isStopping)
        .help(
            model.duplicatesPhase == .comparing
                ? Text("Stop comparing. No result is shown.", bundle: .module)
                : Text("Stop the scan. Nothing is saved; the last results stay, marked.", bundle: .module))
    }
}

/// Home, Macintosh HD, Choose Folder… (09 §4). Disabled while a scan runs.
struct ScopeMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button {
                model.open(.home)
            } label: {
                Text("Home", bundle: .module)
            }
            Button {
                model.open(.disk)
            } label: {
                Text("Macintosh HD", bundle: .module)
            }
            Divider()
            Button {
                chooseFolder(model)
            } label: {
                Text("Choose Folder…", bundle: .module)
            }
        } label: {
            Label(model.scopeTitle, systemImage: "internaldrive")
        }
        .disabled(!model.canScan)
        .help(model.scope.root)
    }
}

@MainActor func chooseFolder(_ model: AppModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = String(localized: "Scan", bundle: .module)
    guard panel.runModal() == .OK, let url = panel.url, let root = Scope.resolved(url.path) else { return }
    model.open(.folder(root))
}
