import XCTest
@testable import Homeport

/// The backend switch changes how much text each prompt may carry. These pin
/// the arithmetic so a budget tweak cannot silently overflow the on-device
/// model's window, and exercise the real model when this Mac has one.
final class LocalLLMTests: XCTestCase {

    /// ~1.35 tokens per English ASR word, plus the longest fixed prompt text.
    private let tokensPerWord = 1.35
    private let promptOverheadTokens = 450
    private let onDeviceWindow = 4096

    func testDefaultBackendIsHTTPSoDeployedBehaviourIsUnchanged() throws {
        guard ProcessInfo.processInfo.environment["HOMEPORT_LLM_BACKEND"] == nil,
              LocalLLM.fileConfig == nil else {
            throw XCTSkip("backend is configured on this host (env or llm.json)")
        }
        XCTAssertEqual(LocalLLM.backend, .http)
        XCTAssertEqual(LocalLLM.budget.chunkWords, 2200)
    }

    // MARK: - Configuration precedence

    func testEnvironmentBeatsFileBeatsDefault() {
        let file = LocalLLM.Config(backend: nil, url: "http://file/v1/chat/completions",
                                   model: "file-model", budget: nil)
        let env = ["HOMEPORT_LLM_MODEL": "env-model"]

        let model = LocalLLM.pick("MODEL", env: env, config: file, file: \.model, default: "d")
        XCTAssertEqual(model.value, "env-model"); XCTAssertEqual(model.source, "env")

        let url = LocalLLM.pick("URL", env: env, config: file, file: \.url, default: "d")
        XCTAssertEqual(url.value, "http://file/v1/chat/completions"); XCTAssertEqual(url.source, "file")

        let backend = LocalLLM.pick("BACKEND", env: env, config: file, file: \.backend, default: "http")
        XCTAssertEqual(backend.value, "http"); XCTAssertEqual(backend.source, "default")
    }

    func testEmptyValuesFallThrough() {
        let file = LocalLLM.Config(backend: nil, url: "", model: nil, budget: nil)
        let r = LocalLLM.pick("URL", env: ["HOMEPORT_LLM_URL": ""], config: file,
                              file: \.url, default: "fallback")
        XCTAssertEqual(r.value, "fallback")
    }

    func testConfigParses() throws {
        let json = #"{"backend":"http","url":"http://x:1234/v1/chat/completions","model":"m","budget":"large"}"#
        let c = try XCTUnwrap(LocalLLM.Config.parse(Data(json.utf8)))
        XCTAssertEqual(c.model, "m"); XCTAssertEqual(c.budget, "large")
        XCTAssertNil(LocalLLM.Config.parse(Data("not json".utf8)))
    }

    func testDefaultsStayLocal() {
        XCTAssertEqual(LocalLLM.defaultURL, "http://localhost:1234/v1/chat/completions")
        XCTAssertEqual(LocalLLM.defaultModel, "qwen/qwen3-14b")
    }

