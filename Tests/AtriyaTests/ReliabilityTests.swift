import Foundation
import Testing
@testable import Atriya

/// Answers each request with the status and headers set up for its host,
/// and counts the requests per host – one host per test.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: (status: Int, headers: [String: String])] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        let (status, headers) = Self.lock.withLock {
            Self.counts[host, default: 0] += 1
            return Self.responses[host] ?? (204, [:])
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// A transport to a host of its own that answers with `status`.
    static func transport(status: Int = 204, headers: [String: String] = [:]) -> (HTTPTransport, host: String) {
        let host = "t\(UUID().uuidString.prefix(8).lowercased()).atriya.invalid"
        lock.withLock { responses[host] = (status, headers) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let transport = HTTPTransport(baseURL: URL(string: "https://\(host)")!, session: URLSession(configuration: configuration))
        return (transport, host)
    }

    static func requests(to host: String) -> Int { lock.withLock { counts[host] ?? 0 } }
}

private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "atriya-tests-\(UUID())")!
}

private func temporaryStore() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "atriya-\(UUID())/queue.json")
}

private func makeClient(
    defaults: UserDefaults = freshDefaults(),
    transport: EventTransport = MockTransport(),
    storeURL: URL? = nil,
    clock: TestClock = TestClock(),
    anonymous: Bool = false
) -> AtriyaClient {
    var options = Atriya.Options()
    options.trackAppLifecycle = false
    options.reportCrashes = false
    options.anonymous = anonymous
    return AtriyaClient(
        apiKey: "k",
        baseURL: URL(string: "http://localhost")!,
        options: options,
        context: .test,
        defaults: defaults,
        transport: transport,
        storeURL: storeURL,
        uptime: clock.now
    )
}

private func storedKeys(_ defaults: UserDefaults) -> [String] {
    Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("io.atriya.") }.map(withoutNamespace)).sorted()
}

@Suite struct ValuesJSONCantHoldTests {
    @Test func nanAndInfinityAreLeftOut() {
        let atriya = makeClient()
        atriya.record(type: "event", name: "speed", value: .nan, properties: ["ratio": .double(1 / 0.0), "ok": 1])
        let event = atriya.queue.pending.first
        #expect(event?.value == nil)
        #expect(event?.properties == ["ok": 1])
    }

    @Test func theyNeverHoldUpTheQueue() async {
        let (transport, host) = StubProtocol.transport()
        let atriya = makeClient(transport: transport)
        atriya.record(type: "event", name: "speed", value: -.infinity)
        for index in 0..<5 { atriya.record(type: "event", name: "e\(index)") }
        await atriya.queue.flush()
        #expect(StubProtocol.requests(to: host) == 1)
        #expect(atriya.queue.count == 0)
    }

    @Test func aBatchThatCantBeEncodedIsDroppedNotRetried() async {
        let (transport, host) = StubProtocol.transport()
        let poisoned = QueuedEvent(type: "event", value: .nan, occurredAt: Date())
        let batch = WireBatch(apiKey: "k", context: .test, events: [poisoned], sentAt: Date())
        #expect(await transport.send(batch) == .rejected)
        #expect(StubProtocol.requests(to: host) == 0)
    }

    @Test func persistingKeepsWorking() {
        let url = temporaryStore()
        let atriya = makeClient(storeURL: url)
        atriya.record(type: "event", name: "a")
        atriya.record(type: "event", name: "ratio", properties: ["r": .double(.nan)])
        atriya.queue.persist()
        let next = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        next.restore()
        #expect(next.pending.map(\.name) == ["a", "ratio"])
    }
}

@Suite struct ServerLimitTests {
    @Test func textsAreCutInUTF16UnitsBetweenCharacters() {
        let emoji = String(repeating: "🙂", count: 200)      // 400 UTF-16 units
        let atriya = makeClient()
        atriya.record(type: "event", name: emoji, path: "/" + String(repeating: "a", count: 3000))
        let event = atriya.queue.pending.first
        #expect(event?.name?.utf16.count == 256)
        #expect(event?.name == String(repeating: "🙂", count: 128))
        #expect(event?.path?.utf16.count == Limits.path)
    }

    @Test func propertiesFitIntoEightKilobytes() throws {
        let atriya = makeClient()
        atriya.record(type: "event", name: "big", properties: [
            "log": .string(String(repeating: "x", count: 20_000)),
            "plan": "pro",
            "seats": 3,
        ])
        let properties = try #require(atriya.queue.pending.first?.properties)
        #expect(properties["plan"] == "pro")
        #expect(properties["seats"] == 3)
        guard case .string(let log) = properties["log"] else {
            Issue.record("the long text should be shortened, not dropped")
            return
        }
        #expect(log.count < 8 * 1024)
        let json = try JSONEncoder().encode(properties)
        #expect(json.count <= 8 * 1024)
    }

