import AppCore
import AppKit
import ScanCore
import SwiftUI

/// At most two banners between the status line and the content, each dismissible for the session (09 §6, §10).
struct Banners: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.showsAccessBanner {
                AccessBanner { model.accessBannerDismissed = true }
                Divider()
            }
            if model.showsUnreadableBanner {
                UnreadableBanner(folders: model.unreadable) { model.unreadableBannerDismissed = true }
                Divider()
            }
        }
    }
}

private struct BannerFrame<Content: View>: View {
    let dismiss: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(Text("Dismiss", bundle: .module))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.16))
    }
}

private struct AccessBanner: View {
    let dismiss: () -> Void

    var body: some View {
        BannerFrame(dismiss: dismiss) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield").foregroundStyle(.orange).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        "Fil cannot read some folders, such as Mail and other apps' data, so sizes are too low. Give Fil Full Disk Access in System Settings.",
                        bundle: .module)
                    Text("After turning it on, quit and reopen Fil.", bundle: .module)
                        .font(.callout).foregroundStyle(.secondary)
                    Button {
                        if let url = URL(string: FullDiskAccess.settingsURL) { NSWorkspace.shared.open(url) }
                    } label: {
                        Text("Open System Settings", bundle: .module)
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

private struct UnreadableBanner: View {
    let folders: [UnreadableFolder]
    let dismiss: () -> Void
    @State private var open = false

    var body: some View {
        BannerFrame(dismiss: dismiss) {
            DisclosureGroup(isExpanded: $open) {
                VStack(alignment: .leading, spacing: 2) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(folders) { f in
                                HStack(spacing: 6) {
                                    Text(Format.tilde(f.path)).lineLimit(1).truncationMode(.middle)
                                    let note = Words.text(f.kind)
                                    if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
                                }
                                .font(.callout)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                    if folders.contains(where: { $0.kind == .privacyProtected }) {
                        Text("Full Disk Access lifts this", bundle: .module)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
            } label: {
                Text(header)
            }
        }
    }

    private var header: String {
        let n = folders.count
        if folders.contains(where: { $0.kind == .incomplete }) {
            return String(
                localized: "\(n) folders could not be read fully; sizes below them are too low", bundle: .module)
        }
        return String(localized: "\(n) folders could not be read; sizes below them are missing", bundle: .module)
    }
}
