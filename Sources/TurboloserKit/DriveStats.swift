import Foundation

/// One point of a drive in Dragon Drive's format: `[lat, lon, t ms, speed m/s, altitude m|null, gLong|null, gLat|null,
/// gTotal|null]`. g values come from a device that measures them (RaceBox accelerometer, phone motion); without them the
/// stats work g out from GPS.
public struct DrivePoint: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    /// Milliseconds since 1970.
    public var time: Double
    /// Metres per second over the ground.
    public var speed: Double
    public var altitude: Double?
    public var gLong: Double?
    public var gLat: Double?
    public var gTotal: Double?

    public init(latitude: Double, longitude: Double, time: Double, speed: Double, altitude: Double? = nil,
                gLong: Double? = nil, gLat: Double? = nil, gTotal: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.time = time
        self.speed = speed
        self.altitude = altitude
        self.gLong = gLong
        self.gLat = gLat
        self.gTotal = gTotal
    }

    /// Dragon Drive's array form, rounded the way its `compact()` does (6 decimals for position, 2 for speed and g,
    /// 1 for altitude, whole milliseconds).
    public var array: [Double?] {
        func r(_ x: Double, _ d: Double) -> Double { (x * d).rounded() / d }
        return [r(latitude, 1e6), r(longitude, 1e6), time.rounded(), r(speed, 100), altitude.map { r($0, 10) },
                gLong.map { r($0, 100) }, gLat.map { r($0, 100) }, gTotal.map { r($0, 100) }]
    }
}

/// What Dragon Drive's `analyze()` gives for a drive (app.html), so a run recorded anywhere has the same numbers: distance,
/// time moving, average and top speed, climb, g, and the timed runs (0-60 MPH, 60-130 MPH, 60 ft, 1/8 and 1/4 mile).
/// Encodes to the same JSON keys, so it can be stored as a Dragon Drive drive's `stats` as is. It is a copy of that
/// JavaScript, kept equal by one sample both sides are tested against (dragon-drive `contract/drive-stats.sample.json`):
/// change both together.
public struct DriveStats: Codable, Equatable, Sendable {
    /// Metres.
    public var dist: Double
    /// Seconds from first point to last.
    public var dur: Double
    /// Seconds spent above 1 m/s.
    public var moving: Double
    /// Metres per second over the time moving.
    public var avg: Double
    /// Top speed, m/s.
    public var max: Double
    /// Climb and descent in metres, counted in steps over 2 m so GPS altitude jitter does not add up.
    public var up: Double
    public var down: Double
    public var altMin: Double?
    public var altMax: Double?
    public var gAcc: Double
    public var gBrk: Double
    public var gLat: Double
    public var gTot: Double
    /// True when the g came from a device's sensor, not from GPS.
    public var gSensor: Bool
    /// Points per second.
    public var hz: Double
    /// Keyed by `TimedRun.Kind.rawValue`; a kind that never happened is absent.
    public var runs: [String: Best]

    public struct Attempt: Codable, Equatable, Sendable {
        /// Seconds.
        public var t: Double
        /// Speed at the line, m/s (distance runs only).
        public var trap: Double?
        /// Seconds into the drive the attempt started.
        public var at: Double
    }

    /// The quickest attempt, and every attempt.
    public struct Best: Codable, Equatable, Sendable {
        public var t: Double
        public var trap: Double?
        public var at: Double
        public var all: [Attempt]
    }

    public enum Run: String, CaseIterable, Sendable {
        case zeroTo60 = "z60", sixtyTo130 = "s60_130", sixtyFeet = "ft60", eighth = "eighth", quarter = "quarter"

        /// "0-60 MPH", as the logger shows it (Dragon Drive writes "0–60 mph").
        public var label: String {
            switch self {
            case .zeroTo60: return "0-60 MPH"
            case .sixtyTo130: return "60-130 MPH"
            case .sixtyFeet: return "60 FT"
            case .eighth: return "1/8 MILE"
            case .quarter: return "1/4 MILE"
            }
        }
    }

    public func best(_ r: Run) -> Best? { runs[r.rawValue] }

    // MARK: - analyze()

    public static let earthRadius = 6_371_000.0
    static let g = 9.80665, mph = 0.44704, ft = 0.3048

