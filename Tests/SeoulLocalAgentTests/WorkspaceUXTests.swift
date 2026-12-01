import Foundation
import Testing
@testable import SeoulLocalAgent

@Suite("화면 탐색과 상태 안내")
struct WorkspaceUXTests {
    @Test("화면 검색은 공백·여러 단어·기능 설명을 처리한다")
    func screenSearch() {
        #expect(AppSection.matching(" \n\t ") == AppSection.allCases)
        #expect(AppSection.matching("  PDF\n합치기  ").contains(.pdf))
        #expect(AppSection.matching("사진 배경").contains(.cutout))
        #expect(AppSection.matching("존재하지않는화면").isEmpty)
        #expect(AppSection.matching("PDF 존재하지않는기능").isEmpty)
    }

    @Test("사이드바 묶음은 설정을 뺀 모든 화면을 한 번씩만 담는다")
    func sidebarGroupsCoverEverySection() {
        let grouped = AppSection.Group.allCases.flatMap(\.members)
        #expect(Set(grouped).count == grouped.count)
        #expect(Set(grouped) == Set(AppSection.allCases))
    }
}
