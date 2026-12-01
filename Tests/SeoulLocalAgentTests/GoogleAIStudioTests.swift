import Foundation
import Testing
@testable import SeoulLocalAgent

@Suite("Google AI Studio AI 정리")
struct GoogleAIStudioTests {
    private func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    @Test("원격 모델은 설정의 모델 문자열 하나로 구분되고, 로컬 모델 이름은 그대로 로컬이다")
    func remoteTagRoundTrip() {
        let tag = GoogleAIStudio.tag("gemini-3.5-flash")
        #expect(tag == "gemini:gemini-3.5-flash")
        #expect(GoogleAIStudio.isRemote(tag))
        #expect(GoogleAIStudio.modelID(tag) == "gemini-3.5-flash")
        #expect(!GoogleAIStudio.isRemote("qwen3.6:35b-a3b-nvfp4"))
        #expect(TranscriptOrganizer.displayName(tag) == "Google AI Studio · gemini-3.5-flash")
        #expect(TranscriptOrganizer.displayName("qwen3.6:35b-a3b-nvfp4") == "qwen3.6:35b-a3b-nvfp4")
    }

    @Test("생각 조각은 버리고 답의 글만 이어 붙인다")
    func dropsThoughtParts() throws {
        let body = try data(["candidates": [[
            "content": ["parts": [["text": "계획을 세운다", "thought": true], ["text": "# 강의 노트\n"], ["text": "- 핵심"]]],
            "finishReason": "STOP",
        ]]])
        #expect(try GoogleAIStudio.text(from: body) == "# 강의 노트\n- 핵심")
    }

    @Test("출력 한도에 걸린 답은 잘린 정리로 저장하지 않는다")
    func maxTokensIsAnError() throws {
        let body = try data(["candidates": [["content": ["parts": [["text": "절반만"]]], "finishReason": "MAX_TOKENS"]]])
        #expect(throws: AgentError.self) { try GoogleAIStudio.text(from: body) }
    }

    @Test("차단된 요청과 빈 답은 이유를 말하며 실패한다")
    func blockedAndEmpty() throws {
        let blocked = try data(["promptFeedback": ["blockReason": "SAFETY"]])
        #expect(throws: AgentError.self) { try GoogleAIStudio.text(from: blocked) }
        let empty = try data(["candidates": [["content": ["parts": []], "finishReason": "STOP"]]])
        #expect(throws: AgentError.self) { try GoogleAIStudio.text(from: empty) }
    }

    @Test("원격 정리는 강의 한 편을 나누지 않고 한 번에 넣는다")
    func remoteTakesWholeLecture() {
        let lecture = String(repeating: "가", count: 40_000)
        let run = TranscriptRun(id: UUID(), recordingID: "test", createdAt: Date(), completedAt: Date(), duration: 0,
                                settings: .init(asrModel: .qwen17B, diarization: .disabled, timestampMode: TranscriptionTimestampMode.none, language: .korean),
                                backend: nil, text: lecture, segments: [], engineVersion: "fixture", isLegacy: false)
        #expect(TranscriptOrganizer.chunks(for: run, limit: 150_000).count == 1)
        #expect(TranscriptOrganizer.chunks(for: run).count > 1)
    }
}
