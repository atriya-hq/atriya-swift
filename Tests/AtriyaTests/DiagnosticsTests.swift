import Foundation
import Testing
@testable import Atriya

/// A MetricKit report from `Fixtures`, as `jsonRepresentation()` writes it.
func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite struct FlatJSONTests {
    @Test func readsWhatJSONHolds() throws {
        let json = #"{"list": [1, -2.5, true, false, null, "x", 1e3], "empty": {}, "none": [], "nested": {"a": {"b": [[]]}}}"#
        let root = try #require(FlatJSON(Data(json.utf8))?.root)
        let list = root["list"]?.elements ?? []
        #expect(list.count == 7)
        #expect(list[0].int == 1)
        #expect(list[1].double == -2.5)
        #expect(list[1].int == nil, "not a whole number")
        #expect(list[2].bool == true)
        #expect(list[3].bool == false)
        #expect(list[4].string == nil && list[4].int == nil)
        #expect(list[5].string == "x")
        #expect(list[6].int == 1000)
        #expect(root["empty"]?["anything"] == nil)
        #expect(root["none"]?.elements.isEmpty == true)
        #expect(root["nested"]?["a"]?["b"]?.elements.first?.elements.isEmpty == true)
        #expect(root["missing"] == nil)
        #expect(root["list"]?.string == nil, "an array isn't a string")
    }

    @Test func readsEscapesAndUnicode() throws {
        let json = #"{"text": "\"quoted\" back\\slash \/ \b\f\n\r\t é 🙂 ünï 🙂", "lone": "\ud83d!"}"#
        let root = try #require(FlatJSON(Data(json.utf8))?.root)
        #expect(root["text"]?.string == "\"quoted\" back\\slash / \u{08}\u{0C}\n\r\t é 🙂 ünï 🙂")
        #expect(root["lone"]?.string == "\u{FFFD}!")
    }

    /// Addresses and 64-bit codes: what fits into Int stays whole.
    @Test func readsLargeNumbers() throws {
        let json = "[9223372036854775807, -9223372036854775808, 18446744073709551615]"
        let numbers = try #require(FlatJSON(Data(json.utf8))?.root.elements)
        #expect(numbers[0].int == Int.max)
        #expect(numbers[1].int == Int.min)
        #expect(numbers[2].int == nil)
        #expect(numbers[2].double == Double(UInt64.max))
    }

    @Test func refusesWhatIsntJSON() {
        for text in ["", " ", "{", "[1 2]", #"{"a" 1}"#, #"{"a":1,}"#, "[1,]", #""open"#, "{} x", "tru", "[01x]", #"{"a":"\x"}"#] {
            #expect(FlatJSON(Data(text.utf8)) == nil, "\(text)")
        }
    }

    /// JSONSerialization gives up at 512 levels; this reader doesn't, and releasing the
    /// document doesn't recurse either.
    @Test func readsAnyDepth() throws {
        let depth = 100_000
        let json = Data((String(repeating: "[", count: depth) + "7" + String(repeating: "]", count: depth)).utf8)
        #expect((try? JSONSerialization.jsonObject(with: json)) == nil)
        var value = try #require(FlatJSON(json)?.root)
        for _ in 0..<depth {
            guard let inner = value.elements.first else { break }
            value = inner
        }
        #expect(value.int == 7)
    }
}

/// A client that doesn't send (every attempt fails), with defaults and queue file of its own.
private func diagnosticsClient(
    defaults: UserDefaults = UserDefaults(suiteName: "atriya-tests-\(UUID())")!,
    storeURL: URL? = nil,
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
        transport: MockTransport(fallback: .retryLater),
        storeURL: storeURL
    )
}

private func temporaryQueueFile() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "atriya-\(UUID())/queue.json")
}

/// MetricKit's reports arrive on a later launch and are recorded apart from other events.
@Suite struct DiagnosticEventTests {
    @Test func reportsCarryNoScreen() {
        let atriya = diagnosticsClient()
        atriya.record(type: "pageview", path: "/Timer")
        atriya.record(type: "error", name: "Crash: EXC_CRASH (SIGKILL)", properties: ["kind": "crash"], diagnostic: true)
        atriya.record(type: "app_exits", properties: ["to": "2026-11-08T00:00:00Z"], diagnostic: true)
        atriya.record(type: "event", name: "timer_started")
        // A handled error still happened on the screen that is open.
        atriya.record(type: "error", name: "NSURLErrorDomain -1001", properties: ["kind": "error"])
        #expect(atriya.queue.pending.map(\.path) == ["/Timer", nil, nil, "/Timer", "/Timer"])
    }

