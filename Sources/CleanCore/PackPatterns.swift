import Foundation

extension Rules {
    /// Subtrees no rule pack may touch, relative to home (chapter 11 §4.1, D40): the M10 list plus personal data,
    /// secrets and cloud folders. A component may use `*`. Matched case-insensitively.
    public static let packExcludedSubtrees: [String] =
        excludedSubtrees + [
            "Documents", "Desktop", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications",
            "Library/Mobile Documents", "Library/CloudStorage", "Library/Mail", "Library/Messages", "Library/Keychains",
            "Library/Accounts", "Library/Cookies", "Library/Calendars", "Library/Safari", "Library/Preferences",
            "Library/Application Support/MobileSync", "Library/Application Support/AddressBook",
            "Library/Application Support/CloudDocs", "Library/Application Support/FileProvider",
            "Library/Application Support/Google/DriveFS", "Library/Application Support/com.apple.TCC",
            "Library/Containers/com.apple.Notes", "Library/Group Containers/group.com.apple.notes",
            ".ssh", ".gnupg", ".aws", ".kube", ".password-store",
        ]

    /// Folder names that hold sign-ins, site data, extensions, settings or backups: never in a pack pattern or a
    /// matched path, anywhere, case-insensitive (chapter 11 §4.1).
    public static let deniedComponentNames: [String] = [
        "Local Storage", "Session Storage", "IndexedDB", "databases", "File System", "Cookies", "Network",
        "Extensions", "Local Extension Settings", "Sync Data", "Keychains", "Preferences", "Backup", "Backups", ".git",
        ".ssh", ".gnupg",
    ]

    /// Paths the specific built-in rules before the packs claim (chapter 11 §6). A pack pattern at or below one is a
    /// lint error: the pack would never report it.
    public static let builtinClaims: [String] = [
        "Library/Developer/Xcode/DerivedData", "Library/Developer/Xcode/*DeviceSupport",
        "Library/Developer/Xcode/Archives", "Library/Android/sdk/system-images", "Library/Caches/Homebrew",
        ".npm/_cacache", ".npm/_npx", "Library/pnpm/store", "Library/Caches/Yarn", "go/pkg/mod",
        "Library/Caches/go-build", "Library/Caches/pip", ".cache/uv", ".cargo/registry/cache", ".gradle/caches",
        "Library/Caches/CocoaPods",
    ]

    /// The rule that claims one of `builtinClaims`.
    static func builtinClaimRule(_ claim: String) -> String {
        if claim.hasSuffix("DerivedData") { return "xcode-derived" }
        if claim.hasSuffix("DeviceSupport") { return "xcode-device-support" }
        if claim.hasSuffix("Archives") { return "xcode-archives" }
        if claim.hasSuffix("system-images") { return "android-system-images" }
        if claim.hasSuffix("Homebrew") { return "homebrew-cache" }
        return "pkg-caches"
    }

    /// Ids a pack may not take besides the built-in rule ids (`duplicates` is not one of `Rules.all`).
    static let reservedPackIds: Set<String> = ["pack", "rules", "all", Duplicates.ruleId]

    static let foldedDeniedNames: Set<String> = Set(deniedComponentNames.map(PackPattern.foldKey))
    static let packExcludedGlobs: [[PackPattern.Glob]] = packExcludedSubtrees.map(PackPattern.globs)
    static let sharedGlobs: [[PackPattern.Glob]] = (sharedLocations.sorted()).map(PackPattern.globs)
    static let builtinClaimGlobs: [[PackPattern.Glob]] = builtinClaims.map(PackPattern.globs)
    /// Each denied name with its literal glob, built once.
    static let deniedGlobs: [(name: String, glob: PackPattern.Glob)] = deniedComponentNames.map {
        ($0, PackPattern.Glob(literal: $0))
    }

    /// Whether a name ends with a package suffix of `excludedPackageSuffixes`, case-insensitively.
    static func hasPackageSuffixFolded(_ name: String) -> Bool {
        let key = PackPattern.foldKey(name)
        return excludedPackageSuffixes.contains { key.hasSuffix($0) }
    }

