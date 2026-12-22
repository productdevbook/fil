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

private func unused(_ f: Fixture, variables: [String: String] = [:]) async throws -> [Candidate] {
    let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
    let ctx = RuleContext(
        home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
        tools: Cleanup.startToolQueries(
            home: f.root,
            environment: ToolEnvironment(
                home: f.root, runner: FakeRunner([:]), locate: { _ in nil }, variables: variables)),
        isInUse: { _ in false })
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

    @Test(
        "an AVD below a folder named by an environment variable keeps its image",
        arguments: [
            ("ANDROID_AVD_HOME", "moved"), ("ANDROID_USER_HOME", "moved/avd"), ("ANDROID_EMULATOR_HOME", "moved/avd"),
            ("ANDROID_SDK_HOME", "moved/.android/avd"),
        ])
    func movedAVDFolder(variable: String, folder: String) async throws {
        try await Fixture.withAsync("home") { f in
            try image(f, "android-37.0/play/arm64-v8a")
            try image(f, "android-37.0/wear/arm64-v8a")
            try avd(f, "A", under: folder, config: "image.sysdir.1=system-images/android-37.0/play/arm64-v8a/\n")
            #expect(try await unused(f).count == 2)
            for value in [f.path("moved"), f.path("moved") + "/"] {
                let list = try await unused(f, variables: [variable: value])
                #expect(list.map(\.id) == ["android-system-images:\(sdk)/android-37.0/wear/arm64-v8a"])
            }
        }
    }

    @Test("a moved AVD folder that cannot be read or is missing reports nothing; an empty one changes nothing")
    func movedAVDFolderFailSafe() async throws {
        try await Fixture.withAsync("home") { f in
            try image(f, "android-37.0/play/arm64-v8a")
            let set = ["ANDROID_AVD_HOME": f.path("moved")]
            #expect(try await unused(f, variables: set).isEmpty)  // missing: a disk that is not connected
            #expect(try await unused(f, variables: ["ANDROID_AVD_HOME": "moved"]).isEmpty)  // relative
            #expect(try await unused(f, variables: ["ANDROID_AVD_HOME": ""]).count == 1)
            try f.mkdir("moved")
            #expect(try await unused(f, variables: set).count == 1)
            #expect(try await unused(f, variables: ["ANDROID_USER_HOME": f.path("moved")]).count == 1)
            try f.chmod("moved", 0o000)
            #expect(try await unused(f, variables: set).isEmpty)
            try f.chmod("moved", 0o755)
            try write(f, "moved/X.ini", "path=\(f.root)/gone/X.avd\n")  // names an emulator without config.ini
            #expect(try await unused(f, variables: set).isEmpty)
            try f.chmod("moved/X.ini", 0o000)
            #expect(try await unused(f, variables: set).isEmpty)
            try f.chmod("moved/X.ini", 0o644)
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
