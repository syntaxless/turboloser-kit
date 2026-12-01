import Foundation

/// A crash-safe record of the run (or drive) being recorded right now.
///
/// While a run records, every reading is appended to a file as it arrives, so a run survives the app being closed
/// from the app switcher, iOS ending it in the background, or a crash: the next launch finds the run with `pending()`
/// and saves it (or carries on with it, for a Bluetooth relaunch). This is Dragon Drive's DriveRecorder file, taken
/// out of the app so the Dyno Logger records the same way.
///
/// On disk, in `directory`:
/// - `current.json`: the run's description (`meta`), any JSON the app chooses (id, start time, vehicle, source...).
///   It is small and rewritten whole (atomically) by `begin` and `updateMeta`.
/// - `current.jsonl`: one JSON object per line, one line per reading, appended. A crash can cut the last line short;
///   `pending()` drops a line that is not complete JSON, so everything before it is kept.
///
/// Both files are readable and writable with the phone locked, once it has been unlocked since it was turned on
/// (`completeUntilFirstUserAuthentication`), because a run started by Siri or CarPlay records with the phone locked.
///
/// Writes go to the file at once (the OS keeps them if the app crashes) and are forced to the disk every
/// `flushEvery` readings and by `flush()`, which an app calls when it goes to the background, so a power loss or a
/// kernel panic costs at most that many readings.
///
/// Thread-safe: `append` may be called from any thread (Dragon Drive calls it from CoreLocation and Bluetooth).
public final class RunJournal: @unchecked Sendable {
    /// A run left on disk by an earlier launch.
    public struct Pending: Sendable {
        /// The `current.json` written by `begin` or `updateMeta`.
        public let meta: Data
        /// The complete lines of `current.jsonl`, in order, without their newlines.
        public let lines: [Data]

        /// `meta` decoded with the journal's decoder (default `JSONDecoder` date strategy, as `begin` encodes it).
        public func meta<T: Decodable>(as type: T.Type) -> T? {
            try? JSONDecoder().decode(type, from: meta)
        }

        /// `meta` as a JSON object, for apps that use JSONSerialization (Dragon Drive).
        public var metaObject: [String: Any]? {
            (try? JSONSerialization.jsonObject(with: meta)) as? [String: Any]
        }

        /// Every line that decodes as `T`, in order; a line that does not is skipped.
        public func records<T: Decodable>(as type: T.Type) -> [T] {
            let dec = JSONDecoder()
            return lines.compactMap { try? dec.decode(type, from: $0) }
        }

        /// Every line as a JSON object, for apps that use JSONSerialization.
        public var objects: [[String: Any]] {
            lines.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        }
    }

    public let directory: URL
    /// Readings between forced writes to the disk. Dragon Drive uses 15 for Phone GPS (1 Hz) and 25 for a RaceBox
    /// (25 Hz): about once a second either way, or every 15 s for 1 Hz.
    public var flushEvery: Int

    public var metaURL: URL { directory.appendingPathComponent("current.json") }
    public var linesURL: URL { directory.appendingPathComponent("current.jsonl") }

