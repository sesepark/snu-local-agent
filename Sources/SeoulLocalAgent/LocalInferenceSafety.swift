import Foundation
import CryptoKit

/// Abort the run as a whole: retrying the remaining sources cannot repair an
/// exhausted device or a failed runner. The harvest journal remains unacknowledged.
struct LocalInferenceStop: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message + " 수집 원본은 보존하며 다음 실행에서 복구합니다." }
}

enum BriefingInferenceSafety {
    struct InstalledModel: Decodable, Sendable {
        let name: String
        let size: UInt64
        let digest: String
    }
    private struct Tags: Decodable { let models: [InstalledModel] }
    private struct Running: Decodable {
        struct Model: Decodable { let name: String }
        let models: [Model]
    }

    /// The alias family `nonSpeculativeModel` writes. Its digest suffix is known
    /// only after `api/tags`, so the first look at `api/ps` accepts the family and
    /// the exact alias is checked once it is known.
    static let aliasPrefix = "seoul-briefing-qwen36-no-mtp-"
    /// The installed model whose multi-token-prediction head the alias strips.
    static let mtpModelTag = "qwen3.6:35b-a3b-nvfp4"
    /// The first Ollama release whose MLX runner rolls speculative state back
    /// correctly on recurrent layers ("Improved speculative decoding reliability in
    /// the MLX runner, including recurrent state handling after rollback").
    static let reliableSpeculationVersion = [0, 40, 4]

    /// `true` only when Ollama says it is at least `reliableSpeculationVersion`.
    /// Anything unreadable keeps the stripped alias, which is the measured-safe path.
    static func speculativeDecodingIsReliable(session: URLSession) async -> Bool {
        struct Version: Decodable { let version: String }
        guard let data = try? await read("api/version", session: session),
              let version = try? JSONDecoder().decode(Version.self, from: data).version else { return false }
        return isAtLeast(version, reliableSpeculationVersion)
    }

    /// Compares dotted release numbers; a pre-release suffix (`0.40.20-rc0`) counts
    /// as its base release.
    static func isAtLeast(_ version: String, _ minimum: [Int]) -> Bool {
        let base = version.split(separator: "-").first.map(String.init) ?? version
        let parts = base.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(parts.count, minimum.count) {
            let have = index < parts.count ? parts[index] : 0
            let need = index < minimum.count ? minimum[index] : 0
            if have != need { return have > need }
        }
        return true
    }

    static func preflight(model: String, session: URLSession) async throws -> String {
        try Task.checkCancellation()
        // Inspect before loading anything, and do not evict another client's model.
        // Memory allocation and thermal management belong to macOS/Ollama.
        let running = try await read("api/ps", session: session)
        let loaded = try JSONDecoder().decode(Running.self, from: running).models.map(\.name)
        // Anything that is neither the requested model nor this app's stripped alias is
        // another job's memory, and is refused before reading anything else.
        let foreign = loaded.filter { !$0.hasPrefix(aliasPrefix) && !isSameModel($0, model) }
        guard foreign.isEmpty else { throw otherModelLoaded(foreign) }
        let tags = try JSONDecoder().decode(Tags.self, from: await read("api/tags", session: session))
        guard let installed = tags.models.first(where: { $0.name == model || $0.name == model + ":latest" }) else {
            throw LocalInferenceStop(message: "로컬 모델 \(model)이 설치되지 않았습니다. `ollama pull \(model)`로 설치해 주세요.")
        }
        let inference: String
        if installed.name == mtpModelTag, await speculativeDecodingIsReliable(session: session) {
            // Ollama 0.40.4 fixed the MLX runner's speculative rollback on this hybrid
            // model; 0.40.3 panicked in mtp settle/flush. Measured on 0.40.19
            // (2026-12-01, scripts/eval, 22 items × 3 runs): no panic or JSON failure,
            // 58 → 67–68 tok/s and about 19% less wall time than the stripped alias.
            inference = installed.name
        } else {
            inference = try nonSpeculativeModel(installed)
        }
        let others = loaded.filter { !isSameModel($0, inference) }
        guard others.isEmpty else { throw otherModelLoaded(others) }
        // A session is opened before this run has loaded anything, so the model it is
        // about to use already being resident means someone else loaded it — and the
        // session would unload it when it ends. Only the stripped alias is this app's
        // alone; a copy of it can only be a run of ours that has not finished unloading.
        if !inference.hasPrefix(aliasPrefix) {
            let resident = loaded.filter { isSameModel($0, inference) }
            guard resident.isEmpty else { throw otherModelLoaded(resident) }
        }
        return inference
    }