    @Test func manyPropertiesAreDroppedUntilTheRestFits() throws {
        var many: [String: PropertyValue] = [:]
        for index in 0..<2_000 { many["key\(index)"] = .int(index) }
        let properties = try #require(Limits.properties(many))
        #expect(!properties.isEmpty)
        #expect(try JSONEncoder().encode(properties).count <= 8 * 1024)
    }

    @Test func aLongUserIDNoLongerSpoilsEveryBatch() {
        let atriya = makeClient(transport: MockTransport(identifyResults: [.retryLater]))
        atriya.identify(userId: String(repeating: "u", count: 400), email: nil, name: nil, properties: nil)
        atriya.record(type: "event", name: "after")
        #expect(atriya.userId?.utf16.count == 256)
        #expect(atriya.queue.pending.last?.userId?.utf16.count == 256)
        #expect(atriya.queue.pendingIdentifies.first?.userId.utf16.count == 256)
    }

    @Test func identifyLeavesOutAnEmailTheServerWouldRefuse() {
        let atriya = makeClient(transport: MockTransport(identifyResults: [.retryLater]))
        atriya.identify(userId: "u-1", email: "not an email", name: String(repeating: "n", count: 300), properties: nil)
        atriya.identify(userId: "u-2", email: "anna@example.com", name: "Anna", properties: nil)
        let identifies = atriya.queue.pendingIdentifies
        #expect(identifies.first?.email == nil)
        #expect(identifies.first?.name?.utf16.count == 128)
        #expect(identifies.last?.email == "anna@example.com")
    }

    @Test func theDeviceContextFits() {
        var context = DeviceContext.test
        context.appVersion = String(repeating: "9", count: 100)
        context.os = String(repeating: "o", count: 40)
        let limited = context.limited()
        #expect(limited.appVersion?.count == 64)
        #expect(limited.os.count == 32)
    }
}

@Suite struct BackoffTests {
    @Test func failedSendsPauseLongerAndLonger() async {
        let transport = MockTransport(fallback: .retryLater)
        let clock = TestClock()
        // Without jitter: always the longest possible pause.
        let queue = EventQueue(
            apiKey: "k", context: .test, transport: transport, storeURL: nil,
            uptime: clock.now, random: { $0.upperBound }
        )
        queue.enqueue(QueuedEvent(type: "event", occurredAt: Date()))

        await queue.flush()
        #expect(transport.batches.count == 1)
        await queue.flush()
        #expect(transport.batches.count == 1, "paused")
        clock.advance(14)
        await queue.flush()
        #expect(transport.batches.count == 1, "the first pause is 15 s")
        clock.advance(1)
        await queue.flush()
        #expect(transport.batches.count == 2)
        clock.advance(29)
        await queue.flush()
        #expect(transport.batches.count == 2, "the second pause is 30 s")
        clock.advance(1)
        await queue.flush()
        #expect(transport.batches.count == 3)
    }

    @Test func pausesStopGrowingAtTenMinutes() async {
        let transport = MockTransport(fallback: .retryLater)
        let clock = TestClock()
        let queue = EventQueue(
            apiKey: "k", context: .test, transport: transport, storeURL: nil,
            uptime: clock.now, random: { $0.upperBound }
        )
        queue.enqueue(QueuedEvent(type: "event", occurredAt: Date()))
        for _ in 0..<12 {
            await queue.flush()
            clock.advance(EventQueue.longestPause)
        }
        #expect(transport.batches.count == 12)
    }

    @Test func aDeliveryEndsThePause() async {
        let transport = MockTransport(results: [.retryLater, .delivered])
        let clock = TestClock()
        let queue = EventQueue(apiKey: "k", context: .test, transport: transport, storeURL: nil, uptime: clock.now)
        queue.enqueue(QueuedEvent(type: "event", occurredAt: Date()))
        await queue.flush()
        clock.advance(EventQueue.firstPause)
        await queue.flush()
        #expect(queue.count == 0)
        #expect(!queue.isPaused)
        queue.enqueue(QueuedEvent(type: "event", occurredAt: Date()))
        await queue.flush()
        #expect(queue.count == 0, "no pause after a delivery")
    }

