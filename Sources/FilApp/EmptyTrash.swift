import AppCore
import AppKit
import SwiftUI

/// Empty Trash… (10 §5): the button, Fil's confirmation and the alerts. Finder removes the files; Fil only asks.
struct EmptyTrashButton: View {
    let model: AppModel

    var body: some View {
        Button {
            model.requestEmptyTrash()
        } label: {
            Text("Empty Trash…", bundle: .module)
        }
        .controlSize(.small)
        .disabled(!model.canEmptyTrash)
        .help(Text("Ask Finder to empty the Trash. It asks you first.", bundle: .module))
    }
}

/// The confirmation (10 §5.2 step 2) and the alerts (10 §5.2, §5.3) of Empty Trash.
struct EmptyTrashAlerts: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .alert(
                Text("Empty the Trash?", bundle: .module),
                isPresented: Binding(
                    get: { model.emptyTrashRequested }, set: { if !$0 { model.cancelEmptyTrash() } })
            ) {
                Button(role: .cancel) {
                    model.cancelEmptyTrash()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                Button(role: .destructive) {
                    model.confirmEmptyTrash()
                } label: {
                    Text("Empty Trash", bundle: .module)
                }
            } message: {
                Text(confirmation)
            }
            .alert(
                title,
                isPresented: Binding(
                    get: { model.emptyTrashProblem != nil }, set: { if !$0 { model.emptyTrashProblem = nil } })
            ) {
                if model.emptyTrashProblem == .denied {
                    Button {
                        if let url = URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
                        {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("Open System Settings", bundle: .module)
                    }
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: model.home).appendingPathComponent(".Trash"))
                    } label: {
                        Text("Open Trash", bundle: .module)
                    }
                    Button(role: .cancel) {
                    } label: {
                        Text("Cancel", bundle: .module)
                    }
                } else {
                    Button {
                    } label: {
                        Text("OK", bundle: .module)
                    }
                }
            } message: {
                Text(problemText)
            }
    }

    private var title: Text {
        model.emptyTrashProblem == .denied
            ? Text("Fil is not allowed to ask Finder to empty the Trash.", bundle: .module)
            : Text("Empty Trash", bundle: .module)
    }

    private var confirmation: String {
        let allocated = model.sizeMode == .allocated
        let size = model.trashSize?.display(allocated: allocated)
        let first: String
        switch size {
        case .size(let n):
            first = String(
                localized:
                    "Finder removes everything in the Trash for good, \(Format.bytes(n)), including items you put there yourself. This cannot be undone.",
                bundle: .module)
        case .atLeast(let n):
            first = String(
                localized:
                    "Finder removes everything in the Trash for good, at least \(Format.bytes(n)), including items you put there yourself. This cannot be undone.",
                bundle: .module)
        case .empty, nil:
            // Not offered then; the Trash may have been emptied elsewhere while this shows.
            first = String(
                localized: "Finder removes everything in the Trash for good. This cannot be undone.", bundle: .module)
        case .unknown:
            first = String(
                localized:
                    "Fil cannot see inside the Trash without Full Disk Access; Finder removes everything in it for good. This cannot be undone.",
                bundle: .module)
        }
        let second = String(
            localized:
                "Emptying takes as long as the file system needs, about half a minute per million files. Finder does it in the background; you can keep using Fil, but it moves and cleans nothing until Finder is done.",
            bundle: .module)
        return first + "\n\n" + second
    }

    private var problemText: String {
        switch model.emptyTrashProblem {
        case .denied:
            String(
                localized:
                    "You can allow it in System Settings › Privacy & Security › Automation, under Fil, or empty the Trash in Finder yourself.",
                bundle: .module)
        case .finderNotRunning:
            String(localized: "Finder is not running. Open Finder and try again.", bundle: .module)
        case .couldNotAsk(let code):
            String(localized: "Could not ask Finder: \(String(code))", bundle: .module)
        case .finderFailed(let why):
            String(localized: "Finder could not empty the Trash: \(why)", bundle: .module)
        case nil: ""
        }
    }
}
