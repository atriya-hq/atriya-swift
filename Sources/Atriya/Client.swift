import CryptoKit
import Foundation
import os
#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

private let log = Logger(subsystem: "io.atriya.sdk", category: "client")

/// `UserDefaults` is thread-safe, only not marked `Sendable`.
private struct UncheckedDefaults: @unchecked Sendable {
    let defaults: UserDefaults
}

/// The running SDK instance behind the static `Atriya` API.
final class AtriyaClient: @unchecked Sendable {
    let apiKey: String
    let options: Atriya.Options
    let queue: EventQueue
    private let transport: EventTransport
    private let defaults: UserDefaults
    private let context: DeviceContext
    private let storeURL: URL?
    private let legacyStoreURL: URL?

    private let lock = NSLock()
    private var currentScreen: String?
    private var foregroundSince: Date?
    private var backgroundSince: Date?
    /// The install ID once read or created – created only once, also when the
    /// first events come from several threads at the same time.
    private var installId: String?
    private var observers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    #if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
    private var crashReporter: AnyObject?
    #endif

    private enum Keys {
        static let installId = "io.atriya.installId"
        static let userId = "io.atriya.userId"
        static let optedOut = Atriya.optOutKey
        static let lastAppVersion = "io.atriya.lastAppVersion"
        /// Kept per server and key (see `Names`); the opt-out holds for all of them.
        static let perKey = [installId, userId, lastAppVersion]
    }

    /// Where this client keeps install ID, user ID and the last app version: the names of
    /// `Keys` with a hash of server and key (`io.atriya.installId.1a2b…`). A debug build with a
    /// test key and the release build, or two keys in one app, share none of them.
    struct Names: Sendable {
        let installId: String
        let userId: String
        let lastAppVersion: String

        init(apiKey: String, baseURL: URL) {
            let suffix = "." + AtriyaClient.namespace(apiKey: apiKey, baseURL: baseURL)
            installId = Keys.installId + suffix
            userId = Keys.userId + suffix
            lastAppVersion = Keys.lastAppVersion + suffix
        }
    }

    let names: Names
    /// The identifiers of all keys are forgotten once after an opt-out set elsewhere, not at
    /// every event.
    private var forgotAfterOptOut = false

    init(
        apiKey: String,
        baseURL: URL,
        options: Atriya.Options,
        context: DeviceContext,
        defaults: UserDefaults = .standard,
        transport: EventTransport? = nil,
        storeURL: URL? = nil,
        legacyStoreURL: URL? = nil,
        uptime: @escaping @Sendable () -> TimeInterval = { EventQueue.monotonicSeconds() }
    ) {
        self.apiKey = apiKey
        self.options = options
        self.context = context.limited()
        self.defaults = defaults
        self.storeURL = storeURL
        self.legacyStoreURL = legacyStoreURL
        self.names = Names(apiKey: apiKey, baseURL: baseURL)
        // Before anything can read the install ID – events may come from other threads as soon
        // as the client is published.
        if !options.anonymous { Self.adoptEarlierIdentity(in: defaults, names: names) }
        let transport = transport ?? HTTPTransport(baseURL: baseURL)
        self.transport = transport
        let optOut = UncheckedDefaults(defaults: defaults)
        self.queue = EventQueue(
            apiKey: apiKey,
            context: self.context,
            transport: transport,
            // Anonymous: events that couldn't be sent stay in memory only.
            storeURL: options.anonymous ? nil : storeURL,
            legacyStoreURL: options.anonymous ? nil : legacyStoreURL,
            anonymous: options.anonymous,
            isOptedOut: { AtriyaClient.isOptedOut(in: optOut.defaults) },
            uptime: uptime
        )
    }

    // MARK: - Where the queue lives

