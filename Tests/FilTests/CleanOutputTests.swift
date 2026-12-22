import CleanCore
import Foundation
import Testing

@testable import fil

/// The lines of `fil list`, the dry run and `--yes` for a Trash item and a command item (chapter 05 §5.3, §6.2, §6.3).
/// A `--home` fixture runs no tools, so only here does a command removal reach the printed text.
@Suite struct CleanOutputTests {
    static let argv = ["/usr/bin/xcrun", "simctl", "delete", "unavailable"]
    let trash = Candidate(
        id: "logs:Library/Logs/foo", ruleId: "logs", path: "/h/Library/Logs/foo", bytes: 3_100_000, safety: .safe)
    let command = Candidate(
        id: "simulators-unavailable:all", ruleId: "simulators-unavailable", path: "/h/Devices", bytes: 2_000_000_000,
        safety: .review, removal: .command(argv: argv))

    @Test func listMarksACommandAsPermanent() {
        func section(_ id: String) -> [String] {
            sectionLines(id, title: "T", explanation: "E.", pack: nil, [trash, command], expand: false)
        }
        #expect(
            section("simulators-unavailable") == [
                "", "T  2.0 GB  1 item · simulators-unavailable", "  E.", "     2.0 GB  review   /h/Devices",
                "             id simulators-unavailable:all -> runs: /usr/bin/xcrun simctl delete unavailable (permanent)",
            ])
        #expect(section("logs").last == "             id logs:Library/Logs/foo -> trash")
        #expect(section("docker").isEmpty)
        #expect(listFooter == "Preview with: fil clean <id|rule>   Clean with: fil clean <id|rule> --yes")
        // The JSON value stays the plain argv.
        #expect(candidateJSON(command)["removal"] as? String == Self.argv.joined(separator: " "))
    }

    @Test func dryRunHasBothFooters() {
        #expect(
            dryRunLines([trash, command], leftOut: [], home: "/h") == [
                "Would clean  /h",
                "     3.1 MB  safe     logs:Library/Logs/foo  -> Trash",
                "     2.0 GB  review   simulators-unavailable:all  -> would run: /usr/bin/xcrun simctl delete unavailable",
                "",
                "Would move 3.1 MB to the Trash; space is freed once the Trash is emptied.",
                "Would remove 2.0 GB permanently with the tools' own commands; this cannot be undone from the Trash.",
                "Dry run, nothing changed; add --yes to do it.",
            ])
        #expect(!dryRunLines([trash], leftOut: [], home: "/h").contains { $0.contains("permanently") })
        #expect(!dryRunLines([command], leftOut: [], home: "/h").contains { $0.contains("Would move") })
    }

    @Test func yesHasBothFooters() {
        let done: [(Candidate, Cleanup.Outcome)] = [
            (trash, .trashed(URL(fileURLWithPath: "/t/foo"))), (command, .commandRan),
        ]
        #expect(
            outcomeLines(done, chosen: [trash, command], leftOut: []) == [
                "  ✓    3.1 MB  logs:Library/Logs/foo  -> /t/foo",
                "  ✓    2.0 GB  simulators-unavailable:all  ran: /usr/bin/xcrun simctl delete unavailable (permanent)",
                "",
                "Moved 3.1 MB to the Trash (1 item). Space is freed when you empty the Trash.",
                "Removed 2.0 GB permanently with the tools' own commands (1 item).",
            ])
        let failed: [(Candidate, Cleanup.Outcome)] = [
            (command, .failed(.commandFailed(tool: "xcrun", reason: "exit 1")))
        ]
        #expect(
            outcomeLines(failed, chosen: [command], leftOut: []) == [
                "  ✗    2.0 GB  simulators-unavailable:all  failed: xcrun failed: exit 1", "Nothing was cleaned.",
            ])
    }

    @Test func shownCommandsQuoteWhatAShellWouldRead() {
        let shown = shownCommand(["/usr/bin/tool", "a b", "--x=1", "$HOME", "it's", ""])
        #expect(shown == #"/usr/bin/tool 'a b' --x=1 '$HOME' 'it'\''s' ''"#)
    }
}
