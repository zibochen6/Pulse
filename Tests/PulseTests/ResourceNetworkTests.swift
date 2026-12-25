import XCTest

@testable import Pulse

final class ResourceNetworkTests: XCTestCase {
  func testReadsHeaderOrderDotsCommasAndDeltaTime() throws {
    var parser = ResourceNetworkParser()
    parser.append(",bytes_out,bytes_in,")
    parser.append("my.app, worker.42,100,300,")
    parser.append("another.86,0,120,")
    XCTAssertNil(parser.finish(at: 0))
    parser.append(",bytes_in,ignored,bytes_out,")
    parser.append("my.app, worker.42,500,-,102,")
    parser.append("another.86,120,-,0,")
    parser.append("new.91,300,-,400,")
    let rates = try XCTUnwrap(parser.finish(at: 2))
    XCTAssertEqual(rates[42], ResourceTraffic(download: 100, upload: 1))
    XCTAssertEqual(rates[86], ResourceTraffic(download: 0, upload: 0))
    XCTAssertNil(rates[91])
  }

  func testInvalidRowsResetAndMissingSamplesDoNotBecomeZero() {
    var parser = ResourceNetworkParser()
    parser.append(",bytes_in,bytes_out,")
    parser.append("worker.5,10,500,")
    XCTAssertNil(parser.finish(at: 1))
    parser.append(",bytes_in,bytes_out,")
    parser.append("worker.5,2,900,")
    parser.append("missing.5,5,")
    parser.append("invalid.5,10,error,")
    parser.append("worker.0,10,999,")
    XCTAssertNil(parser.finish(at: 2))
    parser.append(",unknown,bytes_out,")
    parser.append("worker.5,10,2000,")
    XCTAssertNil(parser.finish(at: 3))
    parser.append(",bytes_in,bytes_out,")
    parser.append("worker.5,900,1000,")
    XCTAssertNil(parser.finish(at: 8))
  }

  func testInterfaceChangesNeedNewBaselineAndCountersAre64Bit() {
    let initial = ResourceByteCounts(incoming: 6_000_000_000, outgoing: 7_000_000_000)
    let current = ResourceByteCounts(incoming: 6_000_000_100, outgoing: 7_000_000_060)
    XCTAssertNil(ResourceInterfaces.rate([2: current], since: [1: initial], elapsed: 1))
    XCTAssertNil(ResourceInterfaces.rate([1: initial], since: [1: current], elapsed: 1))
    XCTAssertNil(ResourceInterfaces.rate([1: current], since: [1: initial], elapsed: 0))
    XCTAssertEqual(
      ResourceInterfaces.rate(
        [1: current, 2: current], since: [1: initial, 2: initial], elapsed: 2),
      ResourceTraffic(download: 100, upload: 60))
  }

  func testBackgroundWindowCapturesBurstsWithWeightedRatesAndDiscardsStaleValues() {
    var window = ResourceRateWindow<Int32>()
    window.append([5: ResourceTraffic(download: 600, upload: 12)], elapsed: 0.5, now: 1)
    window.append([5: ResourceTraffic(download: 0, upload: 0)], elapsed: 2.5, now: 3.5)
    XCTAssertEqual(window.snapshot(at: 4)[5], ResourceTraffic(download: 100, upload: 2))
    window.append([5: ResourceTraffic(download: 0, upload: 0)], elapsed: 1, now: 4.5)
    XCTAssertEqual(window.snapshot(at: 5)[5], ResourceTraffic(download: 0, upload: 0))
    XCTAssertTrue(window.snapshot(at: 10).isEmpty)
    window.append([5: ResourceTraffic(download: 500, upload: 50)], elapsed: 1, now: 11)
    window.append([:], elapsed: 1, now: 12)
    XCTAssertTrue(window.snapshot(at: 12).isEmpty)
  }

  func testInactiveReaderHasNoTraffic() {
    let reader = ResourceNetwork()
    reader.stop()
    let sample = reader.snapshot()
    XCTAssertNil(sample.download)
    XCTAssertNil(sample.upload)
    XCTAssertNil(sample.lastUpdate)
    XCTAssertTrue(sample.processes.isEmpty)
  }
}