    /// Measuring without asking, an exception's message stays on the device – Core Data writes an object's values
    /// into it. With consent it goes along, as do name and class in either mode.
    @Test func anonymousModeLeavesTheExceptionMessageOut() {
        let crash: [String: PropertyValue] = [
            "kind": "crash",
            "exceptionName": "NSInvalidArgumentException",
            "exceptionClass": "NSException",
            "exceptionMessage": #"(entity: Task; id: 0x8a1f…; data: { name = "Kunde A"; })"#,
        ]
        let anonymous = diagnosticsClient(anonymous: true)
        anonymous.record(type: "error", name: "Crash: EXC_CRASH (SIGABRT)", properties: crash, diagnostic: true)
        let sent: [String: PropertyValue] = anonymous.queue.pending.first?.properties ?? [:]
        #expect(sent["exceptionMessage"] == nil)
        #expect(sent["exceptionName"] == "NSInvalidArgumentException")
        #expect(sent["exceptionClass"] == "NSException")
        #expect(sent["kind"] == "crash")

        let withConsent = diagnosticsClient(anonymous: false)
        withConsent.record(type: "error", name: "Crash: EXC_CRASH (SIGABRT)", properties: crash, diagnostic: true)
        let kept: [String: PropertyValue] = withConsent.queue.pending.first?.properties ?? [:]
        #expect(kept["exceptionMessage"] == crash["exceptionMessage"])

        // An event the app records itself keeps what the app put into it.
        anonymous.record(type: "event", name: "own", properties: ["exceptionMessage": "mine"])
        #expect(anonymous.queue.pending.last?.properties?["exceptionMessage"] == "mine")
    }

    @Test func reportsAreNeverWrittenToTheDevice() {
        let url = temporaryQueueFile()
        let atriya = diagnosticsClient(storeURL: url)
        atriya.record(type: "event", name: "kept")
        atriya.record(type: "error", name: "Crash: EXC_CRASH (SIGKILL)", properties: ["kind": "crash"], diagnostic: true)
        atriya.record(type: "app_exits", properties: ["to": "2026-11-08T00:00:00Z"], diagnostic: true)
        atriya.queue.persist()
        let nextLaunch = EventQueue(apiKey: "k", context: .test, transport: MockTransport(), storeURL: url)
        nextLaunch.restore()
        #expect(nextLaunch.pending.map(\.name) == ["kept"])

        // With nothing else waiting there is no file at all; the report waits in memory.
        let other = temporaryQueueFile()
        let onlyReports = diagnosticsClient(storeURL: other)
        onlyReports.record(type: "error", name: "Hang: 4 sec", properties: ["kind": "hang"], diagnostic: true)
        onlyReports.queue.persist()
        #expect(!FileManager.default.fileExists(atPath: other.path))
        #expect(onlyReports.queue.count == 1)
    }

    @Test func reportsMayTakeThirtyTwoKilobytes() throws {
        let atriya = diagnosticsClient()
        let stack: [String: PropertyValue] = ["frames": .string(String(repeating: "SwiftUICore +0x3b6d8c\n", count: 1000))]
        atriya.record(type: "error", name: "Crash: EXC_BREAKPOINT (SIGTRAP)", properties: stack, diagnostic: true)
        atriya.record(type: "error", name: "NSCocoaErrorDomain 260", properties: stack)
        atriya.record(type: "error", properties: ["frames": .string(String(repeating: "x", count: 40_000))], diagnostic: true)
        let pending = atriya.queue.pending
        #expect(pending[0].properties == stack, "kept whole")
        #expect(Limits.jsonLength(try #require(pending[1].properties)) <= Limits.propertiesJSON)
        #expect(Limits.jsonLength(try #require(pending[2].properties)) <= Limits.diagnosticJSON)
        #expect(Limits.jsonLength(try #require(pending[2].properties)) > Limits.propertiesJSON)
    }

    @Test func inAnonymousModeReportsCarryNoIDsAndNothingIsStored() {
        let defaults = UserDefaults(suiteName: "atriya-tests-\(UUID())")!
        let url = temporaryQueueFile()
        let atriya = diagnosticsClient(defaults: defaults, storeURL: url, anonymous: true)
        atriya.record(type: "error", name: "Crash: EXC_CRASH (SIGKILL)", properties: ["kind": "crash"], diagnostic: true)
        atriya.record(type: "app_exits", properties: ["to": "2026-11-08T00:00:00Z"], diagnostic: true)
        atriya.queue.persist()
        #expect(atriya.queue.pending.allSatisfy { $0.visitorId == nil && $0.userId == nil })
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("io.atriya.") }.isEmpty)
    }
}

