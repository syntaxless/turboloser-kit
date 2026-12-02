import Foundation
import XCTest
@testable import TurboloserKit

final class NMEATests: XCTestCase {
    func testRMCWithGGA() {
        var n = NMEAAssembler()
        let text = "$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n"
            + "$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*6A\r\n"
        let half = text.index(text.startIndex, offsetBy: 40)
        XCTAssertTrue(n.feed(Data(text[..<half].utf8)).isEmpty)
        let pts = n.feed(Data(text[half...].utf8))
        XCTAssertEqual(pts.count, 1)
        guard let p = pts.first else { return }
        XCTAssertEqual(p.latitude, 48.1173, accuracy: 1e-6)
        XCTAssertEqual(p.longitude, 11.516666, accuracy: 1e-5)
        XCTAssertEqual(p.speed!, 22.4 * 1852 / 3600, accuracy: 1e-9)
        XCTAssertEqual(p.course!, 84.4, accuracy: 1e-9)
        XCTAssertEqual(p.altitude, 545.4)
        XCTAssertEqual(p.satellites, 8)
        XCTAssertEqual(p.dop, 0.9)
    }

    func testBadChecksumIgnored() {
        var n = NMEAAssembler()
        XCTAssertTrue(n.feed(Data("$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*00\n".utf8)).isEmpty)
    }

    func testVoidFixIgnored() {
        var n = NMEAAssembler()
        let body = "GPRMC,123519,V,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W"
        let sum = body.utf8.reduce(UInt8(0), ^)
        XCTAssertTrue(n.feed(Data("$\(body)*\(String(format: "%02X", sum))\n".utf8)).isEmpty)
    }
}

final class RaceBoxTests: XCTestCase {
    static func packet(fix: UInt8 = 3, valid: UInt8 = 1) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 80)
        func put(_ v: Int, at o: Int, bytes: Int) { for i in 0..<bytes { p[o + i] = UInt8((v >> (8 * i)) & 0xFF) } }
        put(2026, at: 4, bytes: 2)
        p[6] = 10; p[7] = 10; p[8] = 17; p[9] = 5; p[10] = 3
        put(125_000_000, at: 16, bytes: 4)
        p[20] = fix; p[21] = valid; p[23] = 12
        put(-1_049_902_510, at: 24, bytes: 4)
        put(397_392_358, at: 28, bytes: 4)
        put(1_609_300, at: 36, bytes: 4)
        put(1_500, at: 40, bytes: 4)
        put(26_822, at: 48, bytes: 4)
        put(9_250_000, at: 52, bytes: 4)
        put(-1000, at: 68, bytes: 2)
        put(250, at: 70, bytes: 2)
        p[67] = 87
        var packet: [UInt8] = [0xB5, 0x62, 0xFF, 0x01, 80, 0] + p
        var a: UInt8 = 0, b: UInt8 = 0
        for x in packet[2...] { a = a &+ x; b = b &+ a }
        packet += [a, b]
        return packet
    }

    func testDataMessageAcrossPackets() {
        let packet = Self.packet()
        var d = RaceBoxDecoder()
        XCTAssertTrue(d.feed(Data([0x00, 0x13] + packet[..<30])).isEmpty)
        let r = d.feed(Data(packet[30...]))
        XCTAssertEqual(r.count, 1)
        guard let m = r.first, let f = m.fix else { return XCTFail("no fix") }
        XCTAssertEqual(f.time, Date(timeIntervalSince1970: 1_791_651_903.125))
        XCTAssertEqual(f.latitude, 39.7392358, accuracy: 1e-9)
        XCTAssertEqual(f.longitude, -104.990251, accuracy: 1e-9)
        XCTAssertEqual(f.altitude!, 1609.3, accuracy: 1e-9)
        XCTAssertEqual(f.speed!, 26.822, accuracy: 1e-9)
        XCTAssertEqual(f.course!, 92.5, accuracy: 1e-9)
        XCTAssertEqual(f.accuracy!, 1.5, accuracy: 1e-9)
        XCTAssertEqual(m.gx, -1, accuracy: 1e-9)
        XCTAssertEqual(m.gy, 0.25, accuracy: 1e-9)
        XCTAssertEqual(m.batteryPercent, 87)
        XCTAssertEqual(m.satellites, 12)
    }

    func testNoFixStillGivesStatus() {
        var d = RaceBoxDecoder()
        let r = d.feed(Data(Self.packet(fix: 0, valid: 0)))
        XCTAssertEqual(r.count, 1)
        XCTAssertNil(r.first?.fix)
        XCTAssertEqual(r.first?.batteryPercent, 87)
    }

    func test2DFixHasNoAltitude() {
        var d = RaceBoxDecoder()
        XCTAssertNil(d.fixes(Data(Self.packet(fix: 2))).first?.altitude)
    }

    func testBadChecksumSkipped() {
        var p = Self.packet()
        p[p.count - 1] ^= 0xFF
        var d = RaceBoxDecoder()
        XCTAssertTrue(d.feed(Data(p + Self.packet())).count == 1)
    }
}

