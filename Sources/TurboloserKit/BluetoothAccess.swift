import Foundation

/// Bluetooth on the phone, as the start rules see it. Mirrors CBManagerState so the rules build and test on Linux.
public enum BluetoothPower: String, Sendable {
    case unknown, resetting, unsupported, unauthorized, off, on
}

/// The app's Bluetooth permission. Mirrors CBManagerAuthorization. iOS asks for it only while the app is on screen,
/// so a run started with the phone locked can use Bluetooth only once it has been allowed.
public enum BluetoothAccess: String, Sendable {
    case notDetermined, allowed, denied, restricted
}

/// Whether a run that needs a Bluetooth device (a RaceBox, say) can start now, the same rule in both apps. Each app
/// says it in its own words (Siri dialog, car screen notice).
public enum DeviceStart: Equatable, Sendable {
    /// Start it. The device may still be off or out of range: iOS connects it, and wakes the app, when it shows up.
    case ok
    /// The device was never connected in the app, or Bluetooth was never allowed: open the app once to connect it.
    case needsDevice
    /// Bluetooth is off on the phone.
    case bluetoothOff

    /// `remembered`: the app has connected this device before. `power` may be `.unknown` for a moment after a launch
    /// in the background; wait for `BluetoothCentral.whenReady()` first.
    public static func check(remembered: Bool, access: BluetoothAccess, power: BluetoothPower) -> DeviceStart {
        guard remembered, access == .allowed else { return .needsDevice }
        switch power {
        case .off: return .bluetoothOff
        case .unauthorized, .unsupported: return .needsDevice
        case .on, .unknown, .resetting: return .ok
        }
    }
}

/// The Bluetooth devices an app connects on its own (by iOS identifier, no scan), kept in UserDefaults: each with a
/// role (what the app uses it as, such as "obd", "gps", "gopro") and a name to show. A role is either one device (a
/// new GPS replaces the old one) or several (GoPros).
public struct RememberedDevices: Sendable {
    public struct Device: Equatable, Sendable {
        public var id: UUID
        public var role: String
        public var name: String
        /// Anything else the app keeps with it (a GoPro's model, firmware, "record with runs").
        public var extra: [String: String]
        public init(id: UUID, role: String, name: String, extra: [String: String] = [:]) {
            self.id = id; self.role = role; self.name = name; self.extra = extra
        }
    }

    public let key: String
    private let suite: String?

    /// `suite` nil is UserDefaults.standard.
    public init(key: String, suite: String? = nil) {
        self.key = key
        self.suite = suite
    }

    private var defaults: UserDefaults { suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    public var all: [Device] {
        let raw = defaults.array(forKey: key) as? [[String: String]] ?? []
        return raw.compactMap { d in
            guard let s = d["id"], let id = UUID(uuidString: s), let role = d["role"] else { return nil }
            var extra = d
            for k in ["id", "role", "name"] { extra[k] = nil }
            return Device(id: id, role: role, name: d["name"] ?? "", extra: extra)
        }
    }

    private func store(_ list: [Device]) {
        defaults.set(list.map { d -> [String: String] in
            var o = d.extra
            o["id"] = d.id.uuidString; o["role"] = d.role; o["name"] = d.name
            return o
        }, forKey: key)
    }

    public func devices(_ role: String) -> [Device] { all.filter { $0.role == role } }
    public func device(_ id: UUID) -> Device? { all.first { $0.id == id } }

    /// Adds or updates a device. `single`: it replaces any other device in the same role.
    public func remember(_ d: Device, single: Bool) {
        var list = all.filter { $0.id != d.id && !(single && $0.role == d.role) }
        list.append(d)
        store(list)
    }

    public func forget(_ id: UUID) { store(all.filter { $0.id != id }) }
}
