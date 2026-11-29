import Foundation
import os

private let log = Logger(subsystem: "io.atriya.sdk", category: "queue")

/// Buffers events and `identify` calls in memory and sends them in batches.
/// When the app goes to the background the buffer is written to disk, so it
/// survives termination and goes out on the next launch.
final class EventQueue: @unchecked Sendable {
    /// The backend accepts at most 100 events per request.
    static let batchLimit = 100
    /// And requests of up to 512 KB (1 MB from the release that goes with SDK
    /// 0.2.0); a larger one would be refused, and every event in it dropped. A
    /// batch stays below 400 KB of events, which one event never comes near:
    /// a crash report takes about 32 KB.
    static let batchBytes = 400 * 1024
    /// Upper bound while the backend is unreachable; the oldest events go first.
    static let maxStored = 1000
    /// `identify` calls waiting – the latest per user.
    static let maxIdentifies = 20
    /// The pause after a failed attempt: 15 s, doubling with every further
    /// failure up to 10 minutes, each time somewhere between half and all of it.
    static let firstPause: TimeInterval = 15
    static let longestPause: TimeInterval = 600
    /// The longest wait a server's `Retry-After` gets: a day, as when a platform used up its
    /// daily allowance and the server asks to wait until UTC midnight.
    static let longestRetryAfter: TimeInterval = 86_400
    /// Spread after a long wait, so the devices of an app don't all send at the same moment:
    /// up to a tenth of the wait, at most half an hour.
    static let longestRetrySpread: TimeInterval = 1800

    private let lock = NSLock()
    private var events: [QueuedEvent] = []
    private var identifies: [PendingIdentify] = []
    private var isFlushing = false
    private var failures = 0
    /// Uptime (`uptime()`) before which nothing is sent.
    private var pausedUntil: TimeInterval?

    private let apiKey: String
    private let context: DeviceContext
    private let transport: EventTransport
    private let storeURL: URL?
    /// Where 0.1.4 and older kept the queue; read once and deleted.
    private let legacyStoreURL: URL?
    private let anonymous: Bool
    private let isOptedOut: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    /// Seconds on a clock that keeps running while the device sleeps and
    /// ignores changes to the time of day – for the pauses.
    private let uptime: @Sendable () -> TimeInterval
    private let random: @Sendable (ClosedRange<Double>) -> Double