final class GoProBLETests: XCTestCase {
    func testCommands() {
        XCTAssertEqual(GoProBLE.shutter(true), [0x03, 0x01, 0x01, 0x01])
        XCTAssertEqual(GoProBLE.shutter(false), [0x03, 0x01, 0x01, 0x00])
        XCTAssertEqual(GoProBLE.command, "B5F90072-AA8D-11E3-9046-0002A5D5C51B")
        XCTAssertEqual(GoProBLE.request(for: GoProBLE.queryResponse.lowercased()), GoProBLE.query)
        XCTAssertEqual(GoProBLE.statusQuery, [0x06, 0x13, 8, 10, 70, 35, 6])
    }

    func testClockIsLocalWithZone() throws {
        let tz = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        // 2026-10-10 17:05:03 UTC = 10:05:03 PDT (UTC-7, daylight saving).
        let m = GoProBLE.clock(Date(timeIntervalSince1970: 1_791_651_903), timeZone: tz)
        XCTAssertEqual(m[0], [0x09, 0x0D, 0x07, 0x07, 0xEA, 10, 10, 10, 5, 3])
        XCTAssertEqual(m[1], [0x0C, 0x0F, 0x0A, 0x07, 0xEA, 10, 10, 10, 5, 3, 0xFE, 0x5C, 1])
    }

    func testAssemblerJoinsContinuations() {
        var a = GoProBLE.Assembler()
        // Extended 13-bit header: length 0x020 = 32 bytes, then a continuation packet.
        let body = (0..<32).map { UInt8($0) }
        XCTAssertNil(a.add(Data([0x20, 0x20] + body[0..<18])))
        XCTAssertEqual(a.add(Data([0x80] + body[18...])), Data(body))
        XCTAssertEqual(a.add(Data([0x02, 0x01, 0x00])), Data([0x01, 0x00]))
    }

    func testStatusesAndHardwareInfo() {
        let s = GoProBLE.statuses([8, 1, 0, 10, 1, 1, 70, 1, 64, 35, 4, 0, 0, 0x0E, 0x10])
        XCTAssertEqual(s[8], 0)
        XCTAssertEqual(s[10], 1)
        XCTAssertEqual(s[70], 64)
        XCTAssertEqual(s[35], 3600)
        func lv(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }
        let info = GoProBLE.hardwareInfo(lv("62") + lv("HERO12 Black") + lv("") + lv("H23.01.02.32.00"))
        XCTAssertEqual(info.model, "HERO12 Black")
        XCTAssertEqual(info.firmware, "H23.01.02.32.00")
    }
}

