import Foundation
import PackagePlugin

/// Compiles every `rules/packs/*.json` into the target as `BundledPacks.swift` (chapter 11 §5.2). The packs are
/// declared as input files, so a changed pack rebuilds; the generated file lives in the plugin work directory, never
/// in git. Runs `RulePackEmbed`, a tool built from this package; no network, no file outside the package is read.
@main
struct RulePacksPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let folder = context.package.directoryURL.appending(path: "rules/packs")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        let packs = names.filter { $0.hasSuffix(".json") }.sorted().map { folder.appending(path: $0) }
        let output = context.pluginWorkDirectoryURL.appending(path: "BundledPacks.swift")
        return [
            .buildCommand(
                displayName: "Embedding \(packs.count) rule packs",
                executable: try context.tool(named: "RulePackEmbed").url,
                arguments: [output.path(percentEncoded: false)] + packs.map { $0.path(percentEncoded: false) },
                inputFiles: packs + [folder],
                outputFiles: [output])
        ]
    }
}