    /// Run time, chapter 11 §4.2 1 and 3 on a path relative to home that a pattern matched: the reason it may not be
    /// taken, or nil. In an excluded subtree, a denied name or a package on the path, an ancestor of an excluded
    /// subtree, or a shared location or an ancestor of one.
    static func packExclusion(relative parts: [String]) -> String? {
        let globs = parts.map { PackPattern.Glob(literal: $0) }
        for (i, e) in packExcludedGlobs.enumerated() {
            if PackPattern.atOrBelow(globs, e) { return packExcludedSubtrees[i] }
            if PackPattern.ancestor(globs, of: e) { return "holds \(packExcludedSubtrees[i])" }
        }
        for p in parts {
            if foldedDeniedNames.contains(PackPattern.foldKey(p)) { return p }
            if hasPackageSuffixFolded(p) { return p }
        }
        for (i, s) in sharedGlobs.enumerated() where parts.count <= s.count && PackPattern.atOrBelow(s, globs) {
            return "shared folder ~/\(sharedLocations.sorted()[i])"
        }
        return nil
    }
}

/// Pattern syntax and allowed roots of rule packs (chapter 11 §3). Matching is case-insensitive and does not depend
/// on Unicode normalization (APFS is insensitive to both by default).
public enum PackPattern {
    /// The case-insensitive comparison key of a name. Swift string equality already ignores normalization.
    static func foldKey(_ s: String) -> String {
        if s.utf8.allSatisfy({ $0 < 0x80 }) { return s.lowercased() }
        return s.folding(options: .caseInsensitive, locale: nil)
    }

    /// One pattern component: a literal name, or a name with `*` (any run of characters inside the component).
    struct Glob: Equatable {
        let source: String
        let key: String
        /// The folded name split at `*`; nil for a literal.
        let pieces: [[Unicode.Scalar]]?

        init(_ component: String) {
            source = component
            key = PackPattern.foldKey(component)
            pieces =
                PackPattern.hasStar(component)
                ? key.split(separator: "*", omittingEmptySubsequences: false).map {
                    Array(String($0).decomposedStringWithCanonicalMapping.unicodeScalars)
                } : nil
        }

        /// A name taken as it is: a `*` in it is an ordinary character.
        init(literal name: String) {
            source = name
            key = PackPattern.foldKey(name)
            pieces = nil
        }

        var isLiteral: Bool { pieces == nil }
        var isBareStar: Bool { source == "*" }

        /// Whether `name` (a real folder name) matches.
        func matches(_ name: String) -> Bool { matches(key: PackPattern.foldKey(name)) }

        /// Whether a name whose `foldKey` is `folded` matches.
        func matches(key folded: String) -> Bool {
            guard let pieces else { return folded == key }
            return PackPattern.globMatch(pieces, PackPattern.matchScalars(folded))
        }

        /// Whether some name matches both.
        func intersects(_ other: Glob) -> Bool {
            switch (pieces, other.pieces) {
            case (nil, nil): return key == other.key
            case (nil, _): return other.matches(key: key)
            case (_, nil): return matches(key: other.key)
            case (let a?, let b?): return PackPattern.globsIntersect(a, b)
            }
        }
    }

    static func globs(_ pattern: String) -> [Glob] {
        components(pattern, omittingEmpty: false).map { Glob($0) }
    }

