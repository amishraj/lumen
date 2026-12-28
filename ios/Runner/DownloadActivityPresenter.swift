import ActivityKit
import Foundation

/// The Live Activity, behind a protocol so `DownloadCenter` can hold one on
/// iOS versions that have none.
protocol DownloadActivityPresenting: AnyObject {
  /// In the background this only updates; iOS refuses to start one there.
  func show(
    item: DownloadCenter.Item, fraction: Double?, projection: ClosedRange<Date>?,
    waiting: Int, inBackground: Bool)
  /// The queue drained. Leaves the outcome on the Lock Screen for a while.
  func end(item: DownloadCenter.Item, failed: Bool)
  /// Nothing is downloading any more; remove it now.
  func clear()
  /// Calls back once every update so far has reached the system.
  func flush(then done: @escaping () -> Void)
}

@available(iOS 16.2, *)
final class DownloadActivityPresenter: DownloadActivityPresenting {
  private typealias State = DownloadActivityAttributes.ContentState

  /// Updates are async and must land in order.
  private var last: Task<Void, Never>?

  private func enqueue(_ work: @escaping () async -> Void) {
    let previous = last
    last = Task {
      await previous?.value
      await work()
    }
  }

  /// Found by asking the system, since the app may have been relaunched since
  /// the activity was started.
  private static var running: [Activity<DownloadActivityAttributes>] {
    Activity<DownloadActivityAttributes>.activities.filter {
      $0.activityState == .active || $0.activityState == .stale
    }
  }

  func show(
    item: DownloadCenter.Item, fraction: Double?, projection: ClosedRange<Date>?,
    waiting: Int, inBackground: Bool
  ) {
    let state = State(
      phase: .downloading, title: item.title, detail: item.detail,
      fraction: fraction, projection: projection, inBackground: inBackground, waiting: waiting)
    // Past this, what is on screen is no longer known to be true.
    let stale = (projection?.upperBound ?? Date()).addingTimeInterval(60)
    let content = ActivityContent(state: state, staleDate: stale)
    enqueue {
      if let activity = Self.running.first {
        await activity.update(content)
      } else if !inBackground, ActivityAuthorizationInfo().areActivitiesEnabled {
        _ = try? Activity.request(attributes: DownloadActivityAttributes(), content: content)
      }
    }
  }

  func end(item: DownloadCenter.Item, failed: Bool) {
    let state = State(
      phase: failed ? .failed : .finished, title: item.title, detail: item.detail,
      fraction: nil, projection: nil, inBackground: false, waiting: 0)
    enqueue {
      for activity in Self.running {
        await activity.end(
          ActivityContent(state: state, staleDate: nil),
          dismissalPolicy: .after(Date(timeIntervalSinceNow: 15 * 60)))
      }
    }
  }

  func clear() {
    enqueue {
      for activity in Self.running {
        await activity.end(nil, dismissalPolicy: .immediate)
      }
    }
  }

  func flush(then done: @escaping () -> Void) {
    enqueue { done() }
  }
}