    @Test func retryAfterFromTheServerWins() async {
        let transport = MockTransport(results: [.retryAfter(120)])
        let clock = TestClock()
        let queue = EventQueue(
            apiKey: "k", context: .test, transport: transport, storeURL: nil,
            uptime: clock.now, random: { $0.lowerBound }
        )
        queue.enqueue(QueuedEvent(type: "event", occurredAt: Date()))
        await queue.flush()
        clock.advance(119)
        await queue.flush()
        #expect(transport.batches.count == 1)
        clock.advance(1)
        await queue.flush()
        #expect(transport.batches.count == 2)
        #expect(queue.count == 0)
    }

    /// A platform that used up its daily allowance: 429 with the seconds until UTC midnight.
    @Test func aDailyLimitWaitsUntilMidnightAndKeepsTheEvents() async {
        let transport = MockTransport(results: [.retryAfter(6 * 3600)])
        let clock = TestClock()
        let queue = EventQueue(
            apiKey: "k", context: .test, transport: transport, storeURL: nil,
            uptime: clock.now, random: { $0.upperBound }
        )
        for index in 0..<3 { queue.enqueue(QueuedEvent(type: "event", name: "e\(index)", occurredAt: Date())) }
        await queue.flush()
        clock.advance(6 * 3600)
        await queue.flush()
        #expect(transport.batches.count == 1, "plus up to half an hour of spread")
        #expect(queue.count == 3)
        clock.advance(EventQueue.longestRetrySpread)
        await queue.flush()
        #expect(transport.batches.count == 2)
        #expect(queue.count == 0)
    }

    @Test func manyEventsDontStormAFailingServer() async throws {
        let transport = MockTransport(fallback: .retryLater)
        let atriya = makeClient(transport: transport)
        for index in 0..<90 {
            atriya.record(type: "event", name: "e\(index)")
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(transport.batches.count <= 1, "was one attempt per event before")
        #expect(atriya.queue.count == 90)
    }
}

@Suite struct HTTPResultTests {
    @Test func statusCodesBecomeResults() async {
        let batch = WireBatch(apiKey: "k", context: .test, events: [QueuedEvent(type: "event", occurredAt: Date())], sentAt: Date())
        #expect(await StubProtocol.transport(status: 204).0.send(batch) == .delivered)
        #expect(await StubProtocol.transport(status: 400).0.send(batch) == .rejected)
        #expect(await StubProtocol.transport(status: 503).0.send(batch) == .retryLater)
        #expect(await StubProtocol.transport(status: 408).0.send(batch) == .retryLater)
        #expect(await StubProtocol.transport(status: 429, headers: ["Retry-After": "120"]).0.send(batch) == .retryAfter(120))
    }

    @Test func retryAfterCanBeADate() {
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let later = "Mon, 26 Oct 2026 09:06:40 GMT"   // 1_793_005_600 – 5600 s later
        #expect(HTTPTransport.retryAfterSeconds(later, now: now) == 5_600)
        #expect(HTTPTransport.retryAfterSeconds("soon", now: now) == nil)
        #expect(HTTPTransport.retryAfterSeconds("-5", now: now) == nil)
        #expect(HTTPTransport.result(status: 503, retryAfter: "30") == .retryAfter(30))
    }
}

@Suite struct DuplicateTests {
    @Test func aFlushAfterTheBackgroundUpdatesTheFile() async {
        let url = temporaryStore()
        let clock = TestClock()
        let transport = MockTransport(results: [.retryLater], fallback: .delivered)
        let queue = EventQueue(apiKey: "k", context: .test, transport: transport, storeURL: url, uptime: clock.now)
        queue.enqueue(QueuedEvent(type: "event", name: "sent-once", occurredAt: Date()))
        // To the background while offline: written, the upload fails.
        queue.persist()
        await queue.flush()
        // Back in front, the next flush gets through; then the app crashes.
        clock.advance(EventQueue.firstPause)
        await queue.flush()
        #expect(transport.batches.count == 2)

        let nextLaunch = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        nextLaunch.restore()
        #expect(nextLaunch.count == 0, "delivered events don't come back")
    }

    @Test func eventsKeepTheirIDOnDiskAndOnTheWire() async throws {
        let url = temporaryStore()
        let before = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        let event = QueuedEvent(type: "event", name: "a", occurredAt: Date())
        before.enqueue(event)
        before.persist()

        let transport = MockTransport()
        let after = EventQueue(apiKey: "k", context: .test, transport: transport, storeURL: url)
        after.restore()
        await after.flush()
        #expect(transport.batches.first?.events.first?.id == event.id.uuidString.lowercased())
    }

