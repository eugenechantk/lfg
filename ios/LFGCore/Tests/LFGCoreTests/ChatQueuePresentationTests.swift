import Foundation
import Testing
@testable import LFGCore

@MainActor @Suite struct ChatQueuePresentationTests {
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("workspace.json") }
    private var host: ScheduledTaskHost { .init(id: "pro", name: "Pro", baseURL: URL(string: "https://pro.test")!) }
    @Test func pendingMessagesSurviveRestartWithoutBecomingTranscriptBubbles() throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = ChatWorkspace(url: url), record = try workspace.createDefault(hosts: [host]).session
        try workspace.enqueue(record.id, text: "First pending", on: host)
        try workspace.enqueue(record.id, text: "Second pending", on: host)
        let restored = ChatWorkspace(url: url)
        #expect(restored.queued(for: record.id).map(\.text) == ["First pending", "Second pending"])
        #expect(restored.messages(record.id).isEmpty)
        #expect(restored.transcript(record.id).isEmpty)
    }
    @Test func busyAndFailedSendsStayOutsideTheTranscriptUntilAccepted() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = ChatWorkspace(url: url), record = try workspace.createDefault(hosts: [host]).session
        try workspace.enqueue(record.id, text: "Follow up", on: host)
        let id = workspace.queued(for: record.id)[0].id
        for code in [409, 400] {
            await workspace.flush(hosts: [host], transport: .init(available: { hosts, _ in hosts.first }, create: { _, record in record }, send: { _, _ in throw ChatClientError(message: "Wait", status: code) }))
            #expect(workspace.messages(record.id).isEmpty)
            #expect(workspace.transcript(record.id).isEmpty)
            #expect(workspace.queued(for: record.id).map(\.id) == [id])
        }
        workspace.retry(record.id)
        await workspace.flush(hosts: [host], transport: .init(available: { hosts, _ in hosts.first }, create: { _, record in record }, send: { _, message in #expect(message.id == id) }))
        #expect(workspace.queued(for: record.id).isEmpty)
        #expect(workspace.messages(record.id).map(\.text) == ["Follow up"])
        workspace.remember(.init(session: record, messages: [.init(id: "canonical", sequence: 1, role: "user", text: "Follow up", ts: 1, requestID: id)], hasMore: false), on: host)
        #expect(workspace.messages(record.id).map(\.id) == ["canonical"])
    }
    @Test func lostAcknowledgmentWaitsForCanonicalEchoWithoutLosingTheQueue() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = ChatWorkspace(url: url), record = try workspace.createDefault(hosts: [host]).session
        try workspace.enqueue(record.id, text: "Once", on: host)
        let id = workspace.queued(for: record.id)[0].id
        await workspace.flush(hosts: [host], transport: .init(available: { hosts, _ in hosts.first }, create: { _, record in record }, send: { _, _ in throw URLError(.networkConnectionLost) }))
        let restored = ChatWorkspace(url: url)
        #expect(restored.messages(record.id).isEmpty)
        #expect(restored.queued(for: record.id).map(\.id) == [id])
        restored.remember(.init(session: record, messages: [.init(id: "echo", sequence: 1, role: "user", text: "Once", ts: 1, requestID: id)], hasMore: false), on: host)
        #expect(restored.queued(for: record.id).isEmpty)
        #expect(restored.transcript(record.id).map(\.text) == ["Once"])
    }
    @Test func unsentFilesDoNotAppearInTheConversationResourceIndex() throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = ChatWorkspace(url: url), record = try workspace.createDefault(hosts: [host]).session
        try workspace.enqueue(record.id, text: "[Pending file](/tmp/pending.pdf)", on: host)
        #expect(TranscriptResourceIndex.collect(from: workspace.transcript(record.id)).files.isEmpty)
    }
    @Test func retryingOneQueuedMessageDoesNotClearAnotherFailure() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = ChatWorkspace(url: url), record = try workspace.createDefault(hosts: [host]).session
        try workspace.enqueue(record.id, text: "Rejected first", on: host)
        await workspace.flush(hosts: [host], transport: .init(available: { hosts, _ in hosts.first }, create: { _, record in record }, send: { _, _ in throw ChatClientError(message: "Rejected", status: 400) }))
        let first = workspace.queued(for: record.id)[0]
        try workspace.enqueue(record.id, text: "Waiting second", on: host)
        let second = workspace.queued(for: record.id)[1]
        workspace.retry(record.id, requestID: second.id)
        #expect(workspace.queued(for: record.id)[0].failure == "Rejected")
        workspace.retry(record.id, requestID: first.id)
        #expect(workspace.queued(for: record.id)[0].failure == nil)
        #expect(workspace.queued(for: record.id).map(\.id) == [first.id, second.id])
        #expect(workspace.messages(record.id).isEmpty)
    }

}