    /// Great-circle distance in metres (Dragon Drive's `hav`).
    public static func distance(_ aLat: Double, _ aLon: Double, _ bLat: Double, _ bLon: Double) -> Double {
        let dLat = rad(bLat - aLat), dLon = rad(bLon - aLon)
        let x = pow(sin(dLat / 2), 2) + cos(rad(aLat)) * cos(rad(bLat)) * pow(sin(dLon / 2), 2)
        return 2 * earthRadius * asin(sqrt(x))
    }

    static func distance(_ a: DrivePoint, _ b: DrivePoint) -> Double {
        distance(a.latitude, a.longitude, b.latitude, b.longitude)
    }

    static func rad(_ d: Double) -> Double { d * Double.pi / 180 }

    static func bearing(_ a: DrivePoint, _ b: DrivePoint) -> Double {
        let y = sin(rad(b.longitude - a.longitude)) * cos(rad(b.latitude))
        let x = cos(rad(a.latitude)) * sin(rad(b.latitude)) - sin(rad(a.latitude)) * cos(rad(b.latitude)) * cos(rad(b.longitude - a.longitude))
        return atan2(y, x) * 180 / Double.pi
    }

    /// The stats for a drive's full-rate points (before `thin`). `timedRuns: false` leaves the runs out.
    public init(_ pts: [DrivePoint], timedRuns full: Bool = true) {
        var dist = 0.0, moving = 0.0, top = 0.0, up = 0.0, down = 0.0
        var altMin = Double.infinity, altMax = -Double.infinity
        var lastAlt: Double?
        var gAcc = 0.0, gBrk = 0.0, gLat = 0.0, gTot = 0.0, sensor = false, dir = false, qAcc = 0.0, qBrk = 0.0, qLat = 0.0
        let n = pts.count
        let sp: [Double] = (0..<n).map { i in (pts[Swift.max(0, i - 1)].speed + pts[i].speed + pts[Swift.min(n - 1, i + 1)].speed) / 3 }
        for i in 0..<n {
            let p = pts[i]
            if let al = p.altitude {
                altMin = Swift.min(altMin, al)
                altMax = Swift.max(altMax, al)
                if let l = lastAlt {
                    if al - l > 2 { up += al - l; lastAlt = al } else if l - al > 2 { down += l - al; lastAlt = al }
                } else { lastAlt = al }
            }
            top = Swift.max(top, p.speed)
            if p.gLong != nil || p.gTotal != nil {
                sensor = true
                if let gl = p.gLong { dir = true; gAcc = Swift.max(gAcc, gl); gBrk = Swift.max(gBrk, -gl) }
                if let gs = p.gLat { dir = true; gLat = Swift.max(gLat, abs(gs)) }
                gTot = Swift.max(gTot, p.gTotal ?? hypot(p.gLong ?? 0, p.gLat ?? 0))
            }
            if i == 0 { continue }
            let a = pts[i - 1], d = Self.distance(a, p), dt = (p.time - a.time) / 1000
            dist += d
            if dt > 0 && d / dt > 1 { moving += dt }
            if !dir && dt > 0 && dt < 5 {
                let lo = (sp[i] - sp[i - 1]) / dt / Self.g
                var la = 0.0
                if i > 1 && p.speed > 5 {
                    let h1 = Self.bearing(pts[i - 2], a), h2 = Self.bearing(a, p)
                    var dh = h2 - h1
                    dh = (dh + 540).truncatingRemainder(dividingBy: 360) - 180
                    la = abs(Self.rad(dh) / dt * p.speed) / Self.g
                }
                if abs(lo) < 1.6 { qAcc = Swift.max(qAcc, lo); qBrk = Swift.max(qBrk, -lo) }
                if la < 1.3 { qLat = Swift.max(qLat, la) }
            }
        }
        if !dir { gAcc = qAcc; gBrk = qBrk; gLat = qLat }
        if !sensor { gTot = Swift.max(gAcc, gBrk, gLat) }
        let dur = n > 1 ? (pts[n - 1].time - pts[0].time) / 1000 : 0
        self.dist = dist
        self.dur = dur
        self.moving = moving
        self.avg = moving != 0 ? dist / moving : 0
        self.max = top
        self.up = up
        self.down = down
        self.altMin = altMin.isFinite ? altMin : nil
        self.altMax = altMax.isFinite ? altMax : nil
        self.gAcc = gAcc
        self.gBrk = gBrk
        self.gLat = gLat
        self.gTot = gTot
        self.gSensor = sensor
        self.hz = dur > 0 ? (Double(n - 1) / dur * 10).rounded() / 10 : 0
        self.runs = full ? Self.timedRuns(pts) : [:]
    }