    @Test func queuesOfOlderVersionsAreRestoredWithTheirIDs() throws {
        let url = temporaryStore()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let id = UUID()
        let legacy = """
            [{"id":"\(id.uuidString)","event":{"type":"pageview","path":"/Timer","visitorId":"v","occurredAt":800000000}}]
            """
        try Data(legacy.utf8).write(to: url)
        let queue = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        queue.restore()
        #expect(queue.pending.map(\.id) == [id])
        #expect(queue.pending.first?.path == "/Timer")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

@Suite struct QueueFileTests {
    @Test func everyAppAndKeyHasItsOwnFile() throws {
        let first = try #require(AtriyaClient.defaultStoreURL(apiKey: "atr_pk_one"))
        let second = try #require(AtriyaClient.defaultStoreURL(apiKey: "atr_pk_two"))
        #expect(first != second)
        #expect(first.deletingLastPathComponent() == AtriyaClient.storeDirectory())
        // Caches/<this app>/io.atriya/queue-….json, not right in the caches directory.
        let appFolder = first.deletingLastPathComponent().deletingLastPathComponent()
        #expect(first.deletingLastPathComponent().lastPathComponent == "io.atriya")
        #expect(appFolder.lastPathComponent != "Caches")
        #expect(appFolder.deletingLastPathComponent().lastPathComponent == "Caches")
        #expect(!first.lastPathComponent.contains("atr_pk"), "the key itself isn't in the name")
    }

    /// This test process runs outside the sandbox, like a Mac app from the
    /// web: the old shared file may be another app's and stays untouched.
    @Test func theSharedFileOfOlderVersionsIsOnlyAdoptedInTheSandbox() {
        #if os(macOS)
        #expect(!AtriyaClient.isSandboxed)
        #expect(AtriyaClient.legacyStoreURL() == nil)
        #endif
    }

    @Test func inTheSandboxTheOldFileIsMovedOver() throws {
        let legacy = temporaryStore()
        let current = temporaryStore()
        let old = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: legacy)
        old.enqueue(QueuedEvent(type: "event", name: "from 0.1.4", occurredAt: Date()))
        old.persist()

        let queue = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: current, legacyStoreURL: legacy)
        queue.restore()
        #expect(queue.pending.map(\.name) == ["from 0.1.4"])
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }
}

@Suite struct ErrorReportTests {
    private enum LoginError: Error { case wrongPassword(email: String) }

    @Test func onlyDomainCodeAndTypeAreSent() throws {
        let fileError = NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [
            NSFilePathErrorKey: "/Users/anna.mueller/Documents/Steuer 2025.pdf",
        ])
        let urlError = URLError(.timedOut, userInfo: [
            NSURLErrorFailingURLStringErrorKey: "https://api.example.com/reset?token=SECRET&email=anna@example.com",
        ])
        let file = Atriya.errorReport(fileError, properties: nil)
        #expect(file.name == "NSCocoaErrorDomain 260")
        #expect(file.properties == ["kind": "error", "errorType": "NSError", "errorDomain": "NSCocoaErrorDomain", "errorCode": 260])

        let url = Atriya.errorReport(urlError, properties: ["screen": "Reset"])
        #expect(url.name == "NSURLErrorDomain -1001")
        #expect(url.properties["errorDomain"] == "NSURLErrorDomain")
        #expect(url.properties["errorCode"] == -1001)
        #expect(url.properties["screen"] == "Reset")

        let swift = Atriya.errorReport(LoginError.wrongPassword(email: "anna@example.com"), properties: nil)
        #expect(swift.name.hasSuffix("LoginError 0"))
        let everything = "\(swift.name) \(swift.properties)"
        #expect(!everything.contains("anna"))
        #expect(!"\(file) \(url)".contains("SECRET") && !"\(file)".contains("anna.mueller"))
    }
}

@Suite struct OptOutTests {
    @Test func anOptOutForgetsTheInstallAndUserID() {
        let defaults = freshDefaults()
        let atriya = makeClient(defaults: defaults)
        atriya.record(type: "event", name: "before")
        atriya.userId = "u-1"
        let before = atriya.visitorId
        #expect(storedKeys(defaults) == ["io.atriya.installId", "io.atriya.userId"])

        atriya.isOptedOut = true
        #expect(storedKeys(defaults) == ["io.atriya.optedOut"])

        atriya.isOptedOut = false
        #expect(storedKeys(defaults).isEmpty, "opting in stores nothing")
        atriya.record(type: "event", name: "after")
        #expect(atriya.queue.pending.last?.visitorId != before, "a new install ID")
        #expect(atriya.queue.pending.last?.userId == nil)
    }