    func testConfigReloadsChangesDeletionAndInvalidFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("llm.json")
        XCTAssertNil(LocalLLM.loadConfig(at: url.path))
        try Data(#"{"model":"first","extractDates":false}"#.utf8).write(to: url)
        XCTAssertEqual(LocalLLM.loadConfig(at: url.path)?.model, "first")
        XCTAssertEqual(LocalLLM.loadConfig(at: url.path)?.extractDates, false)
        try Data(#"{"model":"second"}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: url.path)
        XCTAssertEqual(LocalLLM.loadConfig(at: url.path)?.model, "second")
        try Data("invalid".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: url.path)
        XCTAssertNil(LocalLLM.loadConfig(at: url.path))
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(LocalLLM.loadConfig(at: url.path))
    }

    func testModelsURLDerivesFromChatEndpoint() {
        XCTAssertEqual(LocalLLM.modelsURL(for: "http://h:1234/v1/chat/completions")?.absoluteString,
                       "http://h:1234/v1/models")
        XCTAssertEqual(LocalLLM.modelsURL(for: "http://h:11434/api/chat")?.absoluteString,
                       "http://h:11434/v1/models")
    }

    func testEndpointStatusDropsCredentialsPathQueryAndFragment() {
        XCTAssertEqual(LocalLLM.endpointOrigin("https://user:password@example.com:8443/secret?token=hidden#private"),
                       "https://example.com:8443")
        XCTAssertEqual(LocalLLM.endpointOrigin("http://[::1]:1234/v1/chat/completions"), "http://[::1]:1234")
        for invalid in ["not a URL", "file:///private/settings", "https:///secret", "//example.com/path"] {
            XCTAssertNil(LocalLLM.endpointOrigin(invalid))
        }
        let status = LocalLLM.status
        XCTAssertEqual(status.string("httpEndpoint"), LocalLLM.endpointOrigin(LocalLLM.endpointString) ?? "invalid")
        XCTAssertTrue(["configured", "none"].contains(status.string("configFile") ?? ""))
    }

    // MARK: - Budgets

    func testBudgetNames() {
        XCTAssertEqual(LocalLLM.Budget.named("large")?.singlePassLimit, LocalLLM.Budget.large.singlePassLimit)
        XCTAssertEqual(LocalLLM.Budget.named("HTTP")?.chunkWords, 2200)
        XCTAssertNil(LocalLLM.Budget.named("huge"))
    }

    func testLargeBudgetFitsA64KWindow() {
        let b = LocalLLM.Budget.large
        let singlePass = Int(Double(b.singlePassLimit) * tokensPerWord) + promptOverheadTokens + b.reduceTokens
        let mapPass = Int(Double(b.chunkWords) * tokensPerWord) + promptOverheadTokens + b.mapTokens
        XCTAssertLessThan(singlePass, 65_536)
        XCTAssertLessThan(mapPass, 65_536)
        XCTAssertLessThan(b.chunkWords, b.singlePassLimit, "a single chunk must fit the final pass")
    }

    // MARK: - Outage vs failure

    func testUnavailableIsDistinguishedFromAnswerFailures() {
        XCTAssertTrue(LocalLLM.isUnavailable(LocalLLM.unavailable("down")))
        XCTAssertFalse(LocalLLM.isUnavailable(ToolError("Router returned an unreadable answer")))
        XCTAssertFalse(LocalLLM.isUnavailable(URLError(.cannotConnectToHost)))
    }

    func testTransportOutagesAreRecognised() {
        XCTAssertTrue(LocalLLM.isOutage(URLError(.cannotConnectToHost)))
        XCTAssertTrue(LocalLLM.isOutage(URLError(.timedOut)))
        XCTAssertFalse(LocalLLM.isOutage(URLError(.appTransportSecurityRequiresSecureConnection)),
                       "an ATS refusal is a config bug, not an outage to wait out")
        XCTAssertFalse(LocalLLM.isOutage(ToolError("x")))
    }

    func testColdModelGetsTheLongerTimeout() {
        // No success recorded in this test process for 10+ minutes -> cold.
        XCTAssertGreaterThanOrEqual(
            LocalLLM.effectiveTimeout(120, now: Date().addingTimeInterval(3600)),
            LocalLLM.coldLoadTimeout)
    }

    func testOnDeviceBudgetFitsTheWindow() {
        let b = LocalLLM.Budget.onDevice
        let mapPass = Int(Double(b.chunkWords) * tokensPerWord) + promptOverheadTokens + b.mapTokens
        let reducePass = Int(Double(b.singlePassLimit) * tokensPerWord) + promptOverheadTokens + b.reduceTokens
        XCTAssertLessThan(mapPass, onDeviceWindow, "a map chunk would overflow the on-device window")
        XCTAssertLessThan(reducePass, onDeviceWindow, "the final pass would overflow the on-device window")
        XCTAssertLessThan(b.overlapWords, b.chunkWords / 4)
    }

    func testOnDeviceModelAnswersWhenAvailable() throws {
        guard ProcessInfo.processInfo.environment["HOMEPORT_TEST_ON_DEVICE"] == "1" else {
            throw XCTSkip("Set HOMEPORT_TEST_ON_DEVICE=1 to test the live Apple model service")
        }
        guard OnDeviceLLM.availability == "available" else {
            throw XCTSkip("on-device model \(OnDeviceLLM.availability)")
        }
        let raw = try OnDeviceLLM.complete(
            system: "Reply with JSON only.",
            user: #"Return exactly this JSON and nothing else: {"ok": true, "n": 3}"#,
            maxTokens: 60, temperature: 0)
        let obj = try XCTUnwrap(LocalLLM.extractJSON(raw), "unparseable reply: \(raw)")
        XCTAssertEqual(obj["ok"] as? Bool, true)
    }
}
