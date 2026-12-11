import Foundation

/// Reads the macOS "Press globe key to" setting. Fn only works as a
/// push-to-talk key when that setting is "Do Nothing".
enum GlobeKeyCheck {
    /// `AppleFnUsageType`: 0 Do Nothing, 1 Change Input Source, 2 Show Emoji,
    /// 3 Start Dictation. Returns false when the key is absent (system default
    /// is not "Do Nothing").
    static func isDoNothing() -> Bool {
        guard let defaults = UserDefaults(suiteName: "com.apple.HIToolbox"),
              let value = defaults.object(forKey: "AppleFnUsageType") as? Int
        else { return false }
        return value == 0
    }
}
