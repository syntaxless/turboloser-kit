import Foundation

/// RaceBox Mini / Mini S / Micro: 25 Hz GPS over Bluetooth LE, Nordic UART service, "RaceBox Data Message" packets
/// (UBX framing, class 0xFF, id 0x01, 80-byte payload), per RaceBox's published BLE protocol document. Dragon Drive's
/// page (makeUbxParser in app.html), its RaceBoxLink and Dyno Logger all read the same offsets.
public struct RaceBoxDecoder: Sendable {
    /// One data message. Every message carries the receiver's status; `fix` is set only with a valid 2D or 3D fix.
    public struct Message: Equatable, Sendable {
        /// 0 none, 2 2D, 3 3D (u-blox fix type).
        public var fixStatus: UInt8
        public var satellites: Int
        public var batteryPercent: Int
        /// Longitudinal, lateral and vertical acceleration in g.
        public var gx: Double, gy: Double, gz: Double
        /// The position, when the fix is good and the date valid.
        public var fix: GPSFix?
    }

    private var buffer: [UInt8] = []

    public init() {}

    /// Feeds notification bytes; returns every complete data message (with or without a fix).
    public mutating func feed(_ data: Data) -> [Message] {
        buffer += data
        var out: [Message] = []
        while true {
            guard let start = buffer.firstIndex(of: 0xB5) else { buffer.removeAll(); break }
            if start > 0 { buffer.removeFirst(start) }
            guard buffer.count >= 8 else { break }
            guard buffer[1] == 0x62 else { buffer.removeFirst(); continue }
            let length = Int(buffer[4]) | Int(buffer[5]) << 8
            guard length <= 512 else { buffer.removeFirst(); continue }
            guard buffer.count >= 8 + length else { break }
            let packet = Array(buffer[0..<(8 + length)])
            if Self.checksumOK(packet), packet[2] == 0xFF, packet[3] == 0x01, length == 80,
               let m = Self.decode(Array(packet[6..<(6 + length)])) {
                out.append(m)
            }
            buffer.removeFirst(8 + length)
        }
        return out
    }

    /// Feeds bytes and returns only the positions (messages with a good fix).
    public mutating func fixes(_ data: Data) -> [GPSFix] { feed(data).compactMap(\.fix) }

    static func checksumOK(_ p: [UInt8]) -> Bool {
        var a: UInt8 = 0, b: UInt8 = 0
        for byte in p[2..<(p.count - 2)] {
            a = a &+ byte
            b = b &+ a
        }
        return a == p[p.count - 2] && b == p[p.count - 1]
    }

    /// Decodes an 80-byte data message payload.
    public static func decode(_ p: [UInt8]) -> Message? {
        guard p.count >= 80 else { return nil }
        func u16(_ o: Int) -> Int { Int(p[o]) | Int(p[o + 1]) << 8 }
        func i16(_ o: Int) -> Int { Int(Int16(bitPattern: UInt16(u16(o)))) }
        func u32(_ o: Int) -> UInt32 { UInt32(p[o]) | UInt32(p[o + 1]) << 8 | UInt32(p[o + 2]) << 16 | UInt32(p[o + 3]) << 24 }
        func i32(_ o: Int) -> Int { Int(Int32(bitPattern: u32(o))) }
        let fix = p[20]
        var m = Message(fixStatus: fix, satellites: Int(p[23]), batteryPercent: Int(p[67] & 0x7F),
                        gx: Double(i16(68)) / 1000, gy: Double(i16(70)) / 1000, gz: Double(i16(72)) / 1000, fix: nil)
        guard fix >= 2, p[21] & 0x01 != 0 else { return m }
        var c = DateComponents()
        c.timeZone = TimeZone(identifier: "UTC")
        c.year = u16(4)
        c.month = Int(p[6])
        c.day = Int(p[7])
        c.hour = Int(p[8])
        c.minute = Int(p[9])
        c.second = Int(p[10])
        guard u16(4) >= 2020, let whole = Calendar(identifier: .gregorian).date(from: c) else { return m }
        m.fix = GPSFix(
            time: whole.addingTimeInterval(Double(i32(16)) / 1e9),   // nanoseconds, may be negative
            latitude: Double(i32(28)) / 1e7,
            longitude: Double(i32(24)) / 1e7,
            altitude: fix == 3 ? Double(i32(36)) / 1000 : nil,
            speed: max(0, Double(i32(48)) / 1000),
            course: Double(i32(52)) / 1e5,
            satellites: Int(p[23]),
            dop: Double(u16(64)) / 100,
            accuracy: Double(u32(40)) / 1000
        )
        return m
    }
}
