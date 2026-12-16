import Foundation

extension Rules {
    /// What the AVD scan found: the `image.sysdir.<n>` values of every emulator, or why the answer cannot be
    /// trusted.
    enum AndroidImageUse: Equatable {
        case used([String])
        /// An emulator folder that cannot be read or names no image: no image is reported (fail safe).
        case unknown
    }

    private static func iniValues(_ file: String) -> [String: String]? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            out[key] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// An SDK-relative path (no leading or trailing `/`) for an `image.sysdir.<n>` value; nil for an absolute
    /// path outside the SDK or an empty value.
    private static func sdkRelative(_ value: String, sdk: String) -> String? {
        var v = value
        while v.hasSuffix("/") { v.removeLast() }
        if v.hasPrefix("/") {
            guard v.hasPrefix(sdk + "/") else { return nil }
            v = String(v.dropFirst(sdk.count + 1))
        }
        return v.isEmpty ? nil : v
    }

    /// Reads the `config.ini` of every AVD folder: children `*.avd` of `~/.android/avd` and
    /// `~/.android/avd/gradle-managed`, and the `path=` of each `~/.android/avd/*.ini`. Only these small files
    /// are read; the emulator folders themselves are never candidates (chapter 04 §12.8, D22).
    static func androidImageUse(home: String, sdk: String) -> AndroidImageUse {
        let avdRoot = home + "/.android/avd"
        let fm = FileManager.default
        var folders: Set<String> = []
        for dir in [avdRoot, avdRoot + "/gradle-managed"] {
            for n in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
                if n.lowercased().hasSuffix(".avd") { folders.insert(dir + "/" + n) }
            }
        }
        for n in ((try? fm.contentsOfDirectory(atPath: avdRoot)) ?? []).sorted() where n.hasSuffix(".ini") {
            guard let ini = iniValues(avdRoot + "/" + n) else { return .unknown }
            if let p = ini["path"], !p.isEmpty {
                folders.insert(p.hasSuffix("/") ? String(p.dropLast()) : p)
            } else if let rel = ini["path.rel"], !rel.isEmpty {
                folders.insert(home + "/.android/" + rel)
            } else {
                return .unknown
            }
        }
        var values: [String] = []
        for folder in folders.sorted() {
            guard let config = iniValues(folder + "/config.ini") else { return .unknown }
            let dirs = config.filter { $0.key.hasPrefix("image.sysdir.") && Int($0.key.dropFirst(13)) != nil }
                .compactMap { sdkRelative($0.value, sdk: sdk) }
            if dirs.isEmpty { return .unknown }
            values += dirs
        }
        return .used(values)
    }

    /// An image at `path` (relative to the SDK) is in use when a value equals it or lies below or above it.
    static func androidImageInUse(_ path: String, values: [String]) -> Bool {
        values.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
    }

    /// Chapter 04 §12.8: `system-images/<api>/<tag>/<abi>` folders of `~/Library/Android/sdk` that no AVD names.
    static func androidSystemImages(_ ctx: RuleContext) -> [Candidate] {
        let sdkRel = "Library/Android/sdk"
        let sdk = ctx.home + "/" + sdkRel
        guard let root = ctx.node(sdkRel + "/system-images") else { return [] }
        var images: [(node: Int, path: String, name: String)] = []
        for api in ctx.children(of: root) {
            for tag in ctx.children(of: api) {
                for abi in ctx.children(of: tag) {
                    let path = ctx.tree.path(of: abi)
                    var st = stat()
                    let marked = ["source.properties", "package.xml"].contains {
                        lstat(path + "/" + $0, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
                    }
                    guard marked else { continue }
                    images.append(
                        (
                            abi, String(path.dropFirst(sdk.count + 1)),
                            "\(ctx.name(of: api)) \(ctx.name(of: tag)) \(ctx.name(of: abi))"
                        ))
                }
            }
        }
        guard !images.isEmpty, case .used(let values) = androidImageUse(home: ctx.home, sdk: sdk) else { return [] }
        return images.compactMap { image in
            guard !androidImageInUse(image.path, values: values) else { return nil }
            return ctx.make(
                rule: "android-system-images", node: image.node, safety: .review,
                note: .androidSystemImage(name: image.name), generic: true)
        }
    }
}