/// Lists and objects exist for the SDK's own reports (the threads of a crash); what apps pass
/// stays flat.
@Suite struct PropertyValueTests {
    @Test func listsAndObjectsGoOutAsJSONAndComeBack() throws {
        let thread: PropertyValue = .object(["number": 1, "main": true, "frames": "SimpleTime +0x1a2b"])
        let event = QueuedEvent(type: "error", properties: ["kind": "crash", "threads": .array([thread])], occurredAt: Date())
        let batch = WireBatch(apiKey: "k", context: .test, events: [event], sentAt: Date())
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(batch)) as? [String: Any])
        let properties = try #require((json["events"] as? [[String: Any]])?.first?["properties"] as? [String: Any])
        let threads = try #require(properties["threads"] as? [[String: Any]])
        #expect(threads.first?["number"] as? Int == 1)
        #expect(threads.first?["main"] as? Bool == true)
        #expect(threads.first?["frames"] as? String == "SimpleTime +0x1a2b")

        let decoded = try JSONDecoder().decode(QueuedEvent.self, from: JSONEncoder().encode(event))
        #expect(decoded.properties == event.properties)
    }

    @Test func appPropertiesKeepTheirValues() {
        let values: [String: AtriyaValue] = ["plan": "pro", "seats": 3, "ratio": 2.5, "billable": true]
        #expect(values.propertyValues == ["plan": "pro", "seats": 3, "ratio": 2.5, "billable": true])
    }

    @Test func numbersJSONCantHoldAreLeftOutAlsoWhenNested() {
        let properties: [String: PropertyValue] = ["list": .array([1, .double(.nan)]), "ok": 1]
        #expect(Limits.properties(properties) == ["ok": 1])
    }
}

// MARK: - Crash reports

/// The binaries of the fixtures' app.
private let simpleTime: Set<String> = ["SimpleTime", "SimpleTimeKit"]

private func text(_ value: PropertyValue?) -> String {
    guard case .string(let text) = value else { return "" }
    return text
}

private func lines(_ value: PropertyValue?) -> [String] {
    text(value).split(separator: "\n").map(String.init)
}

/// A thread as the report sends it.
private struct SentThread {
    var number: Int
    var main: Bool
    var frames: [String]
    var omitted: Int
}

private func sentThreads(_ report: DiagnosticParser.Report) -> [SentThread] {
    guard case .array(let threads) = report.properties["threads"] else { return [] }
    return threads.compactMap { thread in
        guard case .object(let thread) = thread, case .int(let number) = thread["number"] else { return nil }
        let omitted: Int = if case .int(let omitted) = thread["omitted"] { omitted } else { 0 }
        return SentThread(number: number, main: thread["main"] == true, frames: lines(thread["frames"]), omitted: omitted)
    }
}

@Suite struct CrashReportTests {
    /// SwiftUI stacks run deep: 300 frames on the main thread here, the app's own frames 205
    /// down. MetricKit nests every caller one level deeper, which JSONSerialization refuses –
    /// 0.1.5 lost such reports.
    @Test func aDeepSwiftUICrashComesWithAllItsFramesAndThreads() throws {
        let json = try fixture("crash-swiftui")
        #expect((try? JSONSerialization.jsonObject(with: json)) == nil)
        let report = try #require(DiagnosticParser.crash(from: json, appBinaries: simpleTime))
        #expect(report.name == "Crash: EXC_BREAKPOINT (SIGTRAP)")
        #expect(report.properties["terminationReason"] == "Namespace SIGNAL, Code 5 Trace/BPT trap: 5")
        let frames = lines(report.properties["frames"])
        #expect(frames.count == 300)
        #expect(frames.first == "libswiftCore.dylib +0x3e4c8")
        #expect(frames[205] == "SimpleTime +0x2f4c8")
        #expect(frames[208] == "SimpleTimeKit +0x14c3c")
        #expect(frames.last == "dyld +0x14bb4")
        #expect(report.properties["framesOmitted"] == nil)
        #expect(report.properties["crashedThread"] == 0)

        // The crashed main thread isn't sent twice. First the threads running the app's code,
        // then the others with their top five frames.
        let threads = sentThreads(report)
        #expect(threads.map(\.number) == [3, 6, 1, 2, 4, 5])
        #expect(threads.map(\.frames.count) == [14, 8, 5, 3, 5, 3])
        #expect(threads.map(\.omitted) == [0, 0, 8, 0, 7, 0])
        #expect(!threads.contains { $0.main })
        #expect(threads.first?.frames[3] == "SimpleTimeKit +0x2a7c4")
        #expect(report.properties["threadsOmitted"] == nil)

        #expect(report.properties["appBinaries"] == "SimpleTime\nSimpleTimeKit")
        let images = lines(report.properties["binaryImages"])
        #expect(images.first == "7A1D2E3F-4B5C-3D6E-8F70-81A2B3C4D5E6 libswiftCore.dylib")
        #expect(images.contains("9E8D8DE8-794B-3F11-9C1C-4D3C1B2F8E10 SimpleTime"))
        #expect(images.contains("2B3C4D5E-6F70-3819-8A2B-3C4D5E6F7081 libswift_Concurrency.dylib"), "from a thread")
        #expect(!images.contains { $0.hasSuffix(" CFNetwork") }, "only in frames that weren't sent")
        #expect(Set(images.map { $0.split(separator: " ")[1] }).count == images.count, "each binary once")
        #expect(Limits.jsonLength(report.properties) <= Limits.diagnosticJSON)
    }

