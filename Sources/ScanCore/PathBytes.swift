import Foundation

/// Paths compared and split by their UTF-8 bytes. A `Character` can hold a slash and the scalar after it: `/` followed
/// by a combining mark, a variation selector, a zero-width joiner or a skin-tone modifier is one `Character`, so
/// `split(separator: "/")` and `hasPrefix(folder + "/")` do not see that slash. File names may start with any of these.
/// The same holds for the colon of a candidate id and the dot of a hidden name.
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

    /// The part of `path` before its last slash ("" for `/a`); nil when it holds none.
    public static func parent(_ path: some StringProtocol) -> Substring? {
        let path = Substring(path)
        return path.utf8.lastIndex(of: slash).map { path[..<$0] }
    }

    /// `path` starts with a slash.
    public static func isAbsolute(_ path: some StringProtocol) -> Bool { path.utf8.first == slash }

    /// `name` starts with a dot.
    public static func isHidden(_ name: some StringProtocol) -> Bool { name.utf8.first == UInt8(ascii: ".") }

    /// What follows `prefix` in `text`, such as the path in `<rule>:<path>`; nil when `text` does not start with it.
    public static func suffix(of text: String, after prefix: String) -> Substring? {
        guard text.utf8.starts(with: prefix.utf8) else { return nil }
        return Substring(text.utf8.dropFirst(prefix.utf8.count))
    }

    /// `path` without trailing slashes (`/` stays).
    static func trimmed(_ path: Substring) -> Substring {
        var p = path.utf8
        while p.count > 1 && p.last == slash { p = p.dropLast() }
        return Substring(p)
    }
}
