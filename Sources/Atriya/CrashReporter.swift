#if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
import Foundation
import MetricKit

/// Receives MetricKit's reports: crashes, hangs, CPU and disk write exceptions
/// and slow launches with the call stacks of the threads, and how often the app
/// ended and why. iOS delivers a crash on the next launch, the rest at most
/// once a day.
final class CrashReporter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    /// An event to record: an error, or `app_exits`.
    struct Report: Sendable {
        var type = "error"
        var name: String?
        var properties: [String: PropertyValue]
        var date: Date
    }

    private let onReports: @Sendable ([Report]) -> Void

    private init(onReports: @escaping @Sendable ([Report]) -> Void) {
        self.onReports = onReports
    }

    static func register(onReports: @escaping @Sendable ([Report]) -> Void) -> CrashReporter {
        let reporter = CrashReporter(onReports: onReports)
        MXMetricManager.shared.add(reporter)
        return reporter
    }

    deinit {
        MXMetricManager.shared.remove(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let binaries = Self.appBinaries()
        var reports: [Report] = []
        for payload in payloads {
            var parsed: [DiagnosticParser.Report?] = []
            parsed += (payload.crashDiagnostics ?? []).map {
                DiagnosticParser.crash(from: $0.jsonRepresentation(), appBinaries: binaries)
            }
            parsed += (payload.hangDiagnostics ?? []).map {
                DiagnosticParser.hang(from: $0.jsonRepresentation(), appBinaries: binaries)
            }
            parsed += (payload.cpuExceptionDiagnostics ?? []).map {
                DiagnosticParser.cpuException(from: $0.jsonRepresentation(), appBinaries: binaries)
            }
            parsed += (payload.diskWriteExceptionDiagnostics ?? []).map {
                DiagnosticParser.diskWriteException(from: $0.jsonRepresentation(), appBinaries: binaries)
            }
            #if !os(macOS)
            // iOS 16 and later; the Mac has none.
            parsed += (payload.appLaunchDiagnostics ?? []).map {
                DiagnosticParser.appLaunch(from: $0.jsonRepresentation(), appBinaries: binaries)
            }
            #endif
            reports += parsed.compactMap { $0 }.map {
                Report(name: $0.name, properties: $0.properties, date: payload.timeStampEnd)
            }
        }
        if !reports.isEmpty { onReports(reports) }
    }

    /// A day's metrics; of them only the app's exits go out.
    func didReceive(_ payloads: [MXMetricPayload]) {
        let reports = payloads.compactMap { payload -> Report? in
            guard payload.applicationExitMetrics != nil,
                  let exits = DiagnosticParser.appExits(
                      from: payload.jsonRepresentation(), begin: payload.timeStampBegin, end: payload.timeStampEnd
                  )
            else { return nil }
            return Report(type: "app_exits", properties: exits, date: payload.timeStampEnd)
        }
        if !reports.isEmpty { onReports(reports) }
    }

    /// The names MetricKit gives the app's own binaries: its executable and the frameworks it
    /// ships. In an app extension (`MyApp.app/PlugIns/Widget.appex`), the extension's
    /// executable and frameworks, and those of its app.
    static func appBinaries(bundle: Bundle = .main) -> Set<String> {
        var bundles = [bundle]
        if let app = containingApp(of: bundle.bundleURL).flatMap({ Bundle(url: $0) }) {
            bundles.append(app)
        }
        var names: Set<String> = []
        for bundle in bundles {
            if let executable = bundle.executableURL?.lastPathComponent {
                names.insert(executable)
            }
            // Names only – no file attributes, which would need a declared reason.
            guard let folder = bundle.privateFrameworksURL,
                  let frameworks = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
            else { continue }
            for framework in frameworks where framework.hasSuffix(".framework") {
                names.insert(String(framework.dropLast(".framework".count)))
            }
        }
        return names
    }

    /// The app an extension belongs to: `MyApp.app/PlugIns/Widget.appex`, on the Mac
    /// `MyApp.app/Contents/PlugIns/Widget.appex`.
    static func containingApp(of url: URL) -> URL? {
        guard url.pathExtension == "appex" else { return nil }
        var candidate = url.deletingLastPathComponent()
        for _ in 0..<3 {
            if candidate.pathExtension == "app" { return candidate }
            candidate = candidate.deletingLastPathComponent()
        }
        return nil
    }
}
#endif