    /// `Caches/<bundle ID>/io.atriya/queue-<key hash>.json`: an app's own
    /// file also where apps share the caches directory (Mac apps outside the
    /// sandbox, command-line tools), and one per key.
    static func defaultStoreURL(apiKey: String, bundle: Bundle = .main) -> URL? {
        let hash = SHA256.hash(data: Data(apiKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return storeDirectory(bundle: bundle)?.appending(path: "queue-\(hash).json")
    }

    static func storeDirectory(bundle: Bundle = .main) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let owner = (bundle.bundleIdentifier ?? ProcessInfo.processInfo.processName)
            .map { $0.isLetter || $0.isNumber || ".-_".contains($0) ? String($0) : "_" }
            .joined()
        return caches
            .appending(path: owner.isEmpty ? "app" : owner, directoryHint: .isDirectory)
            .appending(path: "io.atriya", directoryHint: .isDirectory)
    }

    /// Where 0.1.4 and older kept the queue, right in the caches directory.
    /// Only in the sandbox is that directory the app's own – elsewhere the
    /// file may belong to another app and is left alone.
    static func legacyStoreURL() -> URL? {
        guard isSandboxed else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "io.atriya.queue.json")
    }

    static var isSandboxed: Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        #else
        true
        #endif
    }

    // MARK: - Identity

    /// A hash of server and key. Trailing slashes of the server don't count.
    static func namespace(apiKey: String, baseURL: URL) -> String {
        var server = baseURL.absoluteString
        while server.hasSuffix("/") { server.removeLast() }
        return SHA256.hash(data: Data("\(server)|\(apiKey)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Earlier versions kept install ID, user ID and the last app version under one name for
    /// every key. The first key that starts after the update takes them over – all keys of an
    /// app are its own – and from there no other key gets them.
    private static func adoptEarlierIdentity(in defaults: UserDefaults, names: Names) {
        let moves = [(Keys.installId, names.installId), (Keys.userId, names.userId), (Keys.lastAppVersion, names.lastAppVersion)]
        for (earlier, now) in moves {
            guard let value = defaults.object(forKey: earlier) else { continue }
            if defaults.object(forKey: now) == nil { defaults.set(value, forKey: now) }
            defaults.removeObject(forKey: earlier)
        }
    }

    /// Removes these kinds for every server and key, and under the names of earlier versions.
    private static func removeAll(_ kinds: [String], in defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys
        where kinds.contains(where: { key == $0 || key.hasPrefix($0 + ".") }) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Anonymous per-install ID (no IDFA, no tracking permission needed).
    /// Reinstalling the app starts a new one. None in anonymous mode: the
    /// backend derives one per day instead.
    var visitorId: String? {
        guard !options.anonymous else { return nil }
        return lock.withLock {
            if let installId { return installId }
            let id = defaults.string(forKey: names.installId) ?? UUID().uuidString.lowercased()
            defaults.set(id, forKey: names.installId)
            installId = id
            return id
        }
    }

    var userId: String? {
        get { options.anonymous ? nil : defaults.string(forKey: names.userId) }
        set {
            guard !options.anonymous else { return }
            defaults.set(newValue?.truncated(toUTF16: Limits.userId), forKey: names.userId)
        }
    }

    var isOptedOut: Bool {
        get { Self.isOptedOut(in: defaults) }
        set {
            lock.withLock {
                if newValue { installId = nil }
                forgotAfterOptOut = newValue
            }
            Self.setOptedOut(newValue, in: defaults)
            // What was recorded before the opt-out doesn't go out after it.
            if newValue { queue.clear() }
        }
    }

    /// The opt-out lives in the app's user defaults (`Atriya.optOutKey`), so
    /// it holds across launches and can be set before `Atriya.start`.
    static func isOptedOut(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: Keys.optedOut)
    }

    /// An opt-out also forgets the install and user ID – of every key: the
    /// consent to keep an identifier on the device is withdrawn with it. Opting
    /// in again starts with a new install ID. Opting in stores nothing.
    static func setOptedOut(_ optedOut: Bool, in defaults: UserDefaults) {
        if optedOut {
            defaults.set(true, forKey: Keys.optedOut)
            forgetIdentifiers(in: defaults)
        } else {
            defaults.removeObject(forKey: Keys.optedOut)
        }
    }

    private static func forgetIdentifiers(in defaults: UserDefaults) {
        removeAll([Keys.installId, Keys.userId], in: defaults)
    }

    /// Everything this SDK keeps on the device except the opt-out: install
    /// and user ID, the last app version and what is waiting to be sent.
    func deleteLocalData() {
        lock.withLock {
            installId = nil
            currentScreen = nil
        }
        Self.deleteLocalData(in: defaults, files: [storeURL, legacyStoreURL])
        queue.clear()
    }

    /// The same without a running client, e.g. before `Atriya.start`: all
    /// queues of this app, whatever key they were for.
    static func deleteLocalData(in defaults: UserDefaults, files: [URL?]? = nil) {
        removeAll(Keys.perKey, in: defaults)
        let urls = files ?? [storeDirectory(), legacyStoreURL()]
        for url in urls.compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Recording

    /// Events carry the current screen unless they name one – except
    /// MetricKit's reports (`diagnostic`): they arrive on a later launch, when
    /// the screen has nothing to do with them.
    func record(
        type: String,
        name: String? = nil,
        value: Double? = nil,
        path: String? = nil,
        properties: [String: PropertyValue]? = nil,
        at date: Date = Date(),
        diagnostic: Bool = false
    ) {
        guard !isOptedOut else {
            forgetIdentifiersAfterOptOut()
            return
        }
        let screen: String? = lock.withLock {
            if type == "pageview", let path { currentScreen = path }
            return currentScreen
        }
        // Measuring without asking, the app can't vouch for free text it didn't write: an exception's message is
        // whatever raised it put there – Core Data, for one, writes the values of an object into it. Name and class
        // still go along.
        let properties = diagnostic && options.anonymous
            ? properties?.filter { $0.key != "exceptionMessage" }
            : properties
        let event = QueuedEvent(
            type: type,
            name: name,
            value: value,
            path: path ?? (diagnostic ? nil : screen),
            properties: properties,
            userId: userId,
            visitorId: visitorId,
            occurredAt: date,
            isDiagnostic: diagnostic
        )
        // Once enough is waiting, send at once – unless the last attempt
        // failed: then the pause decides, not every new event.
        if queue.enqueue(event.limited()) >= options.flushAt, !queue.isPaused {
            Task { await queue.flush() }
        }
    }

    /// An opt-out the app set in the user defaults itself (e.g. synced from
    /// another device) forgets the identifiers too.
    private func forgetIdentifiersAfterOptOut() {
        let first = lock.withLock { () -> Bool in
            installId = nil
            defer { forgotAfterOptOut = true }
            return !forgotAfterOptOut
        }
        if first {
            Self.forgetIdentifiers(in: defaults)
        } else {
            // Cheap at every event: what this client may have written since.
            for key in [names.installId, names.userId] where defaults.object(forKey: key) != nil {
                defaults.removeObject(forKey: key)
            }
        }
    }

    func identify(userId: String, email: String?, name: String?, properties: [String: AtriyaValue]?) {
        guard !isOptedOut, !options.anonymous else { return }
        guard !userId.isEmpty else {
            log.error("Atriya.identify needs a user ID; the call was ignored.")
            return
        }
        let identify = PendingIdentify(
            userId: userId, email: email, name: name, properties: properties?.propertyValues
        ).limited()
        if identify.userId.utf16.count < userId.utf16.count {
            log.error("Atriya.identify: user IDs are cut to \(Limits.userId) characters.")
        }
        self.userId = identify.userId
        // Kept with the events and retried like them until it arrives.
        queue.enqueue(identify: identify)
        Task { [queue] in await queue.flush() }
    }

    // MARK: - Setup

    /// Restores events from an earlier launch and reports installs and updates
    /// – in anonymous mode it removes what earlier launches stored instead –,
    /// starts the flush timer and hooks into the app lifecycle and MetricKit.
    @MainActor
    func activate() {
        if options.anonymous {
            forgetStoredIdentity()
        } else {
            if isOptedOut { forgetIdentifiersAfterOptOut() }
            queue.restore()
            recordInstallOrUpdate()
        }
        startTimer()
        if options.trackAppLifecycle { observeLifecycle() }
        #if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
        if options.reportCrashes {
            crashReporter = CrashReporter.register { [weak self] reports in
                guard let self else { return }
                for report in reports {
                    self.record(
                        type: report.type, name: report.name, properties: report.properties, at: report.date, diagnostic: true
                    )
                }
                Task { await self.queue.flush() }
            }
        }
        #endif
        Task { await queue.flush() }
    }

    /// Removes what a launch without anonymous mode left on the device: the
    /// install and user ID, the last app version and the events waiting on
    /// disk – they carry the install ID and are dropped, not sent.
    private func forgetStoredIdentity() {
        Self.removeAll(Keys.perKey, in: defaults)
        for url in [storeURL, legacyStoreURL].compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func recordInstallOrUpdate() {
        guard let version = context.appVersion else { return }
        let previous = defaults.string(forKey: names.lastAppVersion)
        if previous == nil {
            record(type: "app_install", properties: ["version": .string(version)])
        } else if previous != version {
            record(type: "app_update", properties: ["from": .string(previous ?? ""), "to": .string(version)])
        }
        defaults.set(version, forKey: names.lastAppVersion)
    }

    // MARK: - Timer

    /// At least a second; NaN falls back to the default.
    private var foregroundInterval: TimeInterval {
        options.flushInterval.isNaN ? Atriya.Options().flushInterval : max(options.flushInterval, 1)
    }

    /// Apps that keep running in the background (location, workouts, audio)
    /// send less often there, so the radio can rest.
    private var backgroundInterval: TimeInterval { max(foregroundInterval, 60) }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.queue.flush() }
        }
        Self.schedule(timer, every: foregroundInterval)
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    private func setTimerInterval(_ interval: TimeInterval) {
        guard let timer = lock.withLock({ self.timer }) else { return }
        Self.schedule(timer, every: interval)
    }

    /// With 10 % leeway (at most a minute), so the system can bundle the
    /// wake-up with others.
    private static func schedule(_ timer: DispatchSourceTimer, every interval: TimeInterval) {
        let leeway = DispatchTimeInterval.milliseconds(Int(min(interval * 100, 60_000)))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    }

    // MARK: - App lifecycle

    @MainActor
    private func observeLifecycle() {
        #if os(watchOS)
        let active = WKApplication.didBecomeActiveNotification
        let inactive = WKApplication.didEnterBackgroundNotification
        #elseif os(iOS) || os(visionOS)
        let active = UIApplication.didBecomeActiveNotification
        let inactive = UIApplication.didEnterBackgroundNotification
        #else
        let active = NSApplication.didBecomeActiveNotification
        let inactive = NSApplication.didResignActiveNotification
        #endif
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: active, object: nil, queue: nil) { [weak self] _ in
            self?.didBecomeActive()
        })
        observers.append(center.addObserver(forName: inactive, object: nil, queue: nil) { [weak self] _ in
            self?.didEnterBackground()
        })
        #if os(macOS)
        // Quitting while in front doesn't resign active first.
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) {
            [weak self] _ in self?.queue.persist()
        })
        #endif
    }

    /// Short app switches (under a minute) continue the same foreground period.
    static let resumeGrace: TimeInterval = 60

    func didBecomeActive(now: Date = Date()) {
        let isNewOpen = lock.withLock { () -> Bool in
            defer {
                if foregroundSince == nil { foregroundSince = now }
                backgroundSince = nil
            }
            guard foregroundSince == nil else { return false }
            guard let backgroundSince else { return true }
            return now.timeIntervalSince(backgroundSince) >= Self.resumeGrace
        }
        setTimerInterval(foregroundInterval)
        if isNewOpen { record(type: "app_open", at: now) }
    }

    func didEnterBackground(now: Date = Date()) {
        let seconds = lock.withLock { () -> Int? in
            backgroundSince = now
            guard let since = foregroundSince else { return nil }
            foregroundSince = nil
            let elapsed = now.timeIntervalSince(since)
            return elapsed.isFinite ? Int(min(max(elapsed, 0), 1e9).rounded()) : nil
        }
        if let seconds {
            record(type: "app_background", properties: ["foregroundSeconds": .int(seconds)], at: now)
        }
        setTimerInterval(backgroundInterval)
        // Write first, so nothing is lost if the system suspends the app
        // mid-upload, then send and rewrite the file with what is still pending.
        queue.persist()
        let queue = self.queue
        #if os(macOS)
        // macOS doesn't suspend apps that lose focus.
        Task {
            await queue.flush()
            queue.persist()
        }
        #else
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Atriya: send analytics") { expired in
            guard !expired else {
                queue.persist()
                return
            }
            let done = DispatchSemaphore(value: 0)
            Task {
                await queue.flush()
                queue.persist()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 20)
        }
        #endif
    }
}