    /// Dragon Drive's `timedRuns()`: standing starts from below 0.5 m/s (0-60, 60 ft, 1/8, 1/4 mile, no rollout) and rolling
    /// 60-130 pulls, every attempt kept and the quickest as the headline.
    public static func timedRuns(_ pts: [DrivePoint]) -> [String: Best] {
        var out: [String: Best] = [:]
        let n = pts.count
        if n < 3 { return out }
        let tStart = pts[0].time
        func best(_ k: Run, _ t: Double, _ trap: Double?, _ t0: Double) {
            let v = Attempt(t: t, trap: trap, at: Swift.max(0, (t0 - tStart) / 1000))
            var all = out[k.rawValue]?.all ?? []
            all.append(v)
            var b = all[0]
            for y in all.dropFirst() where y.t < b.t { b = y }
            out[k.rawValue] = Best(t: b.t, trap: b.trap, at: b.at, all: all)
        }
        func lerp(_ a: Double, _ b: Double, _ f: Double) -> Double { a + (b - a) * f }
        func or1(_ x: Double) -> Double { x == 0 || x.isNaN ? 1 : x }
        var cd = [0.0]
        for i in 1..<n {
            cd.append(cd[i - 1] + (pts[i - 1].speed + pts[i].speed) / 2 * Swift.max(0, (pts[i].time - pts[i - 1].time) / 1000))
        }
        let still = 0.5, v60 = 60 * mph, v130 = 130 * mph
        let dists: [(Run, Double)] = [(.sixtyFeet, 60 * ft), (.eighth, 660 * ft), (.quarter, 1320 * ft)]
        for i in 1..<n {
            let v0 = pts[i - 1].speed, v1 = pts[i].speed
            if v0 <= still && v1 > still {
                let f = (still - v0) / or1(v1 - v0)
                let t0 = lerp(pts[i - 1].time, pts[i].time, f), d0 = lerp(cd[i - 1], cd[i], f)
                var need: Set<Run> = [.zeroTo60, .sixtyFeet, .eighth, .quarter]
                for j in i..<n {
                    let a = pts[j - 1], b = pts[j]
                    if b.speed <= still { break }
                    if need.contains(.zeroTo60) && a.speed < v60 && b.speed >= v60 {
                        let g = (v60 - a.speed) / (b.speed - a.speed)
                        best(.zeroTo60, (lerp(a.time, b.time, g) - t0) / 1000, nil, t0)
                        need.remove(.zeroTo60)
                    }
                    for (r, d) in dists where need.contains(r) {
                        if cd[j - 1] - d0 < d && cd[j] - d0 >= d {
                            let g = (d - (cd[j - 1] - d0)) / or1(cd[j] - cd[j - 1])
                            best(r, (lerp(a.time, b.time, g) - t0) / 1000, lerp(a.speed, b.speed, g), t0)
                            need.remove(r)
                        }
                    }
                    if need.isEmpty { break }
                }
            }
            if v0 < v60 && v1 >= v60 {
                let f = (v60 - v0) / (v1 - v0)
                let t0 = lerp(pts[i - 1].time, pts[i].time, f)
                var j = i + 1
                while j < n {
                    let a = pts[j - 1], b = pts[j]
                    if b.speed < v60 { break }
                    if a.speed < v130 && b.speed >= v130 {
                        let g = (v130 - a.speed) / (b.speed - a.speed)
                        best(.sixtyTo130, (lerp(a.time, b.time, g) - t0) / 1000, nil, t0)
                        break
                    }
                    j += 1
                }
            }
        }
        return out
    }

