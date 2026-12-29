import Flutter
import UIKit
import UserNotifications

/// Runs downloads in the system's background transfer service, so they carry on
/// while Lumen is suspended or terminated. The Dart side is
/// `lib/platform/native_downloads.dart`.
///
/// Dart owns the queue and its order. This class owns whatever has to work when
/// Dart is not running: filing a finished download, remembering the result
/// until Dart asks, notifying, and the Live Activity.
///
/// All state is confined to `queue`, which is also the session's delegate queue.
final class DownloadCenter: NSObject {
  static let shared = DownloadCenter()

  struct Item: Codable {
    var key: String
    var url: String
    var file: String
    var title: String
    var detail: String
    var order = 0
    /// Scheduled to start later, behind the items ahead of it.
    var deferred = false
    /// Continues an earlier attempt from saved resume data.
    var resumed = false
  }

  private struct Transfer {
    let task: URLSessionDownloadTask
    let item: Item
    var received: Int64 = 0
    var total: Int64 = 0
    var speed: Double = 0
    var sample: (at: Date, bytes: Int64)?
    var lastSent = Date.distantPast

    var isRunning: Bool { received > 0 || !item.deferred }
  }

  private let queue: OperationQueue = {
    let q = OperationQueue()
    q.name = "org.lumen.downloads"
    q.maxConcurrentOperationCount = 1
    return q
  }()

  private var session: URLSession!
  private var channel: FlutterMethodChannel?
  private var transfers: [String: Transfer] = [:]
  private var pending: [Item] = []
  private var saveErrors: [Int: String] = [:]
  private var afterLoad: [() -> Void]? = []
  private var inBackground = true
  private var systemCompletion: (() -> Void)?
  private var lastActivityUpdate = Date.distantPast
  private let activity: DownloadActivityPresenting?