    @Test func aSIGKILLWithoutReason() throws {
        let report = try #require(DiagnosticParser.crash(from: fixture("crash-sigkill"), appBinaries: simpleTime))
        #expect(report.name == "Crash: EXC_CRASH (SIGKILL)")
        #expect(report.properties["kind"] == "crash")
        #expect(report.properties["exceptionType"] == "EXC_CRASH")
        #expect(report.properties["signal"] == "SIGKILL")
        #expect(report.properties["exceptionCode"] == 0)
        #expect(report.properties["terminationReason"] == nil)
        #expect(report.properties["osVersion"] == "iPhone OS 18.6.2 (22G100)")
        #expect(report.properties["isTestFlightApp"] == false)
        #expect(lines(report.properties["frames"]).first == "libsystem_kernel.dylib +0xce4")
        #expect(sentThreads(report).map(\.number) == [1])
    }

    /// A watchdog's reason says what it waited for – longer than the 500 characters 0.1.5
    /// kept. The UUID in it names the user's persona on the device and is left out.
    @Test func aWatchdogKeepsItsWholeReason() throws {
        let report = try #require(DiagnosticParser.crash(from: fixture("crash-watchdog"), appBinaries: simpleTime))
        #expect(report.name == "Crash: EXC_CRASH (SIGKILL)")
        let reason = text(report.properties["terminationReason"])
        #expect(reason.hasPrefix("Namespace FRONTBOARD, Code 0x8badf00d"))
        #expect(reason.contains("scene-update watchdog transgression: app<com.lacodea.simpletime(UUID)>:2214"))
        #expect(reason.contains("WatchdogVisibility: Background"))
        #expect(reason.hasSuffix("maxTerminationResistance:Interactive>"))
        #expect(reason.utf16.count > 500)
        #expect(!reason.contains("6F0C1B2A"))
        #expect(lines(report.properties["frames"])[5] == "SimpleTimeKit +0x3b2d0")
    }

    @Test func reasonsAreCutAtAThousandCharacters() throws {
        let reason = String(repeating: "WatchdogCPUStatistics ", count: 100)
        let json = #"{"diagnosticMetaData": {"exceptionType": 10, "signal": 9, "terminationReason": "\#(reason)"}}"#
        let report = try #require(DiagnosticParser.crash(from: Data(json.utf8)))
        #expect(text(report.properties["terminationReason"]).utf16.count == 1000)
        #expect(report.properties["frames"] == nil && report.properties["crashedThread"] == nil, "no stacks")
    }

    @Test func anObjectiveCExceptionNamesItself() throws {
        let report = try #require(DiagnosticParser.crash(from: fixture("crash-objc-exception"), appBinaries: simpleTime))
        #expect(report.name == "Crash: EXC_CRASH (SIGABRT)")
        #expect(report.properties["exceptionName"] == "NSRangeException")
        #expect(report.properties["exceptionClass"] == "NSException")
        #expect(report.properties["exceptionMessage"] == "*** -[__NSArrayM objectAtIndex:]: index 3 beyond bounds [0 .. 2]")
        #expect(lines(report.properties["frames"])[10] == "SimpleTime +0x4d2a8")
    }

