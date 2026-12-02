#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

/// One Live Activity at a time (the run on the lock screen and in the Dynamic Island), following the recorder. Both
/// apps had the same code: start it when a run starts, update it only when something shown changed and at most every
/// `minInterval` seconds (iOS budgets updates), leave it alone once the user swiped it away, and end any left over
/// from an earlier launch (the app was closed mid-run).
///
/// From the background, iOS lets an app start a Live Activity only inside an App Intent that conforms to
/// LiveActivityStartingIntent (Siri's start); otherwise the next `sync` tries again, at the latest when the app is on
/// screen. Main thread only.
@available(iOS 16.2, *)
public final class LiveActivityController<A: ActivityAttributes> {
    private var activity: Activity<A>?
    private var last: A.ContentState?
    private var lastAt = Date.distantPast
    public let minInterval: TimeInterval

    public init(minInterval: TimeInterval = 10) { self.minInterval = minInterval }

    /// Whether one is showing now.
    public var isActive: Bool { activity.map { $0.activityState == .active || $0.activityState == .stale } ?? false }

    /// `on`: a run is recording. `attributes` is used only when the activity starts.
    public func sync(on: Bool, attributes: @autoclosure () -> A, state: A.ContentState) {
        if !on {
            if let a = activity { Task { await a.end(nil, dismissalPolicy: .immediate) } }
            activity = nil
            last = nil
            endStray()
            return
        }
        if let a = activity {
            // Swiped away from the lock screen: it stays away for this run.
            guard a.activityState == .active || a.activityState == .stale else { return }
            if state != last && Date().timeIntervalSince(lastAt) >= minInterval {
                last = state
                lastAt = Date()
                Task { await a.update(ActivityContent(state: state, staleDate: nil)) }
            }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        endStray()
        if let a = try? Activity.request(attributes: attributes(), content: ActivityContent(state: state, staleDate: nil)) {
            activity = a
            last = state
            lastAt = Date()
        }
    }

    /// Ends every activity of this type except the current one.
    public func endStray() {
        for a in Activity<A>.activities where a.id != activity?.id {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
#endif
