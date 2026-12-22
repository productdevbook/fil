import AppCore
import AppKit
import CleanCore
import MapCore
import SwiftUI

/// Breadcrumb above the Disk Map (the scope title down to the shown folder), the map itself, and the hover bar along
/// its bottom edge.
struct DiskMapView: View {
    let model: AppModel
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            Breadcrumb(model: model)
            Divider()
            GeometryReader { geo in
                let layout = model.layout(size: geo.size)
                let selection = model.selection
                let hover = hovered
                let removed = model.removedNodes
                let dark = scheme == .dark
                ZStack(alignment: .bottomLeading) {
                    Canvas { ctx, _ in
                        MapPainter.paint(
                            layout, selection: selection, hovered: hover, removed: removed, dark: dark, into: &ctx)
                    }
                    .background(Palette.background(dark: dark))
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { hovered = hit(layout, p)?.id } else { hovered = nil }
                    }
                    .gesture(
                        SpatialTapGesture(count: 2).onEnded { v in
                            if let id = hit(layout, v.location)?.folder { model.zoom(into: id) }
                        }
                        .exclusively(
                            before: SpatialTapGesture().onEnded { v in
                                model.select(
                                    folder: hit(layout, v.location)?.folder,
                                    extend: NSEvent.modifierFlags.contains(.command))
                            })
                    )
                    .contextMenu { contextMenu(layout) }
                    if layout.tiles.isEmpty { emptyNote }
                    if let tile = hover.flatMap({ id in layout.tiles.first { $0.id == id } }) {
                        HoverBar(model: model, tile: tile)
                    }
                }
                .overlay(alignment: .top) { lastKnownStrip }
            }
        }
    }

    /// The deepest tile under the point: the last one in layout order that contains it.
    private func hit(_ layout: MapLayout, _ p: CGPoint) -> MapTile? {
        layout.tiles.last { $0.rect.contains(p) }
    }

    /// A strip across the top repeats the label, so the map alone never shows last-known sizes as current.
    @ViewBuilder private var lastKnownStrip: some View {
        if model.isLastKnown {
            Text(model.statusLine.text)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .background(.orange.opacity(0.85))
                .foregroundStyle(.black)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var emptyNote: some View {
        if !model.isRunning {
            Text("Nothing here takes up space.", bundle: .module)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func contextMenu(_ layout: MapLayout) -> some View {
        if let view = model.view, let id = hovered, let tile = layout.tiles.first(where: { $0.id == id }),
            let folder = tile.folder
        {
            Button {
                model.zoom(into: folder)
            } label: {
                Text("Open", bundle: .module)
            }
            Button {
                FolderActions.reveal([folder], in: view)
            } label: {
                Text("Reveal in Finder", bundle: .module)
            }
            Button {
                FolderActions.copyPath([folder], in: view)
            } label: {
                Text("Copy Path", bundle: .module)
            }
            Divider()
            let targets = model.selection.contains(folder) ? model.selection : [folder]
            let refusal = model.trashNotice(for: targets)
            Button {
                model.requestTrash(targets)
            } label: {
                Text("Move to Trash…", bundle: .module)
            }
            .disabled(refusal != nil)
            .help(refusal.map(Words.text) ?? "")
        }
    }
}

private struct Breadcrumb: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(model.breadcrumb.enumerated()), id: \.element) { index, id in
                if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary) }
                let last = id == model.shown
                Button {
                    model.zoom(toBreadcrumb: id)
                } label: {
                    Text(index == 0 ? model.scopeTitle : model.view?.name(of: id) ?? "")
                        .fontWeight(last ? .semibold : .regular)
                }
                .buttonStyle(.plain)
                .foregroundStyle(last ? Color.primary : Color.accentColor)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .lineLimit(1)
    }
}

/// Path, size, share of the shown folder and file count of the tile under the pointer, along the bottom edge so
/// that it never hides the tile (09 §7.4).
private struct HoverBar: View {
    let model: AppModel
    let tile: MapTile

