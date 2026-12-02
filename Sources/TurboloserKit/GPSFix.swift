import Foundation

/// One position from a Bluetooth GPS (a RaceBox or an NMEA receiver). Each app turns it into its own point type
/// (Dyno Logger's TrackPoint, Dragon Drive's DriveFix).
public struct GPSFix: Equatable, Sendable {
    /// UTC time of the fix, from the receiver (not the phone's clock).
    public var time: Date
    public var latitude: Double
    public var longitude: Double
    /// Metres above mean sea level. Nil without a 3D fix.
    public var altitude: Double?
    /// Metres per second over the ground.
    public var speed: Double?
    /// Degrees from true north.
    public var course: Double?
    public var satellites: Int?
    /// HDOP from NMEA; PDOP from a RaceBox (the closest thing its message has).
    public var dop: Double?
    /// Horizontal accuracy estimate, metres, when the receiver sends one (RaceBox).
    public var accuracy: Double?

    public init(time: Date, latitude: Double, longitude: Double, altitude: Double? = nil, speed: Double? = nil,
                course: Double? = nil, satellites: Int? = nil, dop: Double? = nil, accuracy: Double? = nil) {
        self.time = time
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.speed = speed
        self.course = course
        self.satellites = satellites
        self.dop = dop
        self.accuracy = accuracy
    }
}