    /// The components of a path split at `/`. Split by Unicode scalar, as the file system splits by byte: a combining
    /// mark after a `/` belongs to the next component.
    static func components(_ path: String, omittingEmpty: Bool) -> [String] {
        path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: omittingEmpty).map { String($0) }
    }

    /// Whether a name has a `*`.
    static func hasStar(_ s: String) -> Bool { s.utf8.contains(UInt8(ascii: "*")) }

    /// The scalars `globMatch` compares for a folded key: canonically decomposed, so the match does not depend on
    /// Unicode normalization. An ASCII key is its own decomposition.
    static func matchScalars(_ folded: String) -> [Unicode.Scalar] {
        folded.utf8.allSatisfy({ $0 < 0x80 })
            ? Array(folded.unicodeScalars) : Array(folded.decomposedStringWithCanonicalMapping.unicodeScalars)
    }

    /// Whether a string has a control character: Unicode general category Cc, which is exactly U+0000–U+001F and
    /// U+007F–U+009F (a stable property), so no property table is read.
    static func hasControlCharacter(_ s: String) -> Bool {
        var ascii = true
        for b in s.utf8 {
            if b < 0x20 || b == 0x7F { return true }
            if b >= 0x80 { ascii = false }
        }
        return !ascii && s.unicodeScalars.contains { (0x7F...0x9F).contains($0.value) }
    }

    /// `s.contains(where: \.isWhitespace)`, with ASCII checked byte by byte (tab, line feed, vertical tab, form
    /// feed, carriage return, space); a string with other characters is checked character by character.
    static func hasWhitespace(_ s: String) -> Bool {
        var ascii = true
        for b in s.utf8 {
            if b == 0x20 || (0x09...0x0D).contains(b) { return true }
            if b >= 0x80 { ascii = false }
        }
        return !ascii && s.contains(where: \.isWhitespace)
    }

    /// `*` matching of a name split at its stars.
    static func globMatch(_ pieces: [[Unicode.Scalar]], _ name: [Unicode.Scalar]) -> Bool {
        guard let first = pieces.first else { return name.isEmpty }
        if pieces.count == 1 { return name == first }
        guard name.count >= first.count, name.prefix(first.count).elementsEqual(first) else { return false }
        let last = pieces[pieces.count - 1]
        guard name.count - first.count >= last.count, name.suffix(last.count).elementsEqual(last) else { return false }
        var i = first.count
        let end = name.count - last.count
        for piece in pieces.dropFirst().dropLast() where !piece.isEmpty {
            // Leftmost occurrence of each middle piece is enough for `*`-only globs.
            var found = false
            var j = i
            while j + piece.count <= end {
                if name[j..<j + piece.count].elementsEqual(piece) {
                    found = true
                    break
                }
                j += 1
            }
            guard found else { return false }
            i = j + piece.count
        }
        return true
    }

    /// Whether two `*` globs (split at their stars) have a common match.
    static func globsIntersect(_ a: [[Unicode.Scalar]], _ b: [[Unicode.Scalar]]) -> Bool {
        enum T: Equatable {
            case c(Unicode.Scalar)
            case star
        }
        func tokens(_ p: [[Unicode.Scalar]]) -> [T] {
            var out: [T] = []
            for (k, piece) in p.enumerated() {
                if k > 0 { out.append(.star) }
                out += piece.map { .c($0) }
            }
            return out
        }
        let x = tokens(a), y = tokens(b)
        var memo: [Int: Bool] = [:]
        func go(_ i: Int, _ j: Int) -> Bool {
            let k = i * (y.count + 1) + j
            if let m = memo[k] { return m }
            let r: Bool
            if i == x.count && j == y.count {
                r = true
            } else if i < x.count, x[i] == .star {
                r = go(i + 1, j) || (j < y.count && go(i, j + 1))
            } else if j < y.count, y[j] == .star {
                r = go(i, j + 1) || (i < x.count && go(i + 1, j))
            } else if i < x.count, j < y.count {
                r = x[i] == y[j] && go(i + 1, j + 1)
            } else {
                r = false
            }
            memo[k] = r
            return r
        }
        return go(0, 0)
    }

    /// `p` at or below `base`: every component of `base` has a common match with `p`'s at the same place.
    static func atOrBelow(_ p: [Glob], _ base: [Glob]) -> Bool {
        p.count >= base.count && zip(p, base).allSatisfy { $0.intersects($1) }
    }

    /// `p` a proper ancestor of `other`.
    static func ancestor(_ p: [Glob], of other: [Glob]) -> Bool {
        p.count < other.count && zip(p, other).allSatisfy { $0.intersects($1) }
    }

    /// Two patterns can match the same path or one inside the other.
    static func overlap(_ a: [Glob], _ b: [Glob]) -> Bool { atOrBelow(a, b) || atOrBelow(b, a) }

    /// An Apple component: `com.apple.` anywhere in a component (`com.apple.Safari`, a group
    /// `243LU875E5.groups.com.apple.podcasts`). D52 says "starting with"; any position is the stricter reading.
    public static func hasAppleComponent(_ pattern: String) -> Bool {
        // `com.apple.` has no `/`, so finding it in the folded path finds it inside one component.
        foldKey(pattern).contains("com.apple.")
    }

    static func isApple(_ component: String) -> Bool { foldKey(component).contains("com.apple.") }

    /// The syntax errors of one path relative to home, shared by patterns and examples (chapter 11 §3.1): not
    /// absolute, no `~`, no empty, `.` or `..` component, no control character, at most 12 components and 255 bytes.
    static func pathSyntaxErrors(_ path: String) -> [String] {
        var errors: [String] = []
        if path.isEmpty { return ["empty path"] }
        if path.hasPrefix("/") { errors.append("absolute path; give a path relative to home") }
        if path.hasPrefix("~") { errors.append("leading '~'; give a path relative to home without it") }
        if path.utf8.count > 255 { errors.append("longer than 255 bytes") }
        if hasControlCharacter(path) { errors.append("control character") }
        let parts = components(path, omittingEmpty: false)
        if parts.count > 12 { errors.append("more than 12 components") }
        if !path.hasPrefix("/"), parts.contains(where: \.isEmpty) { errors.append("empty component") }
        if parts.contains(where: { $0 == "." || $0 == ".." }) { errors.append("'.' or '..' component") }
        return errors
    }

    /// A root of chapter 11 §3.2 that a pattern starts with.
    struct Root {
        let name: String
        /// Index of the last component of the owner part (literal).
        let ownerEnd: Int
        let minimum: Int
        /// Kinds the root allows; nil: every kind.
        let kinds: Set<PackKind>?
    }

    /// The allowed root of a pattern's components, or why it has none.
    static func root(of c: [String]) -> Result<Root, RootError> {
        // Folded once; the words below are ASCII, so lowercasing them is their fold.
        let k = c.prefix(6).map(foldKey)
        func eq(_ i: Int, _ word: String) -> Bool { i < k.count && k[i] == word.lowercased() }
        let n = c.count
        if eq(0, "Library") {
            if eq(1, "Caches") {
                return .success(Root(name: "Library/Caches/<x>", ownerEnd: 2, minimum: 3, kinds: nil))
            }
            if eq(1, "Logs") {
                return .success(
                    Root(name: "Library/Logs/<x>", ownerEnd: 2, minimum: 3, kinds: [.logs, .crashReports]))
            }
            if eq(1, "Application Support") {
                return .success(
                    Root(name: "Library/Application Support/<App>/<y>", ownerEnd: 2, minimum: 4, kinds: nil))
            }
            if eq(1, "Containers") {
                let apple = n > 2 && isApple(c[2])
                if eq(3, "Data"), eq(4, "Library"), eq(5, "Caches") {
                    return .success(
                        Root(name: "Library/Containers/<id>/Data/Library/Caches", ownerEnd: 5, minimum: 6, kinds: nil))
                }
                if eq(2, "com.apple.mail"), eq(3, "Data"), eq(4, "Library"),
                    eq(5, "Mail Downloads")
                {
                    return .success(
                        Root(
                            name: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads", ownerEnd: 5,
                            minimum: 6, kinds: [.temp]))
                }
                if apple { return .failure(.appleContainer) }
                if eq(3, "Data"), eq(4, "Library"), eq(5, "Application Support") {
                    return .success(
                        Root(
                            name: "Library/Containers/<id>/Data/Library/Application Support/<App>/<y>", ownerEnd: 6,
                            minimum: 8, kinds: nil))
                }
                if eq(3, "Data"), eq(4, "tmp") {
                    return .success(
                        Root(name: "Library/Containers/<id>/Data/tmp", ownerEnd: 4, minimum: 5, kinds: [.temp]))
                }
                return .failure(.none)
            }
            if eq(1, "Group Containers") {
                if n > 2, isApple(c[2]) {
                    guard eq(3, "Library"), eq(4, "Caches") else { return .failure(.appleGroup) }
                    return .success(
                        Root(name: "Library/Group Containers/<g>/Library/Caches", ownerEnd: 4, minimum: 5, kinds: nil))
                }
                return .success(Root(name: "Library/Group Containers/<g>/<y>", ownerEnd: 2, minimum: 4, kinds: nil))
            }
            if eq(1, "Developer") {
                return .success(Root(name: "Library/Developer/<x>/<y>", ownerEnd: 2, minimum: 4, kinds: nil))
            }
            if eq(1, "iTunes") {
                return .success(Root(name: "Library/iTunes/<x>", ownerEnd: 2, minimum: 3, kinds: [.installers]))
            }
            return .failure(.none)
        }
        if let first = c.first, first.hasPrefix("."), first != ".", first != ".." {
            // A shared hidden folder (`.cache`, `.local/share`) holds many tools: the owner is the folder below it.
            if eq(0, ".local"), eq(1, "share") || eq(1, "state") {
                return .success(Root(name: ".local/\(c[1])/<tool>/<y>", ownerEnd: 2, minimum: 4, kinds: nil))
            }
            if eq(0, ".cache") || eq(0, ".config") || eq(0, ".local") {
                return .success(Root(name: "\(first)/<tool>/<y>", ownerEnd: 1, minimum: 3, kinds: nil))
            }
            return .success(Root(name: ".<tool>/<y>", ownerEnd: 0, minimum: 2, kinds: nil))
        }
        if let first = k.first, Rules.toolHomes.contains(where: { $0.lowercased() == first }) {
            return .success(Root(name: "<toolhome>/<y>", ownerEnd: 0, minimum: 2, kinds: nil))
        }
        return .failure(.none)
    }

    enum RootError: Error {
        case none, appleContainer, appleGroup

        var message: String {
            switch self {
            case .none: "not under an allowed root (chapter 11 §3.2)"
            case .appleContainer:
                "an Apple container allows only Data/Library/Caches and the named exception Data/Library/Mail Downloads"
            case .appleGroup: "an Apple group container allows only Library/Caches"
            }
        }
    }

    /// Every error of §3.1 and §3.2 for one pattern of an entry.
    /// `syntaxChecked`: the caller already found no `pathSyntaxErrors`.
    static func errors(_ pattern: String, kind: PackKind, match: PackMatch, syntaxChecked: Bool = false) -> [String] {
        var errors = syntaxChecked ? [] : pathSyntaxErrors(pattern)
        guard errors.isEmpty else { return errors }
        let c = components(pattern, omittingEmpty: true)
        let u = Array(pattern.utf8)
        for bad in ["?", "[", "]", "{", "}", "\\"] as [Unicode.Scalar] where u.contains(UInt8(bad.value)) {
            errors.append("'\(bad)' is not allowed; only '*' inside one component")
        }
        if zip(u, u.dropFirst()).contains(where: { $0 == UInt8(ascii: "*") && $1 == UInt8(ascii: "*") }) {
            errors.append("'**' is not allowed")
        }
        if c.filter(hasStar).count > 3 { errors.append("more than 3 components with '*'") }
        if c.last == "*", !kind.allowsBareStar {
            errors.append("a last component of only '*' is allowed for kinds logs, crash-reports and old-versions")
        }
        switch root(of: c) {
        case .failure(let e): errors.append(e.message)
        case .success(let r):
            if c.count < r.minimum {
                errors.append("too shallow: \(r.name) needs at least \(r.minimum) components")
            }
            if c.prefix(r.ownerEnd + 1).contains(where: hasStar) {
                errors.append("'*' in the owner part (\(r.name)); the folder that names the app must be literal")
            }
            if let kinds = r.kinds, !kinds.contains(kind) {
                errors.append(
                    "\(r.name) allows kind \(kinds.map(\.rawValue).sorted().joined(separator: ", ")) only")
            }
        }
        return errors
    }

    /// Lint, chapter 11 §4.2 1–3 and §6 for one pattern: excluded subtrees both ways, denied names, packages, shared
    /// locations, built-in claims.
    static func exclusionErrors(_ pattern: String) -> [String] {
        let p = globs(pattern)
        var errors: [String] = []
        for (i, e) in Rules.packExcludedGlobs.enumerated() {
            if atOrBelow(p, e) {
                errors.append("inside excluded ~/\(Rules.packExcludedSubtrees[i])")
            } else if ancestor(p, of: e) {
                errors.append("would contain excluded ~/\(Rules.packExcludedSubtrees[i])")
            }
        }
        for g in p where !g.isBareStar {
            for (name, denied) in Rules.deniedGlobs where g.intersects(denied) {
                errors.append("'\(g.source)' can name the denied folder '\(name)'")
            }
            // A name that ends in a package suffix as written; a glob ending in `*` is left to the run-time check,
            // which refuses every real package name it matches.
            let tail = g.pieces.map { String(String.UnicodeScalarView($0.last ?? [])) } ?? g.key
            for suffix in Rules.excludedPackageSuffixes where tail.hasSuffix(suffix) {
                errors.append("'\(g.source)' can name a package ('\(suffix)')")
            }
        }
        for (i, s) in Rules.sharedGlobs.enumerated() where p.count <= s.count && atOrBelow(s, p) {
            errors.append("is or contains the shared folder ~/\(Rules.sharedLocations.sorted()[i])")
        }
        for (claim, c) in zip(Rules.builtinClaims, Rules.builtinClaimGlobs) where atOrBelow(p, c) {
            errors.append(
                "claimed by built-in rule `\(Rules.builtinClaimRule(claim))` (~/\(claim)); the pack would never report it"
            )
        }
        return errors
    }
}
