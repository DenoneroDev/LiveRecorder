import WidgetKit
import SwiftUI
import ActivityKit

@main
struct LiveRecorderWidgetBundle: WidgetBundle {
    var body: some Widget { RecordingLiveActivity() }
}

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.state.isRecording ? "waveform.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(context.state.isRecording ? .red : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.statusText).font(.headline)
                    Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if context.state.pendingUploads > 0 {
                    Label("\(context.state.pendingUploads)", systemImage: "icloud.and.arrow.up").font(.caption)
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "waveform").foregroundStyle(context.state.isRecording ? .red : .orange)
                }
                DynamicIslandExpandedRegion(.center) { Text(context.state.statusText) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                        .monospacedDigit().frame(maxWidth: 70)
                }
            }
            compactLeading: { Image(systemName: "waveform").foregroundStyle(context.state.isRecording ? .red : .orange) }
            compactTrailing: { Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false).monospacedDigit().frame(maxWidth: 48) }
            minimal: { Image(systemName: "waveform").foregroundStyle(context.state.isRecording ? .red : .orange) }
        }
    }
}
