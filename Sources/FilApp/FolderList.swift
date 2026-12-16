import AppCore
import SwiftUI

/// The shown folder's folders, largest first, beside the map. Shares the map's selection (09 §7.5).
struct FolderList: View {
    @Bindable var model: AppModel

    var body: some View {
        List(model.rows, selection: $model.selection) { row in
            FolderRowView(row: row)
                .selectionDisabled(row.kind == .files)
                .listRowSeparator(.hidden)
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: Int32.self) { ids in
            let folders = ids.filter { $0 >= 0 }
            if let view = model.view, !folders.isEmpty {
                if folders.count == 1, let id = folders.first {
                    Button {
                        model.zoom(into: id)
                    } label: {
                        Text("Open", bundle: .module)
                    }
                }
                Button {
                    FolderActions.reveal(folders, in: view)
                } label: {
                    Text("Reveal in Finder", bundle: .module)
                }
                Button {
                    FolderActions.copyPath(folders, in: view)
                } label: {
                    Text("Copy Path", bundle: .module)
                }
                Divider()
                let refusal = model.trashNotice(for: Set(folders))
                Button {
                    model.requestTrash(Set(folders))
                } label: {
                    Text("Move to Trash…", bundle: .module)
                }
                .disabled(refusal != nil)
                .help(refusal.map(Words.text) ?? "")
            }
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first, id >= 0 { model.zoom(into: id) }
        }
    }
}

private struct FolderRowView: View {
    let row: FolderRow

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: row.kind == .files ? "doc" : "folder.fill")
                .foregroundStyle(row.safety?.tint ?? Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                if row.kind == .files {
                    Text("Files in this folder", bundle: .module).foregroundStyle(.secondary)
                } else {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
                if let safety = row.safety {
                    Text(safety.phrase).font(.caption).foregroundStyle(safety.tint)
                }
            }
            Spacer(minLength: 8)
            ShareBar(share: row.share).frame(width: 44, height: 6)
            Text(Format.bytes(row.bytes)).monospacedDigit().frame(minWidth: 62, alignment: .trailing)
        }
        .opacity(row.removed ? 0.4 : 1)
        .help(row.removed ? String(localized: "Moved to Trash", bundle: .module) : "")
        .padding(.vertical, 1)
    }
}

private struct ShareBar: View {
    let share: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.secondary).frame(width: max(2, geo.size.width * min(max(share, 0), 1)))
            }
        }
    }
}
