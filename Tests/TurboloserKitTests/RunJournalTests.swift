import Foundation
import XCTest
@testable import TurboloserKit

final class RunJournalTests: XCTestCase {
    struct Meta: Codable, Equatable { var id: String; var start: Date; var vehicle: String }
    struct Fix: Codable, Equatable { var t: Double; var lat: Double; var lon: Double; var v: Double? }

    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func fixes(_ n: Int) -> [Fix] {
        (0..<n).map { Fix(t: Double($0), lat: 51 + Double($0) * 1e-5, lon: -1, v: $0 % 2 == 0 ? 20 : nil) }
    }

    func testNothingPendingAtFirst() {
        XCTAssertNil(RunJournal(directory: dir).pending())
    }

    func testRunSurvivesWithoutClose() throws {
        let meta = Meta(id: "a1", start: Date(timeIntervalSince1970: 1_800_000_000), vehicle: "Golf R")
        let j = RunJournal(directory: dir, flushEvery: 4)
        try j.begin(meta)
        let rows = fixes(10)
        for r in rows { j.append(r) }
        // A new launch: a fresh journal on the same folder, the old one never closed (a crash).
        let p = try XCTUnwrap(RunJournal(directory: dir).pending())
        XCTAssertEqual(p.meta(as: Meta.self), meta)
        XCTAssertEqual(p.records(as: Fix.self), rows)
        XCTAssertEqual(p.lines.count, 10)
    }

    func testTornLastLineIsDropped() throws {
        let j = RunJournal(directory: dir)
        try j.begin(Meta(id: "a2", start: Date(), vehicle: ""))
        j.append(fixes(3))
        j.close()
        // What a crash in the middle of a write leaves.
        let h = try FileHandle(forWritingTo: j.linesURL)
        _ = try h.seekToEnd()
        try h.write(contentsOf: Data("{\"t\":3,\"lat\":51.0".utf8))
        try h.close()
        let p = try XCTUnwrap(j.pending())
        XCTAssertEqual(p.records(as: Fix.self), fixes(3))
    }

    func testResumeAppendsOnAFreshLine() throws {
        let j = RunJournal(directory: dir)
        try j.begin(metaObject: ["id": "rb", "source": "racebox"])
        j.append(objects: [["t": 1.0, "lat": 1.0, "lon": 2.0]])
        j.close()
        let h = try FileHandle(forWritingTo: j.linesURL)
        _ = try h.seekToEnd()
        try h.write(contentsOf: Data("{\"t\":2,".utf8))
        try h.close()

        let k = RunJournal(directory: dir)
        XCTAssertTrue(k.resume())
        XCTAssertTrue(k.isOpen)
        k.append(objects: [["t": 3.0, "lat": 1.0, "lon": 2.0]])
        k.flush()
        let p = try XCTUnwrap(k.pending())
        XCTAssertEqual(p.metaObject?["source"] as? String, "racebox")
        XCTAssertEqual(p.objects.compactMap { $0["t"] as? Double }, [1, 3])
    }

    func testResumeWithNothingOnDisk() {
        let j = RunJournal(directory: dir)
        XCTAssertFalse(j.resume())
        XCTAssertFalse(j.isOpen)
        j.append(fixes(2))   // ignored, no run
        XCTAssertNil(j.pending())
    }

    func testBeginReplacesAndDiscardRemoves() throws {
        let j = RunJournal(directory: dir)
        try j.begin(Meta(id: "old", start: Date(), vehicle: ""))
        j.append(fixes(5))
        try j.begin(Meta(id: "new", start: Date(), vehicle: ""))
        j.append(fixes(2))
        let p = try XCTUnwrap(j.pending())
        XCTAssertEqual(p.meta(as: Meta.self)?.id, "new")
        XCTAssertEqual(p.lines.count, 2)
        j.discard()
        XCTAssertFalse(j.isOpen)
        XCTAssertNil(j.pending())
        j.append(fixes(1))
        XCTAssertNil(j.pending())
    }

    func testUpdateMetaKeepsLines() throws {
        let j = RunJournal(directory: dir)
        try j.begin(Meta(id: "m", start: Date(timeIntervalSince1970: 0), vehicle: ""))
        j.append(fixes(3))
        j.updateMeta(Meta(id: "m", start: Date(timeIntervalSince1970: 0), vehicle: "Golf R"))
        let p = try XCTUnwrap(j.pending())
        XCTAssertEqual(p.meta(as: Meta.self)?.vehicle, "Golf R")
        XCTAssertEqual(j.storedMeta(as: Meta.self)?.vehicle, "Golf R")
        XCTAssertEqual(p.lines.count, 3)
    }

    func testAppendFromManyThreads() throws {
        let j = RunJournal(directory: dir, flushEvery: 7)
        try j.begin(metaObject: ["id": "threads"])
        DispatchQueue.concurrentPerform(iterations: 8) { k in
            for i in 0..<250 { j.append(Fix(t: Double(k * 1000 + i), lat: 0, lon: 0, v: nil)) }
        }
        j.close()
        let rows = try XCTUnwrap(j.pending()).records(as: Fix.self)
        XCTAssertEqual(rows.count, 2000)
        XCTAssertEqual(Set(rows.map(\.t)).count, 2000)
    }
}

final class LocationStartTests: XCTestCase {
    func testRules() {
        // On screen: anything but off can start (iOS asks for While Using then).
        XCTAssertEqual(LocationStart.check(.notDetermined, appActive: true), .ok)
        XCTAssertEqual(LocationStart.check(.whenInUse, appActive: true), .ok)
        XCTAssertEqual(LocationStart.check(.always, appActive: true), .ok)
        // Locked: only Always.
        XCTAssertEqual(LocationStart.check(.always, appActive: false), .ok)
        XCTAssertEqual(LocationStart.check(.whenInUse, appActive: false), .needsForeground)
        XCTAssertEqual(LocationStart.check(.notDetermined, appActive: false), .needsForeground)
        // Off: Settings only, on screen or not.
        XCTAssertEqual(LocationStart.check(.denied, appActive: true), .denied)
        XCTAssertEqual(LocationStart.check(.restricted, appActive: false), .denied)
        // A Bluetooth GPS needs no location permission.
        for a in LocationAccess.allCases {
            XCTAssertEqual(LocationStart.check(a, appActive: false, needsPhoneGPS: false), .ok)
        }
    }

    func testNamesMatchDragonDrivePage() {
        XCTAssertEqual(LocationAccess.allCases.map(\.name), ["prompt", "whenInUse", "always", "denied", "restricted"])
    }
}