    @Test func anOptOutBeforeStartForgetsThemToo() {
        let defaults = freshDefaults()
        defaults.set("old-install", forKey: "io.atriya.installId")
        defaults.set("u-1", forKey: "io.atriya.userId")
        AtriyaClient.setOptedOut(true, in: defaults)
        #expect(storedKeys(defaults) == ["io.atriya.optedOut"])
    }

    @Test func anOptOutSetElsewhereForgetsThemAtTheNextEvent() {
        let defaults = freshDefaults()
        let atriya = makeClient(defaults: defaults)
        atriya.record(type: "event", name: "before")
        defaults.set(true, forKey: Atriya.optOutKey)
        atriya.record(type: "event", name: "ignored")
        #expect(storedKeys(defaults) == ["io.atriya.optedOut"])
    }

    @Test func deletingLocalDataLeavesNothingBehind() async {
        let defaults = freshDefaults()
        let url = temporaryStore()
        let transport = MockTransport(fallback: .retryLater, identifyResults: [.retryLater])
        let atriya = makeClient(defaults: defaults, transport: transport, storeURL: url)
        await MainActor.run { atriya.activate() }
        atriya.identify(userId: "u-1", email: "anna@example.com", name: nil, properties: nil)
        atriya.queue.persist()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(storedKeys(defaults) == ["io.atriya.installId", "io.atriya.lastAppVersion", "io.atriya.userId"])

        atriya.deleteLocalData()
        #expect(storedKeys(defaults).isEmpty)
        #expect(atriya.queue.count == 0)
        #expect(atriya.queue.pendingIdentifies.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func deletingLocalDataKeepsTheOptOut() {
        let defaults = freshDefaults()
        let atriya = makeClient(defaults: defaults)
        atriya.isOptedOut = true
        atriya.deleteLocalData()
        #expect(storedKeys(defaults) == ["io.atriya.optedOut"])
        #expect(atriya.isOptedOut)
    }
}

@Suite struct IdentityTests {
    @Test func concurrentFirstEventsShareOneInstallID() {
        for _ in 0..<20 {
            let atriya = makeClient(transport: MockTransport(fallback: .retryLater))
            DispatchQueue.concurrentPerform(iterations: 8) { _ in atriya.record(type: "event", name: "x") }
            #expect(Set(atriya.queue.pending.compactMap(\.visitorId)).count == 1)
        }
    }

    @Test func identifyIsRetriedUntilItArrives() async {
        let transport = MockTransport(identifyResults: [.retryLater, .delivered])
        let clock = TestClock()
        let atriya = makeClient(transport: transport, clock: clock)
        atriya.identify(userId: "u-1", email: "anna@example.com", name: "Anna", properties: ["plan": "pro"])
        await atriya.queue.flush()
        #expect(atriya.queue.pendingIdentifies.count == 1, "offline: kept")
        clock.advance(EventQueue.longestPause)
        await atriya.queue.flush()
        #expect(atriya.queue.pendingIdentifies.isEmpty)
        #expect(transport.identifyCalls.map(\.userId) == ["u-1", "u-1"])
        #expect(transport.identifyCalls.last?.email == "anna@example.com")
    }

    @Test func identifyCallsSurviveARestart() {
        let url = temporaryStore()
        let atriya = makeClient(transport: MockTransport(identifyResults: [.retryLater]), storeURL: url)
        atriya.identify(userId: "u-1", email: nil, name: "Anna", properties: nil)
        atriya.queue.persist()

        let nextLaunch = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        nextLaunch.restore()
        #expect(nextLaunch.pendingIdentifies.map(\.name) == ["Anna"])
    }

    @Test func theLatestIdentifyPerUserWins() {
        let atriya = makeClient(transport: MockTransport(identifyResults: [.retryLater, .retryLater]))
        atriya.identify(userId: "u-1", email: nil, name: "Old", properties: nil)
        atriya.identify(userId: "u-1", email: nil, name: "New", properties: nil)
        #expect(atriya.queue.pendingIdentifies.map(\.name) == ["New"])
    }

    @Test func anOptOutDropsWaitingIdentifyCalls() {
        let atriya = makeClient(transport: MockTransport(identifyResults: [.retryLater]))
        atriya.identify(userId: "u-1", email: nil, name: nil, properties: nil)
        atriya.isOptedOut = true
        #expect(atriya.queue.pendingIdentifies.isEmpty)
    }
}
