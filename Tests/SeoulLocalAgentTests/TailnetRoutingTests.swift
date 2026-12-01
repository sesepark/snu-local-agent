import Foundation
import Testing
@testable import SeoulLocalAgent

@Suite("LAN·Tailnet 전환")
struct TailnetRoutingTests {
    @Test("LAN 연결 실패 후 Tailnet에서 실제 요청은 한 번 보낸다")
    func fallbackBeforeMutation() async throws {
        var probes: [String] = []
        var requests: [String] = []
        let result = try await RemoteHostFallback.performOnce(["lan", "tailnet"], probe: { host in
            probes.append(host)
            if host == "lan" { throw AgentError.processFailed("offline") }
        }, perform: { host in
            requests.append(host)
            return "accepted"
        })
        #expect(result == "accepted")
        #expect(probes == ["lan", "tailnet"])
        #expect(requests == ["tailnet"])
    }

    @Test("접수 후 응답 유실은 다른 주소에 요청을 다시 보내지 않는다")
    func lostReplyDoesNotResubmit() async {
        var requests: [String] = []
        do {
            let _: String = try await RemoteHostFallback.performOnce(["lan", "tailnet"], probe: { _ in }, perform: { host in
                requests.append(host)
                throw AgentError.processFailed("reply lost after submission")
            })
            Issue.record("응답 유실을 성공으로 처리하면 안 된다")
        } catch { }
        #expect(requests == ["lan"])
    }

    @Test("모든 주소가 끊겼거나 취소되면 실행 요청을 보내지 않는다")
    func unavailableAndCancellation() async {
        for cancelled in [false, true] {
            var requests = 0
            var probes = 0
            do {
                let _: String = try await RemoteHostFallback.performOnce(["lan", "tailnet"], probe: { _ in
                    probes += 1
                    if cancelled { throw CancellationError() }
                    throw AgentError.processFailed("offline")
                }, perform: { _ in
                    requests += 1
                    return "unexpected"
                })
                Issue.record("도달 가능한 주소가 없는데 실행했다")
            } catch { }
            #expect(requests == 0)
            #expect(probes == (cancelled ? 1 : 2))
        }
    }

    @Test("주소 후보는 빈 칸과 중복을 빼고 지난번에 열린 주소를 앞에 둔다")
    func orderedCandidates() {
        #expect(RemoteHostFallback.ordered(["lan", "tailnet", "lan", ""], preferred: "tailnet") == ["tailnet", "lan"])
        #expect(RemoteHostFallback.ordered(["lan", "tailnet"], preferred: "gone") == ["lan", "tailnet"])
    }
}