  private override init() {
    if #available(iOS 16.2, *) {
      activity = DownloadActivityPresenter()
    } else {
      activity = nil
    }
    super.init()
  }

  // MARK: Launch

  /// Call from `didFinishLaunching`. Recreating the session is what makes iOS
  /// deliver results from while the app was gone.
  func start() {
    guard session == nil else { return }
    let config = URLSessionConfiguration.background(withIdentifier: "org.lumen.downloads")
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    config.httpMaximumConnectionsPerHost = 1
    config.httpAdditionalHeaders = ["User-Agent": "Lumen/2.2"]
    session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    session.getAllTasks { tasks in
      self.queue.addOperation { self.adopt(tasks) }
    }

    let center = NotificationCenter.default
    center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { _ in self.enteredBackground() }
    center.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { _ in self.setForeground() }
    center.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in self.setForeground() }
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/downloads", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = channel
  }

  /// iOS woke the app because the session has results. `completion` tells it we
  /// are finished and may be suspended again.
  func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
    queue.addOperation { self.systemCompletion = completion }
  }

  private func adopt(_ tasks: [URLSessionTask]) {
    for case let task as URLSessionDownloadTask in tasks {
      guard let item = Self.item(of: task), transfers[item.key] == nil,
        task.state == .running || task.state == .suspended
      else { continue }
      transfers[item.key] = Transfer(
        task: task, item: item,
        received: task.countOfBytesReceived,
        total: max(0, task.countOfBytesExpectedToReceive))
    }
    let waiting = afterLoad ?? []
    afterLoad = nil
    waiting.forEach { $0() }
  }

  /// Runs `work` on `queue` once the session's existing tasks are known.
  func whenLoaded(_ work: @escaping () -> Void) {
    queue.addOperation {
      if self.afterLoad != nil {
        self.afterLoad?.append(work)
      } else {
        work()
      }
    }
  }

  // MARK: Calls from Dart

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    func reply(_ value: Any?) {
      DispatchQueue.main.async { result(value) }
    }
    switch call.method {
    case "sync":
      whenLoaded { reply(self.snapshot()) }
    case "apply":
      let args = call.arguments as? [String: Any] ?? [:]
      let raw = args["items"] as? [[String: Any]] ?? []
      let handover = args["handover"] as? Bool ?? false
      let items = raw.enumerated().compactMap { index, m -> (Item, TimeInterval)? in
        guard let key = m["key"] as? String, let url = m["url"] as? String,
          let file = m["file"] as? String
        else { return nil }
        let delay = m["delay"] as? Double ?? 0
        let item = Item(
          key: key, url: url, file: file,
          title: m["title"] as? String ?? "", detail: m["detail"] as? String ?? "",
          order: index, deferred: delay > 0)
        return (item, delay)
      }
      whenLoaded { reply(self.apply(items, handover: handover)) }
    case "pause":
      let key = call.arguments as? String ?? ""
      whenLoaded { self.pause(key) { reply(nil) } }
    case "cancel":
      let key = call.arguments as? String ?? ""
      whenLoaded {
        self.cancel(key)
        reply(nil)
      }
    case "ack":
      let key = call.arguments as? String ?? ""
      whenLoaded {
        self.results[key] = nil
        reply(nil)
      }
    case "askToNotify":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
        reply(nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func snapshot() -> [String: Any] {
    [
      "running": transfers.values.filter(\.isRunning).map(Self.progressEvent),
      "events": Array(results.values),
    ]
  }

  /// Make the session match Dart's queue. See `NativeDownloads.apply`.
  func apply(_ items: [(Item, TimeInterval)], handover: Bool) -> [String] {
    // A result Dart has not processed yet can make its queue out of date.
    let current = items.filter { results[$0.0.key] == nil }
    pending = current.map(\.0)

    let wanted = Set(pending.map(\.key))
    for (key, transfer) in transfers {
      let isWaiting = !handover && !transfer.isRunning
      if isWaiting || !wanted.contains(key) {
        transfers[key] = nil
        transfer.task.cancel()
      }
    }

    if handover {
      for (item, delay) in current where transfers[item.key] == nil {
        begin(item, after: delay)
      }
    } else if transfers.isEmpty, var head = pending.first {
      head.deferred = false
      begin(head, after: 0)
    }

    refreshActivity()
    return transfers.filter { $0.value.isRunning }.map(\.key)
  }

  func pause(_ key: String, done: @escaping () -> Void) {
    pending.removeAll { $0.key == key }
    guard let transfer = transfers.removeValue(forKey: key) else { return done() }
    transfer.task.cancel { data in
      self.queue.addOperation {
        if let data { self.saveResumeData(data, for: transfer.item) }
        done()
      }
    }
  }

  func cancel(_ key: String) {
    pending.removeAll { $0.key == key }
    results[key] = nil
    if let transfer = transfers.removeValue(forKey: key) { transfer.task.cancel() }
    removeResumeData(for: key)
  }

  // MARK: Transfers

  private func begin(_ item: Item, after delay: TimeInterval) {
    var item = item
    let task: URLSessionDownloadTask
    if let data = resumeData(for: item) {
      item.resumed = true
      task = session.downloadTask(withResumeData: data)
    } else if let url = URL(string: item.url) {
      item.resumed = false
      task = session.downloadTask(with: url)
    } else {
      finish(item, error: "This download link is not valid")
      return
    }
    task.taskDescription = (try? JSONEncoder().encode(item)).map { String(decoding: $0, as: UTF8.self) }
    if delay > 0 { task.earliestBeginDate = Date(timeIntervalSinceNow: delay) }
    transfers[item.key] = Transfer(task: task, item: item)
    task.resume()
  }

  /// Record a result, tell everyone, and leave the queue.
  private func finish(_ item: Item, received: Int64 = 0, error: String? = nil) {
    transfers[item.key] = nil
    pending.removeAll { $0.key == item.key }
    if error == nil { removeResumeData(for: item.key) }

    var event: [String: Any] = [
      "kind": error == nil ? "done" : "error", "key": item.key, "received": received,
    ]
    event["error"] = error
    results[item.key] = event
    send(event)
    notify(item, error: error)

    if pending.isEmpty && transfers.isEmpty {
      activity?.end(item: item, failed: error != nil)
    } else {
      refreshActivity()
    }
  }

  private func send(_ event: [String: Any]) {
    DispatchQueue.main.async { self.channel?.invokeMethod("event", arguments: event) }
  }

  private static func progressEvent(_ t: Transfer) -> [String: Any] {
    var event: [String: Any] = [
      "kind": "progress", "key": t.item.key, "received": t.received, "total": t.total,
    ]
    if t.speed > 0 { event["speed"] = t.speed }
    return event
  }

  private static func item(of task: URLSessionTask) -> Item? {
    guard let text = task.taskDescription else { return nil }
    return try? JSONDecoder().decode(Item.self, from: Data(text.utf8))
  }

  // MARK: Storage

  /// Results Dart has not acknowledged. Persisted, because the app may be
  /// terminated between a download finishing and Dart next running.
  private var results: [String: [String: Any]] {
    get {
      UserDefaults.standard.dictionary(forKey: "downloads.results") as? [String: [String: Any]]
        ?? [:]
    }
    set { UserDefaults.standard.set(newValue, forKey: "downloads.results") }
  }

  private static var supportDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  }

  /// The same directory as `DownloadPaths` in Dart.
  static func destination(for file: String) -> URL {
    supportDirectory.appendingPathComponent("downloads").appendingPathComponent(file)
  }

  private struct SavedResume: Codable {
    var url: String
    var data: Data
  }

  private func resumeFile(for key: String) -> URL {
    let name = Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
    return Self.supportDirectory.appendingPathComponent("download_resume/\(name)")
  }

  private func saveResumeData(_ data: Data, for item: Item) {
    let file = resumeFile(for: item.key)
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? PropertyListEncoder().encode(SavedResume(url: item.url, data: data)).write(to: file)
  }

  private func resumeData(for item: Item) -> Data? {
    guard let raw = try? Data(contentsOf: resumeFile(for: item.key)),
      let saved = try? PropertyListDecoder().decode(SavedResume.self, from: raw),
      saved.url == item.url
    else { return nil }
    return saved.data
  }

  private func removeResumeData(for key: String) {
    try? FileManager.default.removeItem(at: resumeFile(for: key))
  }

  // MARK: Leaving and returning

  private func setForeground() {
    queue.addOperation {
      self.inBackground = false
      self.refreshActivity()
    }
  }

  private func enteredBackground() {
    let app = UIApplication.shared
    var id = UIBackgroundTaskIdentifier.invalid
    let end = {
      DispatchQueue.main.async {
        guard id != .invalid else { return }
        app.endBackgroundTask(id)
        id = .invalid
      }
    }
    id = app.beginBackgroundTask(withName: "Lumen downloads", expirationHandler: end)
    queue.addOperation {
      self.inBackground = true
      self.refreshActivity()
      self.settle(then: end)
    }
  }

  /// Use the seconds iOS allows before suspending us to measure the transfer,
  /// so the Live Activity is left with a realistic estimate.
  private func settle(then done: @escaping () -> Void) {
    let finish = {
      self.refreshActivity()
      if let activity = self.activity { activity.flush(then: done) } else { done() }
    }
    guard activity != nil, !transfers.isEmpty else { return finish() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
      self.queue.addOperation(finish)
    }
  }

  // MARK: Notifications

  private func notify(_ item: Item, error: String?) {
    guard inBackground else { return }
    let content = UNMutableNotificationContent()
    content.title = error == nil ? "Ready to watch offline" : "Download stopped"
    let name = item.detail.isEmpty ? item.title : "\(item.title) · \(item.detail)"
    content.body = error.map { "\(name). \($0)" } ?? name
    content.sound = .default
    content.threadIdentifier = "downloads"
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: item.key, content: content, trigger: nil))
  }

  // MARK: Live Activity

  private func refreshActivity(onlyIfDue: Bool = false) {
    guard let activity else { return }
    // iOS drops updates that come too often from the background, where the
    // projection moves the bar by itself anyway.
    let interval: TimeInterval = inBackground ? 15 : 2
    if onlyIfDue, Date().timeIntervalSince(lastActivityUpdate) < interval { return }
    lastActivityUpdate = Date()

    let order = Dictionary(
      pending.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { a, _ in a })
    let ranked = transfers.values.sorted {
      order[$0.item.key] ?? $0.item.order < order[$1.item.key] ?? $1.item.order
    }
    let current = ranked.first { $0.received > 0 } ?? ranked.first
    guard let item = current?.item ?? pending.first else {
      activity.clear()
      return
    }

    let total = current?.total ?? 0
    let received = current?.received ?? 0
    let fraction = total > 0 ? min(1, Double(received) / Double(total)) : nil
    var projection: ClosedRange<Date>?
    if inBackground, let fraction, let speed = current?.speed, speed > 0 {
      let now = Date()
      let whole = Double(total) / speed
      projection =
        now.addingTimeInterval(-whole * fraction)...now.addingTimeInterval(whole * (1 - fraction))
    }
    let everyone = Set(pending.map(\.key)).union(transfers.keys)
    activity.show(
      item: item, fraction: fraction, projection: projection,
      waiting: everyone.count - 1, inBackground: inBackground)
  }
}

