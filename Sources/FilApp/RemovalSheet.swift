import AppCore
import CleanCore
import SwiftUI

/// The confirmation sheet (09 §8.3, §9.3): Trash items and permanent command items apart, bytes, the warning.
struct ConfirmSheet: View {
    let model: AppModel
    let request: RemovalRequest

    var body: some View {
        let plan = request.plan
        VStack(alignment: .leading, spacing: 12) {
            Text(title(plan)).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !plan.trash.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            if !plan.commands.isEmpty {
                                Text("Move to the Trash", bundle: .module).font(.subheadline.bold())
                            }
                            ForEach(Cleanup.grouped(plan.trash), id: \.members[0].id) { entry in
                                if let g = entry.group {
                                    ItemLine(
                                        path: Words.groupTitle(g, folders: entry.members.count),
                                        bytes: entry.members.reduce(0) { $0 + $1.bytes }, detail: nil)
                                } else {
                                    ItemLine(
                                        path: Format.tilde(entry.members[0].path), bytes: entry.members[0].bytes,
                                        detail: entry.members[0].duplicate.map {
                                            String(localized: "Stays: \(Format.tilde($0.keptPath))", bundle: .module)
                                        })
                                }
                            }
                            Text(
                                request.origin != .cleanup
                                    ? "The space comes back when you empty the Trash. You can put them back until then."
                                    : "The space comes back when you empty the Trash.", bundle: .module
                            )
                            .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    if !plan.commands.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Removed by the tool's own command (permanent)", bundle: .module)
                                .font(.subheadline.bold())
                            ForEach(plan.commands) { item in
                                ItemLine(
                                    path: Format.tilde(item.candidate.path), bytes: item.candidate.bytes,
                                    detail: item.line)
                            }
                            Text(
                                "These are removed permanently by the tool. They cannot be put back from the Trash.",
                                bundle: .module
                            )
                            .font(.callout).foregroundStyle(.orange)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            HStack {
                Text("Total \(Format.bytes(plan.totalBytes))", bundle: .module).foregroundStyle(.secondary)
                Spacer()
                Button(role: .cancel) {
                    model.cancelRequest()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .keyboardShortcut(.defaultAction)
                Button(role: request.origin == .cleanup ? .destructive : nil) {
                    model.confirmRemoval()
                } label: {
                    request.origin == .cleanup ? Text("Clean", bundle: .module) : Text("Move to Trash", bundle: .module)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func title(_ plan: RemovalPlan) -> String {
        switch request.origin {
        case .map: String(localized: "Move \(plan.trash.count) folders to the Trash?", bundle: .module)
        case .duplicates: String(localized: "Move \(plan.trash.count) copies to the Trash?", bundle: .module)
        case .cleanup: String(localized: "Clean \(plan.items.count) items?", bundle: .module)
        }
    }
}

private struct ItemLine: View {
    let path: String
    let bytes: Int64
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(path).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(Format.bytes(bytes)).monospacedDigit().foregroundStyle(.secondary)
            }
            if let detail {
                Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

/// The running removal: one row per item, filled when the outcomes arrive; Stop cancels the task (09 §9.4).
struct RunSheet: View {
    let model: AppModel
    let run: RemovalRun

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if !run.isFinished { ProgressView().controlSize(.small) }
                Text(run.isFinished ? "Done" : "Working…", bundle: .module).font(.headline)
            }
            List(Cleanup.grouped(run.plan.items), id: \.members[0].id) { entry in
                if let g = entry.group {
                    GroupRunRow(group: g, members: entry.members, run: run)
                } else {
                    RunItemRow(candidate: entry.members[0], run: run)
                }
            }
            .frame(height: 260)
            if run.isFinished, let summary = run.summary { RunSummary(summary: summary) }
            if run.stoppedEarly {
                Text("Stopped; the remaining items were not touched.", bundle: .module).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                if run.isFinished {
                    if (run.summary?.trashedItems ?? 0) > 0 {
                        Button {
                            model.dismissRun()
                            model.requestEmptyTrash()
                        } label: {
                            Text("Empty Trash…", bundle: .module)
                        }
                        .disabled(!model.canEmptyTrash)
                    }
                    Button {
                        model.dismissRun()
                    } label: {
                        Text("Done", bundle: .module)
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button {
                        model.stopRemoval()
                    } label: {
                        Text("Stop", bundle: .module)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled()
    }
}

private struct RunItemRow: View {
    let candidate: Candidate
    let run: RemovalRun

    var body: some View {
        let c = candidate
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(Format.tilde(c.path)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(Format.bytes(c.bytes)).monospacedDigit().foregroundStyle(.secondary)
            }
            if let outcome = run.outcomes[c.id] {
                OutcomeLine(candidate: c, outcome: outcome)
            } else if run.isFinished {
                Text("Not touched", bundle: .module).font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Waiting…", bundle: .module).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// A project group is one line; progress reads "Moved k of n folders" and the failed members follow (04 §12.12).
private struct GroupRunRow: View {
    let group: CandidateGroup
    let members: [Candidate]
    let run: RemovalRun

    var body: some View {
        let done = members.filter { run.outcomes[$0.id] != nil }
        let moved = members.filter {
            switch run.outcomes[$0.id] {
            case .trashed?, .commandRan?, .commandShared?: true
            default: false
            }
        }.count
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(Words.groupTitle(group, folders: members.count)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(Format.bytes(members.reduce(0) { $0 + $1.bytes })).monospacedDigit().foregroundStyle(.secondary)
            }
            if !done.isEmpty {
                Text("Moved \(moved) of \(members.count) folders", bundle: .module)
                    .font(.callout).foregroundStyle(moved == members.count ? .green : .secondary)
            } else if run.isFinished {
                Text("Not touched", bundle: .module).font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Waiting…", bundle: .module).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(members, id: \.id) { c in
                if case .failed? = run.outcomes[c.id], let outcome = run.outcomes[c.id] {
                    Text(Format.tilde(c.path)).font(.caption).lineLimit(1).truncationMode(.middle)
                    OutcomeLine(candidate: c, outcome: outcome)
                }
            }
        }
    }
}

/// What the finished run moved and removed (10 §4.4).
private struct RunSummary: View {
    let summary: RemovalRun.Summary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if summary.trashedItems > 0 {
                let items = String(localized: "\(summary.trashedItems) items", bundle: .module)
                Text(
                    "Moved \(Format.bytes(summary.trashedBytes)) to the Trash (\(items)). The space comes back when the Trash is emptied.",
                    bundle: .module)
            }
            if summary.removedItems > 0 {
                Text(
                    "Removed \(Format.bytes(summary.removedBytes)) for good with the tools' own commands.",
                    bundle: .module)
            }
        }
        .font(.callout)
    }
}

private struct OutcomeLine: View {
    let candidate: Candidate
    let outcome: Cleanup.Outcome

    var body: some View {
        HStack(spacing: 8) {
            Text(text).font(.callout).foregroundStyle(color)
            if case .failed(.movedOtherItem(let url)) = outcome {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Text("Reveal", bundle: .module)
                }
                .controlSize(.small)
            }
        }
    }

    private var tool: String {
        if case .command(let argv) = candidate.removal, let first = argv.first {
            return (first as NSString).lastPathComponent
        }
        return ""
    }

    private var text: String {
        switch outcome {
        case .trashed: String(localized: "Moved to the Trash", bundle: .module)
        case .commandRan: String(localized: "Removed by \(tool)", bundle: .module)
        case .commandShared: String(localized: "Removed with the item above", bundle: .module)
        case .nothingToDo: ""
        case .failed(let why):
            switch why {
            case .pathChanged where candidate.isFile:
                String(localized: "Skipped: the file changed since the scan", bundle: .module)
            case .pathChanged: String(localized: "Skipped: the folder changed since the scan", bundle: .module)
            case .movedOtherItem(let url):
                String(
                    localized: "A different item was moved to the Trash at \(url.path); put it back",
                    bundle: .module)
            case .movedUnverified:
                String(
                    localized: "Moved to the Trash, but macOS did not say where; check the Trash", bundle: .module)
            case .timedOut(let seconds): String(localized: "Stopped after \(seconds) s", bundle: .module)
            case .commandFailed(let tool, let reason):
                String(localized: "\(tool) failed: \(reason)", bundle: .module)
            case .interrupted: String(localized: "Interrupted; the command was stopped", bundle: .module)
            case .keptCopyChanged:
                String(localized: "Skipped: the copy that would stay changed or is gone", bundle: .module)
            case .sharesData:
                String(
                    localized: "Skipped: it now shares its data with another file, so moving it frees nothing",
                    bundle: .module)
            case .mixedRun:
                String(
                    localized: "Not touched: duplicates are not removed together with other items", bundle: .module)
            case .duplicatesBusy:
                String(
                    localized: "Skipped: another run is moving duplicates in your home folder", bundle: .module)
            case .system(let text): text
            }
        }
    }

    private var color: Color {
        switch outcome {
        case .trashed, .commandRan, .commandShared, .nothingToDo: .green
        case .failed: .red
        }
    }
}
