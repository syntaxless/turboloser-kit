import Foundation

/// Open GoPro over Bluetooth LE (https://gopro.github.io/OpenGoPro/ble/): HERO9 Black (firmware 1.70 or later),
/// HERO10 to HERO13, HERO11 Mini, MAX 2, MISSION and LIT. Only Bluetooth is used, never the camera's Wi-Fi.
///
/// Messages are TLV: commands on GP-0072 (answers on GP-0073), settings on GP-0074 (GP-0075), queries on GP-0076
/// (GP-0077), each packet with a header byte; answers can be longer than one packet and are put back together by
/// `Assembler`. Everything sent here fits in one packet, so it is the 5-bit "general" header (the length) and the
/// payload.
public enum GoProBLE {
    /// The service the camera advertises while paired or in pairing mode (the 16-bit UUID).
    public static let service = "FEA6"

    public static func uuid(_ short: String) -> String { "B5F9\(short)-AA8D-11E3-9046-0002A5D5C51B" }
    public static let command = uuid("0072"), commandResponse = uuid("0073")
    public static let setting = uuid("0074"), settingResponse = uuid("0075")
    public static let query = uuid("0076"), queryResponse = uuid("0077")
    /// The answers to subscribe to. They are encrypted, so subscribing is what makes iOS pair the first time.
    public static let notified = [commandResponse, settingResponse, queryResponse]

    /// The request characteristic a response characteristic answers for.
    public static func request(for response: String) -> String? {
        switch response.uppercased() {
        case commandResponse: return command
        case settingResponse: return setting
        case queryResponse: return query
        default: return nil
        }
    }

    public enum Command {
        public static let shutter: UInt8 = 0x01, sleep: UInt8 = 0x05, dateTime: UInt8 = 0x0D, localDateTime: UInt8 = 0x0F
        public static let hardwareInfo: UInt8 = 0x3C, thirdPartyClient: UInt8 = 0x50, getStatus: UInt8 = 0x13
        /// A pushed status update (registered statuses) uses the query id with the top bit set.
        public static let statusPush: UInt8 = 0x93
    }

    public enum Status {
        public static let hot: UInt8 = 6, busy: UInt8 = 8, encoding: UInt8 = 10, videoLeft: UInt8 = 35, battery: UInt8 = 70
        public static let polled: [UInt8] = [busy, encoding, battery, videoLeft, hot]
    }

    /// Set Shutter: start or stop recording in the current mode.
    public static func shutter(_ on: Bool) -> [UInt8] { [0x03, Command.shutter, 0x01, on ? 0x01 : 0x00] }
    public static let sleep: [UInt8] = [0x01, Command.sleep]
    public static let hardwareInfo: [UInt8] = [0x01, Command.hardwareInfo]
    public static let thirdPartyClient: [UInt8] = [0x01, Command.thirdPartyClient]
    /// Setting 91 (LED) = 66: the BLE keep-alive, written every few seconds so the camera does not sleep.
    public static let keepAlive: [UInt8] = [0x03, 0x5B, 0x01, 0x42]
    /// Get Status Values for the statuses the camera logic needs.
    public static let statusQuery: [UInt8] = [UInt8(Status.polled.count + 1), Command.getStatus] + Status.polled

    /// The camera's clock from the phone's, in local time: Set Date Time for older firmware, then Set Local Date Time
    /// (with the time zone offset in minutes and daylight saving) where the camera has it. File times then match the
    /// run's.
    public static func clock(_ date: Date, timeZone: TimeZone = .current) -> [[UInt8]] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let k = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = UInt16(k.year ?? 2026)
        let dt: [UInt8] = [UInt8(y >> 8), UInt8(y & 0xFF), UInt8(k.month ?? 1), UInt8(k.day ?? 1),
                           UInt8(k.hour ?? 0), UInt8(k.minute ?? 0), UInt8(k.second ?? 0)]
        let tz = UInt16(bitPattern: Int16(timeZone.secondsFromGMT(for: date) / 60))
        let dst: UInt8 = timeZone.isDaylightSavingTime(for: date) ? 1 : 0
        return [[0x09, Command.dateTime, 0x07] + dt,
                [0x0C, Command.localDateTime, 0x0A] + dt + [UInt8(tz >> 8), UInt8(tz & 0xFF), dst]]
    }

    /// Puts one Open GoPro message back together from its packets.
    public struct Assembler: Sendable {
        private var want = -1
        private var data = Data()
        public init() {}
        /// Returns the whole message once it is complete.
        public mutating func add(_ pkt: Data) -> Data? {
            guard let b0 = pkt.first else { return nil }
            let bytes = [UInt8](pkt)
            if b0 & 0x80 != 0 {
                if want < 0 { return nil }
                data.append(contentsOf: bytes.dropFirst())
            } else {
                switch (b0 >> 5) & 0x03 {
                case 0: want = Int(b0 & 0x1F); data = Data(bytes.dropFirst())
                case 1: guard bytes.count >= 2 else { return nil }
                        want = (Int(b0 & 0x1F) << 8) | Int(bytes[1]); data = Data(bytes.dropFirst(2))
                case 2: guard bytes.count >= 3 else { return nil }
                        want = (Int(bytes[1]) << 8) | Int(bytes[2]); data = Data(bytes.dropFirst(3))
                default: return nil
                }
            }
            if want >= 0 && data.count >= want {
                let out = data.prefix(want); want = -1; data = Data(); return Data(out)
            }
            return nil
        }
    }

    /// Status values from a Get Status answer (after its id and result bytes): id, length, big-endian value.
    public static func statuses(_ b: [UInt8]) -> [UInt8: Int] {
        var out: [UInt8: Int] = [:], i = 0
        while i + 2 <= b.count {
            let id = b[i], n = Int(b[i + 1]); i += 2
            if i + n > b.count { break }
            var v = 0
            for x in b[i..<i + n] { v = (v << 8) | Int(x) }
            i += n
            out[id] = v
        }
        return out
    }

    /// Model name and firmware from a Get Hardware Info answer (after its id and result bytes): length-value fields
    /// model number, model name, (deprecated), firmware, serial, AP SSID, AP MAC.
    public static func hardwareInfo(_ rest: [UInt8]) -> (model: String?, firmware: String?) {
        var f: [[UInt8]] = [], i = 0
        while i < rest.count { let n = Int(rest[i]); i += 1; if i + n > rest.count { break }; f.append(Array(rest[i..<i + n])); i += n }
        let model = f.count > 1 ? String(bytes: f[1], encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } : nil
        let fw = f.count > 3 ? String(bytes: f[3], encoding: .utf8) : nil
        return (model, fw)
    }
}
