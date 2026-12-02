#if os(iOS) && canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

extension BluetoothPower {
    public init(_ s: CBManagerState) {
        switch s {
        case .poweredOn: self = .on
        case .poweredOff: self = .off
        case .unauthorized: self = .unauthorized
        case .unsupported: self = .unsupported
        case .resetting: self = .resetting
        default: self = .unknown
        }
    }
}

extension BluetoothAccess {
    /// The app's permission right now (reading it needs no prompt and no central).
    public static var current: BluetoothAccess {
        switch CBManager.authorization {
        case .allowedAlways: return .allowed
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }
}

/// What a device link (RaceBox, GoPro, OBD-II adapter) hears from the central about its own peripherals. The link is
/// the peripheral's CBPeripheralDelegate itself.
public protocol BluetoothCentralClient: AnyObject {
    func central(_ central: BluetoothCentral, didConnect peripheral: CBPeripheral)
    func central(_ central: BluetoothCentral, didFailToConnect peripheral: CBPeripheral, error: Error?)
    func central(_ central: BluetoothCentral, didDisconnect peripheral: CBPeripheral, error: Error?)
    /// iOS relaunched the app and handed this peripheral back (state restoration), connected or still connecting.
    func central(_ central: BluetoothCentral, didRestore peripheral: CBPeripheral)
    /// Bluetooth came on, went off, or the permission changed.
    func centralDidUpdateState(_ central: BluetoothCentral)
}

extension BluetoothCentralClient {
    public func central(_ central: BluetoothCentral, didRestore peripheral: CBPeripheral) {}
    public func centralDidUpdateState(_ central: BluetoothCentral) {}
}

/// The app's one CBCentralManager, the way Dragon Drive's RaceBox link set its own up, for every device:
///
/// - It has a restore identifier, so when iOS ends the app in the background during a run (to free memory), it
///   relaunches it when a connected device sends data and hands the connections back (`didRestore`). Create the
///   central at once in that launch (`setUp()` from `application(_:didFinishLaunchingWithOptions:)` when the options
///   have `.bluetoothCentrals`), or iOS drops them.
/// - It is created lazily otherwise, so an app with no Bluetooth device never shows the Bluetooth permission prompt.
/// - Remembered devices are connected by identifier (`retrievePeripherals`), with no scan: iOS allows a scan off
///   screen only with a service filter, and a connect request never times out, so a device that is off or out of
///   range is connected (and the app woken) as soon as it shows up.
/// - Each peripheral belongs to one client (`claim`), which hears its connect, fail and disconnect.
///
/// Main queue only: the readings are few (25 a second from a RaceBox) and both apps' recorders work on the main thread.
public final class BluetoothCentral: NSObject, CBCentralManagerDelegate {
    public let restoreIdentifier: String?
    public private(set) var manager: CBCentralManager?

    /// Every peripheral seen in a scan: (peripheral, advertised name, advertised services, RSSI), to each listener
    /// (keyed by who listens, such as "devices" or "gopro", so one does not replace another).
    public var discoverListeners: [String: (CBPeripheral, String, [CBUUID], Int) -> Void] = [:]
    /// Bluetooth's state changed (after the clients heard it).
    public var onState: ((BluetoothPower) -> Void)?

    public private(set) var scanning = false
    private var clients: [UUID: BluetoothCentralClient] = [:]
    private var watchers: [WeakClient] = []
    private var restored: [UUID: CBPeripheral] = [:]
    private var readyWaiters: [(BluetoothPower) -> Void] = []
    private var whenOn: [() -> Void] = []

    private struct WeakClient { weak var c: BluetoothCentralClient? }

    /// `restoreIdentifier` must be the same on every launch, and different for each central in an app.
    public init(restoreIdentifier: String?) {
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    /// Creates the CBCentralManager (once).
    public func setUp() {
        if manager != nil { return }
        var opts: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: false]
        if let r = restoreIdentifier { opts[CBCentralManagerOptionRestoreIdentifierKey] = r }
        manager = CBCentralManager(delegate: self, queue: .main, options: opts)
    }

