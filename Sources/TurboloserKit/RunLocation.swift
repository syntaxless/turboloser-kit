#if os(iOS) && canImport(CoreLocation)
import CoreLocation
import UIKit

extension LocationAccess {
    public init(_ status: CLAuthorizationStatus) {
        switch status {
        case .authorizedAlways: self = .always
        case .authorizedWhenInUse: self = .whenInUse
        case .denied: self = .denied
        case .restricted: self = .restricted
        case .notDetermined: self = .notDetermined
        @unknown default: self = .notDetermined
        }
    }

    /// The app's permission right now (reading it needs no prompt and no running manager).
    public static var current: LocationAccess { LocationAccess(CLLocationManager().authorizationStatus) }
}

/// The iPhone's GPS for recording a run, set up the same way in every app: best accuracy for driving, never paused by
/// iOS, the blue location pill while it runs off screen, and on iOS 17 and later a CLBackgroundActivitySession for the
/// length of the run, which tells iOS the app is doing a user-started background activity so it is less likely to be
/// suspended or ended mid-run.
///
/// Use it from the main thread: CoreLocation calls back on the thread that made the manager, and the callbacks
/// (`onLocations`, `onAccess`) come on that thread too.
///
/// Two ways to use it:
/// - Dragon Drive: `beginRun()` when a drive starts, `endRun(keepUpdating: false)` when it ends.
/// - Dyno Logger: `start()` at launch so the fix is warm for the first run (on screen only), then `beginRun()` and
///   `endRun(keepUpdating: true)` around each run.
public final class RunLocation: NSObject, CLLocationManagerDelegate {
    public let manager = CLLocationManager()

    /// New fixes, unfiltered (a fix with a negative horizontalAccuracy is invalid; the app decides what to keep).
    public var onLocations: (([CLLocation]) -> Void)?
    /// The permission changed (also called once iOS answers a prompt).
    public var onAccess: ((LocationAccess) -> Void)?
    /// A real error (the transient `locationUnknown` is left out).
    public var onError: ((Error) -> Void)?

    /// Location updates are on.
    public private(set) var isUpdating = false
    /// Between `beginRun()` and `endRun()`: updates continue off screen.
    public private(set) var isRunning = false

    private var session: AnyObject?          // CLBackgroundActivitySession on iOS 17+
    private var alwaysWaiters: [(LocationAccess) -> Void] = []

    public override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
    }

    public var access: LocationAccess { LocationAccess(manager.authorizationStatus) }
    public var precise: Bool { manager.accuracyAuthorization == .fullAccuracy }
    public var appActive: Bool { UIApplication.shared.applicationState == .active }

    /// Can a run that needs the iPhone's GPS start from where the app is now (on screen, or locked with Always)?
    public func canStartHere() -> Bool { access.canStart(appActive: appActive) }

    /// The shared start rule (see `LocationStart`).
    public func startCheck(needsPhoneGPS: Bool = true) -> LocationStart {
        LocationStart.check(access, appActive: appActive, needsPhoneGPS: needsPhoneGPS)
    }

    /// Turns updates on, asking for While Using the first time. Off screen they stop unless a run is going.
    public func start() {
        if access == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
        isUpdating = true
    }

    /// A run started: updates on, and kept coming off screen until `endRun`.
    public func beginRun() {
        isRunning = true
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        if #available(iOS 17.0, *), session == nil { session = CLBackgroundActivitySession() }
        start()
    }

    /// The run ended. `keepUpdating`: leave updates on for the screen (they stop by themselves off screen).
    public func endRun(keepUpdating: Bool = false) {
        isRunning = false
        if #available(iOS 17.0, *) { (session as? CLBackgroundActivitySession)?.invalidate() }
        session = nil
        manager.allowsBackgroundLocationUpdates = false
        if !keepUpdating { stop() }
    }

    /// Updates off (and the run, if one was going).
    public func stop() {
        if isRunning { endRun(keepUpdating: true) }
        manager.stopUpdatingLocation()
        isUpdating = false
    }

    /// Asks for Always, which a start with the phone locked needs. iOS shows its prompt only once, and only on screen;
    /// when it has already asked, nothing comes back, so after 2.5 s `done` gets the permission as it is.
    public func requestAlways(_ done: @escaping (LocationAccess) -> Void) {
        let a = access
        if a == .always || a.isOff { done(a); return }
        alwaysWaiters.append(done)
        manager.requestAlwaysAuthorization()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.answerAlways(prompted: false) }
    }

    private func answerAlways(prompted: Bool) {
        if alwaysWaiters.isEmpty { return }
        let a = access
        if !prompted && a == .notDetermined { return }
        let w = alwaysWaiters
        alwaysWaiters = []
        for f in w { f(a) }
    }

    // MARK: CLLocationManagerDelegate

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        onLocations?(locations)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let e = error as? CLError, e.code == .locationUnknown { return }
        onError?(error)
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let a = access
        if a != .notDetermined { answerAlways(prompted: true) }
        // A permission granted mid-run (the first prompt, or Settings): carry on.
        if isUpdating && (a == .always || a == .whenInUse) { manager.startUpdatingLocation() }
        onAccess?(a)
    }
}
#endif
