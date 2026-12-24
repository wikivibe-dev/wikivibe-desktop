import XCTest
import SwiftUI
import CryptoKit
@testable import Codenotch

@MainActor
final class WikiVibeKeysTests: XCTestCase {
    private var client: URLSession!
    override func tearDown() {
        client?.invalidateAndCancel()
        KeysProtocol.handler = nil
        super.tearDown()
    }
    private func api(_ handler: @escaping (URLRequest) throws -> (Int, String)) -> WikiVibeKeysAPI {
        KeysProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [KeysProtocol.self]
        client = URLSession(configuration: configuration)
        return WikiVibeKeysAPI(client: client)
    }

    func testTeamSelectionIsolatedAndApplied() async throws {
        let fixture = KeysAuthFixture(refreshStarted: nil)
        let auth = WikiVibeAuthCoordinator(api: fixture, store: KeysStore(fixture.initial))
        await auth.restore(); auth.stopWalletPolling()
        let service = api { request in
            if request.url?.path == "/v1/models" {
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-team" else { return (403, "") }
                return (200, #"{"data":[{"id":"a/chat"},{"id":"b/chat"}]}"#)
            }
            let team = request.url?.query?.contains("scope=team") == true
            return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":1,"name":"test","key":"fixture-\#(team ? "team" : "personal")","status":"active"}]}}"#)
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: home) }
        let model = WikiVibeKeysController(api: service, service: WikiVibeAgentService(home: home), defaults: defaults)
        await model.load(auth: auth)
        model.selectedKeyID = 1
        await model.changeScope(.team, auth: auth)
        XCTAssertNil(model.selectedKeyID)
        model.selectedKeyID = 1
        model.agents = [.pi]
        await model.loadModels(auth: auth)
        model.selectModels([])
        XCTAssertFalse(model.canPreview)
        model.selectModels(["b/chat"])
        let view = NSHostingView(rootView: WikiVibeAPIKeysView(auth: auth, model: model).frame(width: 420))
        XCTAssertGreaterThan(view.fittingSize.height, 180)
        await model.prepare(auth: auth)
        await model.apply(auth: auth)
        let config = try String(contentsOf: home.appendingPathComponent(".pi/agent/models.json"), encoding: .utf8)
        XCTAssertTrue(config.contains("fixture-team") && config.contains("b/chat"))
        XCTAssertFalse(config.contains("a/chat"))
        await model.changeScope(.personal, auth: auth)
        XCTAssertEqual(model.selectedKeyID, 1)
        XCTAssertTrue(model.models.isEmpty && model.selectedModels.isEmpty)
    }

