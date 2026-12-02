#if os(iOS) && canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import UIKit

/// Paired GoPros start recording when a run starts and stop when it ends, with the phone locked too. Dragon Drive's
/// camera code (GoPros.swift), with its decisions in `GoProCamera`:
///
/// - Pairing (once per camera, on screen): the camera has to be in its pairing mode. Its characteristics are
///   encrypted, so subscribing to them makes iOS show its own pairing request, and iOS keeps the bond after that.
/// - A run starts (`run(on: true)`): every paired camera with "Record with runs" on is connected. A camera that is
///   asleep but still advertising (for 8 hours after it goes to sleep) wakes when connected. A connect request never
///   times out, so a camera turned on later in the run connects then and starts recording. Once it is not busy and
///   not already encoding: Set Shutter on.
/// - During the run: Keep Alive and a status query every 3 s (battery, video left, encoding, too hot). A camera that
///   drops out is reconnected and, if it stopped, started again (a new clip).
/// - Paused (`setPaused(true)`, from the car screen): Set Shutter off but stay connected, so resuming is one Set
///   Shutter on. Every run starts unpaused.
/// - The run ends: Set Shutter off, then Sleep if `sleepAfter`, then disconnect, inside a background task, because
///   location stops with the run and the app may be suspended soon after.
///
/// Main thread only. It needs "bluetooth-central" in UIBackgroundModes.
public final class GoProFleet: NSObject, ObservableObject, BluetoothCentralClient, CBPeripheralDelegate {
    public static let role = "gopro"
    private static let service = CBUUID(string: GoProBLE.service)
    private static let cmd = CBUUID(string: GoProBLE.command), set = CBUUID(string: GoProBLE.setting)
    private static let query = CBUUID(string: GoProBLE.query)
    private static let notify = GoProBLE.notified.map { CBUUID(string: $0) }

    /// A camera found by `scan()`, not paired yet.
    public struct Found: Identifiable, Sendable { public let id: UUID; public let name: String; public let rssi: Int }

    /// The paired cameras, by name.
    public var cameras: [GoProCamera] { cams.values.filter(\.saved).sorted { $0.name < $1.name } }
    public private(set) var found: [Found] = []
    public private(set) var scanning = false
    public private(set) var runOn = false
    public private(set) var paused = false
    /// Why the last pairing failed (that camera is not kept).
    public private(set) var pairNote = ""
    /// Something changed (after `objectWillChange`).
    public var onChange: (() -> Void)?

    public let central: BluetoothCentral
    public let store: RememberedDevices
    private let keyPrefix: String
    private var cams: [UUID: GoProCamera] = [:]
    private var links: [UUID: Link] = [:]
    private var foundPeripherals: [UUID: CBPeripheral] = [:]
    private var scanTimer: Timer?
    private var tick: Timer?
    private var runStart = Date()
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var booted = false

    /// The Bluetooth side of one camera's connection.
    private final class Link {
        var p: CBPeripheral?
        var chars: [CBUUID: CBCharacteristic] = [:]
        var subscribed = Set<CBUUID>()
        var asm: [CBUUID: GoProBLE.Assembler] = [:]
        var queue: [CBUUID: [Data]] = [:]
        var inflight: [CBUUID: Date] = [:]
        func reset() { chars = [:]; subscribed = []; asm = [:]; queue = [:]; inflight = [:] }
    }

    /// `keyPrefix` names the settings kept in UserDefaults ("dd.gopro", "logger.gopro").
    public init(central: BluetoothCentral, store: RememberedDevices, keyPrefix: String) {
        self.central = central
        self.store = store
        self.keyPrefix = keyPrefix
        super.init()
        central.watch(self)
    }

    /// Turn the cameras off (Sleep) after a run.
    public var sleepAfter: Bool {
        get { UserDefaults.standard.bool(forKey: keyPrefix + ".sleepAfter") }
        set { UserDefaults.standard.set(newValue, forKey: keyPrefix + ".sleepAfter"); publish() }
    }