    /// Should a report name the exception like MetricKit's property; messages are cut to 500.
    @Test func anExceptionReasonUnderThePropertysName() throws {
        let message = String(repeating: "m", count: 800)
        let json = #"""
            {"diagnosticMetaData": {"exceptionType": 10, "signal": 6, "exceptionReason": {
              "exceptionName": "NSInternalInconsistencyException", "className": "NSException", "composedMessage": "\#(message)"}}}
            """#
        let report = try #require(DiagnosticParser.crash(from: Data(json.utf8)))
        #expect(report.properties["exceptionName"] == "NSInternalInconsistencyException")
        #expect(text(report.properties["exceptionMessage"]).utf16.count == 500)
    }

    /// The crashed thread isn't the main thread: the main thread comes along with it.
    @Test func aBadAccessComesWithTheMainThreadAndTheRegion() throws {
        let report = try #require(DiagnosticParser.crash(from: fixture("crash-bad-access"), appBinaries: simpleTime))
        #expect(report.name == "Crash: EXC_BAD_ACCESS (SIGSEGV)")
        #expect(report.properties["exceptionCode"] == 1)
        #expect(report.properties["isTestFlightApp"] == true)
        #expect(report.properties["crashedThread"] == 2)
        #expect(lines(report.properties["frames"]).first == "SimpleTimeKit +0x1f0a8")
        let threads = sentThreads(report)
        #expect(threads.map(\.number) == [0, 1, 3])
        #expect(threads.map(\.main) == [true, false, false])
        #expect(threads.first?.frames.count == 14)
        #expect(threads.first?.frames.last == "dyld +0x14bb4")

        // The app's container is named by a UUID of this install; it is left out.
        let region = text(report.properties["virtualMemoryRegionInfo"])
        #expect(region.hasPrefix("0x0000000000000010 is not in any region."))
        #expect(region.contains("/var/containers/Bundle/Application/UUID/SimpleTime.app/SimpleTime"))
        #expect(!region.contains("5D3C2B1A"))
        #expect(region.utf16.count == 500)
    }

    @Test func userFoldersAreLeftOutOfTheSystemsTexts() {
        #expect(DiagnosticParser.withoutIdentifiers("mapped file /Users/anna.mueller/Library/Caches/x.db") ==
            "mapped file /Users/USER/Library/Caches/x.db")
    }
}

// MARK: - The budget

private let testBinaries: [String: (uuid: String, load: Int)] = [
    "SimpleTime": ("9E8D8DE8-794B-3F11-9C1C-4D3C1B2F8E10", 0x102B14000),
    "SimpleTimeKit": ("4C2B9A71-0D3E-3B5F-8A6C-1E9F7D2B4A60", 0x1035C8000),
    "SwiftUICore": ("3F1C7A0E-2B4D-3C5E-9A8B-7D6E5F4A3B2C", 0x1C5E40000),
    "libdispatch.dylib": ("9C8B7A6F-5E4D-3C2B-8A19-08F7E6D5C4B3", 0x199D40000),
    "libsystem_kernel.dylib": ("70B89F27-1634-3580-A695-57CDB41D7743", 0x1DFC80000),
]

private typealias TestFrame = (binary: String, offset: Int)

/// A crash report as a device writes it, with these threads – each a chain of frames from the
/// innermost out.
private func crashJSON(_ threads: [[TestFrame]], attributed: Int) -> Data {
    let stacks = threads.enumerated().map { number, frames in
        var chain = ""
        for (depth, frame) in frames.enumerated() {
            let binary = testBinaries[frame.binary]!
            chain += #"{"binaryUUID": "\#(binary.uuid)", "offsetIntoBinaryTextSegment": \#(binary.load), "sampleCount": 1, "#
            chain += #""binaryName": "\#(frame.binary)", "address": \#(binary.load + frame.offset)"#
            chain += depth < frames.count - 1 ? #", "subFrames": ["# : "}" + String(repeating: "]}", count: frames.count - 1)
        }
        return #"{"threadAttributed": \#(number == attributed), "callStackRootFrames": [\#(chain)]}"#
    }
    let meta = #""appVersion": "1.4", "appBuildVersion": "12", "osVersion": "iPhone OS 27.1 (24B83)", "deviceType": "iPhone18,2", "exceptionType": 1, "signal": 11, "exceptionCode": 2"#
    let json = #"{"callStackTree": {"callStackPerThread": true, "callStacks": [\#(stacks.joined(separator: ", "))]}, "diagnosticMetaData": {\#(meta)}}"#
    return Data(json.utf8)
}

@Suite struct StackBudgetTests {
    /// Runaway recursion 2000 frames deep, and 40 more threads: what goes along stays within
    /// 32 KB, the most telling first, and what doesn't is counted.
    @Test func aHugeCrashStaysWithinThirtyTwoKilobytes() throws {
        func thread(_ depth: Int, _ binary: String = "libsystem_kernel.dylib", appFrameAt appDepth: Int? = nil) -> [TestFrame] {
            (0..<depth).map { index in (binary: index == appDepth ? "SimpleTimeKit" : binary, offset: 0x1000 + 4 * index) }
        }
        var stacks = [thread(300, "SwiftUICore"), thread(20), thread(20), thread(2000, "SimpleTime")]
        stacks += (0..<20).map { _ in thread(100, "libdispatch.dylib", appFrameAt: 10) }
        stacks += (0..<17).map { _ in thread(20) }
        #expect(stacks.count == 41)
        let report = try #require(DiagnosticParser.crash(from: crashJSON(stacks, attributed: 3), appBinaries: simpleTime))
        let properties = report.properties
        #expect(Limits.jsonLength(properties) <= Limits.diagnosticJSON)

        let frames = lines(properties["frames"])
        #expect(frames.count == 512)
        #expect(frames.first == "SimpleTime +0x1000")
        #expect(frames.last == "SimpleTime +0x17fc")
        #expect(properties["framesOmitted"] == 1488)
        #expect(properties["crashedThread"] == 3)

        // The main thread first, then those with the app's code, as many as fit.
        let threads = sentThreads(report)
        let main = try #require(threads.first)
        #expect(main.number == 0 && main.main && main.frames.count == 256 && main.omitted == 44)
        let withAppCode = threads.dropFirst()
        #expect(!withAppCode.isEmpty && withAppCode.count < 20, "the budget runs out among them")
        #expect(withAppCode.map(\.number) == Array(4..<4 + withAppCode.count))
        #expect(withAppCode.allSatisfy { $0.frames.count == 64 && $0.omitted == 36 && !$0.main })
        #expect(withAppCode.first?.frames[10] == "SimpleTimeKit +0x1028")
        #expect(properties["threadsOmitted"] == .int(40 - threads.count))
        #expect(properties["appBinaries"] == "SimpleTime\nSimpleTimeKit")

        // It stopped because the next thread didn't fit.
        guard case .array(let sent) = properties["threads"] else { return }
        let nextNumber = 4 + withAppCode.count
        let nextFrames = stacks[nextNumber].prefix(64).map { "\($0.binary) +0x\(String($0.offset, radix: 16))" }
        var withNext = properties
        withNext["threads"] = .array(sent + [.object(["number": .int(nextNumber), "frames": .string(nextFrames.joined(separator: "\n")), "omitted": 36])])
        withNext["threadsOmitted"] = .int(40 - threads.count - 1)
        #expect(Limits.jsonLength(withNext) > Limits.diagnosticJSON)
    }

    /// Frames from the start of the stack fill the budget only so far: binary names that long
    /// are made up, but the stack is cut to what fits, and the rest counted.
    @Test func anAttributedThreadTooLongForTheBudgetIsCut() throws {
        let name = String(repeating: "VeryLongFrameworkName", count: 4)
        let frames: [TestFrame] = (0..<512).map { index in (binary: "SimpleTime", offset: index) }
        var json = String(decoding: crashJSON([frames], attributed: 0), as: UTF8.self)
        json = json.replacingOccurrences(of: #""binaryName": "SimpleTime""#, with: #""binaryName": "\#(name)""#)
        let report = try #require(DiagnosticParser.crash(from: Data(json.utf8)))
        let sent = lines(report.properties["frames"])
        #expect(Limits.jsonLength(report.properties) <= Limits.diagnosticJSON)
        #expect(sent.count < 512 && sent.count > 300)
        #expect(report.properties["framesOmitted"] == .int(512 - sent.count))
        #expect(sent.first == "\(name) +0x0")
    }
}

// MARK: - Sampled diagnostics

@Suite struct SampledDiagnosticTests {
    /// Hangs are sampled from the thread's entry inwards. The frames go along along the path
    /// most samples took – not the first branch – and innermost first, like a crash's.
    @Test func aHangFollowsTheHeaviestPath() throws {
        let report = try #require(DiagnosticParser.hang(from: fixture("hang-sampled"), appBinaries: simpleTime))
        #expect(report.name == "Hang: 4 sec")
        #expect(report.properties["kind"] == "hang")
        #expect(report.properties["duration"] == "4 sec")
        #expect(lines(report.properties["frames"]) == [
            "libsystem_platform.dylib +0x1a40", "libswiftCore.dylib +0x3a0f4", "SimpleTimeKit +0x22b18",
            "SimpleTime +0x6e2c0", "SwiftUI +0x9e6c0", "UIKitCore +0x1b3c8c", "QuartzCore +0x2ec58",
            "QuartzCore +0x2e540", "CoreFoundation +0x9a8c0", "CoreFoundation +0x99d4c", "CoreFoundation +0x39bc8",
            "CoreFoundation +0x38f44", "GraphicsServices +0x1454", "UIKitCore +0x3e5274", "UIKitCore +0x3e4e9c",
            "SwiftUI +0x103c0c4", "SwiftUI +0x103bf18", "SimpleTime +0x5b2c", "dyld +0x14bb4",
        ])
        #expect(report.properties["appBinaries"] == "SimpleTimeKit\nSimpleTime")
        #expect(report.properties["crashedThread"] == 0)
        #expect(report.properties["threads"] == nil)
        #expect(report.properties["exceptionType"] == nil && report.properties["terminationReason"] == nil)
    }

    @Test func aCPUException() throws {
        let report = try #require(DiagnosticParser.cpuException(from: fixture("cpu-exception"), appBinaries: simpleTime))
        #expect(report.name == "CPU: 90 sec")
        #expect(report.properties["kind"] == "cpu")
        #expect(report.properties["totalCPUTime"] == "90 sec")
        #expect(report.properties["totalSampledTime"] == "180 sec")
        #expect(report.properties["appVersion"] == "1.4")
        #expect(lines(report.properties["frames"]) == [
            "SimpleTimeKit +0x35190", "SimpleTimeKit +0x34e04", "SimpleTimeKit +0x33c18", "SimpleTimeKit +0x31a40",
            "libdispatch.dylib +0x1b4c", "libdispatch.dylib +0x3e94", "libdispatch.dylib +0x15d34",
            "libdispatch.dylib +0x16614", "libsystem_pthread.dylib +0x1938", "libsystem_pthread.dylib +0x1a1c",
        ])
        #expect(report.properties["crashedThread"] == 0)
        #expect(report.properties["appBinaries"] == "SimpleTimeKit")
    }

    @Test func diskWrites() throws {
        let report = try #require(DiagnosticParser.diskWriteException(from: fixture("disk-writes"), appBinaries: simpleTime))
        #expect(report.name == "Disk writes: 1073.76 MB")
        #expect(report.properties["kind"] == "disk")
        #expect(report.properties["writesCaused"] == "1073.76 MB")
        #expect(lines(report.properties["frames"]) == [
            "libsystem_kernel.dylib +0x6a80", "Foundation +0x9c2e4", "SimpleTimeKit +0x40f88", "SimpleTimeKit +0x41c2c",
            "libdispatch.dylib +0x1b4c", "libdispatch.dylib +0x15d34", "libdispatch.dylib +0x16614",
            "libsystem_pthread.dylib +0x1938", "libsystem_pthread.dylib +0x1a1c",
        ])
    }

    @Test func aSlowLaunch() throws {
        let report = try #require(DiagnosticParser.appLaunch(from: fixture("launch"), appBinaries: simpleTime))
        #expect(report.name == "Slow launch: 4320 ms")
        #expect(report.properties["kind"] == "launch")
        #expect(report.properties["launchDuration"] == "4320 ms")
        #expect(lines(report.properties["frames"]) == [
            "libsystem_kernel.dylib +0x5d2c", "libsqlite3.dylib +0x8e1a4", "libsqlite3.dylib +0x27b48",
            "SimpleTimeKit +0x59c44", "SimpleTimeKit +0x5a2d0", "SimpleTime +0x3c10", "SwiftUI +0x1f2a4c",
            "SwiftUI +0x103bf18", "SimpleTime +0x5b2c", "dyld +0x14bb4",
        ])
    }

    /// Without a stack per thread (CPU and disk write exceptions), the first stack is no main thread.
    @Test func withoutAStackPerThreadNoStackIsTheMainThread() throws {
        let frame = #"{"binaryUUID": "9C8B7A6F-5E4D-3C2B-8A19-08F7E6D5C4B3", "offsetIntoBinaryTextSegment": 6876889088, "sampleCount": 5, "binaryName": "libdispatch.dylib", "address": 6876896076}"#
        let json = #"""
            {"callStackTree": {"callStackPerThread": false, "callStacks": [{"callStackRootFrames": [\#(frame)]},
              {"threadAttributed": true, "callStackRootFrames": [\#(frame)]}]}, "diagnosticMetaData": {"totalCPUTime": "61 sec"}}
            """#
        let report = try #require(DiagnosticParser.cpuException(from: Data(json.utf8)))
        #expect(report.name == "CPU: 61 sec")
        #expect(report.properties["totalSampledTime"] == nil)
        #expect(report.properties["crashedThread"] == 1)
        #expect(sentThreads(report).map(\.number) == [0])
        #expect(sentThreads(report).map(\.main) == [false])
        #expect(sentThreads(report).first?.frames == ["libdispatch.dylib +0x1b4c"])
    }

    @Test func unreadableDiagnosticsAreIgnored() {
        #expect(DiagnosticParser.cpuException(from: Data("{}".utf8)) == nil)
        #expect(DiagnosticParser.diskWriteException(from: Data("[".utf8)) == nil)
        #expect(DiagnosticParser.appLaunch(from: Data()) == nil)
    }
}

// MARK: - App exits

@Suite struct AppExitTests {
    @Test func aDaysExitsByReason() throws {
        let begin = try Date("2026-11-07T00:00:00Z", strategy: .iso8601)
        let end = try Date("2026-11-07T23:59:00Z", strategy: .iso8601)
        let exits = try #require(DiagnosticParser.appExits(from: fixture("metrics"), begin: begin, end: end))
        #expect(exits == [
            "appVersion": "1.4",
            "appBuildVersion": "12",
            "osVersion": "iPhone OS 27.1 (24B83)",
            "deviceType": "iPhone18,2",
            "from": "2026-11-07T00:00:00Z",
            "to": "2026-11-07T23:59:00Z",
            "foreground": .object(["normal": 3, "watchdog": 1]),
            "background": .object(["memoryPressure": 12, "suspendedWithLockedFile": 1, "backgroundTaskTimeout": 2]),
        ])
    }

    @Test func everyCountByItsName() throws {
        let foreground = [
            "cumulativeNormalAppExitCount": 1, "cumulativeMemoryResourceLimitExitCount": 2, "cumulativeBadAccessExitCount": 3,
            "cumulativeAbnormalExitCount": 4, "cumulativeIllegalInstructionExitCount": 5, "cumulativeAppWatchdogExitCount": 6,
        ]
        let background = [
            "cumulativeNormalAppExitCount": 11, "cumulativeMemoryResourceLimitExitCount": 12,
            "cumulativeCPUResourceLimitExitCount": 13, "cumulativeMemoryPressureExitCount": 14,
            "cumulativeBadAccessExitCount": 15, "cumulativeAbnormalExitCount": 16,
            "cumulativeIllegalInstructionExitCount": 17, "cumulativeAppWatchdogExitCount": 18,
            "cumulativeSuspendedWithLockedFileExitCount": 19, "cumulativeBackgroundTaskAssertionTimeoutExitCount": 20,
        ]
        let json = try JSONSerialization.data(withJSONObject: [
            "applicationExitMetrics": ["foregroundExitData": foreground, "backgroundExitData": background],
        ])
        let exits = try #require(DiagnosticParser.appExits(from: json, begin: .now, end: .now))
        #expect(exits["foreground"] == .object([
            "normal": 1, "memoryLimit": 2, "badAccess": 3, "abnormal": 4, "illegalInstruction": 5, "watchdog": 6,
        ]))
        #expect(exits["background"] == .object([
            "normal": 11, "memoryLimit": 12, "cpuLimit": 13, "memoryPressure": 14, "badAccess": 15, "abnormal": 16,
            "illegalInstruction": 17, "watchdog": 18, "suspendedWithLockedFile": 19, "backgroundTaskTimeout": 20,
        ]))
        #expect(exits["appVersion"] == nil, "none in this payload")
    }

    @Test func noExitsNoEvent() throws {
        #expect(DiagnosticParser.appExits(from: try fixture("metrics-no-exits"), begin: .now, end: .now) == nil)
        #expect(DiagnosticParser.appExits(from: Data(#"{"appVersion": "1.4", "cpuMetrics": {}}"#.utf8), begin: .now, end: .now) == nil)
        #expect(DiagnosticParser.appExits(from: Data("not json".utf8), begin: .now, end: .now) == nil)
    }
}

// MARK: - The app's binaries

#if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
@Suite struct AppBinaryTests {
    /// A Mac bundle: `Contents/Info.plist`, `Contents/MacOS/<executable>`, `Contents/Frameworks`.
    private func makeBundle(at url: URL, executable: String, frameworks: [String] = []) throws {
        let contents = url.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleExecutable": executable,
            "CFBundleIdentifier": "com.example.atriya-\(UUID().uuidString)",
            "CFBundlePackageType": url.pathExtension == "appex" ? "XPC!" : "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        FileManager.default.createFile(
            atPath: contents.appending(path: "MacOS/\(executable)").path, contents: Data(), attributes: [.posixPermissions: 0o755]
        )
        for framework in frameworks {
            let path = contents.appending(path: "Frameworks/\(framework)")
            if framework.hasSuffix(".framework") {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: path.path, contents: Data())
            }
        }
    }

    @Test func theExecutableAndFrameworksOfTheAppAndItsExtensions() throws {
        let appURL = FileManager.default.temporaryDirectory.appending(path: "atriya-\(UUID())/SimpleTime.app")
        try makeBundle(at: appURL, executable: "SimpleTime", frameworks: ["SimpleTimeKit.framework", "libswiftCore.dylib"])
        let widgetURL = appURL.appending(path: "Contents/PlugIns/SimpleTimeWidget.appex")
        try makeBundle(at: widgetURL, executable: "SimpleTimeWidget")
        let app = try #require(Bundle(url: appURL))
        let widget = try #require(Bundle(url: widgetURL))

        #expect(CrashReporter.appBinaries(bundle: app) == ["SimpleTime", "SimpleTimeKit"])
        #expect(CrashReporter.appBinaries(bundle: widget) == ["SimpleTimeWidget", "SimpleTime", "SimpleTimeKit"])
        #expect(CrashReporter.containingApp(of: widget.bundleURL)?.lastPathComponent == "SimpleTime.app")
        #expect(CrashReporter.containingApp(of: app.bundleURL) == nil)
        #expect(CrashReporter.containingApp(of: URL(filePath: "/Applications/SimpleTime.app/PlugIns/Widget.appex"))?.path
            == "/Applications/SimpleTime.app")
    }
}
#endif
