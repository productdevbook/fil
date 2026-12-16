@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-078 (chapter 04 §12.8): `android-system-images`. Fixtures only; emulator folders are only read.

private let sdk = "Library/Android/sdk/system-images"

private func write(_ f: Fixture, _ rel: String, _ text: String) throws {
    try f.mkdir((rel as NSString).deletingLastPathComponent)
    try text.write(toFile: f.path(rel), atomically: true, encoding: .utf8)
}

private func image(_ f: Fixture, _ name: String, marker: String = "source.properties") throws {
    try f.mk("\(sdk)/\(name)/data.img", bytes: 2 << 20)
    try write(f, "\(sdk)/\(name)/\(marker)", "Pkg.Revision=1\n")
}

private func avd(_ f: Fixture, _ name: String, under dir: String = ".android/avd", config: String?) throws {
    try f.mkdir("\(dir)/\(name).avd")
    if let config { try write(f, "\(dir)/\(name).avd/config.ini", config) }
}

private func unused(_ f: Fixture) async throws -> [Candidate] {
    let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
    let ctx = RuleContext(
        home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
        tools: Cleanup.startToolQueries(home: f.root), isInUse: { _ in false })
    return Rules.androidSystemImages(ctx)
}

@Suite("android-system-images")
struct AndroidImagesTests {
    @Test(
        "an image named by an AVD is kept: relative with a trailing slash, absolute below the SDK, gradle-managed, path= elsewhere"
    )
    func usedImages() async throws {
        for (label, config, place) in [
            ("relative", "image.sysdir.1=system-images/android-37.0/play/arm64-v8a/\n", ".android/avd"),
            (
                "absolute", "image.sysdir.2 = ROOT/Library/Android/sdk/system-images/android-37.0/play/arm64-v8a\n",
                ".android/avd"
            ),
            ("gradle", "image.sysdir.1=system-images/android-37.0/play/arm64-v8a/\n", ".android/avd/gradle-managed"),
        ] {
            try await Fixture.withAsync("home") { f in
                try image(f, "android-37.0/play/arm64-v8a")
                try image(f, "android-37.0/wear/arm64-v8a")
                try avd(f, "A", under: place, config: config.replacingOccurrences(of: "ROOT", with: f.root))
                let list = try await unused(f)
                #expect(list.map(\.id) == ["android-system-images:\(sdk)/android-37.0/wear/arm64-v8a"], "\(label)")
                #expect(list.first?.safety == .review && list.first?.removal == .trash)
                #expect(list.first?.note == .androidSystemImage(name: "android-37.0 wear arm64-v8a"))
            }
        }
        try await Fixture.withAsync("home") { f in
            try image(f, "android-37.0/play/arm64-v8a")
            try image(f, "android-37.0/wear/arm64-v8a", marker: "package.xml")
            try f.mkdir("elsewhere/X.avd")
            try write(
                f, "elsewhere/X.avd/config.ini", "image.sysdir.1=system-images/android-37.0/play/arm64-v8a/\n")
            try write(f, ".android/avd/X.ini", "path=\(f.root)/elsewhere/X.avd\n")
            #expect(try await unused(f).map(\.id) == ["android-system-images:\(sdk)/android-37.0/wear/arm64-v8a"])
        }
    }

    @Test("a value above or below the image path counts as use")
    func prefixes() async throws {
        try await Fixture.withAsync("home") { f in
            try image(f, "android-37.0/play/arm64-v8a")
            try image(f, "android-36/play/arm64-v8a")
            try avd(f, "A", config: "image.sysdir.1=system-images/android-37.0/\n")
            #expect(try await unused(f).map(\.id) == ["android-system-images:\(sdk)/android-36/play/arm64-v8a"])
        }
    }

    @Test("fail safe: an AVD without config.ini or without image.sysdir reports nothing")
    func failSafe() async throws {
        for config in [nil, "hw.ramSize=2048\n"] as [String?] {
            try await Fixture.withAsync("home") { f in
                try image(f, "android-37.0/play/arm64-v8a")
                try avd(f, "A", config: "image.sysdir.1=system-images/other/x/y\n")
                try avd(f, "B", config: config)
                #expect(try await unused(f).isEmpty)
            }
        }
    }

    @Test("folders without source.properties or package.xml and the AVD folders are never candidates")
    func notImages() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("\(sdk)/android-37.0/play/arm64-v8a/data.img", bytes: 2 << 20)
            try image(f, "android-37.0/real/arm64-v8a")
            try avd(f, "A", config: "image.sysdir.1=system-images/other/x/y\n")
            try f.mk(".android/avd/A.avd/userdata.img", bytes: 3 << 20)
            let list = try await unused(f)
            #expect(list.map(\.id) == ["android-system-images:\(sdk)/android-37.0/real/arm64-v8a"])
            #expect(list.allSatisfy { !$0.path.contains("/.android/") })
        }
    }
}