    /// Dragon Drive's `thin()`: the lighter copy of a drive kept for maps and charts (a point every 8 m or 3 s, and wherever
    /// the car stops or moves off), with up to 10 points a second from 2 s before to 2 s after a hard acceleration (speed
    /// rising 1.5 m/s per second or more over 2 s), so the Virtual Dyno has the detail a pull needs. Work the stats out
    /// before thinning.
    public static func thin(_ pts: [DrivePoint]) -> [DrivePoint] {
        if pts.count < 3 { return pts }
        let win = hardWindows(pts)
        var w = 0
        var out = [pts[0]]
        for p in pts.dropFirst().dropLast() {
            let l = out[out.count - 1]
            while w < win.count && win[w].1 < p.time { w += 1 }
            let hard = w < win.count && win[w].0 <= p.time
            if (hard && p.time - l.time >= thinGap) || distance(l, p) >= 8 || p.time - l.time >= 3000
                || (l.speed <= 0.5) != (p.speed <= 0.5) { out.append(p) }
        }
        out.append(pts[pts.count - 1])
        return out
    }

    static let thinRise = 1.5, thinSpan = 2000.0, thinPad = 2000.0, thinGap = 100.0

    /// Times (ms) around hard accelerations, merged: Dragon Drive's `hardWindows()`.
    static func hardWindows(_ pts: [DrivePoint]) -> [(Double, Double)] {
        let n = pts.count
        var win: [(Double, Double)] = []
        var j = 0
        for i in 0..<n {
            if j < i { j = i }
            while j < n - 1 && pts[j].time - pts[i].time < thinSpan { j += 1 }
            let dt = pts[j].time - pts[i].time
            if dt >= thinSpan && (pts[j].speed - pts[i].speed) / (dt / 1000) >= thinRise {
                let a = pts[i].time - thinPad, b = pts[j].time + thinPad
                if let l = win.last, a <= l.1 { win[win.count - 1].1 = Swift.max(l.1, b) } else { win.append((a, b)) }
            }
        }
        return win
    }

    /// Fills speeds a source did not give (iPhone GPS reports -1 when it has none) from the distance to the neighbouring
    /// points, so the stats can use the track. Speeds that are there are kept.
    public static func fillSpeeds(_ pts: [DrivePoint], given: [Bool]) -> [DrivePoint] {
        var out = pts
        let n = pts.count
        for i in 0..<n where !(i < given.count && given[i]) {
            let a = pts[Swift.max(0, i - 1)], b = pts[Swift.min(n - 1, i + 1)], dt = (b.time - a.time) / 1000
            out[i].speed = dt > 0 ? distance(a, b) / dt : 0
        }
        return out
    }

    // Dragon Drive writes altMin/altMax as null when a drive has no altitude.
    enum CodingKeys: String, CodingKey { case dist, dur, moving, avg, max, up, down, altMin, altMax, gAcc, gBrk, gLat, gTot, gSensor, hz, runs }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dist, forKey: .dist)
        try c.encode(dur, forKey: .dur)
        try c.encode(moving, forKey: .moving)
        try c.encode(avg, forKey: .avg)
        try c.encode(max, forKey: .max)
        try c.encode(up, forKey: .up)
        try c.encode(down, forKey: .down)
        try c.encode(altMin, forKey: .altMin)
        try c.encode(altMax, forKey: .altMax)
        try c.encode(gAcc, forKey: .gAcc)
        try c.encode(gBrk, forKey: .gBrk)
        try c.encode(gLat, forKey: .gLat)
        try c.encode(gTot, forKey: .gTot)
        try c.encode(gSensor, forKey: .gSensor)
        try c.encode(hz, forKey: .hz)
        try c.encode(runs, forKey: .runs)
    }
}

extension DriveStats {
    /// "2.4 mi", "0.3 mi" (miles, one decimal), or kilometres.
    public static func distanceText(_ metres: Double, km: Bool = false) -> String {
        String(format: "%.1f %@", metres / (km ? 1000 : 1609.344), km ? "km" : "mi")
    }

    /// The headline timed runs, quickest first in the order a driver reads them: "0-60 MPH 4.3 s · 1/4 MILE 11.7 s @ 142 MPH".
    public func runsText(_ kinds: [Run] = [.zeroTo60, .quarter, .sixtyTo130], separator: String = " · ") -> String {
        kinds.compactMap { k in
            guard let b = best(k) else { return nil }
            var s = k.label + " " + String(format: "%.1f s", b.t)
            if let tr = b.trap, k == .eighth || k == .quarter { s += String(format: " @ %.0f MPH", tr / Self.mph) }
            return s
        }.joined(separator: separator)
    }
}
