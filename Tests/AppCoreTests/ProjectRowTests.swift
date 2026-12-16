import CleanCore
import Foundation
import Testing

@testable import AppCore

/// F-083 (chapter 04 §12.12): project groups as rows of the Cleanup tab.
@Suite struct ProjectRowTests {
    private let group = CandidateGroup(
        id: "project-artifacts:work/app#gradle", label: "work/app", kind: .gradle, root: "/h/work/app",
        daysSinceChange: 200)

    private func member(_ name: String) -> Candidate {
        Candidate(
            id: "project-artifacts:work/app/\(name)", ruleId: "project-artifacts", path: "/h/work/app/\(name)",
            bytes: 3 << 20, safety: .review, note: .projectArtifact(kind: "build", daysSinceManifest: 200),
            fileID: FileID(dev: 1, ino: 1), group: group)
    }

    private var items: [Candidate] {
        [
            member("a/build"),
            Candidate(
                id: "project-artifacts:solo/node_modules", ruleId: "project-artifacts", path: "/h/solo/node_modules",
                bytes: 2 << 20, safety: .review),
            member("b/build"), member(".gradle"),
        ]
    }

    @Test func rowsGatherAGroupAtItsFirstMember() throws {
        let sections = CleanupList.sections(items)
        let cleanup = try #require(sections.first?.groups.first)
        #expect(cleanup.items.count == 4 && cleanup.bytes == 11 << 20)
        let rows = cleanup.rows
        #expect(rows.count == 2)
        guard case .project(let g, let members) = rows[0], case .item(let c) = rows[1] else {
            Issue.record("unexpected rows \(rows)")
            return
        }
        #expect(g == group && members.map(\.id).count == 3)
        #expect(c.id == "project-artifacts:solo/node_modules")
        #expect(rows[0].id == group.id)
    }

    @Test func groupCheckboxCoversEveryMemberAndPlanListsThemAll() {
        let members = items.filter { $0.group != nil }
        var selection = CleanupSelection()
        selection.update(candidates: items)
        #expect(selection.state(of: members) == .off)
        selection.toggleGroup(members)
        #expect(selection.state(of: members) == .on)
        #expect(selection.ids == Set(members.map(\.id)))
        selection.set(members[0], to: false)
        #expect(selection.state(of: members) == .mixed)
        selection.toggleGroup(members)
        #expect(selection.state(of: members) == .on)
        let plan = RemovalPlan(selected: selection.selected(in: items))
        #expect(plan.items.map(\.id) == members.map(\.id))
        #expect(plan.items.allSatisfy { $0.group?.id == group.id })
    }
}
