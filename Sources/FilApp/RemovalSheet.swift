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
                            ForEach(plan.trash, id: \.id) { c in
                                ItemLine(path: Format.tilde(c.path), bytes: c.bytes, detail: nil)
                            }
                            Text(
                                request.origin == .map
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
                Button(role: request.origin == .map ? nil : .destructive) {
                    model.confirmRemoval()
                } label: {
                    request.origin == .map ? Text("Move to Trash", bundle: .module) : Text("Clean", bundle: .module)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func title(_ plan: RemovalPlan) -> String {
        if request.origin == .map {
            return String(localized: "Move \(plan.trash.count) folders to the Trash?", bundle: .module)
        }
        return String(localized: "Clean \(plan.items.count) items?", bundle: .module)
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
            List(run.plan.items, id: \.id) { c in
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
            case .pathChanged: String(localized: "Skipped: the folder changed since the scan", bundle: .module)
            case .movedOtherItem(let url):
                String(
                    localized: "A different item was moved to the Trash at \(url.path); put it back",
                    bundle: .module)
            case .movedUnverified:
                String(
                    localized: "Moved to the Trash, but macOS did not say where; check the Trash", bundle: .module)
            case .timedOut(let seconds): String(localized: "Stopped after \(seconds) s", bundle: .module)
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
