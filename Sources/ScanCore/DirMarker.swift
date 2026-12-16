import Darwin

/// Known file names seen among a directory's own non-directory entries (chapter 04 §12.1), stored in
/// `DirNode.markers`. ScanCore only records them; CleanCore decides what they mean. The bit order is part of the
/// snapshot format (chapter 03 §6.5): new names are appended, never inserted.
public struct DirMarker: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let packageJSON = DirMarker(rawValue: 1 << 0)  // package.json
    public static let cargoToml = DirMarker(rawValue: 1 << 1)  // Cargo.toml
    public static let packageSwift = DirMarker(rawValue: 1 << 2)  // Package.swift
    public static let podfile = DirMarker(rawValue: 1 << 3)  // Podfile
    public static let pyvenvCfg = DirMarker(rawValue: 1 << 4)  // pyvenv.cfg
    public static let buildGradle = DirMarker(rawValue: 1 << 5)  // build.gradle
    public static let buildGradleKts = DirMarker(rawValue: 1 << 6)  // build.gradle.kts
    public static let settingsGradle = DirMarker(rawValue: 1 << 7)  // settings.gradle
    public static let settingsGradleKts = DirMarker(rawValue: 1 << 8)  // settings.gradle.kts
    public static let pubspecYaml = DirMarker(rawValue: 1 << 9)  // pubspec.yaml
    public static let pomXML = DirMarker(rawValue: 1 << 10)  // pom.xml
    public static let cachedirTag = DirMarker(rawValue: 1 << 11)  // CACHEDIR.TAG
    /// `.git` as a file (a worktree or a submodule); a `.git` folder is a directory and sets nothing.
    public static let gitFile = DirMarker(rawValue: 1 << 12)  // .git
    public static let nextConfig = DirMarker(rawValue: 1 << 13)  // next.config.*
    public static let nuxtConfig = DirMarker(rawValue: 1 << 14)  // nuxt.config.*
    public static let svelteConfig = DirMarker(rawValue: 1 << 15)  // svelte.config.*
    public static let angularJSON = DirMarker(rawValue: 1 << 16)  // angular.json
    public static let turboJSON = DirMarker(rawValue: 1 << 17)  // turbo.json

    /// The bit of the entry name at `p` (`n` bytes, without its NUL), 0 for any other name. Compared on the raw bytes:
    /// a switch on the length, then the first byte, then `memcmp`; no `String` is made and nothing is allocated, so the
    /// scan's per-file cost stays a few compares for almost every name. `*` names match any non-empty suffix after the
    /// prefix (`next.config.mjs`).
    @inline(__always)
    static func bits(name p: UnsafeRawPointer, length n: Int) -> UInt32 {
        @inline(__always) func eq(_ s: StaticString) -> Bool { memcmp(p, s.utf8Start, s.utf8CodeUnitCount) == 0 }
        let first = p.load(as: UInt8.self)
        var bits: UInt32 = 0
        switch n {
        case 4:
            if first == UInt8(ascii: "."), eq(".git") { bits = gitFile.rawValue }
        case 7:
            if first == UInt8(ascii: "P"), eq("Podfile") {
                bits = podfile.rawValue
            } else if first == UInt8(ascii: "p"), eq("pom.xml") {
                bits = pomXML.rawValue
            }
        case 10:
            if first == UInt8(ascii: "C"), eq("Cargo.toml") {
                bits = cargoToml.rawValue
            } else if first == UInt8(ascii: "p"), eq("pyvenv.cfg") {
                bits = pyvenvCfg.rawValue
            } else if first == UInt8(ascii: "t"), eq("turbo.json") {
                bits = turboJSON.rawValue
            }
        case 12:
            switch first {
            case UInt8(ascii: "p"):
                if eq("package.json") {
                    bits = packageJSON.rawValue
                } else if eq("pubspec.yaml") {
                    bits = pubspecYaml.rawValue
                }
            case UInt8(ascii: "b"): if eq("build.gradle") { bits = buildGradle.rawValue }
            case UInt8(ascii: "C"): if eq("CACHEDIR.TAG") { bits = cachedirTag.rawValue }
            case UInt8(ascii: "a"): if eq("angular.json") { bits = angularJSON.rawValue }
            default: break
            }
        case 13:
            if first == UInt8(ascii: "P"), eq("Package.swift") { bits = packageSwift.rawValue }
        case 15:
            if first == UInt8(ascii: "s"), eq("settings.gradle") { bits = settingsGradle.rawValue }
        case 16:
            if first == UInt8(ascii: "b"), eq("build.gradle.kts") { bits = buildGradleKts.rawValue }
        case 19:
            if first == UInt8(ascii: "s"), eq("settings.gradle.kts") { bits = settingsGradleKts.rawValue }
        default: break
        }
        // Prefix names, longer than their prefix ("next.config." and "nuxt.config." are 12 bytes, "svelte.config." 14).
        if n > 12 {
            if first == UInt8(ascii: "n") {
                if eq("next.config.") {
                    bits |= nextConfig.rawValue
                } else if eq("nuxt.config.") {
                    bits |= nuxtConfig.rawValue
                }
            } else if n > 14 && first == UInt8(ascii: "s") && eq("svelte.config.") {
                bits |= svelteConfig.rawValue
            }
        }
        return bits
    }

    /// `DirMarker.bits(name:length:)` for a Swift string (tests and callers outside the hot path).
    public static func of(name: String) -> DirMarker {
        var name = name
        return DirMarker(rawValue: name.withUTF8 { b in b.baseAddress.map { bits(name: $0, length: b.count) } ?? 0 })
    }
}
