import Foundation

/// Small pieces both apps' Siri intents and car screens use.
public enum RunHelpers {
    /// Waits until `done()` is true or `seconds` pass, checking every quarter second. Returns `done()` at the end.
    /// For Siri's start: the remembered devices reconnect on their own after a launch in the background, and the
    /// answer is better if it can say which ones came up.
    @MainActor
    public static func wait(seconds: Double, every: Double = 0.25, until done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline {
            try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
        }
        return done()
    }

    /// ["OBD-II", "your GPS", "two GoPros"] -> "OBD-II, your GPS and two GoPros".
    public static func spokenList(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        }
    }

    /// "a GoPro", "two GoPros" ... for Siri.
    public static func count(_ n: Int, _ one: String, _ many: String) -> String {
        let words = ["no", "one", "two", "three", "four", "five", "six"]
        if n == 1 { return "a " + one }
        return (n < words.count ? words[n] : String(n)) + " " + many
    }
}
