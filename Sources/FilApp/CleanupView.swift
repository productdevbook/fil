import AppCore
import CleanCore
import SwiftUI

/// The Cleanup tab: candidates by safety, then by rule, with checkboxes from `CleanupSelection` (09 §9.2).
struct CleanupView: View {
    @Bindable var model: AppModel
    @State private var careful: Candidate?

    var body: some View {
        VStack(spacing: 0) {
            if model.cleanupPhase == .scanning {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Scanning…", bundle: .module).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.cleanupPhase == .failed {
                VStack(spacing: 12) {
                    Text(
                        "Fil has no up-to-date scan of your home folder, so it cannot list what to clean up.",
                        bundle: .module
                    )
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    Button {
                        model.retryCleanup()
                    } label: {
                        Text("Try Again", bundle: .module)
                    }
                    .disabled(!model.canScan)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
            Divider()
            bottomBar
        }
        .alert(
            Text("Select this item?", bundle: .module),
            isPresented: Binding(get: { careful != nil }, set: { if !$0 { careful = nil } }),
            presenting: careful
        ) { c in
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
            Button {
                model.cleanupSelection.set(c, to: true, confirmed: true)
            } label: {
                Text("Select", bundle: .module)
            }
        } message: { c in
            Text("\(Format.tilde(c.path)) is careful: your data. \(note(c) ?? "")", bundle: .module)
        }
    }

    private var list: some View {
        List {
            if model.candidates.isEmpty {
                Text("Nothing to clean up.", bundle: .module).foregroundStyle(.secondary)
            }
            ForEach(CleanupList.sections(model.candidates)) { section in
                Section {
                    ForEach(section.groups) { group in
                        GroupRow(model: model, group: group)
                        ForEach(group.rows) { row in
                            switch row {
                            case .item(let c):
                                ItemRow(model: model, candidate: c, ask: { careful = $0 })
                            case .project(let g, let members):
                                ProjectRow(model: model, group: g, members: members, ask: { careful = $0 })
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(title(section.safety)).foregroundStyle(section.safety.tint).font(.headline)
                        Spacer()
                        Text(Format.bytes(section.bytes)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            if !model.skippedCommands.isEmpty {
                Section {
                    ForEach(model.skippedCommands, id: \.self) { line in
                        Text("Not checked: \(line)", bundle: .module).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            DuplicatesSection(model: model)
        }
        .listStyle(.inset)
    }

    private var bottomBar: some View {
        HStack {
            Text(
                "\(model.selectedCount) items selected · \(Format.bytes(model.selectedBytes))", bundle: .module
            ).monospacedDigit()
            Spacer()
            Button {
                model.requestCleanup()
            } label: {
                Text("Clean…", bundle: .module)
            }
            .disabled(!model.canClean)
            .help(model.busyNotice.map(Words.text) ?? "")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func title(_ safety: Safety) -> String {
        switch safety {
        case .safe: String(localized: "Safe to clean", bundle: .module)
        case .review: String(localized: "Review first", bundle: .module)
        case .careful: String(localized: "Careful: your data", bundle: .module)
        }
    }

    private func note(_ c: Candidate) -> String? { c.note.map { CandidateText.text($0) } }
}

private struct GroupRow: View {
    @Bindable var model: AppModel
    let group: CleanupGroup

    var body: some View {
        let state = model.cleanupSelection.state(of: group.items)
        HStack(spacing: 8) {
            Toggle(
                isOn: Binding(
                    get: { state == .on },
                    set: { _ in model.cleanupSelection.toggleGroup(group.items) })
            ) {
                EmptyView()
            }
            .toggleStyle(MixedCheckbox(mixed: state == .mixed))
            .disabled(state == .unavailable)
            VStack(alignment: .leading, spacing: 1) {
                Text(Words.ruleTitle(group)).fontWeight(.semibold)
                if let pack = group.pack {
                    Text(Words.packCaption(pack)).font(.caption).foregroundStyle(.secondary)
                    Text(Words.ruleExplanation(group)).font(.caption).foregroundStyle(.secondary)
                }
                Text("\(group.items.count) items", bundle: .module).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(Format.bytes(group.bytes)).monospacedDigit()
        }
        .help(Words.ruleExplanation(group))
    }
}

/// A project group of `project-artifacts` (04 §12.12): collapsed, with a checkbox over its members; expanded, one
/// ordinary row per member.
private struct ProjectRow: View {
    @Bindable var model: AppModel
    let group: CandidateGroup
    let members: [Candidate]
    let ask: (Candidate) -> Void

    var body: some View {
        let state = model.cleanupSelection.state(of: members)
        DisclosureGroup {
            ForEach(members, id: \.id) { c in
                ItemRow(model: model, candidate: c, ask: ask)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Toggle(
                    isOn: Binding(
                        get: { state == .on },
                        set: { _ in model.cleanupSelection.toggleGroup(members) })
                ) {
                    EmptyView()
                }
                .toggleStyle(MixedCheckbox(mixed: state == .mixed))
                .disabled(state == .unavailable)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Words.groupTitle(group, folders: members.count)).lineLimit(1).truncationMode(.middle)
                    Text(
                        CandidateText.text(
                            .projectArtifact(kind: group.kind.displayName, daysSinceManifest: group.daysSinceChange))
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    Text("Trash", bundle: .module).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(Format.bytes(members.reduce(0) { $0 + $1.bytes })).monospacedDigit()
            }
        }
        .padding(.leading, 22)
        .contextMenu {
            Button {
                FolderActions.reveal(path: group.root)
            } label: {
                Text("Reveal in Finder", bundle: .module)
            }
            Button {
                model.showInDiskMap(path: group.root)
            } label: {
                Text("Show in Disk Map", bundle: .module)
            }
            .disabled(model.view?.node(at: group.root) == nil)
        }
    }
}

private struct ItemRow: View {
    @Bindable var model: AppModel
    let candidate: Candidate
    let ask: (Candidate) -> Void

    var body: some View {
        let c = candidate
        HStack(alignment: .top, spacing: 8) {
            if c.isActionable {
                Toggle(
                    isOn: Binding(
                        get: { model.cleanupSelection.isSelected(c.id) },
                        set: { on in
                            if model.cleanupSelection.set(c, to: on) == .needsConfirmation { ask(c) }
                        })
                ) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
            } else {
                Color.clear.frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(Format.tilde(c.path)).lineLimit(1).truncationMode(.middle)
                if let label = PackWords.rowLabel(c, note: CandidateText.text, language: Words.language),
                    let kind = c.pack?.kind
                {
                    // A rule pack item: its entry title (or the note) and the kind label (chapter 11 §10).
                    Text(verbatim: label + " · " + Words.kindLabel(kind)).font(.caption).foregroundStyle(.secondary)
                } else if let n = c.note {
                    Text(CandidateText.text(n)).font(.caption).foregroundStyle(.secondary)
                }
                switch c.removal {
                case .trash: Text("Trash", bundle: .module).font(.caption).foregroundStyle(.secondary)
                case .command(let argv):
                    Text("Command: \(argv.joined(separator: " ")) (permanent)", bundle: .module)
                        .font(.caption).foregroundStyle(.orange)
                case .none:
                    HStack(spacing: 8) {
                        Text("Empty the Trash in Finder to free this.", bundle: .module)
                            .font(.caption).foregroundStyle(.secondary)
                        EmptyTrashButton(model: model)
                    }
                }
            }
            Spacer(minLength: 8)
            Text(Format.bytes(c.bytes)).monospacedDigit()
        }
        .padding(.leading, 22)
        .help(Words.packHelp(c))
        .contextMenu {
            if case .trash = c.removal {
                Button {
                    FolderActions.reveal(path: c.path)
                } label: {
                    Text("Reveal in Finder", bundle: .module)
                }
            }
            Button {
                model.showInDiskMap(path: c.path)
            } label: {
                Text("Show in Disk Map", bundle: .module)
            }
            .disabled(model.view?.node(at: c.path) == nil)
        }
    }
}

/// A checkbox that can show the mixed state of a group.
private struct MixedCheckbox: ToggleStyle {
    let mixed: Bool

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            Image(systemName: mixed ? "minus.square.fill" : configuration.isOn ? "checkmark.square.fill" : "square")
                .foregroundStyle(mixed || configuration.isOn ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }
}

/// `CandidateNote` in words (the cases are typed so the app can localize them).
enum CandidateText {
    static func text(_ note: CandidateNote) -> String {
        switch note {
        case .appRunning: String(localized: "the app is running", bundle: .module)
        case .macOSComponent: String(localized: "macOS component", bundle: .module)
        case .emptyTrashInFinder: String(localized: "Empty the Trash in Finder", bundle: .module)
        case .projectArtifact(let kind, let days):
            String(localized: "\(kind), project untouched \(days) days", bundle: .module)
        case .androidSystemImage(let name):
            String(localized: "\(name), no emulator uses it", bundle: .module)
        case .simulatorRuntime(let name):
            String(localized: "\(name), no simulator uses it", bundle: .module)
        case .dockerEstimate:
            String(localized: "size reported by Docker; its disk image shrinks later", bundle: .module)
        case .customCacheLocation(let tool):
            String(localized: "\(tool) keeps its cache in a non-default folder", bundle: .module)
        case .appData(let app): String(localized: "\(app)", bundle: .module)
        case .installer(let days): String(localized: "downloaded \(days) days ago", bundle: .module)
        case .largeOld(let days): String(localized: "untouched about \(days) days", bundle: .module)
        case .duplicate(let kept): String(localized: "same content as \(kept)", bundle: .module)
        }
    }
}
