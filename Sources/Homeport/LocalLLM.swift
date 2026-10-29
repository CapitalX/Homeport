import Foundation

/// Local model settings: environment overrides llm.json, then stock defaults.
/// The file is re-read on change; HTTP and Apple on-device inference share budgets.
enum LocalLLM {

    /// Which model answers. `http` (the default) is the OpenAI-compatible
    /// endpoint above. `apple` is Apple's on-device Foundation Model
    /// (macOS 26+, Apple Intelligence on): nothing leaves the process, nothing
    /// needs LM Studio or the tailnet up, but the context window is ~4K tokens,
    /// so callers must size their prompts with `budget`. `auto` tries `apple`
    /// and falls back to `http` when the on-device model is unavailable,
    /// refuses (guardrails) or overflows.
    enum Backend: String { case http, apple, auto }

    static let defaultURL = "http://localhost:1234/v1/chat/completions"
    static let defaultModel = "qwen/qwen3-14b"

    // MARK: - Configuration

    struct Config: Equatable {
        var backend: String?
        var url: String?
        var model: String?
        var budget: String?
        /// Due-date extraction at auto-route time (DueExtractor). nil = on.
        var extractDates: Bool? = nil

        static func parse(_ data: Data) -> Config? {
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else { return nil }
            return Config(backend: obj.string("backend"), url: obj.string("url"),
                          model: obj.string("model"), budget: obj.string("budget"),
                          extractDates: obj["extractDates"] as? Bool)
        }
    }

    static var configPath: String {
        ProcessInfo.processInfo.environment["HOMEPORT_LLM_CONFIG"]
            ?? (NSHomeDirectory() + "/Library/Application Support/homeport/llm.json")
    }

    private static let configLock = NSLock()
    private static var cachedConfig: (path: String, mtime: Date, config: Config)?

    /// The file's contents, re-read only when its modification time changes.
    static var fileConfig: Config? { loadConfig(at: configPath) }

