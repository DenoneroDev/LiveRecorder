import Foundation
import ActivityKit

struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isRecording: Bool
        var statusText: String
        var pendingUploads: Int
    }
    var startedAt: Date
}
