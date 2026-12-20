import Foundation
import Testing

struct StorageJSONAndActivityDataTests {
    @Test func millisecondTimestampsRoundTripWithoutDrift() throws {
        let base = Int64(TestFixtures.now.timeIntervalSince1970 * 1000)
        let data = try JSONEncoder().encode(Array(base ..< base + 1000))
        let dates = try StorageJSON.decoder.decode([Date].self, from: data)
        #expect(try StorageJSON.stableEncoder.encode(dates) == data)
    }

    @Test func eventNamesRequireExactSpelling() {
        #expect(ActivityDataEventKind(eventName: "approvalRequested") == .approvalRequested)
        for name in ["PermissionRequest", "permission_request", "permission-request", "approval.requested", "future_event"] {
            #expect(ActivityDataEventKind(eventName: name) == nil)
        }
    }

    @Test func eventDecodingToleratesMissingMetadataAndUnknownOrigins() throws {
        let event = try TestFixtures.decode(ActivityDataRecord.self, """
        {"timestamp":0,"name":"turnStarted","origin":"future","threadID":"  ","toolName":123}
        """)
        #expect(event.eventKind == .turnStarted)
        #expect(event.origin == .unknown)
        #expect(event.threadID == nil)
        #expect(event.toolName == nil)
    }

    @Test(arguments: [#"{"name":"turnCompleted"}"#, #"{"timestamp":"invalid","name":"turnCompleted"}"#, #"{"timestamp":0,"name":" "}"#])
    func eventDecodingRequiresTimestampAndEvent(_ json: String) {
        #expect(throws: (any Error).self) {
            try TestFixtures.decode(ActivityDataRecord.self, json)
        }
    }

    @Test func eventSerializationRoundTripsEscapedMetadata() throws {
        let event = ActivityDataRecord(
            timestamp: TestFixtures.now, name: "toolStarted", origin: .main,
            cwd: "/projects/a\"b", toolName: "line\nbreak", model: nil,
            effort: nil, threadID: "thread", turnID: "turn", agentThreadID: "agent-thread"
        )
        let data = try StorageJSON.stableEncoder.encode(event)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["threadID"] as? String == "thread")
        #expect(payload["turnID"] as? String == "turn")
        #expect(payload["agentThreadID"] as? String == "agent-thread")
        #expect(!data.contains(StorageJSON.newlineByte))
        #expect(try StorageJSON.decoder.decode(ActivityDataRecord.self, from: data) == event)
    }

    @Test func modelNameDoesNotClassifyTaskOrigin() throws {
        let unknown = try TestFixtures.decode(ActivityDataRecord.self, #"{"timestamp":0,"name":"turnCompleted","model":"codex-auto-review"}"#)
        let explicit = try TestFixtures.decode(ActivityDataRecord.self, #"{"timestamp":0,"name":"turnCompleted","model":"codex-auto-review","origin":"main"}"#)
        #expect(unknown.origin == .unknown)
        #expect(explicit.origin == .main)
    }
}