    private static func otherModelLoaded(_ names: [String]) -> LocalInferenceStop {
        LocalInferenceStop(message: "Ollama에 다른 작업의 모델이 남아 있어 추론을 보류했습니다 (\(names.joined(separator: ", "))).")
    }

    /// Ollama lists an untagged model as `name:latest`.
    static func isSameModel(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ name: String) -> String { name.contains(":") ? name : name + ":latest" }
        return normalized(lhs) == normalized(rhs)
    }

    /// Asks Ollama to drop `model` and waits until `api/ps` no longer lists it.
    ///
    /// The caller must still hold its `LocalModelCoordinator` permit. Ollama expires
    /// a runner asynchronously after a `keep_alive: 0` request, so releasing the
    /// permit as soon as the request returns let the next job's preflight find this
    /// model still listed and refuse to run. Runs detached so that a cancelled caller
    /// still unloads.
    static func unload(model: String, session: URLSession) async {
        await Task.detached {
            var request = URLRequest(url: AppConfig.ollamaURL.appending(path: "api/generate"))
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": 0] as [String: Any])
            _ = try? await session.data(for: request)
            for _ in 0..<40 {
                guard let data = try? await Self.read("api/ps", session: session),
                      let running = try? JSONDecoder().decode(Running.self, from: data) else { return }
                guard running.models.contains(where: { Self.isSameModel($0.name, model) }) else { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }.value
    }

    private static func read(_ path: String, session: URLSession) async throws -> Data {
        var request = URLRequest(url: AppConfig.ollamaURL.appending(path: path))
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LocalInferenceStop(message: "Ollama 자원 상태를 확인할 수 없어 추론을 보류했습니다.")
        }
        return data
    }

    /// Ollama 0.40.3 MLX opens/settles MTP caches even with draft_num_predict=0
    /// and with logprobs enabled. Its qwen3_5 loader enables SelfDraft only when
    /// mtp.fc tensors exist. Make an isolated manifest using the SAME target
    /// tensors, tokenizer and configuration, excluding only the auxiliary head.
    /// No tensor is copied, and the installed original is never edited.
    static func nonSpeculativeModel(_ installed: InstalledModel, root: URL = URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".ollama/models")) throws -> String {
        guard installed.name == "qwen3.6:35b-a3b-nvfp4" else { return installed.name }
        let source = root.appending(path: "manifests/registry.ollama.ai/library/qwen3.6/35b-a3b-nvfp4")
        let original = try Data(contentsOf: source)
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        guard digest == installed.digest,
              var manifest = try JSONSerialization.jsonObject(with: original) as? [String: Any],
              manifest["schemaVersion"] as? Int == 2,
              let layers = manifest["layers"] as? [[String: Any]] else {
            throw LocalInferenceStop(message: "설치된 MLX 모델 구성을 검증하지 못해 추론을 보류했습니다.")
        }
        let targetLayers = layers.filter { !(($0["name"] as? String ?? "").hasPrefix("mtp.")) }
        guard targetLayers.count < layers.count else { return installed.name }
        manifest["layers"] = targetLayers
        let alias = "seoul-briefing-qwen36-no-mtp-" + String(digest.prefix(16))
        let destination = root.appending(path: "manifests/registry.ollama.ai/library/\(alias)/latest")
        let encoded = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination) == encoded else {
                throw LocalInferenceStop(message: "브리핑 전용 모델 구성이 달라 안전하게 중단했습니다.")
            }
        } else {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: destination, options: .atomic)
        }
        return alias + ":latest"
    }

}
