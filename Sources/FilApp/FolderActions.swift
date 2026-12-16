import AppCore
import AppKit

/// What the context menus do to folders of the shown tree (09 §7.3). Move to Trash joins them with the Cleanup work.
@MainActor
enum FolderActions {
    static func reveal(_ ids: some Sequence<Int32>, in view: TreeView) {
        let urls = ids.map { URL(fileURLWithPath: view.path(of: $0)) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    static func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copyPath(_ ids: some Sequence<Int32>, in view: TreeView) {
        let text = ids.map { view.path(of: $0) }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
