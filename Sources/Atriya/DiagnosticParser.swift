import Foundation

/// Turns MetricKit's reports (their `jsonRepresentation()`) into events: diagnostics into
/// errors, the app exits of a metric payload into `app_exits`. Kept free of MetricKit and
/// `Bundle`, so it can be tested with fixture JSON.
enum DiagnosticParser {
    struct Report: Equatable, Sendable {
        var name: String
        var properties: [String: PropertyValue]
    }

    /// How many frames of a thread go along: of the attributed one (crashed or hanging) as
    /// many as a crash needs, of the main thread enough to see what the app was doing, of the
    /// other threads with code of the app enough to find it, of the rest their top frames.
    enum Frames {
        static let attributed = 512
        static let main = 256
        static let withAppCode = 64
        static let other = 5
    }

    /// Texts of the system, cut to what helps.
    static let terminationReasonLength = 1000
    static let exceptionTextLength = 500
    static let regionInfoLength = 500

    // MARK: - Diagnostics

    /// - Parameter appBinaries: The names of the app's own binaries (see
    ///   `CrashReporter.appBinaries`): threads running their code go along first.
    static func crash(from json: Data, appBinaries: Set<String> = []) -> Report? {
        guard let root = FlatJSON(json)?.root, let meta = root["diagnosticMetaData"] else {
            return nil
        }
        let exception = meta["exceptionType"]?.int.map(exceptionName)
        let signal = meta["signal"]?.int.map(signalName)
        let reason = meta["terminationReason"]?.string.map(withoutIdentifiers)
        let title = [exception, signal.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")

        var properties = metadata(meta)
        properties["kind"] = "crash"
        if let exception { properties["exceptionType"] = .string(exception) }
        if let code = meta["exceptionCode"]?.int { properties["exceptionCode"] = .int(code) }
        if let signal { properties["signal"] = .string(signal) }
        properties["terminationReason"] = text(reason, limit: terminationReasonLength)
        properties["virtualMemoryRegionInfo"] = text(
            meta["virtualMemoryRegionInfo"]?.string.map(withoutIdentifiers), limit: regionInfoLength
        )
        // An uncaught Objective-C exception (iOS 17+). Reports seen so far name it
        // `objectiveCexceptionReason`; `exceptionReason` is what the property is called.
        if let exceptionReason = meta["objectiveCexceptionReason"] ?? meta["exceptionReason"] {
            properties["exceptionName"] = text(exceptionReason["exceptionName"]?.string, limit: exceptionTextLength)
            properties["exceptionClass"] = text(exceptionReason["className"]?.string, limit: exceptionTextLength)
            properties["exceptionMessage"] = text(
                exceptionReason["composedMessage"]?.string.map(withoutIdentifiers), limit: exceptionTextLength
            )
        }

        let name = title.isEmpty ? (reason.map { String($0.prefix(200)) } ?? "Unknown") : title
        return Report(
            name: "Crash: \(name)",
            properties: withStacks(properties, root: root, sampled: false, appBinaries: appBinaries)
        )
    }

    static func hang(from json: Data, appBinaries: Set<String> = []) -> Report? {
        guard let root = FlatJSON(json)?.root, let meta = root["diagnosticMetaData"] else {
            return nil
        }
        let duration = measurement(meta["hangDuration"]) ?? "?"
        var properties = metadata(meta)
        properties["kind"] = "hang"
        properties["duration"] = .string(duration)
        return Report(
            name: "Hang: \(duration)",
            properties: withStacks(properties, root: root, sampled: true, appBinaries: appBinaries)
        )
    }

    static func cpuException(from json: Data, appBinaries: Set<String> = []) -> Report? {
        sampled(json, kind: "cpu", title: "CPU", measurements: ["totalCPUTime", "totalSampledTime"], appBinaries: appBinaries)
    }

    static func diskWriteException(from json: Data, appBinaries: Set<String> = []) -> Report? {
        sampled(json, kind: "disk", title: "Disk writes", measurements: ["writesCaused"], appBinaries: appBinaries)
    }

    static func appLaunch(from json: Data, appBinaries: Set<String> = []) -> Report? {
        sampled(json, kind: "launch", title: "Slow launch", measurements: ["launchDuration"], appBinaries: appBinaries)
    }

    /// A diagnostic with a sampled stack and its measurements as MetricKit writes them, named
    /// by the first: "CPU: 90 sec".
    private static func sampled(
        _ json: Data, kind: String, title: String, measurements: [String], appBinaries: Set<String>
    ) -> Report? {
        guard let root = FlatJSON(json)?.root, let meta = root["diagnosticMetaData"] else {
            return nil
        }
        var properties = metadata(meta)
        properties["kind"] = .string(kind)
        for key in measurements {
            properties[key] = measurement(meta[key]).map { .string($0) }
        }
        return Report(
            name: "\(title): \(measurement(meta[measurements[0]]) ?? "?")",
            properties: withStacks(properties, root: root, sampled: true, appBinaries: appBinaries)
        )
    }

    // MARK: - App exits

    /// The counts by the names they go out with, and MetricKit's names for them.
    private static let foregroundExits: [(name: String, key: String)] = [
        ("normal", "cumulativeNormalAppExitCount"),
        ("memoryLimit", "cumulativeMemoryResourceLimitExitCount"),
        ("badAccess", "cumulativeBadAccessExitCount"),
        ("abnormal", "cumulativeAbnormalExitCount"),
        ("illegalInstruction", "cumulativeIllegalInstructionExitCount"),
        ("watchdog", "cumulativeAppWatchdogExitCount"),
    ]
    private static let backgroundExits: [(name: String, key: String)] = [
        ("normal", "cumulativeNormalAppExitCount"),
        ("memoryLimit", "cumulativeMemoryResourceLimitExitCount"),
        ("cpuLimit", "cumulativeCPUResourceLimitExitCount"),
        ("memoryPressure", "cumulativeMemoryPressureExitCount"),
        ("badAccess", "cumulativeBadAccessExitCount"),
        ("abnormal", "cumulativeAbnormalExitCount"),
        ("illegalInstruction", "cumulativeIllegalInstructionExitCount"),
        ("watchdog", "cumulativeAppWatchdogExitCount"),
        ("suspendedWithLockedFile", "cumulativeSuspendedWithLockedFileExitCount"),
        ("backgroundTaskTimeout", "cumulativeBackgroundTaskAssertionTimeoutExitCount"),
    ]

    /// How often the app ended between `begin` and `end`, in the foreground and in the
    /// background, by reason – from a metric payload (`MXMetricPayload.jsonRepresentation()`).
    /// Counts of zero are left out; nil if all are zero.
    static func appExits(from json: Data, begin: Date, end: Date) -> [String: PropertyValue]? {
        guard let root = FlatJSON(json)?.root, let exits = root["applicationExitMetrics"] else {
            return nil
        }
        let foreground = counts(exits["foregroundExitData"], foregroundExits)
        let background = counts(exits["backgroundExitData"], backgroundExits)
        guard !foreground.isEmpty || !background.isEmpty else { return nil }

        let meta = root["metaData"]
        var properties: [String: PropertyValue] = [
            "from": .string(begin.formatted(.iso8601)),
            "to": .string(end.formatted(.iso8601)),
        ]
        // The payload names the app's latest version of the period itself, the rest in its metadata.
        if let version = root["appVersion"]?.string ?? meta?["appVersion"]?.string {
            properties["appVersion"] = .string(version)
        }
        for key in ["appBuildVersion", "osVersion", "deviceType"] {
            if let value = meta?[key]?.string { properties[key] = .string(value) }
        }
        if !foreground.isEmpty { properties["foreground"] = .object(foreground) }
        if !background.isEmpty { properties["background"] = .object(background) }
        return properties
    }

    /// Payloads leave out counts of zero as well.
    private static func counts(_ exits: FlatJSON.Value?, _ names: [(name: String, key: String)]) -> [String: PropertyValue] {
        var counts: [String: PropertyValue] = [:]
        for (name, key) in names {
            if let count = exits?[key]?.int, count > 0 { counts[name] = .int(count) }
        }
        return counts
    }

    // MARK: - Stacks

    /// A frame as it goes out: "SimpleTime +0x1a2b3c". With the UUID of each binary
    /// ("9E8D8DE8-… SimpleTime") the backend finds the dSYM that turns the offsets into
    /// functions, files and lines.
    struct Frame: Equatable {
        var binary: String
        var uuid: String?
        var offset: Int

        var line: String { "\(binary) +0x\(String(offset, radix: 16))" }
    }

    /// The frames of one call stack, innermost first, along its heaviest path: at each level
    /// the frame the most samples went through, the first of equals.
    ///
    /// A crash's stacks are chains from the innermost frame outwards, each caller in the
    /// `subFrames` of the frame it called. Hangs, CPU and disk write exceptions and slow
    /// launches are `sampled` trees the other way round: from the thread's entry inwards,
    /// in each frame's `subFrames` what it called, with how often each was seen.
    static func heaviestPath(_ stack: FlatJSON.Value, sampled: Bool) -> [Frame] {
        var frames: [Frame] = []
        var level = stack["callStackRootFrames"]?.elements ?? []
        while let frame = heaviest(level) {
            frames.append(Frame(
                binary: frame["binaryName"]?.string ?? "???",
                uuid: frame["binaryUUID"]?.string,
                offset: offset(of: frame)
            ))
            level = frame["subFrames"]?.elements ?? []
        }
        return sampled ? frames.reversed() : frames
    }

    private static func heaviest(_ frames: [FlatJSON.Value]) -> FlatJSON.Value? {
        var best: FlatJSON.Value?
        var most = Int.min
        for frame in frames {
            let samples = frame["sampleCount"]?.int ?? 0
            if samples > most {
                best = frame
                most = samples
            }
        }
        return best
    }

    /// The frame's offset into the text segment of its binary. MetricKit
    /// names the field that way, but on devices it holds the address the
    /// binary was loaded at; the offset is then the distance of `address`
    /// from it. Load addresses lie above 4 GB, offsets far below.
    static func offset(of frame: FlatJSON.Value) -> Int {
        let value = frame["offsetIntoBinaryTextSegment"]?.int ?? 0
        guard let address = frame["address"]?.int, address >= value, address - value < 1 << 32 else {
            return value
        }
        return address - value
    }

    /// A thread that goes along with up to so many of its frames.
    private struct ThreadStack {
        let frames: [Frame]
        let value: PropertyValue

        init(number: Int, stack: [Frame], limit: Int, isMain: Bool = false) {
            frames = Array(stack.prefix(limit))
            var thread: [String: PropertyValue] = ["number": .int(number), "frames": DiagnosticParser.lines(frames)]
            if isMain { thread["main"] = true }
            if stack.count > frames.count { thread["omitted"] = .int(stack.count - frames.count) }
            value = .object(thread)
        }
    }

    /// Adds the stacks, as many as fit into `Limits.diagnosticJSON` with `properties`, in this
    /// order: the attributed thread (crashed or hanging), the main thread, the other threads
    /// with code of the app, the rest – each with up to `Frames` frames, until the next doesn't
    /// fit. Nothing is left out silently: `framesOmitted`, `omitted` per thread and
    /// `threadsOmitted` count it.
    static func withStacks(
        _ properties: [String: PropertyValue],
        root: FlatJSON.Value,
        sampled: Bool,
        appBinaries: Set<String>
    ) -> [String: PropertyValue] {
        let tree = root["callStackTree"]
        let callStacks = tree?["callStacks"]?.elements ?? []
        guard !callStacks.isEmpty else { return properties }
        let stacks = callStacks.map { heaviestPath($0, sampled: sampled) }
        let attributed = callStacks.firstIndex { $0["threadAttributed"]?.bool == true } ?? 0
        // Without a stack per thread (CPU and disk write exceptions), the first stack is no
        // main thread.
        let main = tree?["callStackPerThread"]?.bool != false && attributed != 0 ? 0 : nil
        let others = stacks.indices.filter { $0 != attributed && $0 != main }
        let withAppCode = others.filter { stacks[$0].contains { appBinaries.contains($0.binary) } }
        let candidates = (main.map { [ThreadStack(number: $0, stack: stacks[$0], limit: Frames.main, isMain: true)] } ?? [])
            + withAppCode.map { ThreadStack(number: $0, stack: stacks[$0], limit: Frames.withAppCode) }
            + others.filter { !withAppCode.contains($0) }.map { ThreadStack(number: $0, stack: stacks[$0], limit: Frames.other) }

        func assembled(frames count: Int, threads: [ThreadStack]) -> [String: PropertyValue] {
            var result = properties
            let frames = Array(stacks[attributed].prefix(count))
            result["crashedThread"] = .int(attributed)
            if !frames.isEmpty { result["frames"] = lines(frames) }
            if stacks[attributed].count > count { result["framesOmitted"] = .int(stacks[attributed].count - count) }
            if !threads.isEmpty { result["threads"] = .array(threads.map(\.value)) }
            if candidates.count > threads.count { result["threadsOmitted"] = .int(candidates.count - threads.count) }
            let sent = frames + threads.flatMap(\.frames)
            result["binaryImages"] = binaryImages(sent)
            result["appBinaries"] = names(sent.map(\.binary).filter(appBinaries.contains))
            return result
        }
        func fits(_ properties: [String: PropertyValue]) -> Bool {
            Limits.jsonLength(properties) <= Limits.diagnosticJSON
        }

        var count = min(stacks[attributed].count, Frames.attributed)
        if !fits(assembled(frames: count, threads: [])) {
            // Not even the attributed thread fits whole (very long binary names): as many of
            // its innermost frames as do.
            var fitting = 0
            var tooMany = count
            while tooMany - fitting > 1 {
                let middle = (fitting + tooMany) / 2
                if fits(assembled(frames: middle, threads: [])) { fitting = middle } else { tooMany = middle }
            }
            count = fitting
        }
        var result = assembled(frames: count, threads: [])
        var threads: [ThreadStack] = []
        for candidate in candidates {
            let next = assembled(frames: count, threads: threads + [candidate])
            guard fits(next) else { break }
            threads.append(candidate)
            result = next
        }
        return result
    }

    /// "Binary +0xOFFSET" per line.
    private static func lines(_ frames: [Frame]) -> PropertyValue {
        .string(frames.map(\.line).joined(separator: "\n"))
    }

    /// "UUID Name" per line, each binary once.
    private static func binaryImages(_ frames: [Frame]) -> PropertyValue? {
        var seen: Set<String> = []
        var images: [String] = []
        for frame in frames {
            guard let uuid = frame.uuid, !seen.contains(frame.binary) else { continue }
            seen.insert(frame.binary)
            images.append("\(uuid.uppercased()) \(frame.binary)")
        }
        return images.isEmpty ? nil : .string(images.joined(separator: "\n"))
    }

    /// Each name once, one per line, in the order they come.
    private static func names(_ names: [String]) -> PropertyValue? {
        var seen: Set<String> = []
        let unique = names.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : .string(unique.joined(separator: "\n"))
    }

    // MARK: - Texts

    /// What every diagnostic says about the app and the device.
    private static func metadata(_ meta: FlatJSON.Value) -> [String: PropertyValue] {
        var properties: [String: PropertyValue] = [:]
        for key in ["appVersion", "appBuildVersion", "osVersion", "deviceType", "platformArchitecture"] {
            if let value = meta[key]?.string { properties[key] = .string(value) }
        }
        if let testFlight = meta["isTestFlightApp"]?.bool { properties["isTestFlightApp"] = .bool(testFlight) }
        return properties
    }

    /// A text of the report, cut to `limit` UTF-16 units; none if empty.
    private static func text(_ value: String?, limit: Int) -> PropertyValue? {
        guard let value, !value.isEmpty else { return nil }
        return .string(value.truncated(toUTF16: limit))
    }

    /// A measurement as MetricKit writes it: "2.53 sec", "1073.76 MB".
    private static func measurement(_ value: FlatJSON.Value?) -> String? {
        guard let value else { return nil }
        if let text = value.string { return text }
        if let number = value.int { return String(number) }
        return value.double.map { String($0) }
    }

    /// The system's texts name the user's persona and the app's container by UUID
    /// (`app<com.example.app(6F0C…)>`, `/var/containers/Bundle/Application/5D3C…/`), on the Mac
    /// the user's folder: what would tie reports to one device or person. They are replaced.
    static func withoutIdentifiers(_ text: String) -> String {
        text.replacingOccurrences(
            of: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
            with: "UUID",
            options: .regularExpression
        )
        .replacingOccurrences(of: "/Users/[^/\\s]+", with: "/Users/USER", options: .regularExpression)
    }

    private static func exceptionName(_ type: Int) -> String {
        switch type {
        case 1: "EXC_BAD_ACCESS"
        case 2: "EXC_BAD_INSTRUCTION"
        case 3: "EXC_ARITHMETIC"
        case 5: "EXC_SOFTWARE"
        case 6: "EXC_BREAKPOINT"
        case 10: "EXC_CRASH"
        case 11: "EXC_RESOURCE"
        case 12: "EXC_GUARD"
        default: "EXC_\(type)"
        }
    }

    private static func signalName(_ signal: Int) -> String {
        switch signal {
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        case 13: "SIGPIPE"
        default: "SIG\(signal)"
        }
    }
}
