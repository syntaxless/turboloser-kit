import Foundation
import XCTest
@testable import TurboloserKit

final class DriveStatsTests: XCTestCase {
    private var points: [DrivePoint] {
        DriveSample.pts.map { a in
            DrivePoint(latitude: a[0]!, longitude: a[1]!, time: a[2]!, speed: a[3]!, altitude: a[4], gLong: a[5], gLat: a[6], gTotal: a[7])
        }
    }

    private func close(_ x: Double?, _ y: Double?, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let x = x, let y = y else { return XCTAssertEqual(x == nil, y == nil, what, file: file, line: line) }
        XCTAssertEqual(x, y, accuracy: 1e-6 * Swift.max(1, abs(y)), what, file: file, line: line)
    }

    /// The same numbers as Dragon Drive's analyze() on the contract sample, timed runs included.
    func testMatchesDragonDrive() throws {
        let want = try JSONDecoder().decode(DriveStats.self, from: Data(DriveSample.stats.utf8))
        let got = DriveStats(points)
        for (k, a, b) in [("dist", got.dist, want.dist), ("dur", got.dur, want.dur), ("moving", got.moving, want.moving),
                          ("avg", got.avg, want.avg), ("max", got.max, want.max), ("up", got.up, want.up), ("down", got.down, want.down),
                          ("gAcc", got.gAcc, want.gAcc), ("gBrk", got.gBrk, want.gBrk), ("gLat", got.gLat, want.gLat),
                          ("gTot", got.gTot, want.gTot), ("hz", got.hz, want.hz)] {
            close(a, b, k)
        }
        close(got.altMin, want.altMin, "altMin")
        close(got.altMax, want.altMax, "altMax")
        XCTAssertEqual(got.gSensor, want.gSensor)
        XCTAssertEqual(Set(got.runs.keys), Set(want.runs.keys))
        XCTAssertEqual(want.runs.count, 5, "the sample has every kind of timed run")
        for (k, w) in want.runs {
            let g = try XCTUnwrap(got.runs[k], k)
            close(g.t, w.t, k + ".t")
            close(g.trap, w.trap, k + ".trap")
            close(g.at, w.at, k + ".at")
            XCTAssertEqual(g.all.count, w.all.count, k)
        }
        XCTAssertEqual(DriveStats.thin(points).count, DriveSample.thinCount)
        XCTAssertEqual(DriveStats.thin(points).map(\.time), DriveSample.thinT, "the same points as Dragon Drive's thin(), every one around the launch")
    }

    /// Encodes with Dragon Drive's keys, nulls included, so it can be stored as a drive's stats.
    func testEncodesDragonDriveKeys() throws {
        let s = DriveStats([DrivePoint(latitude: 40, longitude: -105, time: 0, speed: 0),
                            DrivePoint(latitude: 40.001, longitude: -105, time: 10000, speed: 11)])
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        XCTAssertEqual(Set(o.keys), ["dist", "dur", "moving", "avg", "max", "up", "down", "altMin", "altMax", "gAcc", "gBrk",
                                     "gLat", "gTot", "gSensor", "hz", "runs"])
        XCTAssertTrue(o["altMin"] is NSNull)
        XCTAssertEqual(s.dist, 111.19, accuracy: 0.01, "one thousandth of a degree north")
    }

    func testTextAndSpeedFill() {
        let s = DriveStats(points)
        XCTAssertEqual(DriveStats.distanceText(s.dist), "2.4 mi")
        XCTAssertTrue(s.runsText().hasPrefix("0-60 MPH 4.3 s · 1/4 MILE 11.7 s @ "), s.runsText())
        let p = [DrivePoint(latitude: 40, longitude: -105, time: 0, speed: 0),
                 DrivePoint(latitude: 40.0001, longitude: -105, time: 1000, speed: 0),
                 DrivePoint(latitude: 40.0002, longitude: -105, time: 2000, speed: 7)]
        let f = DriveStats.fillSpeeds(p, given: [false, false, true])
        XCTAssertEqual(f[1].speed, 11.12, accuracy: 0.01, "from the neighbours")
        XCTAssertEqual(f[2].speed, 7)
    }
}
