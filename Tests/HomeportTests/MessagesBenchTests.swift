import XCTest
@testable import Homeport

/// Timings for the Messages tools against a large chat.db. Skipped unless
/// HOMEPORT_BENCH=1; point CFFIXED_USER_HOME at a folder holding
/// Library/Messages/chat.db (scripts/make-bench-chatdb.py builds a fake one).
final class MessagesBenchTests: XCTestCase {

    private func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec)
            + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    private func measure(_ label: String, _ body: () throws -> Void) rethrows {
        let wall = Date(), cpu = cpuSeconds()
        try body()
        print(String(format: "BENCH %@: wall %.3f s, cpu %.3f s",
                     label, Date().timeIntervalSince(wall), cpuSeconds() - cpu))
    }

    func testBench() throws {
        guard ProcessInfo.processInfo.environment["HOMEPORT_BENCH"] == "1" else {
            throw XCTSkip("set HOMEPORT_BENCH=1")
        }
        let query = try XCTUnwrap(MessageTools.all.first { $0.name == "messages_query" })
        for run in 1...3 {
            try measure("messages_query limit 50, no filter (run \(run))") { _ = try query.handler(["limit": 50]) }
        }
        for run in 1...3 {
            try measure("messages_chats limit 50, no filter (run \(run))") {
                _ = try MessagesStore.chats(limit: 50, since: nil)
            }
        }
        try measure("messages_query one handle, last 30 days") {
            _ = try query.handler(["handle": "+15550000007", "sinceDays": 30])
        }
        measure("confirmDelivery, no reply row, 3 s window") {
            _ = MessagesStore.confirmDelivery(to: "+19999999999", within: 3)
        }
    }
}
