#if os(iOS) && canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import UIKit

/// A Bluetooth GPS over the Nordic UART service: a RaceBox (binary data messages, 25 Hz) or any receiver that sends
/// NMEA text. Built from Dragon Drive's RaceBoxLink, so a run can start, record and finish with the phone locked:
///
/// - The device is the one last connected in the app (remembered by its iOS identifier, role "gps"). It is connected
///   by identifier, with no scan and no picker. A connect request never times out, so if the GPS is off or out of
///   range iOS connects (and wakes the app) as soon as it shows up; while held, a dropped link is asked for again at once.
/// - Two holds keep the link up: `runHold` while a run records, and `screenHold` while the app is on screen (to show the
///   device's status before a run). The screen hold lapses in the background, so a GPS left on does not keep the app
///   awake when no run is recording.
/// - The central has a restore identifier (`BluetoothCentral`), so if iOS ends the app in the background during a
///   run, it relaunches it when the GPS sends data and the app carries on the same run (RunJournal.resume()).
///
/// Main thread only. The readings (`latest`, `rate`, `battery`...) are not @Published one by one: `objectWillChange`
/// fires on a state change and at most about once a second while data flows.
public final class GPSLink: NSObject, ObservableObject, BluetoothCentralClient, CBPeripheralDelegate {
    public enum Kind: String, Sendable { case raceBox, nmea }
    /// idle: not wanted or nothing remembered; waiting: asked iOS to connect; connected: no data yet or no fix;
    /// data: fixes coming in.
    public enum State: String, Sendable { case idle, waiting, connected, data, off, unauthorized }

    public static let uartService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    public static let uartTX = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")   // device -> phone (notify)
    public static let role = "gps"

    @Published public private(set) var state: State = .idle
    @Published public private(set) var name = ""
    @Published public private(set) var kind: Kind = .raceBox
    public private(set) var hasFix = false
    public private(set) var satellites: Int?
    public private(set) var battery: Int?
    /// Messages a second over the last 2 s.
    public private(set) var rate: Double = 0
    public private(set) var latest: GPSFix?
    @Published public private(set) var problem: String?
    public private(set) var lastData: Date?

    /// Every fix, as it arrives.
    public var onFix: ((GPSFix) -> Void)?
    /// Every RaceBox message, fix or not (g-forces, battery).
    public var onRaceBox: ((RaceBoxDecoder.Message) -> Void)?
    /// The state changed (also after `objectWillChange`, for apps that post their own notification).
    public var onChange: (() -> Void)?

    public var runHold = false { didSet { if runHold != oldValue { apply() } } }
    public var screenHold = false { didSet { if screenHold != oldValue { apply() } } }

    public let central: BluetoothCentral
    public let store: RememberedDevices
    private(set) public var peripheral: CBPeripheral?
    private var raceBox = RaceBoxDecoder()
    private var nmea = NMEAAssembler()
    private var window: [Date] = []
    private var lastPublish = Date.distantPast
    private var observing = false

    /// `store` is where the device is remembered (Dragon Drive and the logger each have their own).
    public init(central: BluetoothCentral, store: RememberedDevices) {
        self.central = central
        self.store = store
        super.init()
        central.watch(self)
        if let d = remembered {
            name = d.name
            kind = Kind(rawValue: d.extra["kind"] ?? "") ?? Self.kind(name: d.name)
            central.claim(d.id, by: self)
        }
    }

    /// A RaceBox says so in its name ("RaceBox Mini S 1234"); anything else on the UART service is taken as NMEA.
    public static func kind(name: String) -> Kind { name.lowercased().hasPrefix("racebox") ? .raceBox : .nmea }

    public var remembered: RememberedDevices.Device? { store.devices(Self.role).first }
    public var connected: Bool { state == .connected || state == .data }

    /// Use this device from now on (the app's device list, on screen). A different device replaces the old one.
    public func use(_ p: CBPeripheral, name: String, kind: Kind? = nil) {
        let k = kind ?? Self.kind(name: name)
        if let old = remembered, old.id != p.identifier {
            if let op = peripheral { central.cancel(op) }
            central.release(old.id)
            peripheral = nil
            resetData()
        }
        store.remember(.init(id: p.identifier, role: Self.role, name: name, extra: ["kind": k.rawValue]), single: true)
        self.name = name
        self.kind = k
        central.claim(p.identifier, by: self)
        peripheral = p
        screenHold = true
        apply()
    }

    /// Use the device with this iOS identifier (found by another Bluetooth stack in the app, such as Dragon Drive's
    /// page). Connects only if a hold wants it.
    public func remember(id: UUID, name: String, kind: Kind? = nil) {
        let k = kind ?? Self.kind(name: name)
        if let old = remembered, old.id != id {
            if let op = peripheral { central.cancel(op) }
            central.release(old.id)
            peripheral = nil
            resetData()
        }
        store.remember(.init(id: id, role: Self.role, name: name, extra: ["kind": k.rawValue]), single: true)
        self.name = name
        self.kind = k
        central.claim(id, by: self)
        apply()
    }

