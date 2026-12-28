import ActivityKit
import Foundation

/// What the Lock Screen and Dynamic Island show while downloads run. Compiled
/// into both the app, which writes it, and the widget extension, which draws it.
@available(iOS 16.2, *)
struct DownloadActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    enum Phase: String, Codable {
      case downloading, finished, failed
    }

    var phase: Phase
    var title: String
    var detail: String

    /// Measured progress. Nil until the server has said how big the file is.
    var fraction: Double?

    /// Set when the app is about to be suspended. iOS gives a suspended app no
    /// way to update this activity without a push server, so the bar is drawn
    /// from the measured speed instead, and corrected at the next wake.
    var projection: ClosedRange<Date>?

    /// The app is off screen. Without a projection that means progress is
    /// real but unknown here, which must not read as "stuck at zero".
    var inBackground: Bool

    /// Downloads queued behind this one.
    var waiting: Int
  }
}
