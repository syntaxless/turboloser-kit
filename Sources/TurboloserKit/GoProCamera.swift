import Foundation

/// One paired GoPro and what it is connected for, with the decisions Dragon Drive's camera code makes, kept apart from
/// Bluetooth so they can be tested anywhere. `GoProFleet` (iOS) owns the cameras, does the Bluetooth and carries out
/// the steps `next(now:sleepAfter:)` returns.
public final class GoProCamera {
    /// What a camera is connected for.
    public enum Want: String, Sendable {
        case none
        /// Pairing for the first time (on screen, camera in pairing mode).
        case pair
        /// A run is on: record, and start again after a drop.
        case record
        /// A run is on but filming was paused (car screen): shutter off, stay connected for a quick resume.
        case pause
        /// The run ended: shutter off, then sleep if asked, then disconnect.
        case stop
        /// Connect, read its status, disconnect (the Check button).
        case check
        /// Record about 5 s, then stop (the Test button).
        case test
    }

    public enum State: String, Sendable { case idle, connecting, connected, recording, paused, stopping, error }

    /// What the fleet should do next for this camera.
    public enum Step: Equatable, Sendable {
        case shutter(Bool)
        /// Send Sleep; the camera may drop the link instead of answering, so finish after a couple of seconds anyway.
        case sleep
        /// The stop is done: disconnect.
        case finish
        /// Disconnect now and show this state.
        case drop(State)
    }

    public let id: UUID
    public var name: String
    public var model = ""
    public var firmware = ""
    /// Records with every run ("Record with runs" switch).
    public var auto = true
    /// Paired and kept (an unpaired camera being paired is not).
    public var saved = false
    public var want: Want = .none
    public var state: State = .idle
    /// Why it is not recording, or the last result, in words for the screen.
    public var note = ""

    // Last status from the camera.
    public var busy = true, encoding = false, hot = false, statusSeen = false
    public var battery: Int?, videoLeft: Int?
    /// Connected, subscribed and set up.
    public var ready = false

    public var shutterSent: Date?
    public var stopSent = false, sleepSent = false
    public var testUntil: Date?
    /// Recorded during the current run.
    public var sawRecording = false
    /// Pairing, Check and Test give up after this.
    public var deadline: Date?

    public init(id: UUID, name: String) { self.id = id; self.name = name }

    /// "GoPro HERO12 Black" once the camera has said its model, else its Bluetooth name.
    public var label: String { model.isEmpty ? name : (model.lowercased().hasPrefix("gopro") ? model : "GoPro " + model) }

    /// A new connection: everything the camera said before is out of date.
    public func connected() {
        ready = false
        statusSeen = false
        busy = true
    }

    /// Takes a Get Status answer.
    public func apply(statuses s: [UInt8: Int]) {
        if let v = s[GoProBLE.Status.busy] { busy = v != 0 }
        if let v = s[GoProBLE.Status.encoding] { encoding = v != 0 }
        if let v = s[GoProBLE.Status.battery] { battery = v }
        if let v = s[GoProBLE.Status.videoLeft] { videoLeft = v }
        if let v = s[GoProBLE.Status.hot] { hot = v != 0 }
        statusSeen = true
    }

    /// Asks the camera to do `want` from the start (a new run, Check, Test, resume).
    public func begin(_ w: Want, deadline: Date? = nil) {
        want = w
        note = ""
        shutterSent = nil
        stopSent = false
        sleepSent = false
        testUntil = nil
        self.deadline = deadline
        if w == .record { sawRecording = false }
    }

    /// What to do next, from what the camera is connected for and its last status. Open GoPro's rule: send Set
    /// Shutter only when the camera is not busy, and do not resend while one is pending (4 s).
    public func next(now: Date = Date(), sleepAfter: Bool) -> [Step] {
        guard ready, statusSeen else { return [] }
        func paced() -> Bool { shutterSent.map { now.timeIntervalSince($0) > 4 } ?? true }
        switch want {
        case .record, .test:
            if encoding {
                state = .recording; note = ""; shutterSent = nil
                if want == .record { sawRecording = true }
                if want == .test {
                    if let until = testUntil {
                        if now >= until {
                            note = "Test recording worked."
                            want = .stop; stopSent = false; sleepSent = true; testUntil = nil
                            return next(now: now, sleepAfter: sleepAfter)
                        }
                    } else {
                        testUntil = now.addingTimeInterval(5)
                    }
                }
                return []
            }
            // A test that was recording and stopped by itself still worked.
            if want == .test && testUntil != nil { note = "Test recording worked."; want = .none; return [.drop(.idle)] }
            state = .connected
            if hot { note = "The GoPro is too hot to record." }
            else if videoLeft == 0 { note = "The GoPro's card is full or missing." }
            if !busy && paced() {
                shutterSent = now
                return [.shutter(true)]
            }
            return []
        case .pause:
            state = encoding ? .stopping : .paused
            if encoding && paced() {
                shutterSent = now
                return [.shutter(false)]
            }
            if !encoding { shutterSent = nil; note = "" }
            return []
        case .stop:
            state = .stopping
            if encoding && !stopSent {
                stopSent = true
                return [.shutter(false)]
            }
            if encoding { return [] }          // wait for the stop to show in the status
            if sleepAfter && !sleepSent {
                sleepSent = true
                return [.sleep]
            }
            return [.finish]
        case .check:
            note = ""
            want = .none
            return [.drop(.idle)]
        case .pair, .none:
            return []
        }
    }

    /// The link dropped or a connect failed. Returns whether to ask iOS to connect again (a run keeps trying for its
    /// whole length: out of range or a flat battery, and a camera turned on later in the run then starts recording).
    /// `pairingLost` is true for iOS's "peer removed pairing information" and "encryption timed out" errors.
    public func lost(pairingLost: Bool) -> Bool {
        ready = false
        if pairingLost {
            state = .error
            note = "The pairing is out of date. In iPhone Settings, Bluetooth, tap (i) next to the GoPro and Forget This Device, then pair it again here."
            if want != .record && want != .pause { want = .none }
            return false
        }
        switch want {
        case .record, .pause:
            state = .connecting
            note = "Lost the camera. Reconnecting..."
            return true
        case .pair:
            if note.isEmpty { note = "Couldn't pair. Put the GoPro in pairing mode and try again." }
            state = .error
            want = .none
            return false
        case .stop:
            // It went (asleep, or out of range) while stopping: that is the end of it.
            want = .none
            state = .idle
            return false
        default:
            want = .none
            if state != .error { state = .idle }
            return false
        }
    }

    /// Pairing, Check or Test ran out of time. Returns true when it gave up (then disconnect).
    public func timedOut(now: Date = Date()) -> Bool {
        guard let d = deadline, now > d, want == .pair || want == .check || want == .test else { return false }
        note = want == .pair ? "Couldn't find or pair the GoPro. Check it's in pairing mode and next to the phone."
                             : "The GoPro didn't answer. Check it's on, or asleep for less than 8 hours."
        want = .none
        state = .error
        deadline = nil
        return true
    }
}
