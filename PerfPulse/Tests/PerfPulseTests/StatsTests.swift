import XCTest
@testable import PerfPulse

final class StatsTests: XCTestCase {
    func testPercentile() {
        let v = (1...100).map(Double.init)
        XCTAssertEqual(Stats.percentile(v, 0.5), 51, accuracy: 1)
        XCTAssertEqual(Stats.percentile(v, 0.95), 95, accuracy: 1)
        XCTAssertEqual(Stats.percentile([], 0.5), 0)
    }

    func testVerdictFlagsErrors() {
        func r(_ c: Int, p95: Double, tp: Double, fail: Int) -> ScenarioResult {
            ScenarioResult(name: "t", concurrency: c, iterations: 100, successes: 100 - fail, failures: fail,
                           avgMs: p95, p50Ms: p95, p95Ms: p95, p99Ms: p95, maxMs: p95,
                           throughput: tp, durationSec: 1, memoryDeltaMB: 0, peakMemoryMB: 0, avgCPU: 0)
        }
        XCTAssertTrue(ScenarioRunner.verdict([r(1, p95: 100, tp: 10, fail: 0), r(25, p95: 3000, tp: 12, fail: 30)]).contains("Fails"))
        XCTAssertTrue(ScenarioRunner.verdict([r(1, p95: 100, tp: 10, fail: 0), r(25, p95: 120, tp: 200, fail: 0)]).contains("Scales well"))
    }
}
