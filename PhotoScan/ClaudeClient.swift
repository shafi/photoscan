import Foundation

/// Minimal Claude Messages API client (raw HTTPS: there is no official Swift SDK).
struct ClaudeClient {
    var apiKey: String
    var model: String

    enum ClientError: LocalizedError {
        case http(Int, String)
        case noUsableOutput(String)

        var errorDescription: String? {
            switch self {
            case .http(401, _): return "Claude rejected the API key. Check it in Settings."
            case .http(let code, let body): return "Claude API error \(code): \(body.prefix(300))"
            case .noUsableOutput(let reason): return "Claude returned no usable answer (\(reason))."
            }
        }
    }

    /// Tokens used by one call, and what they cost.
    struct Usage {
        var model: String
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0

        /// US$ per million tokens (input, output). Estimates from published list prices.
        static let prices: [String: (Double, Double)] = [
            "claude-opus-5-6": (4, 20), "claude-opus-5-5": (4, 20), "claude-opus-5": (5, 25),
            "claude-opus-4-8": (5, 25), "claude-sonnet-5-6": (2, 10), "claude-sonnet-5-5": (2, 10),
            "claude-sonnet-5": (2, 10), "claude-haiku-5-5": (0.10, 0.50),
        ]

        var estimatedCost: Double {
            let key = Self.prices.keys.filter { model.hasPrefix($0) }.max { $0.count < $1.count }
            let (inP, outP) = key.flatMap { Self.prices[$0] } ?? (4, 20)
            let input = Double(inputTokens) + Double(cacheReadTokens) * 0.1 + Double(cacheWriteTokens) * 1.25
            return (input * inP + Double(outputTokens) * outP) / 1_000_000
        }
    }

    /// One labelled image in a request.
    struct ImagePart {
        var label: String
        var jpeg: Data
    }

    /// Sends images plus instructions, asks for JSON matching `schema`, and
    /// returns the JSON text of the answer and the tokens it used.
    func analyze(images: [ImagePart], system: String, prompt: String,
                 schema: [String: Any]) async throws -> (Data, Usage) {
        var content: [[String: Any]] = []
        for part in images {
            content.append(["type": "text", "text": part.label])
            content.append(["type": "image",
                            "source": ["type": "base64", "media_type": "image/jpeg",
                                       "data": part.jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": prompt])

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": schema],
            ],
            "messages": [["role": "user", "content": content]],
            // If a safety classifier declines, the API retries on a fallback model in the same call.
            "fallbacks": "default",
        ]

        var attempt = 0
        var useFallbacks = true
        var spent = Usage(model: model)
        while true {
            attempt += 1
            if !useFallbacks { body.removeValue(forKey: "fallbacks") }
            let (data, status) = try await send(body, beta: useFallbacks ? "server-side-fallback-2026-07-01" : nil)

            if status == 400, useFallbacks,
               String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("fallback") {
                useFallbacks = false      // account or model without fallback support
                continue
            }
            if [429, 500, 502, 503, 529].contains(status), attempt < 4 {
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                continue
            }
            guard status == 200 else { throw ClientError.http(status, String(decoding: data, as: UTF8.self)) }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            if let u = json["usage"] as? [String: Any] {
                spent.model = json["model"] as? String ?? model
                spent.inputTokens += u["input_tokens"] as? Int ?? 0
                spent.outputTokens += u["output_tokens"] as? Int ?? 0
                spent.cacheReadTokens += u["cache_read_input_tokens"] as? Int ?? 0
                spent.cacheWriteTokens += u["cache_creation_input_tokens"] as? Int ?? 0
            }
            let stop = json["stop_reason"] as? String ?? "unknown"
            if stop == "schema_enforcement_failed", attempt < 3 { continue }
            guard stop == "end_turn" else { throw ClientError.noUsableOutput(stop) }

            // The JSON answer is in the last text block.
            let blocks = json["content"] as? [[String: Any]] ?? []
            guard let text = blocks.last(where: { $0["type"] as? String == "text" })?["text"] as? String else {
                throw ClientError.noUsableOutput("empty response")
            }
            return (Data(text.utf8), spent)
        }
    }

    private func send(_ body: [String: Any], beta: String?) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if let beta { req.setValue(beta, forHTTPHeaderField: "anthropic-beta") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
