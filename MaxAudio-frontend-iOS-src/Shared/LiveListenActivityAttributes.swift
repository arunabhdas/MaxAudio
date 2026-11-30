import ActivityKit
import Foundation

/// Live Activity shown on the Lock Screen and in the Dynamic Island while
/// Live Listen is running.
struct LiveListenActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var gainDB: Double
        var outputName: String
    }
}
