import ClaudeUsageCore
import Foundation
import XCTest
@testable import ClaudeUsage

final class AccountReconnectTests: XCTestCase {
    @MainActor
    func testReconnectRefreshesExistingAccountAfterTokenRejection() async throws {
        let suiteName = "ClaudeUsageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let account = Account(name: "Work", kind: .claudePlan)
        let analytics = Account(name: "Team", kind: .enterpriseAnalytics)
        let accounts = [account, analytics]
        defaults.set(try JSONEncoder().encode(accounts), forKey: "accounts.v1")

        let expired = OAuthCredential(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: .distantPast)
        var savedCredential = expired
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReconnectURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let state = AppState(
            startBackgroundTasks: false,
            defaults: defaults,
            client: AnthropicClient(session: session),
            openURL: { _ in true },
            readOAuthCredential: { id in
                XCTAssertEqual(id, account.id)
                return savedCredential
            },
            saveOAuthCredential: { credential, id in
                XCTAssertEqual(id, account.id)
                savedCredential = credential
            }
        )

        await state.refresh(account)
        XCTAssertEqual(state.errors[account.id]?.needsSignIn, true)
        XCTAssertEqual(savedCredential, expired)

        XCTAssertTrue(state.beginOAuthLogin(name: account.name, useSSO: true, reconnecting: account))
        let pending = try XCTUnwrap(state.pendingOAuth)
        XCTAssertEqual(pending.account, account)
        XCTAssertTrue(pending.isReconnecting)

        let invalidLogin = await state.completeOAuthLogin(code: "test#wrong-state")
        XCTAssertFalse(invalidLogin)
        XCTAssertEqual(state.pendingOAuth, pending)
        XCTAssertEqual(savedCredential, expired)

        let reconnected = await state.completeOAuthLogin(code: "test#\(pending.authorization.state)")
        XCTAssertTrue(reconnected)
        XCTAssertEqual(savedCredential.accessToken, "new-access")
        XCTAssertEqual(savedCredential.refreshToken, "new-refresh")
        XCTAssertEqual(state.accounts, accounts)
        let persisted = try XCTUnwrap(defaults.data(forKey: "accounts.v1"))
        XCTAssertEqual(try JSONDecoder().decode([Account].self, from: persisted), accounts)
        XCTAssertNil(state.pendingOAuth)
        XCTAssertNil(state.errors[account.id])
        XCTAssertNil(state.globalError)
        XCTAssertEqual(state.menuPercent, 42)
    }
}

private final class ReconnectURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let status: Int
        let body: String
        switch request.url?.path {
        case "/v1/oauth/token":
            let streamData = request.httpBodyStream.flatMap { stream -> Data? in
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                var data = Data()
                var count = stream.read(&buffer, maxLength: buffer.count)
                while count > 0 {
                    data.append(contentsOf: buffer.prefix(count))
                    count = stream.read(&buffer, maxLength: buffer.count)
                }
                return count == 0 ? data : nil
            }
            let requestBody = request.httpBody ?? streamData ?? Data()
            let payload = (try? JSONSerialization.jsonObject(with: requestBody)) as? [String: String]
            switch payload?["grant_type"] {
            case "refresh_token":
                status = 400
                body = #"{"error":"invalid_grant"}"#
            case "authorization_code":
                status = 200
                body = #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#
            default:
                status = 500
                body = "{}"
            }
        case "/api/oauth/usage" where request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access":
            status = 200
            body = #"{"five_hour":{"utilization":42}}"#
        default:
            status = 500
            body = "{}"
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
