import AppCore
import CleanCore
import SwiftUI

/// "Duplicate files" at the end of the Cleanup list (09 §9.6): nothing is read before the button is clicked.
struct DuplicatesSection: View {
    let model: AppModel

    var body: some View {
        Section {
            switch model.duplicatesPhase {
            case .idle:
                intro(Text("Find files of 50 MB or more with the same content.", bundle: .module))
            case .stopped:
                intro(Text("The comparison was stopped.", bundle: .module))
            case .comparing:
                comparing
            case .ready:
                ready
            }
        } header: {
            Text("Duplicate files", bundle: .module).font(.headline)
        }
    }

    private func intro(_ text: Text) -> some View {
        HStack {
            text.foregroundStyle(.secondary)
            Spacer()
            Button {
                model.findDuplicates()
            } label: {
                Text("Find Duplicates", bundle: .module)
            }
            .disabled(!model.canFindDuplicates)
        }
    }

    @ViewBuilder private var comparing: some View {
        let p = model.duplicateProgress
        VStack(alignment: .leading, spacing: 4) {
            if p.totalFiles > 0 {
                ProgressView(value: p.fraction)
                Text("Comparing \(p.files) of \(p.totalFiles) files", bundle: .module)
                    .monospacedDigit().foregroundStyle(.secondary)
            } else {
                // The files are still being picked.
                ProgressView().progressViewStyle(.linear)
                Text("Comparing…", bundle: .module).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var ready: some View {
        if model.duplicateGroups.isEmpty {
            Text("No duplicate files of 50 MB or more.", bundle: .module).foregroundStyle(.secondary)
        }
        ForEach(model.duplicateGroups) { DuplicateGroupRow(model: model, group: $0) }
        if model.duplicatesSkipped > 0 {
            Text(
                "Not compared: \(model.duplicatesSkipped) files (changed, unreadable or only in the cloud)",
                bundle: .module
            )
            .font(.callout).foregroundStyle(.secondary)
        }
        if !model.duplicateGroups.isEmpty {
            HStack {
                Text(
                    "\(model.duplicateChoice.count) copies selected · \(Format.bytes(model.duplicateBytes))",
                    bundle: .module
                ).monospacedDigit()
                Spacer()
                Button {
                    model.requestDuplicateRemoval()
                } label: {
                    Text("Move to Trash…", bundle: .module)
                }
                .disabled(!model.canMoveDuplicates)
                .help(model.busyNotice.map(Words.text) ?? "")
            }
        }
    }
}

private struct DuplicateGroupRow: View {
    let model: AppModel
    let group: DuplicateSet

    var body: some View {
        let kept = group.kept(choice: model.duplicateChoice)
        DisclosureGroup {
            ForEach(group.files) { DuplicateFileRow(model: model, group: group, file: $0, isKept: $0.id == kept?.id) }
        } label: {
            Text(title(kept)).lineLimit(1).truncationMode(.middle)
        }
    }

    private func title(_ kept: DuplicateFile?) -> String {
        let name = ((kept?.path ?? "") as NSString).lastPathComponent
        return String(
            localized: "\(name) · \(group.files.count) copies · \(Format.bytes(group.size)) each", bundle: .module)
    }
}

private struct DuplicateFileRow: View {
    let model: AppModel
    let group: DuplicateSet
    let file: DuplicateFile
    let isKept: Bool

    var body: some View {
        let folder = (file.path as NSString).deletingLastPathComponent
        HStack(alignment: .top, spacing: 8) {
            if file.stays == nil {
                Toggle(
                    isOn: Binding(
                        get: { model.duplicateChoice.contains(file.id) },
                        set: { _ in model.toggleDuplicate(file.id) })
                ) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .disabled(model.isRunning || !group.canToggle(file, choice: model.duplicateChoice))
            } else {
                Color.clear.frame(width: 16, height: 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(Format.tilde(file.path)).lineLimit(1).truncationMode(.middle)
                if let caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            // What moving it frees; nothing is said for a file that cannot be moved.
            if file.stays == nil { Text(Format.bytes(file.bytes)).monospacedDigit() }
        }
        .contextMenu {
            Button {
                FolderActions.reveal(path: file.path)
            } label: {
                Text("Reveal in Finder", bundle: .module)
            }
            // The map has folders only: the file's own is shown.
            Button {
                model.showInDiskMap(path: folder)
            } label: {
                Text("Show in Disk Map", bundle: .module)
            }
            .disabled(model.view?.node(at: folder) == nil)
        }
    }

    private var caption: String? {
        let kept = isKept ? String(localized: "Kept", bundle: .module) : nil
        let parts = [kept, file.stays.map(reason)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func reason(_ stays: DuplicateFile.Stays) -> String {
        switch stays {
        case .sharesData: String(localized: "shares its data with another file", bundle: .module)
        case .hardLink: String(localized: "hard link", bundle: .module)
        case .inRepository: String(localized: "in a git repository", bundle: .module)
        case .inUse: String(localized: "in use", bundle: .module)
        }
    }
}