final class GoProCameraTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func cam(_ want: GoProCamera.Want) -> GoProCamera {
        let c = GoProCamera(id: UUID(), name: "GoPro 1234")
        c.saved = true
        c.begin(want)
        c.ready = true
        return c
    }

    private func status(_ c: GoProCamera, busy: Bool = false, encoding: Bool) {
        c.apply(statuses: [GoProBLE.Status.busy: busy ? 1 : 0, GoProBLE.Status.encoding: encoding ? 1 : 0])
    }

    func testNothingBeforeTheFirstStatus() {
        XCTAssertEqual(cam(.record).next(now: t0, sleepAfter: false), [])
    }

    func testRecordWaitsUntilNotBusyAndPacesTheShutter() {
        let c = cam(.record)
        status(c, busy: true, encoding: false)
        XCTAssertEqual(c.next(now: t0, sleepAfter: false), [])
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0, sleepAfter: false), [.shutter(true)])
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(2), sleepAfter: false), [], "not resent while pending")
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(5), sleepAfter: false), [.shutter(true)])
        status(c, encoding: true)
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(6), sleepAfter: false), [])
        XCTAssertEqual(c.state, .recording)
        XCTAssertTrue(c.sawRecording)
    }

    func testDropMidRunReconnectsAndStartsAgain() {
        let c = cam(.record)
        status(c, encoding: true)
        _ = c.next(now: t0, sleepAfter: false)
        XCTAssertTrue(c.lost(pairingLost: false), "a run keeps trying")
        XCTAssertEqual(c.state, .connecting)
        c.connected()
        c.ready = true
        status(c, encoding: false)          // it stopped while away
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(30), sleepAfter: false), [.shutter(true)])
    }

    func testOutOfDatePairingStopsTrying() {
        let c = cam(.check)
        XCTAssertFalse(c.lost(pairingLost: true))
        XCTAssertEqual(c.state, .error)
        XCTAssertEqual(c.want, .none)
        let r = cam(.record)
        XCTAssertFalse(r.lost(pairingLost: true))
        XCTAssertEqual(r.want, .record, "the run still wants it if the user re-pairs")
    }

    func testStopThenSleepThenFinish() {
        let c = cam(.record)
        status(c, encoding: true)
        _ = c.next(now: t0, sleepAfter: true)
        c.begin(.stop)
        XCTAssertEqual(c.next(now: t0, sleepAfter: true), [.shutter(false)])
        XCTAssertEqual(c.next(now: t0, sleepAfter: true), [], "waits for the stop to show")
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0, sleepAfter: true), [.sleep])
        XCTAssertEqual(c.next(now: t0, sleepAfter: true), [.finish])
        let d = cam(.stop)
        status(d, encoding: false)
        XCTAssertEqual(d.next(now: t0, sleepAfter: false), [.finish])
    }

    func testPauseAndResume() {
        let c = cam(.pause)
        status(c, encoding: true)
        XCTAssertEqual(c.next(now: t0, sleepAfter: false), [.shutter(false)])
        XCTAssertEqual(c.state, .stopping)
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(1), sleepAfter: false), [])
        XCTAssertEqual(c.state, .paused)
        c.begin(.record)
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(2), sleepAfter: false), [.shutter(true)])
    }

    func testTestRecordsFiveSecondsThenStopsWithoutSleep() {
        let c = cam(.test)
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0, sleepAfter: true), [.shutter(true)])
        status(c, encoding: true)
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(1), sleepAfter: true), [])
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(7), sleepAfter: true), [.shutter(false)])
        XCTAssertEqual(c.note, "Test recording worked.")
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0.addingTimeInterval(8), sleepAfter: true), [.finish], "a test never sleeps the camera")
    }

    func testWarnings() {
        let c = cam(.record)
        c.apply(statuses: [GoProBLE.Status.busy: 1, GoProBLE.Status.encoding: 0, GoProBLE.Status.videoLeft: 0])
        _ = c.next(now: t0, sleepAfter: false)
        XCTAssertEqual(c.note, "The GoPro's card is full or missing.")
        c.apply(statuses: [GoProBLE.Status.hot: 1])
        _ = c.next(now: t0, sleepAfter: false)
        XCTAssertEqual(c.note, "The GoPro is too hot to record.")
    }

    func testCheckAndTimeouts() {
        let c = cam(.check)
        status(c, encoding: false)
        XCTAssertEqual(c.next(now: t0, sleepAfter: false), [.drop(.idle)])
        let p = GoProCamera(id: UUID(), name: "GoPro")
        p.begin(.pair, deadline: t0.addingTimeInterval(45))
        XCTAssertFalse(p.timedOut(now: t0.addingTimeInterval(10)))
        XCTAssertTrue(p.timedOut(now: t0.addingTimeInterval(46)))
        XCTAssertEqual(p.state, .error)
        let r = cam(.record)
        r.deadline = t0
        XCTAssertFalse(r.timedOut(now: t0.addingTimeInterval(100)), "a run never times out")
    }

    func testLabel() {
        let c = GoProCamera(id: UUID(), name: "GoPro 1234")
        XCTAssertEqual(c.label, "GoPro 1234")
        c.model = "HERO12 Black"
        XCTAssertEqual(c.label, "GoPro HERO12 Black")
    }
}