// MARK: - URLSession

extension DownloadCenter: URLSessionDownloadDelegate {
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard let key = Self.item(of: downloadTask)?.key, var t = transfers[key],
      t.task.taskIdentifier == downloadTask.taskIdentifier
    else { return }
    let now = Date()
    t.received = totalBytesWritten
    t.total = max(0, totalBytesExpectedToWrite)
    if let sample = t.sample {
      let elapsed = now.timeIntervalSince(sample.at)
      if elapsed >= 0.5 {
        let rate = Double(t.received - sample.bytes) / elapsed
        // A long gap means we were suspended; the average over it is the best
        // figure there is, so it replaces the old one outright.
        t.speed = t.speed == 0 || elapsed > 5 ? rate : t.speed * 0.8 + rate * 0.2
        t.sample = (now, t.received)
      }
    } else {
      t.sample = (now, t.received)
    }
    let due = now.timeIntervalSince(t.lastSent) >= 0.25
    if due { t.lastSent = now }
    transfers[key] = t
    if due { send(Self.progressEvent(t)) }
    refreshActivity(onlyIfDue: true)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let item = Self.item(of: downloadTask), Self.failure(of: downloadTask) == nil else {
      return
    }
    // `location` is deleted as soon as this method returns.
    let target = Self.destination(for: item.file)
    do {
      let files = FileManager.default
      try files.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
      try files.moveItem(at: location, to: target)
    } catch {
      saveErrors[downloadTask.taskIdentifier] = "Could not save the file"
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let item = Self.item(of: task) else { return }
    let live = transfers[item.key]
    let isLive = live?.task.taskIdentifier == task.taskIdentifier
    let info = (error as NSError?)?.userInfo
    let resume = info?[NSURLSessionDownloadTaskResumeData] as? Data

    if let error = error as NSError?, error.code == NSURLErrorCancelled {
      // Cancelled by us, or by iOS because the app was swiped away. Neither is
      // a failure: Dart still has the row and will offer it again.
      if let resume { saveResumeData(resume, for: item) }
      if isLive {
        transfers[item.key] = nil
      } else if resume != nil, let live, live.received == 0, !live.item.resumed {
        // Its replacement started from zero before this arrived. Start over
        // from the saved bytes instead.
        live.task.cancel()
        begin(live.item, after: 0)
      }
      return
    }

    // A task can finish before `adopt` has run, when the app was relaunched for
    // it; then nothing is live under this key yet and the result still counts.
    guard isLive || live == nil else { return }

    if let failure = saveErrors.removeValue(forKey: task.taskIdentifier) {
      finish(item, error: failure)
    } else if error == nil, Self.failure(of: task) == nil {
      let attributes = try? FileManager.default.attributesOfItem(
        atPath: Self.destination(for: item.file).path)
      let size = (attributes?[.size] as? NSNumber)?.int64Value
      finish(item, received: size ?? task.countOfBytesReceived)
    } else if item.resumed {
      // The saved bytes or their link are no longer good. The original link
      // resolves to a fresh one, so begin again before calling it a failure.
      removeResumeData(for: item.key)
      begin(item, after: 0)
    } else {
      if let resume { saveResumeData(resume, for: item) }
      finish(item, error: Self.failure(of: task) ?? "Network error — retry when you're back online")
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    guard let completion = systemCompletion else { return }
    systemCompletion = nil
    settle { DispatchQueue.main.async(execute: completion) }
  }

  /// A download task succeeds even when the server answered with an error page.
  private static func failure(of task: URLSessionTask) -> String? {
    guard let code = (task.response as? HTTPURLResponse)?.statusCode, code >= 400 else {
      return nil
    }
    return [403, 404, 410].contains(code)
      ? "Link expired — retry to fetch a fresh one"
      : "The server refused this download (\(code))"
  }
}
