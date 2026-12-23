import Foundation
import Testing
@testable import LFGCore

@Suite struct CreationEffortTests {
    private var catalog: ModelCatalogResponse {
        get throws {
            try JSONDecoder().decode(ModelCatalogResponse.self, from: Data(#"{"agents":{"codex":{"defaultModel":"astra","models":["astra","small"],"efforts":{"astra":["high","persistent"],"small":["low"]}},"claude":{"defaultModel":"opus","models":["opus"],"efforts":{"opus":["high"]}}}}"#.utf8))
        }
    }

    @Test func createRequestsCarryEffortForBothPurposes() throws {
        let client = LFGClient(baseURL: URL(string: "http://localhost:19067")!)
        for purpose in [SessionCreationPurpose.conversation, .scheduledTask] {
            let request = try client.newSessionRequest(.init(cwd: "/project", prompt: "First prompt", agent: "codex",
                model: "astra", effort: "persistent", purpose: purpose))
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["effort"] as? String == "persistent")
            #expect(body["prompt"] as? String == "First prompt")
            #expect(request.url?.path == (purpose == .scheduledTask ? "/api/scheduled-tasks/chat" : "/api/sessions/new"))
        }
    }

    @Test func defaultRemainsUnsetAndOldRequestsDecode() throws {
        let request = try JSONDecoder().decode(NewSessionRequest.self, from: Data(#"{"cwd":"/project","prompt":"Hello"}"#.utf8))
        #expect(request.effort == nil)
        #expect(SessionEffort.reconciled(nil, agent: .codex, model: "astra", catalog: try catalog) == nil)
    }

    @Test func modelAndHostChangesDropUnsupportedEfforts() throws {
        let catalog = try catalog
        #expect(SessionEffort.reconciled("persistent", agent: .codex, model: "", catalog: catalog) == "persistent")
        #expect(SessionEffort.reconciled("persistent", agent: .codex, model: "small", catalog: catalog) == nil)
        #expect(SessionEffort.reconciled("persistent", agent: .claude, model: "opus", catalog: catalog) == nil)
        #expect(SessionEffort.reconciled("bad; effort", agent: .codex, model: "astra", catalog: catalog) == nil)
    }

    @Test func creationUsesProviderSectionsFromTheSharedModelBuilder() throws {
        let sections = SessionHandoff.modelSections(current: .codex, catalog: try catalog, forCreation: true)
        #expect(sections.map(\.title) == ["Codex", "Claude"])
        #expect(sections[0].models == ["", "astra", "small"])
    }

    @Test func taskEditsPreserveExecutionEffort() throws {
        let task = try JSONDecoder().decode(ScheduledTaskRecord.self, from: Data(#"{"id":"task","name":"Review","prompt":"Review changes","cwd":"/project","agent":"codex","model":"astra","effort":"persistent"}"#.utf8))
        var draft = ScheduledTaskDraft(task: task)
        draft.name = "Renamed review"
        let payload = draft.payload(schedule: .init(kind: "interval", timezone: "UTC", everyMinutes: 60))
        let body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        #expect(body["effort"] as? String == "persistent")
    }
}