final class DeviceStartTests: XCTestCase {
    func testLockedStartRule() {
        XCTAssertEqual(DeviceStart.check(remembered: true, access: .allowed, power: .on), .ok)
        XCTAssertEqual(DeviceStart.check(remembered: true, access: .allowed, power: .unknown), .ok)
        XCTAssertEqual(DeviceStart.check(remembered: false, access: .allowed, power: .on), .needsDevice)
        XCTAssertEqual(DeviceStart.check(remembered: true, access: .notDetermined, power: .on), .needsDevice)
        XCTAssertEqual(DeviceStart.check(remembered: true, access: .denied, power: .on), .needsDevice)
        XCTAssertEqual(DeviceStart.check(remembered: true, access: .allowed, power: .off), .bluetoothOff)
    }
}

final class RememberedDevicesTests: XCTestCase {
    func testSingleAndManyPerRole() {
        let suite = "kit-test-" + UUID().uuidString
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let r = RememberedDevices(key: "devices", suite: suite)
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        r.remember(.init(id: a, role: "gps", name: "RaceBox Mini"), single: true)
        r.remember(.init(id: b, role: "gps", name: "RaceBox Micro"), single: true)
        XCTAssertEqual(r.devices("gps").map(\.id), [b], "a new GPS replaces the old one")
        r.remember(.init(id: c, role: "gopro", name: "GoPro 1", extra: ["model": "HERO12 Black"]), single: false)
        r.remember(.init(id: d, role: "gopro", name: "GoPro 2"), single: false)
        XCTAssertEqual(Set(r.devices("gopro").map(\.id)), [c, d])
        XCTAssertEqual(r.device(c)?.extra["model"], "HERO12 Black")
        r.forget(c)
        XCTAssertNil(r.device(c))
        XCTAssertEqual(RememberedDevices(key: "devices", suite: suite).all.count, 2, "kept across instances")
    }
}

final class RunHelpersTests: XCTestCase {
    func testSpokenList() {
        XCTAssertEqual(RunHelpers.spokenList([]), "")
        XCTAssertEqual(RunHelpers.spokenList(["OBD-II"]), "OBD-II")
        XCTAssertEqual(RunHelpers.spokenList(["OBD-II", "your GPS", "two GoPros"]), "OBD-II, your GPS and two GoPros")
        XCTAssertEqual(RunHelpers.count(1, "GoPro", "GoPros"), "a GoPro")
        XCTAssertEqual(RunHelpers.count(2, "GoPro", "GoPros"), "two GoPros")
    }

    @MainActor
    func testWaitReturnsEarly() async {
        var n = 0
        let ok = await RunHelpers.wait(seconds: 5, every: 0.01) { n += 1; return n >= 3 }
        XCTAssertTrue(ok)
    }
}