    static func loadConfig(at path: String) -> Config? {
        configLock.lock(); defer { configLock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else {
            cachedConfig = nil
            return nil
        }
        if let cached = cachedConfig, cached.path == path, cached.mtime == mtime { return cached.config }
        guard let data = FileManager.default.contents(atPath: path),
              let config = Config.parse(data) else {
            cachedConfig = nil
            Log.warn("llm: invalid configuration; using defaults")
            return nil
        }
        cachedConfig = (path, mtime, config)
        return config
    }

    /// Environment, then file, then default -- and which one supplied it.
    static func resolve(_ key: String, file: KeyPath<Config, String?>,
                        default fallback: String) -> (value: String, source: String) {
        pick(key, env: ProcessInfo.processInfo.environment, config: fileConfig,
             file: file, default: fallback)
    }

    /// The precedence rule on its own, so it can be tested without touching
    /// the host's environment or llm.json.
    static func pick(_ key: String, env: [String: String], config: Config?,
                     file: KeyPath<Config, String?>,
                     default fallback: String) -> (value: String, source: String) {
        if let v = env["HOMEPORT_LLM_\(key)"], !v.isEmpty { return (v, "env") }
        if let v = config?[keyPath: file], !v.isEmpty { return (v, "file") }
        return (fallback, "default")
    }

    static var backend: Backend {
        Backend(rawValue: resolve("BACKEND", file: \.backend, default: "http").value.lowercased()) ?? .http
    }

    static var endpointString: String { resolve("URL", file: \.url, default: defaultURL).value }

    static var model: String { resolve("MODEL", file: \.model, default: defaultModel).value }

    /// Status exposes only the origin; credentials can occur anywhere else in a URL.
    static func endpointOrigin(_ endpoint: String) -> String? {
        guard let source = URLComponents(string: endpoint),
              let scheme = source.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = source.host, !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = source.port
        return origin.string
    }

    /// `/v1/chat/completions` -> `/v1/models`, for the reachability probe.
    static func modelsURL(for endpoint: String) -> URL? {
        guard var c = URLComponents(string: endpoint) else { return nil }
        if c.path.hasSuffix("/chat/completions") {
            c.path = String(c.path.dropLast("/chat/completions".count)) + "/models"
        } else {
            c.path = "/v1/models"
        }
        return c.url
    }

    /// What actually answered the most recent call, for provenance fields such
    /// as `summarizedBy`. Under `auto` this differs call to call, so read it
    /// after the work rather than deriving it from `backend`. Access is locked
    /// because summaries, routing and health probes run on different lanes.
    private static let usedLock = NSLock()
    private static var used = "none"
    private(set) static var lastUsed: String {
        get { usedLock.lock(); defer { usedLock.unlock() }; return used }
        set { usedLock.lock(); defer { usedLock.unlock() }; used = newValue }
    }

    // MARK: - Prompt budget

    /// Prompt sizing for map-reduce callers. Word counts, not tokens: English
    /// ASR output runs ~1.35 tokens/word, and these leave room for the prompt
    /// and the reply inside the model's window.
    struct Budget {
        let chunkWords: Int
        let overlapWords: Int
        let singlePassLimit: Int
        let mapTokens: Int
        let reduceTokens: Int

        /// Qwen3-14B on a 16 GB machine.
        static let http = Budget(chunkWords: 2200, overlapWords: 120, singlePassLimit: 2800,
                                 mapTokens: 900, reduceTokens: 1800)
        /// For a model with a large context window. A single pass
        /// covers ~2 hours of speech; longer recordings still map-reduce.
        static let large = Budget(chunkWords: 12000, overlapWords: 200, singlePassLimit: 20000,
                                  mapTokens: 1200, reduceTokens: 2500)
        /// Apple's ~4K-token on-device window.
        static let onDevice = Budget(chunkWords: 1100, overlapWords: 60, singlePassLimit: 1300,
                                     mapTokens: 400, reduceTokens: 1000)

        static func named(_ name: String) -> Budget? {
            switch name.lowercased() {
            case "http": return .http
            case "large": return .large
            case "ondevice", "on-device", "apple": return .onDevice
            default: return nil
            }
        }
    }

    static var budget: Budget {
        switch backend {
        case .http:
            return Budget.named(resolve("BUDGET", file: \.budget, default: "http").value) ?? .http
        // Sized for the smaller window so an `auto` fallback to http is merely
        // over-chunked, never overflowing.
        case .apple, .auto: return .onDevice
        }
    }

    /// Qwen3 is a hybrid reasoning model. For extraction work the thinking pass
    /// roughly doubles wall-clock for no measurable gain, so it is disabled by
    /// default via the `/no_think` control token. HTTP backend only; the 2507
    /// Instruct builds do not think and ignore it.
    private static let suppressThinking = "\n\n/no_think"

    // MARK: - Availability

    /// Prefix on every error that means "the model server could not be reached",
    /// as opposed to "it answered and the answer was unusable". Callers that
    /// retry -- the reminder observer, the voice-memo watcher, which only sees
    /// the error text -- must not count an outage against the work item.
    static let unavailableMarker = "LLM_UNAVAILABLE:"

    static func isUnavailable(_ error: Error) -> Bool {
        (error as? ToolError)?.message.hasPrefix(unavailableMarker) ?? false
    }

    static func unavailable(_ detail: String) -> ToolError {
        ToolError("\(unavailableMarker) \(detail)")
    }

    /// Transport failures that mean the server is not there, rather than that a
    /// single request went wrong.
    static func isOutage(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost,
             .notConnectedToInternet, .timedOut, .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    private static let probeLock = NSLock()
    private static var probeCache: (at: Date, ok: Bool, detail: String)?
    private static var lastSuccess: Date?

    /// Cheap GET of `/v1/models`, cached for a minute. Used to skip a whole
    /// routing pass during an outage instead of timing out on every reminder.
    static func probe(maxAge: TimeInterval = 60) -> (ok: Bool, detail: String) {
        probeLock.lock()
        if let c = probeCache, Date().timeIntervalSince(c.at) < maxAge {
            probeLock.unlock()
            return (c.ok, c.detail)
        }
        probeLock.unlock()

        var outcome = (ok: false, detail: "unprobed")
        if let url = modelsURL(for: endpointString) {
            var request = URLRequest(url: url)
            // Not 3s: LM Studio answers /v1/models slowly while it is busy
            // generating, and a busy server is not a down one.
            request.timeoutInterval = 8
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: request) { data, response, error in
                defer { done.signal() }
                if let error {
                    outcome = (false, error.localizedDescription)
                } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    outcome = (false, "HTTP \(http.statusCode)")
                } else {
                    let ids = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? JSONObject }
                        .flatMap { $0["data"] as? [JSONObject] }?.compactMap { $0.string("id") } ?? []
                    outcome = ids.contains(model) ? (true, "ok")
                        : (false, "model \(model) is not offered by \(url.host ?? "the server")")
                }
            }.resume()
            done.wait()
        } else {
            outcome = (false, "invalid URL \(endpointString)")
        }

