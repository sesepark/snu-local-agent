import Foundation

/// AI 정리를 이 Mac의 모델 대신 Google AI Studio(Gemini API)로 돌리는 선택지.
///
/// 선택은 기존 설정의 모델 문자열 하나로 표현한다 — `gemini:<모델 ID>`. 그래서 설정
/// 파일 형식이 바뀌지 않고, 로컬 모델을 고른 사람에게는 아무것도 달라지지 않는다.
/// 이 길을 고르면 전사 원문이 Google로 나가므로, 화면이 그 사실을 늘 함께 말한다.
enum GoogleAIStudio {
    static let modelPrefix = "gemini:"
    static let keychainService = "kr.ac.snu.local-agent.google-ai-studio"
    static let keychainAccount = "api-key"
    /// 키가 있으면 API에서 목록을 받아 오고, 그 전에는 이것을 보여 준다.
    static let fallbackModels = ["gemini-3.5-flash", "gemini-3.5-flash-lite"]
    static let missingKeyMessage = "설정 › 전사 / AI 요약 › AI 정리에서 Google AI Studio API 키를 저장해 주세요."

    static func isRemote(_ model: String) -> Bool { model.hasPrefix(modelPrefix) }
    static func modelID(_ model: String) -> String { String(model.dropFirst(modelPrefix.count)) }
    static func tag(_ id: String) -> String { modelPrefix + id }

    static func apiKey() throws -> String {
        let key = try Keychain.string(service: keychainService, account: keychainAccount, missing: missingKeyMessage)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AgentError.missingCredential(missingKeyMessage) }
        return key
    }

    static var hasKey: Bool { (try? apiKey()) != nil }

    static func saveKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AgentError.processFailed("API 키가 비어 있습니다.") }
        try Keychain.save(trimmed, service: keychainService, account: keychainAccount)
    }

    private static let base = URL(string: "https://generativelanguage.googleapis.com/v1beta/")!

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 1_200
        return URLSession(configuration: configuration)
    }()

    /// 글을 만들 수 있는 Gemini 모델 ID. 키는 주소가 아니라 헤더로 보낸다 — 주소에
    /// 실리면 프록시나 로그에 그대로 남는다.
    static func listModels(session: URLSession = session) async throws -> [String] {
        var request = URLRequest(url: base.appending(path: "models").appending(queryItems: [URLQueryItem(name: "pageSize", value: "200")]))
        request.setValue(try apiKey(), forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        struct Model: Decodable { let name: String; let supportedGenerationMethods: [String]? }
        struct Page: Decodable { let models: [Model]? }
        let models = try JSONDecoder().decode(Page.self, from: data).models ?? []
        return models
            .filter { ($0.supportedGenerationMethods ?? []).contains("generateContent") }
            .map { $0.name.hasPrefix("models/") ? String($0.name.dropFirst(7)) : $0.name }
            // 글 정리에 맞는 일반 Gemini만. 임베딩·이미지·음성 전용 모델은 뺀다.
            .filter { $0.hasPrefix("gemini-") && !["embedding", "image", "tts", "audio", "live"].contains(where: $0.contains) }
            .sorted()
    }

    static func generate(model: String, system: String, input: String, maxOutputTokens: Int,
                         session: URLSession = session) async throws -> String {
        let id = modelID(model)
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) else {
            throw AgentError.processFailed("Google AI Studio 모델 이름이 올바르지 않습니다: \(id)")
        }
        var request = URLRequest(url: base.appending(path: "models/\(id):generateContent"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(try apiKey(), forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": [["text": input]]]],
            "generationConfig": ["temperature": 0.2, "maxOutputTokens": maxOutputTokens],
        ])
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        return try text(from: data)
    }

    /// 응답에서 사람이 읽을 글만 꺼낸다. 생각 과정(`thought`) 조각은 버린다.
    static func text(from data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentError.processFailed("Google AI Studio 응답 형식을 읽지 못했습니다.")
        }
        if let feedback = object["promptFeedback"] as? [String: Any], let reason = feedback["blockReason"] as? String {
            throw AgentError.processFailed("Google AI Studio가 이 전사의 처리를 거부했습니다 (\(reason)). 로컬 모델로 다시 정리해 보세요.")
        }
        guard let candidate = (object["candidates"] as? [[String: Any]])?.first else {
            throw AgentError.processFailed("Google AI Studio가 정리 결과를 반환하지 않았습니다.")
        }
        let parts = ((candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
        let output = parts.filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finish = candidate["finishReason"] as? String
        if finish == "MAX_TOKENS" {
            throw AgentError.processFailed("Gemini의 출력 한도에 도달해 정리가 잘렸습니다. 상세도를 낮추거나 전사를 나눠 다시 시도해 주세요.")
        }
        if let finish, ["SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII"].contains(finish) {
            throw AgentError.processFailed("Google AI Studio가 결과를 막았습니다 (\(finish)). 로컬 모델로 다시 정리해 보세요.")
        }
        guard !output.isEmpty else { throw AgentError.processFailed("Google AI Studio가 빈 결과를 반환했습니다.") }
        return output
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AgentError.processFailed("Google AI Studio에 연결하지 못했습니다.")
        }
        guard !(200..<300).contains(http.statusCode) else { return }
        let message = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
        switch http.statusCode {
        case 400 where message?.localizedCaseInsensitiveContains("API key") == true, 401, 403:
            throw AgentError.missingCredential("Google AI Studio API 키가 거부되었습니다. 설정에서 키를 다시 저장해 주세요.")
        case 404:
            throw AgentError.processFailed("Google AI Studio에 이 모델이 없습니다: \(message ?? "HTTP 404"). 설정에서 모델 목록을 새로고침해 주세요.")
        case 429:
            throw AgentError.processFailed("Google AI Studio 사용 한도에 걸렸습니다. 잠시 뒤 다시 시도하거나 로컬 모델로 정리해 주세요.")
        default:
            throw AgentError.processFailed("Google AI Studio HTTP \(http.statusCode): \(message ?? "이유를 알려주지 않았습니다.")")
        }
    }
}