    func testHiddenTeamKeyRequiresMatchingInputAndGatewayApproval() async throws {
        let fixture = KeysAuthFixture(refreshStarted: nil)
        let auth = WikiVibeAuthCoordinator(api: fixture, store: KeysStore(fixture.initial))
        await auth.restore(); auth.stopWalletPolling()
        let service = api { request in
            if request.url?.path == "/v1/models" {
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-team-1234" else { return (403, "") }
                return (200, #"{"data":[{"id":"team/chat"}]}"#)
            }
            return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":1,"name":"Engineering","key":"fixture-****1234","status":"active"},{"id":2,"name":"Missing","status":"active"},{"id":3,"name":"Disabled","team_owner_disabled":true,"status":"active"},{"id":4,"name":"Expired","status":"active","expires_at":"2020-01-01T00:00:00Z"},{"id":5,"name":"Inactive","status":"inactive"}]}}"#)
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: home) }
        let model = WikiVibeKeysController(api: service, service: WikiVibeAgentService(home: home), defaults: defaults)
        await model.load(auth: auth)
        XCTAssertFalse(model.keys.contains(where: model.canSelect))
        await model.changeScope(.team, auth: auth)
        XCTAssertEqual(model.keys.filter(model.canSelect).map(\.id), [1, 2])
        model.selectedKeyID = 1
        try await checkTeamField(auth: auth, model: model, defaults: defaults)
        for invalid in ["", "fixture-****1234", "fixture-...1234", "wrong-team-1234", "fixture-team-4567", "fixture-$KEY1234"] {
            model.enterTeamValue(invalid)
            XCTAssertFalse(model.hasCredential)
        }
        model.enterTeamValue("fixture-denied-1234")
        await model.prepare(auth: auth, installing: .pi)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.error, WikiVibeKeysError.keyDenied.localizedDescription)
        model.enterTeamValue("fixture-team-1234\n")
        await model.loadModels(auth: auth)
        XCTAssertEqual(model.models.map(\.id), ["team/chat"])
        await model.prepare(auth: auth, installing: .pi)
        XCTAssertNotNil(model.preview)
        model.enterTeamValue("")
        XCTAssertNil(model.preview)
        XCTAssertTrue(model.models.isEmpty)
        model.enterTeamValue("fixture-team-1234")
        model.selectedKeyID = 2
        XCTAssertFalse(model.hasCredential)
        model.enterTeamValue("fixture-team-1234")
        XCTAssertTrue(model.hasCredential)
        await model.load(auth: auth)
        XCTAssertFalse(model.hasCredential)
        model.enterTeamValue("fixture-team-1234")
        await model.changeScope(.personal, auth: auth)
        XCTAssertTrue(model.teamValue.isEmpty)
        XCTAssertFalse(String(describing: defaults.persistentDomain(forName: suite)).contains("fixture-team-1234"))
    }

    private func checkTeamField(auth: WikiVibeAuthCoordinator, model: WikiVibeKeysController, defaults: UserDefaults) async throws {
        let original = L10n.defaults
        L10n.defaults = defaults
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 395), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); L10n.defaults = original }
        func secureField(in view: NSView) -> NSSecureTextField? {
            if let field = view as? NSSecureTextField { return field }
            for child in view.subviews {
                if let field = secureField(in: child) { return field }
            }
            return nil
        }
        for language in [AppLanguage.russian, .english, .simplifiedChinese] {
            L10n.apply(language)
            XCTAssertEqual(Preferences(defaults: defaults).language, language)
            let view = NSHostingView(rootView: ScrollView { WikiVibeAPIKeysView(auth: auth, model: model).padding() }.frame(width: 460, height: 395))
            window.contentView = view
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(150))
            let field = try XCTUnwrap(secureField(in: view))
            XCTAssertFalse(field.visibleRect.isEmpty)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: view.bounds.size))
            image.name = "TeamField-" + language.rawValue
            image.lifetime = .keepAlways
            add(image)
        }
    }

    func testContextPreferencesAreScopedAndPreviewChangesRequireConfirmation() async throws {
        let fixture = KeysAuthFixture(refreshStarted: nil)
        let auth = WikiVibeAuthCoordinator(api: fixture, store: KeysStore(fixture.initial))
        await auth.restore(); auth.stopWalletPolling()
        let service = api { request in
            if request.url?.path == "/v1/models" { return (200, #"{"data":[{"id":"gpt-6.1-sol"},{"id":"glm-5.3"}]}"#) }
            return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":1,"name":"first","key":"fixture-safe-key","status":"active"},{"id":2,"name":"second","key":"fixture-other-key","status":"active"}]}}"#)
        }
        let suite = "context-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: home) }
        let storedContexts = "apiKeys.contextWindows.7.1.\(WikiVibeGateway.primary.rawValue)"
        defaults.set(["gpt-6.1-sol": 1_050_000, "custom-model": 1_234_567], forKey: storedContexts)
        let controller = WikiVibeKeysController(api: service, service: WikiVibeAgentService(home: home), defaults: defaults)
        await controller.load(auth: auth)
        controller.selectedKeyID = 1
        XCTAssertEqual(controller.contextWindows["gpt-6.1-sol"], 1_000_000)
        XCTAssertEqual(controller.contextWindows["custom-model"], 1_234_567)
        XCTAssertEqual((defaults.dictionary(forKey: storedContexts)?["gpt-6.1-sol"] as? Int), 1_000_000)
        await controller.loadModels(auth: auth)
        controller.contextWindows = ["gpt-6.1-sol": 1_500_000, "glm-5.3": 250_000]
        await controller.prepare(auth: auth)
        XCTAssertNotNil(controller.preview)
        controller.contextWindows["glm-5.3"] = 500_000
        XCTAssertNil(controller.preview)
        XCTAssertEqual(controller.models.map(\.id), ["glm-5.3", "gpt-6.1-sol"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/config.toml").path))
        controller.selectedKeyID = 2
        XCTAssertTrue(controller.contextWindows.isEmpty)
        controller.selectedKeyID = 1
        XCTAssertEqual(controller.contextWindows["glm-5.3"], 500_000)
        controller.gateway = .alternative
        XCTAssertTrue(controller.contextWindows.isEmpty)
        controller.gateway = .primary
        XCTAssertEqual(controller.contextWindows["gpt-6.1-sol"], 1_500_000)
        controller.clear()
        await controller.load(auth: auth)
        controller.selectedKeyID = 1
        XCTAssertEqual(controller.contextWindows["glm-5.3"], 500_000)
    }

    func testAllPagesAreReadWithoutDuplicateKeyIdentities() async throws {
        let service = api { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(request.url?.path, "/api/v1/keys")
            let page = query.first { $0.name == "page" }?.value
            if page == "1" {
                return (200, #"{"code":0,"data":{"pages":2,"items":[{"id":1,"name":"first","key":"fixture-key-one","status":"active"}]}}"#)
            }
            XCTAssertEqual(page, "2")
            return (200, #"{"code":0,"data":{"pages":2,"items":[{"id":1,"name":"duplicate","key":"fixture-key-one","status":"active"},{"id":2,"name":"second","key":"fixture-key-two","status":"inactive"}]}}"#)
        }
        let keys = try await service.keys(accessToken: "fixture-session")
        XCTAssertEqual(keys.map(\.id), [1, 2])
        XCTAssertEqual(keys.first?.name, "first")
        XCTAssertEqual(keys.map(\.isUsable), [true, false])
    }
    func testCatalogDeduplicatesAndRefusesSecretEchoes() async throws {
        let service = api { request in
            XCTAssertEqual(request.url?.path, "/v1/models")
            return (200, #"{"data":[{"id":"z-model"},{"id":"a-model","type":"image"},{"id":"z-model"},{"id":"retired","available":false}]}"#)
        }
        let models = try await service.models(gateway: .primary, key: "fixture-api-key")
        XCTAssertEqual(models.map(\.id), ["a-model", "z-model"])
        XCTAssertEqual(models.first?.type, "image")
        KeysProtocol.handler = { _ in (200, #"{"data":[{"id":"echo-fixture-api-key"}]}"#) }
        do {
            _ = try await service.models(gateway: .primary, key: "fixture-api-key")
            XCTFail("Credential echo was accepted as a model")
        } catch WikiVibeKeysError.unreadable { }
    }
    func testModelDisplayNameHidesOnlyTheUpstreamPrefix() {
        XCTAssertEqual(WikiVibeModel(id: "ali/qwen3.8-max", type: nil, protocols: nil).displayName, "qwen3.8-max")
        XCTAssertEqual(WikiVibeModel(id: "gpt-6.1-sol", type: nil, protocols: nil).displayName, "gpt-6.1-sol")
        XCTAssertEqual(WikiVibeModel(id: "/model", type: nil, protocols: nil).displayName, "/model")
    }

    func testKeyRefusalIsNotAnExpiredAccountSession() async throws {
        let service = api { _ in (401, #"{"message":"fixture-api-key"}"#) }
        do {
            _ = try await service.models(gateway: .alternative, key: "fixture-api-key")
            XCTFail("Refused API key was accepted")
        } catch WikiVibeKeysError.keyDenied { }
        KeysProtocol.handler = { _ in (403, "access denied") }
        do {
            _ = try await service.keys(accessToken: "fixture-session")
            XCTFail("Forbidden panel response was accepted")
        } catch WikiVibeKeysError.denied { }
    }
    func testWalletAndKeyRequestsShareRotatingRefreshCredential() async throws {
        let started = expectation(description: "refresh started")
        let keyStarted = expectation(description: "key requested")
        let authAPI = KeysAuthFixture(refreshStarted: started)
        let store = KeysStore(authAPI.initial)
        let auth = WikiVibeAuthCoordinator(api: authAPI, store: store)
        await auth.restore(); auth.stopWalletPolling()
        await authAPI.expireAccess()
        let wallet = Task { await auth.loadWallet() }
        await fulfillment(of: [started], timeout: 2)
        let usage = Task { try await auth.usageTotals(from: "2026-02-01", to: "2026-02-28") }
        let keysAPI = KeysFixture(started: keyStarted)
        let keys = Task { try await auth.accountAPIKeys(using: keysAPI) }
        await fulfillment(of: [keyStarted], timeout: 2)
        await authAPI.releaseRefresh()
        await wallet.value
        _ = try await keys.value
        let totals = try await usage.value
        XCTAssertEqual(totals.requests, 27)
        let refreshCount = await authAPI.refreshCount
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(store.value?.refreshToken, "rotated-refresh")
        XCTAssertNotNil(auth.wallet)
        XCTAssertNotNil(auth.account)
    }

    func testCancelledReportDoesNotRetryOrCancelSharedRenewal() async throws {
        let started = expectation(description: "report triggered rotation")
        let api = KeysAuthFixture(refreshStarted: started)
        let store = KeysStore(api.initial)
        let auth = WikiVibeAuthCoordinator(api: api, store: store)
        await auth.restore(); auth.stopWalletPolling()
        let report = Task { try await auth.usageTotals(from: "2026-01-01", to: "2026-01-02") }
        await fulfillment(of: [started], timeout: 2)
        report.cancel()
        await api.releaseRefresh()
        do { _ = try await report.value; XCTFail("Cancelled report returned data") }
        catch is CancellationError {}
        let attempts = await api.reportAttempts
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(store.value?.refreshToken, "rotated-refresh")
        XCTAssertEqual(auth.wallet?.regular, 1)
    }

    func testOldReportCannotReturnAfterRestoringIdenticalSession() async throws {
        let started = expectation(description: "report suspended")
        let api = KeysAuthFixture(refreshStarted: nil, trendStarted: started)
        let store = KeysStore(api.initial)
        let auth = WikiVibeAuthCoordinator(api: api, store: store)
        await auth.restore(); auth.stopWalletPolling()
        let task = Task { try await auth.usageTrend(from: "2026-02-01", to: "2026-02-01") }
        await fulfillment(of: [started], timeout: 2)
        let models = try await auth.usageModels(from: "2026-02-01", to: "2026-02-01")
        XCTAssertEqual(models.first?.actualCost, 2)
        await auth.signOut()
        store.value = api.initial
        await auth.restore(); auth.stopWalletPolling()
        await api.releaseTrend()
        do { _ = try await task.value; XCTFail("Old account report escaped its generation") }
        catch is CancellationError {}
        XCTAssertEqual(auth.state, .signedIn(api.initial.account))
    }

    func testOldKeyResponseAfterSigningBackIntoSameAccountIsDiscarded() async throws {
        let requested = expectation(description: "key request suspended")
        let authAPI = KeysAuthFixture(refreshStarted: nil)
        let store = KeysStore(authAPI.initial)
        let auth = WikiVibeAuthCoordinator(api: authAPI, store: store)
        await auth.restore(); auth.stopWalletPolling()
        let keysAPI = KeysFixture(started: requested, suspend: true)
        let task = Task { try await auth.accountAPIKeys(using: keysAPI) }
        await fulfillment(of: [requested], timeout: 2)
        await auth.signOut()
        store.value = authAPI.initial
        await auth.restore(); auth.stopWalletPolling()
        await keysAPI.release()
        do { _ = try await task.value; XCTFail("Previous session's key data was returned") }
        catch is CancellationError { }
        XCTAssertEqual(auth.state, .signedIn(authAPI.initial.account))
    }
    func testAgentWritesRequirePreviewAndPreserveOriginalFiles() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "{\n  // retain this comment\n  \"model\": \"other/keep\",\n  \"provider\": {\"other\": {\"name\": \"Keep\"}}\n}\n"
        let config = root.appendingPathComponent(".config/opencode/opencode.jsonc")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(original.utf8).write(to: config)
        let service = WikiVibeAgentService(home: root)
        let value = WikiVibeAgentRequest.Value(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue,
                                              models: [.init(id: "gpt-fixture"), .init(id: "other-fixture")], protocols: nil)
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: WikiVibeAgent.allCases.map(\.rawValue), value: value)
        let preview = try await service.run(request)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".codex/config.toml").path))
        XCTAssertTrue(preview.failures?.isEmpty == true)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        let applied = try await service.run(request)
        XCTAssertTrue(applied.failures?.isEmpty == true)
        let updated = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(updated.contains("// retain this comment"))
        XCTAssertTrue(updated.contains("other/keep"))
        let claude = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(".claude/settings.json"))) as! [String: Any]
        XCTAssertEqual((claude["env"] as? [String: String])?["ANTHROPIC_BASE_URL"], "https://api.wikivibe.dev")
        var restore = WikiVibeAgentRequest(operation: "previewRestore", agentIds: request.agentIds, value: nil)
        let restorePreview = try await service.run(restore)
        restore.operation = "restore"; restore.fingerprint = restorePreview.fingerprint
        let restored = try await service.run(restore)
        XCTAssertTrue(restored.failures?.isEmpty == true)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".claude/settings.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".codex/config.toml").path))
    }

    func testAgentPreviewFetchesFreshCatalogAndComparesInstalledModels() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let fixture = KeysAuthFixture(refreshStarted: nil)
        let auth = WikiVibeAuthCoordinator(api: fixture, store: KeysStore(fixture.initial))
        await auth.restore(); auth.stopWalletPolling()
        let api = api { request in
            if request.url?.path == "/v1/models" { return (200, #"{"data":[{"id":"old"},{"id":"keep"}]}"#) }
            return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":1,"name":"first","key":"fixture-safe-key","status":"active"}]}}"#)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let suite = "catalog-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let controller = WikiVibeKeysController(api: api, service: WikiVibeAgentService(home: root), defaults: defaults)
        await controller.load(auth: auth)
        controller.selectedKeyID = 1
        controller.agents = [.pi]
        await controller.prepare(auth: auth)
        await controller.apply(auth: auth)
        XCTAssertEqual(controller.result?.failures?.count, 0)
        let file = root.appendingPathComponent(".pi/agent/models.json")
        let old = try Data(contentsOf: file)
        KeysProtocol.handler = { _ in (200, #"{"data":[{"id":"keep","protocols":["openai_responses"]},{"id":"new"}]}"#) }
        await controller.prepare(auth: auth)
        let change = try XCTUnwrap(controller.preview?.catalogs?.first)
        XCTAssertEqual(change.added, ["new"])
        XCTAssertEqual(change.removed, ["old"])
        XCTAssertEqual(change.changed, ["keep"])
        XCTAssertEqual(try Data(contentsOf: file), old)
        KeysProtocol.handler = { _ in (503, "unavailable") }
        await controller.prepare(auth: auth)
        XCTAssertNil(controller.preview)
        await controller.apply(auth: auth)
        XCTAssertEqual(try Data(contentsOf: file), old)
    }
    func testFilesChangedAfterPreviewAreNotWritten() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = WikiVibeAgentService(home: root)
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["opencode"],
            value: .init(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue, models: [.init(id: "fixture-model")], protocols: nil))
        let preview = try await service.run(request)
        let config = root.appendingPathComponent(".config/opencode/opencode.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let userEdit = Data(#"{"model":"other/after-preview"}"#.utf8)
        try userEdit.write(to: config)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        do { _ = try await service.run(request); XCTFail("Stale preview was applied") }
        catch WikiVibeKeysError.conflict { }
        XCTAssertEqual(try Data(contentsOf: config), userEdit)
    }

    func testResponsesOnlyKeyRoutesNonGPTModelsAndProtectsSecretFiles() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = WikiVibeAgentService(home: root)
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["opencode"],
            value: .init(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue, models: [.init(id: "non-gpt-fixture")], protocols: ["openai_responses"]))
        let preview = try await service.run(request)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        _ = try await service.run(request)
        let config = root.appendingPathComponent(".config/opencode/opencode.json")
        let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
        let provider = (parsed["provider"] as! [String: Any])["wikivibe"] as! [String: Any]
        let model = (provider["models"] as! [String: Any])["non-gpt-fixture"] as! [String: Any]
        XCTAssertEqual((model["provider"] as? [String: String])?["npm"], "@ai-sdk/openai")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let backup = config.deletingLastPathComponent().appendingPathComponent(".wikivibe-gateway-backups")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testOhMyPiExistingImageRoleIsPreserved() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent(".omp/agent")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = directory.appendingPathComponent("config.yml")
        let original = "modelRoles:\n  image: user/custom-image\ngenerate_image:\n  enabled: false\n"
        try Data(original.utf8).write(to: config)
        let service = WikiVibeAgentService(home: root)
        let value = WikiVibeAgentRequest.Value(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue,
                                              models: [.init(id: "gpt-image-2"), .init(id: "gpt-6.1-sol")], protocols: nil)
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["omp"], value: value)
        let preview = try await service.run(request)
        XCTAssertTrue(preview.failures?.isEmpty == true)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        _ = try await service.run(request)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
    }

    func testOhMyPiImageRolePreservesUserRemovalOnReapply() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = WikiVibeAgentService(home: root)
        let value = WikiVibeAgentRequest.Value(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue,
                                              models: [.init(id: "gpt-image-2"), .init(id: "gpt-6.1-sol")], protocols: ["openai_responses"])
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["omp"], value: value)
        var preview = try await service.run(request)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        _ = try await service.run(request)
        let config = root.appendingPathComponent(".omp/agent/config.yml")
        try Data("modelRoles:\n  text: wikivibe/gpt-6.1-sol\n".utf8).write(to: config)
        request.operation = "preview"; request.fingerprint = nil
        preview = try await service.run(request)
        XCTAssertTrue(preview.failures?.isEmpty == true)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        _ = try await service.run(request)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "modelRoles:\n  text: wikivibe/gpt-6.1-sol\n")
    }

    func testCodexActivationRestoresOriginalDefaultConfiguration() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let original = Data("model = 'old-model'\r\nmodel_provider = 'other'\r\nprofile = 'work'\r\n[profiles.work]\r\nmodel = 'gpt-fixture'\r\n[model_providers.other]\r\nname = 'Keep'\r\n".utf8)
        try original.write(to: config)
        let service = WikiVibeAgentService(home: root)
        var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["codex"],
            value: .init(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue, models: [.init(id: "other-fixture"), .init(id: "gpt-fixture")], protocols: ["openai_responses"]))
        let preview = try await service.run(request)
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertTrue(preview.failures?.isEmpty == true)
        request.operation = "apply"; request.fingerprint = preview.fingerprint
        let applied = try await service.run(request)
        XCTAssertTrue(applied.failures?.isEmpty == true)
        let catalogURL = root.appendingPathComponent(".codex/wikivibe-models.json")
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
        XCTAssertEqual((catalog["models"] as? [[String: Any]])?.compactMap { $0["slug"] as? String }, ["other-fixture", "gpt-fixture"])
        var restore = WikiVibeAgentRequest(operation: "previewRestore", agentIds: ["codex"], value: nil)
        let restorePreview = try await service.run(restore)
        restore.operation = "restore"; restore.fingerprint = restorePreview.fingerprint
        let restored = try await service.run(restore)
        XCTAssertTrue(restored.failures?.isEmpty == true)
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalogURL.path))
    }

    func testCodexCutoverRemovesOwnedProfileButRefusesLaterEdits() async throws {
        guard WikiVibeAgentService.nodeURL != nil else { throw XCTSkip("Node.js is not installed") }
        for edited in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let directory = root.appendingPathComponent(".codex")
            let backupDirectory = directory.appendingPathComponent(".wikivibe-gateway-backups")
            try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let profile = directory.appendingPathComponent("wikivibe.config.toml")
            let previous = Data("model_provider = \"wikivibe\"\n".utf8)
            let current = edited ? previous + Data("# user edit\n".utf8) : previous
            try current.write(to: profile)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profile.path)
            let record: [String: Any] = ["version": 1, "agentId": "codex", "rel": ".codex/wikivibe.config.toml", "original": NSNull(), "state": "active",
                                       "appliedHash": SHA256.hash(data: previous).map { String(format: "%02x", $0) }.joined()]
            let backup = backupDirectory.appendingPathComponent("wikivibe.config.toml.json")
            try JSONSerialization.data(withJSONObject: record).write(to: backup)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            let service = WikiVibeAgentService(home: root)
            var request = WikiVibeAgentRequest(operation: "preview", agentIds: ["codex"],
                value: .init(apiKey: "fixture-safe-key", baseUrl: WikiVibeGateway.primary.rawValue, models: [.init(id: "gpt-fixture")], protocols: ["openai_responses"]))
            let preview = try await service.run(request)
            if edited {
                XCTAssertEqual(preview.failures?.map(\.agentId), ["codex"])
                XCTAssertEqual(try Data(contentsOf: profile), current)
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.toml").path))
            } else {
                XCTAssertTrue(preview.failures?.isEmpty == true)
                request.operation = "apply"; request.fingerprint = preview.fingerprint
                let applied = try await service.run(request)
                XCTAssertTrue(applied.failures?.isEmpty == true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            }
        }
    }
    func testConfirmationAcceptsReorderedJSONFields() throws {
        guard let node = WikiVibeAgentService.nodeURL else { throw XCTSkip("Node.js is not installed") }
        let runner = try XCTUnwrap(Bundle.main.url(forResource: "runner", withExtension: "mjs", subdirectory: "AgentSetup"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func invoke(_ json: String) throws -> WikiVibeAgentReport {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = node
            process.arguments = [runner.path]
            process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
            process.standardInput = input; process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(json.utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return try JSONDecoder().decode(WikiVibeAgentReport.self, from: data)
        }
        let preview = try invoke(#"{"operation":"preview","agentIds":["opencode"],"value":{"baseUrl":"https://api.wikivibe.dev/v1","apiKey":"fixture-safe-key","models":[{"id":"fixture-model"}]}}"#)
        let fingerprint = try XCTUnwrap(preview.fingerprint)
        let applied = try invoke(#"{"operation":"apply","fingerprint":"\#(fingerprint)","agentIds":["opencode"],"value":{"models":[{"id":"fixture-model"}],"apiKey":"fixture-safe-key","baseUrl":"https://api.wikivibe.dev/v1"}}"#)
        XCTAssertTrue(applied.ok)
        let config = root.appendingPathComponent(".config/opencode/opencode.json")
        let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
        let provider = (parsed["provider"] as! [String: Any])["wikivibe"] as! [String: Any]
        XCTAssertEqual((provider["options"] as? [String: String])?["baseURL"], WikiVibeGateway.primary.rawValue)
    }
    func testInstallConfigurationUsesChosenKeyAndDoesNotTouchUnselectedAgents() async throws {
        try await exerciseInstallation(fails: false, changeSelection: false)
    }

    func testFailedInstallationDoesNotWriteAgentCredentials() async throws {
        try await exerciseInstallation(fails: true, changeSelection: false)
    }

    func testChangingKeyDuringInstallationDiscardsOldConfiguration() async throws {
        try await exerciseInstallation(fails: false, changeSelection: true)
    }

    func testInstallWithMaskedTeamKeyWritesOnlyConfirmedValue() async throws {
        try await exerciseInstallation(fails: false, changeSelection: false, team: true)
    }

    private func exerciseInstallation(fails: Bool, changeSelection: Bool, team: Bool = false) async throws {
        let fixture = KeysAuthFixture(refreshStarted: nil)
        let auth = WikiVibeAuthCoordinator(api: fixture, store: KeysStore(fixture.initial))
        await auth.restore(); auth.stopWalletPolling()
        let api = api { request in
            if request.url?.path == "/v1/models" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer chosen-fixture-key")
                return (200, #"{"data":[{"id":"chosen-model"},{"id":"ali/second-model"}]}"#)
            }
            if request.url?.query?.contains("scope=team") == true {
                return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":2,"name":"Engineering","key":"chosen-••••-key","status":"active"}]}}"#)
            }
            return (200, #"{"code":0,"data":{"pages":1,"items":[{"id":1,"name":"first","key":"unused-fixture-key","status":"active"},{"id":2,"name":"chosen","key":"chosen-fixture-key","status":"active"}]}}"#)
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let suite = "install-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: home) }
        let started = expectation(description: "installer started")
        let installer = SuspendedInstaller(started: started, fails: fails)
        let controller = WikiVibeKeysController(api: api, service: WikiVibeAgentService(home: home), defaults: defaults, installer: installer)
        if team { await controller.changeScope(.team, auth: auth) } else { await controller.load(auth: auth) }
        controller.selectedKeyID = 2
        if team {
            XCTAssertFalse(controller.hasCredential)
            controller.enterTeamValue("chosen-fixture-key")
        }
        controller.agents = [.codex, .claude]
        await controller.prepare(auth: auth, installing: .pi)
        XCTAssertNotNil(controller.preview)
        let config = home.appendingPathComponent(".pi/agent/models.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        let applying = Task { await controller.apply(auth: auth) }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        if changeSelection { controller.selectedKeyID = 1 }
        await installer.release()
        await applying.value
        if fails || changeSelection {
            XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
            XCTAssertNil(controller.result)
            if fails { XCTAssertNotNil(controller.error) }
        } else {
            let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
            let provider = (parsed["providers"] as! [String: Any])["wikivibe"] as! [String: Any]
            XCTAssertEqual(provider["apiKey"] as? String, "chosen-fixture-key")
            XCTAssertEqual(provider["baseUrl"] as? String, WikiVibeGateway.primary.rawValue)
            XCTAssertEqual((provider["models"] as! [[String: Any]]).compactMap { $0["id"] as? String }, ["ali/second-model", "chosen-model"])
            XCTAssertNotNil(controller.result)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o600)
        }
        for rel in [".codex/config.toml", ".claude/settings.json", ".factory/settings.json", ".qwen/settings.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(rel).path))
        }
    }
}

private final class KeysProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, body) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class KeysStore: WikiVibeSessionStoreInterface {
    var value: WikiVibeSession?
    init(_ value: WikiVibeSession) { self.value = value }
    func load() -> WikiVibeSession? { value }
    func save(_ session: WikiVibeSession) -> Bool { value = session; return true }
    func clear() -> Bool { value = nil; return true }
}

private actor KeysAuthFixture: WikiVibeAuthAPIInterface {
    func checkIn(for session: WikiVibeSession) async -> CheckIn { CheckIn() }

    func spending(for session: WikiVibeSession) async throws -> AccountSpending {
        AccountSpending(today: nil, total: nil)
    }

    nonisolated let initial = WikiVibeSession(accessToken: "initial-access", refreshToken: "initial-refresh", expiresIn: 3600,
                                              account: WikiVibeAccount(id: 7, username: "fixture", email: ""))
    let refreshStarted: XCTestExpectation?
    var refreshCount = 0
    private var expired = false
    private var continuation: CheckedContinuation<Void, Never>?
    private let trendStarted: XCTestExpectation?
    private var trendContinuation: CheckedContinuation<Void, Never>?
    private(set) var reportAttempts = 0
    init(refreshStarted: XCTestExpectation?, trendStarted: XCTestExpectation? = nil) {
        self.refreshStarted = refreshStarted
        self.trendStarted = trendStarted
    }
    func usageTotals(for session: WikiVibeSession, from: String, to: String, timeZone: TimeZone, keyID: Int?) async throws -> UsageTotals {
        reportAttempts += 1
        guard session.accessToken == "rotated-access" else { throw WikiVibeAuthError.sessionExpired }
        return UsageTotals(requests: 27)
    }
    func usageTrend(for session: WikiVibeSession, from: String, to: String, timeZone: TimeZone) async throws -> [UsageDay] {
        if let trendStarted {
            await withCheckedContinuation { trendContinuation = $0; trendStarted.fulfill() }
        }
        return [UsageDay(date: from, actualCost: 1)]
    }
    func releaseTrend() { trendContinuation?.resume(); trendContinuation = nil }
    func usageModels(for session: WikiVibeSession, from: String, to: String, timeZone: TimeZone) async throws -> [UsageModelCost] {
        [UsageModelCost(model: "example", actualCost: 2)]
    }
    func expireAccess() { expired = true }
    func releaseRefresh() { continuation?.resume(); continuation = nil }
    nonisolated func authorizationURL(pkce: WikiVibePKCE, redirectURI: String) throws -> URL { URL(string: "https://auth.wikivibe.dev")! }
    func exchange(code: String, verifier: String, redirectURI: String) async throws -> WikiVibeSession { throw WikiVibeAuthError.sessionExpired }
    func refresh(using session: WikiVibeSession) async throws -> WikiVibeSession {
        refreshCount += 1
        if refreshCount == 1, refreshStarted != nil {
            await withCheckedContinuation { continuation = $0; refreshStarted?.fulfill() }
        }
        return WikiVibeSession(accessToken: "rotated-access", refreshToken: "rotated-refresh", expiresIn: 3600, account: initial.account)
    }
    func account(for session: WikiVibeSession) async throws -> WikiVibeAccount { initial.account }
    func wallet(for session: WikiVibeSession) async throws -> WikiVibeWallet {
        if expired && session.accessToken == initial.accessToken { throw WikiVibeAuthError.sessionExpired }
        return WikiVibeWallet(regular: 1, bonus: nil, frozen: nil, currencyName: "USD", currencySymbol: "$")
    }
    func revoke(refreshToken: String) async {}
}

private actor KeysFixture: WikiVibeKeysAPIInterface {
    let started: XCTestExpectation
    let suspend: Bool
    private var first = true
    private var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation, suspend: Bool = false) { self.started = started; self.suspend = suspend }
    func release() { continuation?.resume(); continuation = nil }
    func keys(accessToken: String) async throws -> [WikiVibeAccountKey] {
        if first {
            first = false
            if suspend { await withCheckedContinuation { continuation = $0; started.fulfill() } }
            else { started.fulfill() }
        }
        if !suspend && accessToken == "initial-access" { throw WikiVibeKeysError.unauthorized }
        return []
    }
}

private actor SuspendedInstaller: WikiVibeAgentInstalling {
    let started: XCTestExpectation
    let fails: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation, fails: Bool) { self.started = started; self.fails = fails }
    nonisolated func executable(for agent: WikiVibeAgent) -> URL? { nil }
    func install(_ agent: WikiVibeAgent) async throws {
        await withCheckedContinuation { continuation = $0; started.fulfill() }
        if fails { throw WikiVibeAgentInstallationError.failed }
    }
    func release() { continuation?.resume(); continuation = nil }
}
