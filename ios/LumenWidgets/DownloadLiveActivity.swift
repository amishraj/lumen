import ActivityKit
import SwiftUI
import WidgetKit

@main
struct LumenWidgets: WidgetBundle {
  var body: some Widget {
    DownloadLiveActivity()
  }
}

private let accent = Color(red: 0.30, green: 0.76, blue: 1.0)  // Aurora.accent

struct DownloadLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 12) {
          StatusIcon(state: context.state).font(.title2)
          Titles(state: context.state)
          Spacer(minLength: 8)
          Amount(state: context.state, isStale: context.isStale)
            .font(.subheadline.weight(.semibold))
        }
        Bar(state: context.state, isStale: context.isStale)
        Footnote(state: context.state, isStale: context.isStale)
      }
      .padding(16)
      .activityBackgroundTint(Color.black.opacity(0.75))
      .activitySystemActionForegroundColor(.white)
      .foregroundStyle(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          StatusIcon(state: context.state).font(.title2).padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.center) {
          Titles(state: context.state)
        }
        DynamicIslandExpandedRegion(.trailing) {
          Amount(state: context.state, isStale: context.isStale)
            .font(.subheadline.weight(.semibold))
            .padding(.trailing, 4)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 6) {
            Bar(state: context.state, isStale: context.isStale)
            Footnote(state: context.state, isStale: context.isStale)
          }
        }
      } compactLeading: {
        StatusIcon(state: context.state)
      } compactTrailing: {
        Ring(state: context.state, isStale: context.isStale)
      } minimal: {
        Ring(state: context.state, isStale: context.isStale)
      }
      .keylineTint(accent)
    }
  }
}

private struct StatusIcon: View {
  let state: DownloadActivityAttributes.ContentState

  var body: some View {
    switch state.phase {
    case .downloading:
      Image(systemName: "arrow.down.circle.fill").foregroundStyle(accent)
    case .finished:
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .failed:
      Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
    }
  }
}

private struct Titles: View {
  let state: DownloadActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
      if !state.detail.isEmpty {
        Text(state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
    }
  }
}

/// A measured percentage while the app is open, a countdown once it is not.
private struct Amount: View {
  let state: DownloadActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    if state.phase != .downloading || isStale {
      EmptyView()
    } else if let projection = state.projection {
      Text(timerInterval: projection, countsDown: true)
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 64)
    } else if let fraction = state.fraction {
      Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
    }
  }
}

private struct Bar: View {
  let state: DownloadActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    if state.phase == .downloading, !isStale {
      Group {
        if let projection = state.projection {
          ProgressView(timerInterval: projection, countsDown: false) {
            EmptyView()
          } currentValueLabel: {
            EmptyView()
          }
        } else if !state.inBackground {
          ProgressView(value: state.fraction ?? 0)
        }
      }
      .progressViewStyle(.linear)
      .tint(accent)
    }
  }
}

private struct Ring: View {
  let state: DownloadActivityAttributes.ContentState
  let isStale: Bool

  var body: some View {
    if state.phase != .downloading || isStale {
      StatusIcon(state: state)
    } else if state.inBackground, state.projection == nil {
      Text("\(state.waiting + 1)").font(.caption.weight(.semibold)).monospacedDigit()
    } else {
      Group {
        if let projection = state.projection {
          ProgressView(timerInterval: projection, countsDown: false) {
            EmptyView()
          } currentValueLabel: {
            EmptyView()
          }
        } else {
          ProgressView(value: state.fraction ?? 0)
        }
      }
      .progressViewStyle(.circular)
      .tint(accent)
      .frame(width: 22, height: 22)
    }
  }
}

private struct Footnote: View {
  let state: DownloadActivityAttributes.ContentState
  let isStale: Bool

  private var text: String {
    switch state.phase {
    case .finished: return "Ready to watch offline"
    case .failed: return "Open Lumen to retry"
    case .downloading:
      var parts: [String] = []
      if isStale {
        parts.append("Open Lumen for exact progress")
      } else if state.projection != nil {
        parts.append("Estimated time left")
      } else if state.inBackground {
        parts.append("Downloading in the background")
      } else if state.fraction == nil {
        parts.append("Starting")
      }
      if state.waiting > 0 { parts.append("\(state.waiting) more waiting") }
      return parts.joined(separator: " · ")
    }
  }

  var body: some View {
    if !text.isEmpty {
      Text(text).font(.caption2).foregroundStyle(.secondary)
    }
  }
}
