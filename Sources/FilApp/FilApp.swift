import AppCore
import AppKit
import SwiftUI

@main
struct FilApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Fil", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 960, minHeight: 600)
                .task { model.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.appBecameActive()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands { FilCommands(model: model) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also when started as a bare executable (`swift run FilApp`), which has no bundle to say it is an app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Menus beyond the standard ones (09 §6).
struct FilCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button {
                model.refresh()
            } label: {
                Text("Refresh", bundle: .module)
            }
            .keyboardShortcut("r")
            .disabled(model.isRunning)
            Button {
                model.rescan()
            } label: {
                Text("Rescan", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.isRunning)
        }
        CommandGroup(after: .toolbar) {
            Button {
                model.tab = .diskMap
            } label: {
                Text("Disk Map", bundle: .module)
            }
            .keyboardShortcut("1")
            Button {
                model.tab = .cleanup
            } label: {
                Text("Cleanup", bundle: .module)
            }
            .keyboardShortcut("2")
            Divider()
            Picker(selection: sizeMode) {
                Text("On Disk", bundle: .module).tag(SizeChoice.onDisk)
                Text("Allocated", bundle: .module).tag(SizeChoice.allocated)
            } label: {
                Text("Size", bundle: .module)
            }
            .pickerStyle(.inline)
            Divider()
            Button {
                model.zoomOut()
            } label: {
                Text("Enclosing Folder", bundle: .module)
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(!model.canZoomOut)
        }
        CommandGroup(replacing: .help) {
            Link(destination: URL(string: "https://github.com/productdevbook/fil#readme")!) {
                Text("Fil Help", bundle: .module)
            }
            Link(destination: URL(string: "https://github.com/sponsors/productdevbook")!) {
                Text("Sponsor Fil…", bundle: .module)
            }
        }
    }

    private var sizeMode: Binding<SizeChoice> {
        Binding(
            get: { SizeChoice(model.sizeMode) },
            set: { model.setSizeMode($0.mode) })
    }
}