    private var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "this app"
    }

    // MARK: launch

    /// On every launch. Bluetooth starts only when a camera has been paired, so nobody without a GoPro gets a
    /// Bluetooth prompt from this.
    public func boot() {
        if booted { return }
        booted = true
        for d in store.devices(Self.role) {
            let c = GoProCamera(id: d.id, name: d.name.isEmpty ? "GoPro" : d.name)
            c.model = d.extra["model"] ?? ""
            c.firmware = d.extra["firmware"] ?? ""
            c.auto = d.extra["auto"] != "false"
            c.saved = true
            cams[d.id] = c
            central.claim(d.id, by: self)
        }
        if !cams.isEmpty { central.setUp() }
        publish()
    }

    private func save(_ c: GoProCamera) {
        guard c.saved else { return }
        store.remember(.init(id: c.id, role: Self.role, name: c.name,
                             extra: ["model": c.model, "firmware": c.firmware, "auto": c.auto ? "true" : "false"]), single: false)
    }

    /// Can a run started with the phone locked use the cameras? (Paired once, Bluetooth allowed and on.)
    public var lockedStart: DeviceStart {
        DeviceStart.check(remembered: !cameras.isEmpty, access: BluetoothAccess.current, power: central.power)
    }

    /// Cameras being paired for the first time (not kept yet).
    public var pairing: [UUID] { cams.values.filter { !$0.saved && $0.want == .pair }.map(\.id) }

    /// Cameras that record with runs.
    public var autoCameras: [GoProCamera] { cameras.filter(\.auto) }
    /// Any camera recording now.
    public var recording: Bool { cams.values.contains { $0.state == .recording } }

    // MARK: the run

    /// Whenever a run starts or ends, whoever started it.
    public func run(on: Bool) {
        if !booted { boot() }
        if on == runOn { return }
        runOn = on
        paused = false
        if on {
            runStart = Date()
            for c in cams.values where c.saved && c.auto {
                c.begin(.record)
                connect(c)
            }
        } else {
            let names = cams.values.filter(\.sawRecording).map(\.label)
            if !names.isEmpty { logSession(names) }
            var any = false
            for c in cams.values where c.want == .record || c.want == .pause || c.want == .test {
                c.sawRecording = false
                c.begin(.stop)
                if c.ready { any = true; c.state = .stopping; act(c) } else { drop(c, state: .idle) }
            }
            if any { holdBackground() }
        }
        publish()
    }

    /// Stop or start filming for the rest of the run (car screen). Only during a run.
    public func setPaused(_ p: Bool) {
        guard runOn, p != paused else { publish(); return }
        paused = p
        for c in cams.values where c.saved && c.auto && (c.want == .record || c.want == .pause || c.want == .none) {
            let keep = c.sawRecording
            c.begin(p ? .pause : .record)
            c.sawRecording = keep
            if c.ready { act(c) } else { connect(c) }
        }
        publish()
    }

    /// Which cameras filmed which run (by time), newest last, at most 20.
    public func sessions() -> [(start: Date, end: Date, cameras: [String])] {
        let list = (UserDefaults.standard.array(forKey: keyPrefix + ".sessions") as? [[String: Any]]) ?? []
        return list.compactMap { d in
            guard let s = d["start"] as? Double, let e = d["end"] as? Double else { return nil }
            return (Date(timeIntervalSince1970: s / 1000), Date(timeIntervalSince1970: e / 1000), d["cams"] as? [String] ?? [])
        }
    }

    private func logSession(_ names: [String]) {
        let key = keyPrefix + ".sessions"
        var list = (UserDefaults.standard.array(forKey: key) as? [[String: Any]]) ?? []
        list.append(["start": (runStart.timeIntervalSince1970 * 1000).rounded(),
                     "end": (Date().timeIntervalSince1970 * 1000).rounded(), "cams": names])
        if list.count > 20 { list.removeFirst(list.count - 20) }
        UserDefaults.standard.set(list, forKey: key)
    }

    private func holdBackground() {
        if bgTask != .invalid { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "Stop GoPros") { [weak self] in self?.endBackground() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in self?.endBackground() }
    }

    private func endBackground() {
        if bgTask == .invalid { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    // MARK: pairing and the buttons (on screen)

    /// Looks for GoPros for 45 s (they advertise their service while paired or in pairing mode).
    public func scan() {
        found = []
        foundPeripherals = [:]
        pairNote = ""
        scanning = true
        central.discoverListeners["gopro"] = { [weak self] p, name, services, rssi in
            guard let self, self.scanning, services.contains(Self.service) || name.lowercased().hasPrefix("gopro") else { return }
            self.saw(p, name: name.isEmpty ? "GoPro" : name, rssi: rssi)
        }
        central.scan(services: [Self.service])
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in self?.stopScan() }
        publish()
    }

    public func stopScan() {
        scanTimer?.invalidate(); scanTimer = nil
        if scanning { central.stopScan() }
        scanning = false
        central.discoverListeners["gopro"] = nil
        publish()
    }

    /// A GoPro the app's own scan found (when the app lists every device itself).
    public func saw(_ p: CBPeripheral, name: String, rssi: Int) {
        foundPeripherals[p.identifier] = p
        found.removeAll { $0.id == p.identifier }
        if cams[p.identifier]?.saved != true { found.append(Found(id: p.identifier, name: name, rssi: rssi)) }
        found.sort { $0.rssi > $1.rssi }
        publish()
    }

    /// Pairs a camera found by a scan. False if it is not in the list any more.
    @discardableResult
    public func pair(_ id: UUID) -> Bool {
        guard let p = foundPeripherals[id] ?? central.peripheral(id) else { return false }
        pair(p, name: found.first { $0.id == id }?.name ?? p.name ?? "GoPro")
        return true
    }

    public func pair(_ p: CBPeripheral, name: String) {
        if scanning { stopScan() }
        pairNote = ""
        let c = cams[p.identifier] ?? GoProCamera(id: p.identifier, name: name)
        link(c).p = p
        c.begin(.pair, deadline: Date().addingTimeInterval(45))
        cams[p.identifier] = c
        central.claim(p.identifier, by: self)
        connect(c)
        publish()
    }

    /// Check: connect, read the status, disconnect. Test: record about 5 s, then stop.
    public func check(_ id: UUID, test: Bool) {
        guard let c = cams[id], c.saved else { return }
        if runOn && (c.want == .record || c.want == .pause) { return }
        c.begin(test ? .test : .check, deadline: Date().addingTimeInterval(30))
        if c.ready { act(c) } else { connect(c) }
        publish()
    }

    public func setAuto(_ id: UUID, _ on: Bool) {
        guard let c = cams[id] else { return }
        c.auto = on
        save(c)
        // Turned on mid-run: join it.
        if on && runOn && c.want == .none { c.begin(paused ? .pause : .record); connect(c) }
        publish()
    }

    public func forget(_ id: UUID) {
        guard let c = cams[id] else { return }
        if let p = links[id]?.p { central.cancel(p) }
        cams[id] = nil
        links[id] = nil
        central.release(id)
        store.forget(c.id)
        publish()
    }

    // MARK: connecting

    private func link(_ c: GoProCamera) -> Link {
        if let l = links[c.id] { return l }
        let l = Link(); links[c.id] = l; return l
    }

    private func connect(_ c: GoProCamera) {
        central.claim(c.id, by: self)
        central.onPowered { [weak self] in
            guard let self else { return }
            let l = self.link(c)
            if l.p == nil { l.p = self.central.peripheral(c.id) }
            guard let p = l.p else {
                c.state = .error
                c.note = "This iPhone doesn't know that GoPro any more. Forget it here and pair it again."
                self.publish()
                return
            }
            p.delegate = self
            if p.state == .connected && c.ready { self.act(c); return }
            c.state = .connecting
            self.central.connect(p)
            self.startTick()
            self.publish()
        }
    }

    private func drop(_ c: GoProCamera, state: GoProCamera.State) {
        c.want = .none
        c.ready = false
        c.state = state
        c.deadline = nil
        if let p = links[c.id]?.p { central.cancel(p) }
        if !c.saved && state != .connecting { cams[c.id] = nil; links[c.id] = nil; central.release(c.id) }
        publish()
    }

    // MARK: BluetoothCentralClient

    public func centralDidUpdateState(_ central: BluetoothCentral) {
        if central.power == .off || central.power == .unauthorized {
            for c in cams.values where c.want != .none {
                c.state = .error
                c.note = central.power == .off ? "Bluetooth is off on this iPhone." : "Bluetooth is off for \(appName) in Settings."
            }
        }
        publish()
    }

    public func central(_ central: BluetoothCentral, didRestore p: CBPeripheral) {
        guard cams[p.identifier] != nil else { central.cancel(p); return }
        link(cams[p.identifier]!).p = p
        p.delegate = self
        // Not wanted (no run took it back): let it go after a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let c = self.cams[p.identifier], c.want == .none else { return }
            self.central.cancel(p)
        }
    }

    public func central(_ central: BluetoothCentral, didConnect p: CBPeripheral) {
        guard let c = cams[p.identifier], c.want != .none else { central.cancel(p); return }
        let l = link(c)
        l.p = p
        l.reset()
        c.connected()
        c.state = .connecting
        p.delegate = self
        p.discoverServices([Self.service])
        publish()
    }

    public func central(_ central: BluetoothCentral, didFailToConnect p: CBPeripheral, error: Error?) {
        guard let c = cams[p.identifier] else { return }
        lost(c, p, error)
    }

    public func central(_ central: BluetoothCentral, didDisconnect p: CBPeripheral, error: Error?) {
        guard let c = cams[p.identifier] else { return }
        lost(c, p, error)
    }

    private func lost(_ c: GoProCamera, _ p: CBPeripheral, _ error: Error?) {
        var pairing = false
        if let e = error as NSError?, e.domain == CBErrorDomain {
            pairing = e.code == CBError.peerRemovedPairingInformation.rawValue || e.code == CBError.encryptionTimedOut.rawValue
        }
        let wasPair = c.want == .pair
        if c.lost(pairingLost: pairing) {
            central.connect(p)
        } else if wasPair && !c.saved {
            pairNote = c.note
            cams[c.id] = nil; links[c.id] = nil; central.release(c.id)
        }
        if !cams.values.contains(where: { $0.want == .stop }) { endBackground() }
        publish()
    }

    // MARK: CBPeripheralDelegate

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else { return }
        p.discoverCharacteristics(nil, for: s)
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let c = cams[p.identifier] else { return }
        let l = link(c)
        for ch in s.characteristics ?? [] { l.chars[ch.uuid] = ch }
        // Subscribing to an encrypted characteristic is what makes iOS pair, the first time.
        for u in Self.notify { if let ch = l.chars[u] { p.setNotifyValue(true, for: ch) } }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard let c = cams[p.identifier] else { return }
        if let e = error as NSError? {
            c.state = .error
            if e.domain == CBATTErrorDomain && (e.code == CBATTError.insufficientEncryption.rawValue || e.code == CBATTError.insufficientAuthentication.rawValue) {
                c.note = c.want == .pair ? "The GoPro didn't accept the pairing. Put it in pairing mode, tap Pair again and accept the iPhone's request."
                                         : "The GoPro has forgotten this iPhone. Forget it here and pair it again."
            } else {
                c.note = "Couldn't talk to the GoPro (\(e.localizedDescription))."
            }
            if c.want == .pair && !c.saved { pairNote = c.note; cams[c.id] = nil; links[c.id] = nil; central.release(c.id) }
            c.want = .none
            central.cancel(p)
            publish()
            return
        }
        let l = link(c)
        if ch.isNotifying { l.subscribed.insert(ch.uuid) }
        if !c.ready && Self.notify.allSatisfy({ l.subscribed.contains($0) }) {
            c.ready = true
            setup(c)
        }
    }

    /// First messages on every connection: say we're a third-party client, set the camera's clock from the phone's (so
    /// clip times match the run), ask its model, and read its status.
    private func setup(_ c: GoProCamera) {
        send(c, Self.cmd, GoProBLE.thirdPartyClient)
        for m in GoProBLE.clock(Date()) { send(c, Self.cmd, m) }
        send(c, Self.cmd, GoProBLE.hardwareInfo)
        pollStatus(c)
        startTick()
        publish()
    }

    // MARK: messages

    private func send(_ c: GoProCamera, _ u: CBUUID, _ bytes: [UInt8]) {
        link(c).queue[u, default: []].append(Data(bytes))
        pump(c, u)
    }

    /// One message in flight per characteristic, like GoPro's own SDK: the next goes when the answer arrives (or 3 s pass).
    private func pump(_ c: GoProCamera, _ u: CBUUID) {
        let l = link(c)
        guard c.ready, l.inflight[u] == nil, var q = l.queue[u], !q.isEmpty, let p = l.p, let ch = l.chars[u] else { return }
        let d = q.removeFirst()
        l.queue[u] = q
        l.inflight[u] = Date()
        p.writeValue(d, for: ch, type: .withResponse)
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let c = cams[p.identifier], let v = ch.value,
              let reqS = GoProBLE.request(for: ch.uuid.uuidString) else { return }
        let req = CBUUID(string: reqS), l = link(c)
        var a = l.asm[ch.uuid] ?? GoProBLE.Assembler()
        let msg = a.add(v)
        l.asm[ch.uuid] = a
        guard let m = msg, m.count >= 2 else { return }
        let b = [UInt8](m)
        l.inflight[req] = nil
        if req == Self.cmd {
            command(c, id: b[0], ok: b[1] == 0, rest: Array(b.dropFirst(2)))
        } else if req == Self.query && (b[0] == GoProBLE.Command.getStatus || b[0] == GoProBLE.Command.statusPush) && b[1] == 0 {
            c.apply(statuses: GoProBLE.statuses(Array(b.dropFirst(2))))
            act(c)
            publish()
        }
        pump(c, req)
    }

    public func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let c = cams[p.identifier], error != nil else { return }
        // A failed write gets no answer: free the slot.
        link(c).inflight[ch.uuid] = nil
        pump(c, ch.uuid)
    }

    private func command(_ c: GoProCamera, id: UInt8, ok: Bool, rest: [UInt8]) {
        switch id {
        case GoProBLE.Command.hardwareInfo where ok:
            let info = GoProBLE.hardwareInfo(rest)
            if let m = info.model { c.model = m }
            if let f = info.firmware { c.firmware = f }
            if c.want == .pair {
                c.saved = true
                c.auto = true
                c.deadline = nil
                save(c)
                c.note = "Paired"
                // Paired mid-run: join it.
                if runOn { c.begin(paused ? .pause : .record); c.note = "Paired"; act(c) } else { drop(c, state: .idle) }
            } else {
                save(c)
            }
            publish()
        case GoProBLE.Command.shutter:
            if !ok { c.shutterSent = nil }        // try again on the next status
        case GoProBLE.Command.sleep:
            finishStop(c)
        default:
            break
        }
    }

    private func pollStatus(_ c: GoProCamera) {
        let l = link(c)
        if l.queue[Self.query]?.isEmpty == false || l.inflight[Self.query] != nil { return }
        send(c, Self.query, GoProBLE.statusQuery)
    }

    /// Carries out what the camera's state says to do next.
    private func act(_ c: GoProCamera) {
        for step in c.next(now: Date(), sleepAfter: sleepAfter) {
            switch step {
            case .shutter(let on): send(c, Self.cmd, GoProBLE.shutter(on))
            case .sleep:
                send(c, Self.cmd, GoProBLE.sleep)
                // The camera may drop the link as it sleeps instead of answering.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.finishStop(c) }
            case .finish: finishStop(c)
            case .drop(let s): drop(c, state: s)
            }
        }
    }

    private func finishStop(_ c: GoProCamera) {
        guard c.want == .stop else { return }
        drop(c, state: .idle)
        if !cams.values.contains(where: { $0.want == .stop }) { endBackground() }
    }

    // MARK: the 3 s tick: keep-alive, status, timeouts

    private func startTick() {
        if tick != nil { return }
        tick = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.onTick() }
    }

    private func onTick() {
        let now = Date()
        var busy = false
        for c in Array(cams.values) {
            if c.timedOut(now: now) {
                let unsaved = !c.saved
                if unsaved { pairNote = c.note }
                drop(c, state: .error)
                continue
            }
            let l = link(c)
            for (u, t) in l.inflight where now.timeIntervalSince(t) > 3 { l.inflight[u] = nil; pump(c, u) }
            if c.ready {
                busy = true
                send(c, Self.set, GoProBLE.keepAlive)
                pollStatus(c)
            } else if c.want != .none { busy = true }
        }
        if !busy && !scanning { tick?.invalidate(); tick = nil }
        publish()
    }

    private func publish() {
        objectWillChange.send()
        onChange?()
    }

    /// For screenshot mode: a paired camera that follows the run, with no Bluetooth.
    public func simulate(name: String) {
        let c = GoProCamera(id: UUID(), name: name)
        c.saved = true
        c.state = .idle
        cams[c.id] = c
        publish()
    }

    /// For screenshot mode: the simulated cameras follow the run.
    public func simulateRun(_ on: Bool) {
        runOn = on
        for c in cams.values { c.state = on ? .recording : .idle }
        publish()
    }
}
#endif
