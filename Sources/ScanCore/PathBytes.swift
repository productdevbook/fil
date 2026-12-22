import Foundation

/// Paths compared and split by their UTF-8 bytes. A `Character` can hold a slash and the scalar after it: `/` followed
/// by a combining mark, a variation selector, a zero-width joiner or a skin-tone modifier is one `Character`, so
/// `split(separator: "/")` and `hasPrefix(folder + "/")` do not see that slash. File names may start with any of these.
public enum PathBytes {
    private static let slash = UInt8(ascii: "/")

    /// The components of `path`.
    public static func components(_ path: some StringProtocol, omittingEmpty: Bool = true) -> [Substring] {
        Substring(path).utf8.split(separator: slash, omittingEmptySubsequences: omittingEmpty).map { Substring($0) }
    }

    /// `path` lies below `folder` (no trailing slash; "" is the folder above `/`).
    public static func isInside(_ path: some StringProtocol, _ folder: some StringProtocol) -> Bool {
        rest(of: Substring(path), after: Substring(folder)).map { !$0.isEmpty } ?? false
    }

    /// The part of `path` below `folder`, without the slash between them; nil when `path` is not below it.
    public static func relative(_ path: some StringProtocol, to folder: some StringProtocol) -> Substring? {
        guard let rest = rest(of: Substring(path), after: Substring(folder)), !rest.isEmpty else { return nil }
        return Substring(rest.utf8.dropFirst())
    }

    /// What follows `folder` in `path`: empty when they are the same, else it starts with a slash. Nil when `path` is
    /// neither `folder` nor below it. Bytes first; a `folder` that is not ASCII also matches in another Unicode
    /// normalization, component by component (a typed root may be NFC while the disk's name is NFD).
    static func rest(of path: Substring, after folder: Substring) -> Substring? {
        let p = path.utf8, f = folder.utf8
        if p.starts(with: f) {
            let end = p.index(p.startIndex, offsetBy: f.count)
            return end == p.endIndex || p[end] == slash ? path[end...] : nil
        }
        guard f.contains(where: { $0 >= 0x80 }) else { return nil }
        let own = components(folder, omittingEmpty: false)
        let parts = components(path, omittingEmpty: false)
        guard parts.count >= own.count, zip(own, parts).allSatisfy({ $0 == $1 }) else { return nil }
        return path[parts[own.count - 1].endIndex...]
    }

    /// `path` without trailing slashes (`/` stays).
    static func trimmed(_ path: Substring) -> Substring {
        var p = path.utf8
        while p.count > 1 && p.last == slash { p = p.dropLast() }
        return Substring(p)
    }
}
