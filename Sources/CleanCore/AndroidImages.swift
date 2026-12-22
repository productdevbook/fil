import Foundation
import ScanCore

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
        if PathBytes.isAbsolute(v) {
            guard let below = PathBytes.relative(v, to: sdk) else { return nil }
            v = String(below)
        }
        return v.isEmpty ? nil : v
    }

    /// A folder that holds emulators because an environment variable says so.
    struct AVDFolder: Sendable, Equatable {
        /// What the variable names. When it is missing (a disk that is not connected), the emulators in it are unknown.
        let named: String
        /// The folder with the `*.ini` files and `*.avd` folders: `named`, or a folder below it.
        let avd: String
    }

    /// Where the emulator also looks for AVDs, from the variables Android documents. An app started by the Finder does
    /// not see the variables of a shell.
    static func avdFolders(_ variables: [String: String]) -> [AVDFolder] {
        [
            ("ANDROID_AVD_HOME", ""), ("ANDROID_USER_HOME", "/avd"), ("ANDROID_EMULATOR_HOME", "/avd"),
            ("ANDROID_SDK_HOME", "/.android/avd"),
        ].compactMap { name, below in
            guard var folder = variables[name], !folder.isEmpty else { return nil }
            while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
            return AVDFolder(named: folder, avd: folder + below)
        }
    }

    /// The names in `folder`; empty when it does not exist, nil when it cannot be read.
    private static func names(in folder: String) -> [String]? {
        var st = stat()
        if stat(folder, &st) != 0 { return errno == ENOENT ? [] : nil }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder))?.sorted()
    }

    /// Reads the `config.ini` of every AVD folder: children `*.avd` of `~/.android/avd` and
    /// `~/.android/avd/gradle-managed`, the `path=` of each `~/.android/avd/*.ini`, and the same below each of `extra`.
    /// Only these small files are read; the emulator folders themselves are never candidates (chapter 04 §12.8, D22).
    static func androidImageUse(home: String, sdk: String, extra: [AVDFolder] = []) -> AndroidImageUse {
        for folder in extra {
            // A relative value depends on the folder a tool was started in.
            guard PathBytes.isAbsolute(folder.named), FileManager.default.fileExists(atPath: folder.named) else {
                return .unknown
            }
        }
        var folders: Set<String> = []
        for root in [home + "/.android/avd"] + extra.map(\.avd) {
            guard let top = names(in: root), let managed = names(in: root + "/gradle-managed") else { return .unknown }
            for n in top where n.lowercased().hasSuffix(".avd") { folders.insert(root + "/" + n) }
            for n in managed where n.lowercased().hasSuffix(".avd") { folders.insert(root + "/gradle-managed/" + n) }
            for n in top where n.hasSuffix(".ini") {
                guard let ini = iniValues(root + "/" + n) else { return .unknown }
                if let p = ini["path"], !p.isEmpty {
                    folders.insert(p.hasSuffix("/") ? String(p.dropLast()) : p)
                } else if let rel = ini["path.rel"], !rel.isEmpty {
                    folders.insert((root as NSString).deletingLastPathComponent + "/" + rel)
                } else {
                    return .unknown
                }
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
        values.contains { $0 == path || PathBytes.isInside($0, path) || PathBytes.isInside(path, $0) }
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
                            abi, PathBytes.relative(path, to: sdk).map(String.init) ?? path,
                            "\(ctx.name(of: api)) \(ctx.name(of: tag)) \(ctx.name(of: abi))"
                        ))
                }
            }
        }
        guard !images.isEmpty,
            case .used(let values) = androidImageUse(home: ctx.home, sdk: sdk, extra: ctx.tools.avdFolders)
        else { return [] }
        return images.compactMap { image in
            guard !androidImageInUse(image.path, values: values) else { return nil }
            return ctx.make(
                rule: "android-system-images", node: image.node, safety: .review,
                note: .androidSystemImage(name: image.name), generic: true)
        }
    }
}
