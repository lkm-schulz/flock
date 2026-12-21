import Foundation
@testable import HerdrKit
import Synchronization
import Testing

@Suite struct NotificationClaimTests {
    @Test func claimLastsUntilServerClosesConnection() async throws {
        let connection = Mutex<FakeConnection?>(nil)
        let server = try FakeSocketServer { request, client in
            client.reply(to: request, ["type": "ok"])
            connection.withLock { $0 = client }
        }
        let claim = try await HerdrNotificationClaims(transport: HerdrSocketTransport(socketPath: server.path)).claim()
        #expect(server.requests.map { $0["method"] } == ["notification.claim"])
        connection.withLock { $0?.close() }
        await #expect(throws: HerdrError.transport("notification.claim: connection closed by server")) {
            for try await _ in claim {}
        }
    }

    @Test func stockHerdrRejectionCountsAsUnsupported() async throws {
        // Reply of Herdr 0.9.5 to a method it does not know.
        let server = try FakeSocketServer { request, client in
            client.send([
                "id": request["id"] ?? .null,
                "error": ["code": "invalid_request", "message": "unknown variant `notification.claim`, expected one of `ping`"],
            ])
        }
        do {
            _ = try await HerdrNotificationClaims(transport: HerdrSocketTransport(socketPath: server.path)).claim()
            Issue.record("claim succeeded on a server without the method")
        } catch let error as HerdrError {
            #expect(error.isUnknownMethod("notification.claim"))
        }
        #expect(!HerdrError.server(code: "invalid_request", message: "missing field `pane_id`").isUnknownMethod("notification.claim"))
        #expect(!HerdrError.transport("closed").isUnknownMethod("notification.claim"))
    }
}