    public var power: BluetoothPower {
        guard let m = manager else { return BluetoothAccess.current == .denied || BluetoothAccess.current == .restricted ? .unauthorized : .unknown }
        return BluetoothPower(m.state)
    }

    public var isOn: Bool { manager?.state == .poweredOn }

    /// Creates the central and answers once its state is known, or after `timeout` seconds (iOS takes a moment after
    /// a launch in the background).
    public func ready(timeout: Double = 3, _ done: @escaping (BluetoothPower) -> Void) {
        setUp()
        if power != .unknown && power != .resetting { done(power); return }
        readyWaiters.append(done)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.answerReady() }
    }

    @MainActor
    public func whenReady(timeout: Double = 3) async -> BluetoothPower {
        await withCheckedContinuation { c in ready(timeout: timeout) { c.resume(returning: $0) } }
    }

    /// Runs `f` now if Bluetooth is on, else as soon as it comes on.
    public func onPowered(_ f: @escaping () -> Void) {
        setUp()
        if isOn { f() } else { whenOn.append(f) }
    }

    private func answerReady() {
        let w = readyWaiters; readyWaiters = []
        for f in w { f(power) }
    }

    // MARK: clients

    /// `client` hears this peripheral's events from now on (and gets it back if iOS restored it).
    public func claim(_ id: UUID, by client: BluetoothCentralClient) {
        clients[id] = client
        if let p = restored.removeValue(forKey: id) { client.central(self, didRestore: p) }
    }

    public func release(_ id: UUID) { clients[id] = nil }

    /// Hears state changes without owning a peripheral.
    public func watch(_ client: BluetoothCentralClient) {
        watchers.removeAll { $0.c == nil || $0.c === client }
        watchers.append(WeakClient(c: client))
    }

    // MARK: peripherals

    /// The peripheral iOS knows by this identifier (a device connected before), restored ones first.
    public func peripheral(_ id: UUID) -> CBPeripheral? {
        if let p = restored[id] { return p }
        return manager?.retrievePeripherals(withIdentifiers: [id]).first
    }

    /// Asks iOS to connect, with no time limit. Claim the peripheral first.
    public func connect(_ p: CBPeripheral) {
        guard let m = manager, m.state == .poweredOn else { return }
        if p.state == .connected {
            clients[p.identifier]?.central(self, didConnect: p)
            return
        }
        if p.state != .connecting { m.connect(p, options: nil) }
    }

    public func cancel(_ p: CBPeripheral) {
        if p.state != .disconnected { manager?.cancelPeripheralConnection(p) }
    }

    /// Drops every restored connection no client claimed (call once the app has set up its devices).
    public func dropUnclaimedRestored() {
        for p in restored.values { cancel(p) }
        restored.removeAll()
    }

    // MARK: scanning (on screen)

    /// `services` nil finds everything (on screen only); a list also works in the background.
    public func scan(services: [CBUUID]? = nil) {
        onPowered { [weak self] in
            guard let self else { return }
            self.scanning = true
            self.manager?.scanForPeripherals(withServices: services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    public func stopScan() {
        if scanning { manager?.stopScan() }
        scanning = false
    }

    // MARK: CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            let w = whenOn; whenOn = []
            for f in w { f() }
        } else {
            scanning = false
        }
        if c.state != .unknown && c.state != .resetting { answerReady() }
        var told = Set<ObjectIdentifier>()
        for client in Array(clients.values) + watchers.compactMap(\.c) where told.insert(ObjectIdentifier(client)).inserted {
            client.centralDidUpdateState(self)
        }
        onState?(BluetoothPower(c.state))
    }

    public func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        for p in (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? [] {
            if let client = clients[p.identifier] { client.central(self, didRestore: p) } else { restored[p.identifier] = p }
        }
    }

    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        for f in discoverListeners.values { f(p, name, services, rssi.intValue) }
    }

    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard let client = clients[p.identifier] else { c.cancelPeripheralConnection(p); return }
        client.central(self, didConnect: p)
    }

    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        clients[p.identifier]?.central(self, didFailToConnect: p, error: error)
    }

    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        clients[p.identifier]?.central(self, didDisconnect: p, error: error)
    }
}
#endif