    var body: some View {
        if let view = model.view {
            HStack(spacing: 10) {
                Text(title(view)).lineLimit(1).truncationMode(.middle)
                Text(Format.bytes(tile.bytes)).bold()
                Text(Format.percent(share(view))).foregroundStyle(.secondary)
                if let files = fileText(view) { Text(files).foregroundStyle(.secondary) }
                if let note = note(view) { Text(note.0).foregroundStyle(note.1) }
            }
            .font(.system(size: 11, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .allowsHitTesting(false)
        }
    }

    private func title(_ view: TreeView) -> String {
        switch tile.kind {
        case .folder(let id): Format.tilde(view.path(of: id))
        case .files: String(localized: "Files in \(Format.tilde(view.path(of: tile.owner)))", bundle: .module)
        case .rest(let n): String(localized: "\(n) smaller items", bundle: .module)
        }
    }

    private func share(_ view: TreeView) -> Double {
        let total = view.total(of: model.shown, mode: model.sizeMode)
        return total > 0 ? Double(tile.bytes) / Double(total) : 0
    }

    private func fileText(_ view: TreeView) -> String? {
        switch tile.kind {
        case .folder(let id): String(localized: "\(view.totalFiles(of: id)) files", bundle: .module)
        case .files: String(localized: "\(view.ownFiles(of: tile.owner)) files", bundle: .module)
        case .rest: nil
        }
    }

    private func note(_ view: TreeView) -> (String, Color)? {
        if case .folder(let id) = tile.kind {
            if view.isUnreadable(id) {
                return (String(localized: "could not be read: size missing", bundle: .module), .orange)
            }
            if view.isIncomplete(id) {
                return (String(localized: "read in part: size too low", bundle: .module), .orange)
            }
        }
        guard let safety = tile.safety else { return nil }
        // The colour of a tile is its own candidate's or that of the nearest folder above it, and so is the rule.
        var id = tile.owner
        if case .folder(let folder) = tile.kind { id = folder }
        let rule = view.ruleId(covering: id).map { Words.ruleTitle(id: $0) + " · " } ?? ""
        return (rule + safety.phrase, safety.tint)
    }
}

/// Draws a layout in one pass, in layout order: a depth-0 tile first, its children over its body (09 §7.2).
enum MapPainter {
    static func paint(
        _ layout: MapLayout, selection: Set<Int32>, hovered: Int?, removed: Set<Int32>, dark: Bool,
        into ctx: inout GraphicsContext
    ) {
        var hue = -1
        let ink = Palette.text(dark: dark)
        for tile in layout.tiles {
            if tile.depth == 0 { hue += 1 }
            let r = tile.rect.insetBy(dx: 0.5, dy: 0.5)
            guard r.width > 0, r.height > 0 else { continue }
            ctx.fill(Path(r), with: .color(color(tile, hue: hue, dark: dark)))
            ctx.stroke(Path(r), with: .color(.black.opacity(dark ? 0.55 : 0.25)), lineWidth: 1)
            label(tile, in: r, ink: ink, into: &ctx)
            if let f = tile.folder, removed.contains(f) { hatch(r, ink: ink, into: &ctx) }
        }
        // Outlines last, so a neighbour never paints over them.
        for tile in layout.tiles {
            if let f = tile.folder, selection.contains(f) {
                ctx.stroke(Path(tile.rect.insetBy(dx: 1.5, dy: 1.5)), with: .color(.accentColor), lineWidth: 2)
            } else if tile.id == hovered {
                ctx.stroke(Path(tile.rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(.white), lineWidth: 1)
            }
        }
    }

    /// A removed folder: dimmed, with diagonal lines and a label, until the update publishes a new view (09 §9.5).
    private static func hatch(_ r: CGRect, ink: Color, into ctx: inout GraphicsContext) {
        clipped(&ctx, r) { layer in
            layer.fill(Path(r), with: .color(.gray.opacity(0.65)))
            var lines = Path()
            var x = r.minX - r.height
            while x < r.maxX {
                lines.move(to: CGPoint(x: x, y: r.maxY))
                lines.addLine(to: CGPoint(x: x + r.height, y: r.minY))
                x += 8
            }
            layer.stroke(lines, with: .color(ink.opacity(0.35)), lineWidth: 1)
            if r.width >= 60, r.height >= 16 {
                layer.draw(
                    layer.resolve(
                        Text("Moved to Trash", bundle: .module).font(.system(size: 11, weight: .semibold))
                            .foregroundColor(ink)),
                    at: CGPoint(x: r.midX, y: r.midY))
            }
        }
    }

    private static func color(_ tile: MapTile, hue: Int, dark: Bool) -> Color {
        switch tile.kind {
        case .files: Palette.files(depth: tile.depth, dark: dark)
        case .rest: Palette.rest(depth: tile.depth, dark: dark)
        case .folder:
            if let s = tile.safety {
                Palette.safety(s, depth: tile.depth, dark: dark)
            } else {
                Palette.folder(hue: max(hue, 0), depth: tile.depth, dark: dark)
            }
        }
    }

    private static func name(_ tile: MapTile) -> String {
        switch tile.kind {
        case .folder: tile.name
        case .files: String(localized: "Files", bundle: .module)
        case .rest(let n): String(localized: "\(n) smaller items", bundle: .module)
        }
    }

    private static func label(_ tile: MapTile, in r: CGRect, ink: Color, into ctx: inout GraphicsContext) {
        let font = Font.system(size: tile.depth == 0 ? 11 : 10, weight: tile.depth == 0 ? .semibold : .regular)
        func text(_ s: String, opacity: Double) -> Text {
            Text(s).font(font).foregroundColor(ink.opacity(opacity))
        }
        if tile.expanded {
            // Name in the header strip, size right-aligned when it fits.
            let header = CGRect(x: r.minX + 4, y: r.minY, width: r.width - 8, height: MapLayouter.headerHeight)
            let size = ctx.resolve(text(tile.sizeText, opacity: 0.65))
            let sizeWidth = size.measure(in: CGSize(width: 200, height: 20)).width
            var nameRect = header
            if sizeWidth + 8 < header.width / 2 {
                ctx.draw(size, at: CGPoint(x: header.maxX, y: header.midY), anchor: .trailing)
                nameRect.size.width -= sizeWidth + 8
            }
            clipped(&ctx, nameRect) {
                $0.draw(
                    $0.resolve(text(name(tile), opacity: 0.95)), at: CGPoint(x: nameRect.minX, y: nameRect.midY),
                    anchor: .leading)
            }
            return
        }
        guard r.width >= 40, r.height >= 14 else { return }
        let box = r.insetBy(dx: 4, dy: 2)
        clipped(&ctx, box) {
            $0.draw(
                $0.resolve(text(name(tile), opacity: 0.9)), at: CGPoint(x: box.minX, y: box.minY), anchor: .topLeading)
            // The size goes on a second line once the tile is big enough (09 §7.2).
            if r.width >= 44, r.height >= 30, !tile.sizeText.isEmpty {
                $0.draw(
                    $0.resolve(text(tile.sizeText, opacity: 0.65)), at: CGPoint(x: box.minX, y: box.minY + 14),
                    anchor: .topLeading)
            }
        }
    }

    private static func clipped(_ ctx: inout GraphicsContext, _ rect: CGRect, _ body: (inout GraphicsContext) -> Void) {
        var layer = ctx
        layer.clip(to: Path(rect))
        body(&layer)
    }
}
