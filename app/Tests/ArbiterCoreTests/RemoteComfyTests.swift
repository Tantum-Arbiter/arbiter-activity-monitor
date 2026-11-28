import XCTest
@testable import ArbiterCore

final class RemoteComfyTests: XCTestCase {
    private let stats = #"""
    {"system":{"os":"darwin","ram_total":137438953472,"ram_free":42949672960,"comfyui_version":"0.46.0","python_version":"3.12.9","pytorch_version":"2.9.0",
     "argv":["main.py","--listen","127.0.0.1","ARGV_SECRET_SENTINEL"],"embedded_python":false,"comfy_package_versions":{"x":"ARGV_SECRET_SENTINEL"}},
     "devices":[{"name":"mps","type":"mps","index":null,"vram_total":137438953472,"vram_free":42949672960,"torch_vram_total":0,"torch_vram_free":0}]}
    """#
    private let queue = #"""
    {"queue_running":[[7,"job-a",{"3":{"inputs":{"text":"PROMPT_SENTINEL"}}},{},["9"]]],
     "queue_pending":[[8,"job-b",{"3":{"inputs":{"text":"PROMPT_SENTINEL"}}},{},["9"]],[9,"job-c",{},{},[]]]}
    """#

    func testSystemStatsKeepsHardwareFieldsAndDropsTheCommandLine() throws {
        let status = try XCTUnwrap(ComfyParse.systemStats(Data(stats.utf8), at: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(status.ramTotal, 128 << 30)
        XCTAssertEqual(status.ramFree, 40 << 30)
        XCTAssertEqual(status.ramUsed, 88 << 30)
        XCTAssertEqual(try XCTUnwrap(status.ramPercent), 68.75, accuracy: 1e-9)
        XCTAssertEqual(status.deviceType, "mps")
        XCTAssertTrue(status.sharedMemory)
        XCTAssertEqual(status.comfyVersion, "0.46.0")
        XCTAssertEqual(status.pytorchVersion, "2.9.0")
        XCTAssertFalse(String(describing: status).contains("ARGV_SECRET_SENTINEL"))
        XCTAssertFalse(String(describing: status).contains("main.py"))
    }

    func testRejectsRepliesWithoutMemoryFigures() {
        XCTAssertNil(ComfyParse.systemStats(Data(#"{"system":{"os":"darwin"}}"#.utf8), at: Date()))
        XCTAssertNil(ComfyParse.systemStats(Data("not json".utf8), at: Date()))
        let clamped = ComfyParse.systemStats(Data(#"{"system":{"ram_total":10,"ram_free":20}}"#.utf8), at: Date())
        XCTAssertEqual(clamped?.ramUsed, 0)
        XCTAssertNil(clamped?.deviceType)
    }

    func testQueueCountsJobsAndReadsOnlyTheirIDs() throws {
        let parsed = try XCTUnwrap(ComfyParse.queue(Data(queue.utf8)))
        XCTAssertEqual(parsed.running, 1)
        XCTAssertEqual(parsed.pending, 2)
        XCTAssertEqual(parsed.runningIDs, ["job-a"])
        XCTAssertNil(ComfyParse.queue(Data(#"{"queue_running":[]}"#.utf8)))
    }

    func testTrackerTimesJobsFromFirstSeenToGone() {
        var tracker = ComfyJobTracker()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(tracker.update(running: ["a"], at: t0).isEmpty)
        XCTAssertEqual(tracker.current?.id, "a")
        XCTAssertTrue(tracker.update(running: ["a"], at: t0.addingTimeInterval(5)).isEmpty)
        let done = tracker.update(running: ["b"], at: t0.addingTimeInterval(45))
        XCTAssertEqual(done.map(\.id), ["a"])
        XCTAssertEqual(done.first?.seconds, 45)
        XCTAssertEqual(tracker.current?.id, "b")
        XCTAssertEqual(tracker.update(running: [], at: t0.addingTimeInterval(50)).map(\.id), ["b"])
        XCTAssertNil(tracker.current)
    }

    func testMonitorReadsBothEndpointsOverLoopback() async throws {
        XCTAssertEqual(ComfyMonitor.base(port: 8188).host, "127.0.0.1")
        StubProtocol.responses = ["/system_stats": (200, stats), "/queue": (200, queue)]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let result = await ComfyMonitor(configuration: configuration).sample(port: 8188)
        let status = try result.get()
        XCTAssertEqual(status.running, 1); XCTAssertEqual(status.pending, 2); XCTAssertEqual(status.runningIDs, ["job-a"])
        StubProtocol.responses = ["/system_stats": (503, "")]
        let failed = await ComfyMonitor(configuration: configuration).sample(port: 8188)
        XCTAssertEqual(failed, .failure(.http(503)))
    }

    func testNothingListeningReadsAsNotConnected() async {
        let result = await ComfyMonitor().sample(port: 1)
        XCTAssertEqual(result, .failure(.notConnected))
    }
}
