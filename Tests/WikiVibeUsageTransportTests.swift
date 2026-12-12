import XCTest
@testable import Codenotch

final class WikiVibeUsageTransportTests: XCTestCase {
    private let session = WikiVibeSession(accessToken: "fixture-access", refreshToken: "fixture-refresh", expiresIn: 3600,
                                          account: WikiVibeAccount(id: 12, username: "fixture", email: ""))
    private let from = "2024-02-29"
    private let to = "2024-03-01"

    private func client() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UsageProtocol.self]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    func testAccountAndKeyTotalsDoNotConfuseListPriceOrMissingCountersWithActualUsage() async throws {
        let client = client()
        defer { client.invalidateAndCancel() }
        let api = WikiVibeAuthAPI(session: client)
        let account = try await api.usageTotals(for: session, from: from, to: to, keyID: nil)
        XCTAssertEqual(account, UsageTotals(actualCost: 1.25, requests: 9, tokens: 5_000_000_000,
                                            inputTokens: 10, outputTokens: 11, cacheReadTokens: 12, cacheWriteTokens: 13))
        let key = try await api.usageTotals(for: session, from: from, to: to, keyID: 76)
        XCTAssertEqual(key, UsageTotals(requests: 0))
    }

    func testDailyTrendAndModelsKeepServerAmountsAndDoNotFillGaps() async throws {
        let client = client()
        defer { client.invalidateAndCancel() }
        let api = WikiVibeAuthAPI(session: client)
        let days = try await api.usageTrend(for: session, from: from, to: to)
        XCTAssertEqual(days, [UsageDay(date: "2024-03-01", actualCost: 0)])
        let models = try await api.usageModels(for: session, from: from, to: to)
        XCTAssertEqual(models, [UsageModelCost(model: "provider/model", actualCost: 0.0007)])
    }

    func testMissingActualCostIsNotAnEmptyOrZeroCostSeries() async throws {
        let client = client()
        defer { client.invalidateAndCancel() }
        let api = WikiVibeAuthAPI(session: client)
        do {
            _ = try await api.usageTrend(for: session, from: from, to: from)
            XCTFail("A list price cannot stand in for daily actual cost")
        } catch WikiVibeAuthError.transport {}
        let models = try await api.usageModels(for: session, from: from, to: from)
        XCTAssertEqual(models, [])
    }

    func testRefusedTotalsNeverBecomeAValidSummary() async throws {
        let client = client()
        defer { client.invalidateAndCancel() }
        let api = WikiVibeAuthAPI(session: client)
        for id in [91, 92] {
            do {
                _ = try await api.usageTotals(for: session, from: from, to: to, keyID: id)
                XCTFail("HTTP and envelope errors both invalidate totals")
            } catch WikiVibeAuthError.transport {}
        }
    }
}

/// No mutable global handler: fixtures are selected entirely by the incoming request.
private final class UsageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "api.wikivibe.dev")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let params = query.map { "\($0.name)=\($0.value ?? "")" }.sorted().joined(separator: "&")
        let range = "end_date=2024-03-01&start_date=2024-02-29"
        let single = "end_date=2024-02-29&start_date=2024-02-29"
        let body: String
        var status = 200
        switch (url.path, params) {
        case ("/api/v1/usage/stats", range):
            body = #"{"code":0,"data":{"total_actual_cost":1.25,"total_cost":9,"total_requests":9,"total_tokens":5000000000,"total_input_tokens":10,"total_output_tokens":11,"total_cache_read_tokens":12,"total_cache_creation_tokens":13}}"#
        case ("/api/v1/usage/stats", "api_key_id=76&" + range):
            body = #"{"code":0,"data":{"total_requests":0,"total_cost":1.25,"total_tokens":null}}"#
        case ("/api/v1/usage/stats", "api_key_id=91&" + range):
            body = #"{"code":42,"data":{"total_actual_cost":0}}"#
        case ("/api/v1/usage/stats", "api_key_id=92&" + range):
            status = 503
            body = #"{"code":0,"data":{"total_actual_cost":0}}"#
        case ("/api/v1/usage/dashboard/trend", "end_date=2024-03-01&granularity=day&start_date=2024-02-29"):
            body = #"{"code":0,"data":{"trend":[{"date":"2024-03-01","cost":3,"actual_cost":0}]}}"#
        case ("/api/v1/usage/dashboard/trend", "end_date=2024-02-29&granularity=day&start_date=2024-02-29"):
            body = #"{"code":0,"data":{"trend":[{"date":"2024-02-29","cost":3}]}}"#
        case ("/api/v1/usage/dashboard/models", range):
            body = #"{"code":0,"data":{"models":[{"model":"provider/model","cost":3,"actual_cost":0.0007}]}}"#
        case ("/api/v1/usage/dashboard/models", single):
            body = #"{"code":0,"data":{"models":[]}}"#
        default:
            XCTFail("Unexpected usage endpoint or filters")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