    /// Stop using the remembered device.
    public func forget() {
        if let p = peripheral { central.cancel(p) }
        if let d = remembered { central.release(d.id); store.forget(d.id) }
        peripheral = nil
        resetData()
        setState(.idle)
    }

    // MARK: connecting

    private var wanted: Bool {
        runHold || (screenHold && UIApplication.shared.applicationState != .background)
    }

    private func observe() {
        if observing { return }
        observing = true
        let nc = NotificationCenter.default
        for n in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.apply() }
        }
    }

    /// Connects or drops the link to match the holds.
    public func apply() {
        observe()
        if wanted { central.setUp(); connect() } else { drop() }
    }

    private func connect() {
        guard central.isOn, let dev = remembered else { publish(force: true); return }
        let p = (peripheral?.identifier == dev.id ? peripheral : nil) ?? central.peripheral(dev.id)
        guard let per = p else { setState(.idle); return }
        peripheral = per
        per.delegate = self
        central.claim(dev.id, by: self)
        switch per.state {
        case .connected:
            if state == .idle || state == .waiting { setState(.connected); discover(per) }
        default:
            setState(.waiting)
            central.connect(per)
        }
    }

    private func drop() {
        if let p = peripheral { central.cancel(p) }
        resetData()
        if state != .off && state != .unauthorized { setState(.idle) }
    }

    private func resetData() {
        raceBox = RaceBoxDecoder(); nmea = NMEAAssembler()
        hasFix = false; rate = 0; window = []; lastData = nil; latest = nil
    }

    private func discover(_ p: CBPeripheral) { p.discoverServices([Self.uartService]) }

    // MARK: BluetoothCentralClient

    public func centralDidUpdateState(_ c: BluetoothCentral) {
        switch c.power {
        case .on:
            if state == .off || state == .unauthorized { state = .idle }
            apply()
        case .off: resetData(); setState(.off)
        case .unauthorized: resetData(); setState(.unauthorized)
        default: break
        }
    }

    public func central(_ c: BluetoothCentral, didRestore p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        if p.state == .connected { setState(.connected); discover(p) }
        // Nobody took the run back within a few seconds: let it go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.wanted else { return }
            self.drop()
        }
    }

    public func central(_ c: BluetoothCentral, didConnect p: CBPeripheral) {
        guard wanted else { c.cancel(p); return }
        peripheral = p
        p.delegate = self
        problem = nil
        setState(.connected)
        discover(p)
    }

    public func central(_ c: BluetoothCentral, didFailToConnect p: CBPeripheral, error: Error?) {
        problem = error?.localizedDescription
        if wanted { setState(.waiting); c.connect(p) }
    }

    public func central(_ c: BluetoothCentral, didDisconnect p: CBPeripheral, error: Error?) {
        resetData()
        // Ask again straight away: iOS reconnects whenever the GPS is back in range, and wakes the app for it.
        if wanted && c.isOn { setState(.waiting); c.connect(p) } else { setState(.idle) }
    }

    // MARK: CBPeripheralDelegate

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.uartService }) else {
            problem = "This device has no Nordic UART service."
            publish(force: true)
            return
        }
        p.discoverCharacteristics(nil, for: s)
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] where ch.properties.contains(.notify) { p.setNotifyValue(true, for: ch) }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard error == nil, let d = ch.value, !d.isEmpty else { return }
        received(d)
    }

    /// Bytes from the device (also the way to feed a simulated device in screenshot mode).
    public func received(_ data: Data) {
        var fixes: [GPSFix] = []
        let now = Date()
        if kind == .raceBox {
            for m in raceBox.feed(data) {
                satellites = m.satellites
                battery = m.batteryPercent
                window.append(now)
                onRaceBox?(m)
                if let f = m.fix { fixes.append(f) }
            }
            if !window.isEmpty || !fixes.isEmpty { lastData = now }
        } else {
            fixes = nmea.feed(data)
            for f in fixes { window.append(now); if let s = f.satellites { satellites = s } }
            if !fixes.isEmpty { lastData = now }
        }
        window.removeAll { now.timeIntervalSince($0) > 2 }
        let hadFix = hasFix
        if let last = fixes.last {
            latest = last
            hasFix = true
            for f in fixes { onFix?(f) }
        } else if kind == .raceBox && lastData == now {
            hasFix = false
        }
        let newState: State = hasFix ? .data : .connected
        if newState != state || hadFix != hasFix { setState(newState) } else { publish() }
    }

    // MARK: status

    private func setState(_ s: State) {
        state = s
        publish(force: true)
    }

    private func publish(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastPublish) < 1 { return }
        lastPublish = now
        rate = Double(window.count) / 2
        objectWillChange.send()
        onChange?()
    }

    /// For screenshot mode: shows a device as connected with no Bluetooth.
    public func simulate(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
        setState(.connected)
    }

    /// For screenshot mode: a fix as if it came from the device.
    public func simulate(_ f: GPSFix, battery: Int? = nil, rate: Double = 25) {
        latest = f
        hasFix = true
        self.battery = battery
        lastData = Date()
        window = Array(repeating: Date(), count: Int(rate * 2))
        state = .data
        onFix?(f)
        publish()
    }
}
#endif