    /// True between `begin` (or `resume`) and `close` or `discard`.
    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return handle != nil }

    private var handle: FileHandle?
    private var unflushed = 0
    private let lock = NSLock()
    private let encoder = JSONEncoder()

    /// `directory` is created if needed. Each app keeps its own (Dragon Drive: Application Support/DriveRecorder).
    public init(directory: URL, flushEvery: Int = 15) {
        self.directory = directory
        self.flushEvery = max(1, flushEvery)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: RunJournal.protection)
    }

    /// The usual place: Application Support/<name>.
    public static func standard(_ name: String, flushEvery: Int = 15) -> RunJournal {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return RunJournal(directory: base.appendingPathComponent(name, isDirectory: true), flushEvery: flushEvery)
    }

    // MARK: recording

    /// Starts a new run: writes `meta` and an empty readings file, replacing whatever was there. Call `pending()`
    /// first on launch, or an interrupted run is lost.
    public func begin(meta: Data) throws {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
        try write(meta, to: metaURL)
        try? FileManager.default.removeItem(at: linesURL)
        guard FileManager.default.createFile(atPath: linesURL.path, contents: nil, attributes: RunJournal.protection) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: linesURL)
        unflushed = 0
    }

    public func begin<M: Encodable>(_ meta: M) throws {
        try begin(meta: try encoder.encode(meta))
    }

    /// For Dragon Drive's JSONSerialization dictionaries.
    public func begin(metaObject: [String: Any]) throws {
        try begin(meta: try JSONSerialization.data(withJSONObject: metaObject))
    }

    /// Rewrites the run's description (a device that connected later, the weather fetched at the start...).
    public func updateMeta(_ meta: Data) {
        try? write(meta, to: metaURL)
    }

    public func updateMeta<M: Encodable>(_ meta: M) {
        if let d = try? encoder.encode(meta) { updateMeta(d) }
    }

    /// Carries on with the run already on disk (Dragon Drive's RaceBox drive after iOS relaunched the app for the
    /// RaceBox): new lines are appended after the old ones. False when there is no run on disk.
    @discardableResult
    public func resume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
        guard FileManager.default.fileExists(atPath: metaURL.path) else { return false }
        if !FileManager.default.fileExists(atPath: linesURL.path) {
            FileManager.default.createFile(atPath: linesURL.path, contents: nil, attributes: RunJournal.protection)
        }
        guard let h = try? FileHandle(forWritingTo: linesURL) else { return false }
        _ = try? h.seekToEnd()
        // A line cut short by the crash would join the next one: start on a fresh line.
        if let r = try? FileHandle(forReadingFrom: linesURL) {
            if let size = try? r.seekToEnd(), size > 0 {
                try? r.seek(toOffset: size - 1)
                let last = (try? r.read(upToCount: 1)) ?? Data()
                if last != Data([0x0A]) { try? h.write(contentsOf: Data([0x0A])) }
            }
            try? r.close()
        }
        handle = h
        unflushed = 0
        return true
    }

    /// Appends readings that are already JSON (one object each, no newlines). Does nothing when no run is open.
    public func append(lines: [Data]) {
        if lines.isEmpty { return }
        var out = Data()
        for l in lines { out.append(l); out.append(0x0A) }
        lock.lock(); defer { lock.unlock() }
        guard let h = handle else { return }
        try? h.write(contentsOf: out)
        unflushed += lines.count
        if unflushed >= flushEvery { flushLocked() }
    }

    public func append<T: Encodable>(_ records: [T]) {
        append(lines: records.compactMap { try? encoder.encode($0) })
    }

    public func append<T: Encodable>(_ record: T) {
        append([record])
    }

    /// For Dragon Drive's JSONSerialization dictionaries.
    public func append(objects: [[String: Any]]) {
        append(lines: objects.compactMap { try? JSONSerialization.data(withJSONObject: $0) })
    }

    /// Forces what was written to the disk. Call it when the app goes to the background or is about to end.
    public func flush() {
        lock.lock(); defer { lock.unlock() }
        flushLocked()
    }

    /// Stops writing but keeps the files (read them with `pending()`, then `discard()` once the run is saved).
    public func close() {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
    }

    /// Stops writing and removes the run from disk: it was saved, or it is not wanted.
    public func discard() {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: linesURL)
    }

    // MARK: launch

    /// The run on disk, if any: one that an earlier launch did not finish, or this one's (after `close`). It is left
    /// on disk; `discard()` it once it has been saved, so a crash while saving does not lose it.
    public func pending() -> Pending? {
        lock.lock(); defer { lock.unlock() }
        guard let meta = try? Data(contentsOf: metaURL) else { return nil }
        var lines: [Data] = []
        if let data = try? Data(contentsOf: linesURL) {
            for part in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                let line = Data(part)
                // A line cut short by a crash is not valid JSON; skip it, keep the rest.
                if (try? JSONSerialization.jsonObject(with: line)) != nil { lines.append(line) }
            }
        }
        return Pending(meta: meta, lines: lines)
    }

    /// Only the run's description from disk, without reading its readings: which run is in the journal now.
    public func storedMeta() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return try? Data(contentsOf: metaURL)
    }

    public func storedMeta<T: Decodable>(as type: T.Type) -> T? {
        storedMeta().flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    // MARK: private

    private func flushLocked() {
        try? handle?.synchronize()
        unflushed = 0
    }

    private func closeLocked() {
        guard let h = handle else { return }
        try? h.synchronize()
        try? h.close()
        handle = nil
        unflushed = 0
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    private static var protection: [FileAttributeKey: Any]? {
        #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return nil
        #endif
    }
}