    init(
        apiKey: String,
        context: DeviceContext,
        transport: EventTransport,
        storeURL: URL?,
        legacyStoreURL: URL? = nil,
        anonymous: Bool = false,
        isOptedOut: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() },
        uptime: @escaping @Sendable () -> TimeInterval = { EventQueue.monotonicSeconds() },
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.apiKey = apiKey
        self.context = context
        self.transport = transport
        self.storeURL = storeURL
        self.legacyStoreURL = legacyStoreURL
        self.anonymous = anonymous
        self.isOptedOut = isOptedOut
        self.now = now
        self.uptime = uptime
        self.random = random
    }

    /// `CLOCK_MONOTONIC` counts on during sleep on Apple platforms.
    static func monotonicSeconds() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    var count: Int { lock.withLock { events.count } }

    var pending: [QueuedEvent] { lock.withLock { events } }

    var pendingIdentifies: [PendingIdentify] { lock.withLock { identifies } }

    /// After a failed attempt, until the pause is over.
    var isPaused: Bool {
        lock.withLock { pausedUntil.map { uptime() < $0 } ?? false }
    }

    /// Adds an event and returns the new queue length.
    @discardableResult
    func enqueue(_ event: QueuedEvent) -> Int {
        lock.withLock {
            events.append(event)
            if events.count > Self.maxStored {
                events.removeFirst(events.count - Self.maxStored)
            }
            return events.count
        }
    }

    /// Adds an `identify` call; an earlier one for the same user is replaced.
    func enqueue(identify: PendingIdentify) {
        lock.withLock {
            identifies.removeAll { $0.userId == identify.userId }
            identifies.append(identify)
            if identifies.count > Self.maxIdentifies {
                identifies.removeFirst(identifies.count - Self.maxIdentifies)
            }
        }
    }

    /// Sends everything queued, `identify` calls first, then the events
    /// batch by batch. A failed attempt pauses sending (see `firstPause`,
    /// or as long as the server's `Retry-After` says); until then calls
    /// return at once, as they do while a flush is running. After an opt-out
    /// it sends nothing and drops what is waiting.
    func flush() async {
        let started = lock.withLock { () -> Bool in
            if isFlushing { return false }
            if let pausedUntil, uptime() < pausedUntil { return false }
            isFlushing = true
            return true
        }
        guard started else { return }
        var delivered = false
        defer {
            lock.withLock { isFlushing = false }
            // Events written at the last trip to the background that are now
            // delivered must not come back after a crash.
            if delivered { updateFileOnDisk() }
        }

        while true {
            // Checked before every request: the opt-out can come while sending,
            // or be set in the user defaults by the app (e.g. synced from
            // another device) without going through the client.
            if isOptedOut() {
                clear()
                return
            }
            if let identify = lock.withLock({ identifies.first }) {
                let result = await transport.identify(identify.payload(apiKey: apiKey))
                guard proceed(after: result) else { return }
                if result == .rejected {
                    log.error("Atriya refused an identify call; check the API key and the user ID.")
                }
                lock.withLock { identifies.removeAll { $0.id == identify.id } }
                delivered = true
                continue
            }
            let batch = Self.batch(from: lock.withLock { Array(events.prefix(Self.batchLimit)) })
            guard !batch.isEmpty else { return }
            let body = WireBatch(
                apiKey: apiKey, context: context, events: batch, sentAt: now(), anonymous: anonymous
            )
            let result = await transport.send(body)
            guard proceed(after: result) else { return }
            if result == .rejected {
                log.error("Atriya refused a batch of \(batch.count) events; check the API key.")
            }
            let sent = Set(batch.map(\.id))
            lock.withLock { events.removeAll { sent.contains($0.id) } }
            delivered = true
        }
    }

    /// The oldest of `events` that fit into `batchBytes` of JSON, measured as
    /// the event is kept – about what it takes in the request. At least one.
    static func batch(from events: [QueuedEvent]) -> [QueuedEvent] {
        let encoder = JSONEncoder()
        var bytes = 0
        var batch: [QueuedEvent] = []
        for event in events {
            bytes += (try? encoder.encode(event).count) ?? 0
            guard batch.isEmpty || bytes <= batchBytes else { break }
            batch.append(event)
        }
        return batch
    }

    /// Whether to go on after an attempt; a failure starts the next pause.
    private func proceed(after result: DeliveryResult) -> Bool {
        lock.withLock {
            switch result {
            case .delivered, .rejected:
                failures = 0
                pausedUntil = nil
                return true
            case .retryLater:
                failures += 1
                let pause = min(Self.longestPause, Self.firstPause * pow(2, Double(min(failures - 1, 10))))
                pausedUntil = uptime() + pause / 2 + random(0...(pause / 2))
                return false
            case .retryAfter(let seconds):
                // The events stay queued; only sending waits.
                failures += 1
                let wait = min(max(seconds, 1), Self.longestRetryAfter)
                pausedUntil = uptime() + wait + random(0...min(wait / 10, Self.longestRetrySpread))
                return false
            }
        }
    }

    /// Drops everything waiting, in memory and on disk – after an opt-out,
    /// nothing recorded before it goes out either.
    func clear() {
        lock.withLock {
            events.removeAll()
            identifies.removeAll()
        }
        persist()
    }

    /// Writes the queue to disk, or removes the file when nothing is pending
    /// – also after an opt-out. MetricKit's reports stay in memory only: no
    /// crash report or other diagnostic is ever written to the device.
    func persist() {
        guard let storeURL else { return }
        if isOptedOut() {
            lock.withLock {
                events.removeAll()
                identifies.removeAll()
            }
        }
        let stored = lock.withLock { Stored(events: events.filter { !$0.isDiagnostic }, identifies: identifies) }
        do {
            if stored.isEmpty {
                if FileManager.default.fileExists(atPath: storeURL.path) {
                    try FileManager.default.removeItem(at: storeURL)
                }
            } else {
                try FileManager.default.createDirectory(
                    at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try stored.encoded().write(to: storeURL, options: .atomic)
            }
        } catch {
            log.error("Atriya couldn't persist its queue: \(error.localizedDescription)")
        }
    }

    /// Rewrites the file only if there is one, i.e. since the last trip to
    /// the background – in the foreground the queue lives in memory.
    private func updateFileOnDisk() {
        guard let storeURL, FileManager.default.fileExists(atPath: storeURL.path) else { return }
        persist()
    }

    /// Loads what an earlier launch persisted and deletes the file. After
    /// an opt-out it is only deleted.
    func restore() {
        // The older file first: what it holds happened before.
        for url in [legacyStoreURL, storeURL].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url) else { continue }
            try? FileManager.default.removeItem(at: url)
            guard !isOptedOut(), let stored = Stored.decode(data) else { continue }
            lock.withLock {
                let known = Set(events.map(\.id))
                events.insert(contentsOf: stored.events.filter { !known.contains($0.id) }.map { $0.limited() }, at: 0)
                if events.count > Self.maxStored {
                    events.removeFirst(events.count - Self.maxStored)
                }
                for identify in stored.identifies where !identifies.contains(where: { $0.userId == identify.userId }) {
                    identifies.insert(identify.limited(), at: 0)
                }
                if identifies.count > Self.maxIdentifies {
                    identifies.removeFirst(identifies.count - Self.maxIdentifies)
                }
            }
        }
    }

    /// The file: events and `identify` calls. 0.1.4 and older wrote a list of
    /// `{ id, event }`.
    private struct Stored: Codable {
        var events: [QueuedEvent]
        var identifies: [PendingIdentify]

        var isEmpty: Bool { events.isEmpty && identifies.isEmpty }

        /// Entries JSON can't hold are left out instead of failing the whole file.
        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(self) { return data }
            let writable = Stored(
                events: events.filter { (try? encoder.encode($0)) != nil },
                identifies: identifies.filter { (try? encoder.encode($0)) != nil }
            )
            return try encoder.encode(writable)
        }

        static func decode(_ data: Data) -> Stored? {
            let decoder = JSONDecoder()
            if let stored = try? decoder.decode(Stored.self, from: data) { return stored }
            guard let legacy = try? decoder.decode([LegacyEntry].self, from: data) else { return nil }
            return Stored(
                events: legacy.map { entry in
                    var event = entry.event
                    event.id = entry.id
                    return event
                },
                identifies: []
            )
        }
    }

    private struct LegacyEntry: Decodable {
        var id: UUID
        var event: QueuedEvent
    }
}