        probeLock.lock()
        probeCache = (Date(), outcome.ok, outcome.detail)
        probeLock.unlock()
        return outcome
    }

    /// LM Studio loads a model on first request and unloads it when idle, so
    /// the first call after a quiet spell pays the load (~20s observed for
    /// Qwen3-30B-A3B, more after a reboot). A short caller timeout would turn
    /// that into a spurious failure; stretch it when the model may be cold.
    static let coldLoadTimeout: TimeInterval = 300

    static func effectiveTimeout(_ requested: TimeInterval, now: Date = Date()) -> TimeInterval {
        probeLock.lock(); defer { probeLock.unlock() }
        let warm = lastSuccess.map { now.timeIntervalSince($0) < 600 } ?? false
        return warm ? requested : max(requested, coldLoadTimeout)
    }

    private static func recordSuccess() {
        probeLock.lock(); defer { probeLock.unlock() }
        lastSuccess = Date()
        probeCache = (Date(), true, "ok")
    }

    private static func recordOutage(_ detail: String) {
        probeLock.lock(); defer { probeLock.unlock() }
        probeCache = (Date(), false, detail)
    }

    /// Reported by `bridge_ping`.
    static var status: JSONObject {
        probeLock.lock()
        let cached = probeCache
        probeLock.unlock()
        let reachable: Any = backend == .apple ? true : (cached.map { $0.ok } as Any? ?? NSNull())
        let detail = backend == .apple ? "not used" : (cached.map { $0.ok ? "reachable" : "unavailable" }
            ?? "not probed (health checks never wait on the model)")
        return [
            "backend": backend.rawValue,
            "onDevice": OnDeviceLLM.availability,
            "httpEndpoint": endpointOrigin(endpointString) ?? "invalid",
            "httpModel": model,
            "httpReachable": reachable,
            "httpDetail": detail,
            "configFile": FileManager.default.fileExists(atPath: configPath) ? "configured" : "none",
            "source": [
                "backend": resolve("BACKEND", file: \.backend, default: "http").source,
                "url": resolve("URL", file: \.url, default: defaultURL).source,
                "model": resolve("MODEL", file: \.model, default: defaultModel).source
            ],
            "budgetSinglePassWords": budget.singlePassLimit,
            "lastUsed": lastUsed
        ]
    }

    // MARK: - Completion

    static func complete(system: String, user: String, maxTokens: Int = 1500,
                         timeout: TimeInterval = 900, temperature: Double = 0.2) throws -> String {
        try CallDeadline.check()
        switch backend {
        case .http:
            return try completeHTTP(system: system, user: user, maxTokens: maxTokens,
                                    timeout: timeout, temperature: temperature)
        case .apple:
            let text = try OnDeviceLLM.complete(system: system, user: user, maxTokens: maxTokens,
                                                temperature: temperature)
            lastUsed = "apple:on-device"
            return text
        case .auto:
            do {
                let text = try OnDeviceLLM.complete(system: system, user: user, maxTokens: maxTokens,
                                                    temperature: temperature)
                lastUsed = "apple:on-device"
                return text
            } catch is ToolError {
                Log.warn("on-device model unavailable; falling back to configured HTTP endpoint")
                return try completeHTTP(system: system, user: user, maxTokens: maxTokens,
                                        timeout: timeout, temperature: temperature)
            }
        }
    }

    private static func completeHTTP(system: String, user: String, maxTokens: Int,
                                     timeout: TimeInterval, temperature: Double) throws -> String {
        let endpoint = endpointString
        let model = self.model
        guard let url = URL(string: endpoint) else {
            throw ToolError("Invalid local model URL: \(endpoint)")
        }
        let payload: JSONObject = [
            "model": model,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user + suppressThinking]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = min(effectiveTimeout(timeout), CallDeadline.current?.remaining ?? .infinity)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        var result: Result<String, Error>?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error {
                let detail = "Could not reach the model at \(endpoint): \(error.localizedDescription). "
                    + "Is the configured model server running and reachable from this Mac?"
                result = .failure(isOutage(error) ? unavailable(detail) : ToolError(detail))
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let body = data.map { String(decoding: $0, as: UTF8.self).prefix(300) } ?? ""
                let detail = "Model server returned HTTP \(http.statusCode): \(body)"
                // 5xx: LM Studio up but the model failed to load or crashed.
                result = .failure(http.statusCode >= 500 ? unavailable(detail) : ToolError(detail))
                return
            }
            guard let data,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject,
                  let choices = root["choices"] as? [JSONObject],
                  let message = choices.first?["message"] as? JSONObject,
                  let content = message.string("content") else {
                result = .failure(ToolError("Model server returned an unreadable response."))
                return
            }
            result = .success(content)
        }.resume()
        done.wait()

        guard let result else { throw ToolError("Model call finished without a result.") }
        do {
            let text = stripThinking(try result.get())
            recordSuccess()
            lastUsed = "local:\(model)"
            return text
        } catch {
            if isUnavailable(error) { recordOutage((error as? ToolError)?.message ?? "\(error)") }
            throw error
        }
    }

    /// Some builds still emit a `<think>` block even with `/no_think`.
    private static func stripThinking(_ text: String) -> String {
        guard let end = text.range(of: "</think>") else { return text }
        return String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Models wrap JSON in prose or fences often enough that asking politely is
    /// not sufficient; recover the outermost object.
    static func extractJSON(_ text: String) -> JSONObject? {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fence = candidate.range(of: "```") {
            let afterFence = candidate[fence.upperBound...]
            let body = afterFence.hasPrefix("json") ? afterFence.dropFirst(4) : afterFence
            if let close = body.range(of: "```") {
                candidate = String(body[..<close.lowerBound])
            }
        }
        guard let start = candidate.firstIndex(of: "{"),
              let end = candidate.lastIndex(of: "}"), start < end else { return nil }
        let slice = String(candidate[start...end])
        return (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) as? JSONObject
    }
}
