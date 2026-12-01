import Foundation

/// The app's location permission, as the start rules see it. A mirror of CLAuthorizationStatus that builds on Linux,
/// so the rules can be tested there.
public enum LocationAccess: String, Sendable, CaseIterable {
    case notDetermined, whenInUse, always, denied, restricted

    /// The short names Dragon Drive's page already uses ("prompt", "whenInUse", "always", "denied", "restricted").
    public var name: String {
        switch self {
        case .notDetermined: return "prompt"
        case .whenInUse: return "whenInUse"
        case .always: return "always"
        case .denied: return "denied"
        case .restricted: return "restricted"
        }
    }

    public var isOff: Bool { self == .denied || self == .restricted }

    /// Can the app start the iPhone's GPS from where it is now? iOS lets an app with While Using permission start
    /// location only while it is on screen, so a start with the phone locked (Siri, CarPlay) needs Always. Not yet
    /// asked counts as on screen only, because iOS asks only then.
    public func canStart(appActive: Bool) -> Bool {
        switch self {
        case .always: return true
        case .whenInUse, .notDetermined: return appActive
        case .denied, .restricted: return false
        }
    }
}

/// Whether a run that wants the iPhone's GPS can start now, the same rule in both apps. Each app says it in its own
/// words (Siri dialog, car screen notice).
public enum LocationStart: Equatable, Sendable {
    /// Start it.
    case ok
    /// Location is off for the app: only Settings can change that.
    case denied
    /// Started off screen with While Using: open the app to start (Siri: needsToContinueInForeground).
    case needsForeground

    /// `needsPhoneGPS` is false when the run has another position source (a RaceBox or other Bluetooth GPS), which
    /// needs no location permission at all.
    public static func check(_ access: LocationAccess, appActive: Bool, needsPhoneGPS: Bool = true) -> LocationStart {
        if !needsPhoneGPS { return .ok }
        if access.isOff { return .denied }
        return access.canStart(appActive: appActive) ? .ok : .needsForeground
    }
}
