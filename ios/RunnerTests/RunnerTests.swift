import XCTest

@testable import Runner

/// Real transfers through the system's background service, served by
/// `server.py` on port 8099.
class RunnerTests: XCTestCase {
  private let center = DownloadCenter.shared
  private var keys: [String] = []

  override func setUp() {
    continueAfterFailure = false
    // The app itself launches alongside the tests and reports its own, empty,
    // queue. Let that pass first.
    Thread.sleep(forTimeInterval: 5)
  }

  override func tearDown() {
    onQueue { self.keys.forEach(self.center.cancel) }
    for key in keys { try? FileManager.default.removeItem(at: file(key)) }
  }

  func testDownloadsRunOneAtATimeInOrder() {
    let items = [item("first", "4/3/first.mkv"), item("second", "1/1/second.mkv")]
    XCTAssertEqual(apply(items), ["first"])
    waitForResult("first", kind: "done")
    XCTAssertEqual(size("first"), 4 << 20)
    XCTAssertEqual(size("second"), nil, "the second must wait for the app to offer it")

    XCTAssertEqual(apply(items), ["second"], "a finished item is not started again")
    waitForResult("second", kind: "done")
    XCTAssertEqual(size("second"), 1 << 20)
  }

  func testHandoverFinishesTheQueueWithoutBeingAsked() {
    let first = item("one", "2/2/one.mkv")
    var second = item("two", "1/1/two.mkv")
    second.0.deferred = true
    second.1 = 4
    XCTAssertEqual(apply([first, second], handover: true), ["one"])
    waitForResult("one", kind: "done")
    XCTAssertEqual(size("two"), nil)
    waitForResult("two", kind: "done")
    XCTAssertEqual(size("two"), 1 << 20)
  }

  func testPauseKeepsWhatArrived() {
    let items = [item("paused", "20/20/paused.mkv")]
    _ = apply(items)
    Thread.sleep(forTimeInterval: 10)
    let paused = expectation(description: "paused")
    center.whenLoaded { self.center.pause("paused") { paused.fulfill() } }
    wait(for: [paused], timeout: 10)

    let resumed = Date()
    _ = apply(items)
    waitForResult("paused", kind: "done")
    XCTAssertEqual(size("paused"), 20 << 20)
    XCTAssertLessThan(Date().timeIntervalSince(resumed), 17, "it started over")
  }

  func testAnErrorPageIsNotSavedAsAFilm() {
    _ = apply([item("missing", "missing.mkv")])
    waitForResult("missing", kind: "error")
    XCTAssertNil(size("missing"))
  }

  // MARK: Helpers

  private func item(_ key: String, _ path: String) -> (DownloadCenter.Item, TimeInterval) {
    keys.append(key)
    return (
      DownloadCenter.Item(
        key: key, url: "http://127.0.0.1:8099/\(path)", file: "test_\(key).mkv",
        title: "Severance", detail: "S1 E1 · Good News About Hell"), 0
    )
  }

  private func onQueue(_ work: @escaping () -> Void) {
    let ran = expectation(description: "ran")
    center.whenLoaded {
      work()
      ran.fulfill()
    }
    wait(for: [ran], timeout: 10)
  }

  private func apply(
    _ items: [(DownloadCenter.Item, TimeInterval)], handover: Bool = false
  ) -> [String] {
    var running: [String] = []
    onQueue { running = self.center.apply(items, handover: handover) }
    return running
  }

  private func waitForResult(_ key: String, kind: String) {
    let landed = expectation(
      for: NSPredicate { _, _ in
        let all = UserDefaults.standard.dictionary(forKey: "downloads.results")
        return (all?[key] as? [String: Any])?["kind"] as? String == kind
      }, evaluatedWith: nil)
    wait(for: [landed], timeout: 60)
  }

  private func file(_ key: String) -> URL {
    DownloadCenter.destination(for: "test_\(key).mkv")
  }

  private func size(_ key: String) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: file(key).path))?[.size] as? Int
  }
}

extension RunnerTests {
  func testZLook() {
    let c = DownloadCenter.shared
    let mk = { (k: String, o: Int, d: TimeInterval) in
      (DownloadCenter.Item(key: k, url: "http://127.0.0.1:8099/60/120/\(k).mkv", file: "test_\(k).mkv",
        title: "Severance", detail: "S1 E\(o + 1) · Good News About Hell", order: o, deferred: d > 0), d)
    }
    c.whenLoaded { _ = c.apply([mk("la", 0, 0), mk("lb", 1, 200), mk("lc", 2, 400)], handover: true) }
    let e = expectation(description: "x"); e.isInverted = true
    wait(for: [e], timeout: 120)
  }
}
