import Foundation
import Testing
@testable import SeoulLocalAgent

/// 공개판이 다른 사람의 Mac에서 처음 켜질 때 지켜야 하는 것들.
@Suite("공개판 첫 실행")
struct PublicDistributionTests {
    @Test("기본 분류 기준에는 만든 사람의 전공·학번·관심 분야가 없다")
    func genericDefaults() {
        #expect(!BriefingPreferences.defaultInstructions.contains("25학번"))
        #expect(!BriefingPreferences.defaultInstructions.contains("전기·정보공학부"))
        #expect(BriefingPreferences.defaultInterests.isEmpty)
    }

    @Test("손대지 않은 1.2.0 기본 문구는 새 기본 문구로 옮기고, 고친 문구는 그대로 둔다")
    func previousDefaultMigrates() throws {
        let untouched = BriefingPreferences(userInstructions: BriefingPreferences.previousDefaultInstructions)
        let migrated = try JSONDecoder().decode(BriefingPreferences.self, from: JSONEncoder().encode(untouched))
        #expect(migrated.userInstructions == BriefingPreferences.defaultInstructions)

        let edited = BriefingPreferences(userInstructions: "나는 경영학과 학생이다.")
        let kept = try JSONDecoder().decode(BriefingPreferences.self, from: JSONEncoder().encode(edited))
        #expect(kept.userInstructions == "나는 경영학과 학생이다.")
    }

    @Test("Python 환경은 설정 스크립트가 만드는 사용자 폴더를 먼저 찾는다")
    func environmentsLiveInApplicationSupport() {
        let first = ProjectRoot.candidates(for: ".venv-media/bin/python").first ?? ""
        #expect(first.hasPrefix(ProjectRoot.environmentRoot))
        #expect(ProjectRoot.environmentRoot.hasSuffix("Library/Application Support/SeoulLocalAgent/venvs"))
        // 실행 스크립트는 사용자 폴더에서 찾지 않는다.
        #expect(!ProjectRoot.candidates(for: "scripts/media_runner.py").contains { $0.hasPrefix(ProjectRoot.environmentRoot) })
    }

    @Test("안내하는 설정 명령은 따옴표로 감싼 절대 경로다")
    func setupCommandIsAbsolute() {
        let command = ProjectRoot.setupCommand("setup-media-env.sh")
        #expect(command.hasPrefix("\"/"))
        #expect(command.hasSuffix("scripts/setup-media-env.sh\""))
    }

    @Test("전사 모델 변환 명령은 어느 폴더에서 붙여 넣어도 돈다")
    func conversionCommandIsAbsolute() throws {
        let command = try #require(TranscriptionService.conversionCommand(for: .qwen17B))
        #expect(command.hasPrefix("\"/"))
        #expect(command.contains("convert-qwen3-asr-8bit.py\" 1.7B"))
    }
}
