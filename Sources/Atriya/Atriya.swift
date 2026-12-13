import Foundation
import os

/// Atriya Analytics for iOS, iPadOS, macOS, watchOS and visionOS apps.
///
/// ```swift
/// Atriya.start(apiKey: "atr_pk_…", baseURL: URL(string: "https://intern.atriya.io")!)
/// Atriya.screen("Timer")                 // or `.atriyaScreen("Timer")` in SwiftUI
/// Atriya.track("timer_started", properties: ["project": "Website"])
/// ```
///
/// Screen views count like pageviews, so sessions, retention, funnels and
/// goals work for apps the same way as for websites. App opens and time in
/// the foreground are recorded automatically; crashes, hangs and MetricKit's
/// other diagnostics show up as errors, and how often the app ended and why as
/// app exits. No advertising ID is used, so no tracking
/// permission prompt is needed. With `Options.anonymous` nothing is kept on the
/// device at all.
public enum Atriya {
    public static let sdkVersion = "0.2.1"

    public struct Options: Sendable {
        /// Records app opens and foreground time (`app_open`, `app_background`).
        public var trackAppLifecycle = true
        /// Reports what MetricKit collects: crashes, hangs, CPU and disk write
        /// exceptions and slow launches with their stacks, and the app's exits.
        /// They stay in memory until sent, never on the device.
        public var reportCrashes = true
        /// Seconds between automatic uploads (at least one). Apps that keep
        /// running in the background upload at most once a minute there.
        public var flushInterval: TimeInterval = 15
        /// Uploads immediately once this many events are waiting.
        public var flushAt = 30
        /// Keeps nothing on the device: no install ID, no user ID, no
        /// `app_install` or `app_update`, and events that couldn't be sent
        /// stay in memory instead of the caches directory. The backend tells
        /// devices apart for one day at a time instead, keeps the country but
        /// not region and city, and `identify` is ignored. Crash reports leave
        /// out the message of an Objective-C exception (since 0.2.1).
        ///
        /// Daily figures stay – active devices, opens, time in the app,
        /// screens, events, crashes and hangs. Installs, retention and unique
        /// users over more than a day aren't available.
        ///
        /// Meant for apps that measure without asking: in the EU, storing an
        /// identifier on the device or reading it back needs consent
        /// (Art. 5(3) ePrivacy Directive, § 25 TDDDG in Germany).
        public var anonymous = false

        public init() {}
    }

    private static let storage = OSAllocatedUnfairLock<AtriyaClient?>(initialState: nil)

    static var client: AtriyaClient? { storage.withLock { $0 } }

    /// Starts the SDK. Call once, as early as possible – e.g. in your `App`
    /// initializer or `application(_:didFinishLaunchingWithOptions:)`.
    /// Further calls are ignored.
    ///
    /// - Parameters:
    ///   - apiKey: The platform's key from the Atriya dashboard (`atr_pk_…`).
    ///   - baseURL: Your Atriya backend, e.g. `https://intern.atriya.io`.
    @MainActor
    public static func start(apiKey: String, baseURL: URL, options: Options = Options()) {
        let context = DeviceContext.current()
        let created = storage.withLock { state -> AtriyaClient? in
            guard state == nil else { return nil }
            let client = AtriyaClient(
                apiKey: apiKey,
                baseURL: baseURL,
                options: options,
                context: context,
                storeURL: AtriyaClient.defaultStoreURL(apiKey: apiKey),
                legacyStoreURL: AtriyaClient.legacyStoreURL()
            )
            state = client
            return client
        }
        created?.activate()
    }

    /// Records a screen view. Screens appear like pages in the dashboard.
    public static func screen(_ name: String, properties: [String: AtriyaValue]? = nil) {
        client?.record(type: "pageview", path: screenPath(name), properties: properties?.propertyValues)
    }

    /// Records a custom event, e.g. `track("timer_started")`.
    ///
    /// Names are cut to 256 characters, properties to 8 KB of JSON; numbers
    /// that JSON can't hold (NaN, infinity) are left out.
    ///
    /// - Parameter value: Optional amount, e.g. a purchase price. Values of
    ///   custom events add up to the revenue figures in the dashboard.
    public static func track(_ name: String, value: Double? = nil, properties: [String: AtriyaValue]? = nil) {
        client?.record(type: "event", name: name, value: value, properties: properties?.propertyValues)
    }

    /// Reports a handled error. It appears in the dashboard's error list,
    /// next to crashes, as its domain and code (`NSURLErrorDomain -1001`),
    /// with the error's type. Nothing else of the error is sent: its message
    /// and details often carry file paths with user names, addresses with
    /// tokens or the values of a Swift enum's cases. Add what helps – and
    /// is safe to send – as `properties`.
    public static func track(error: any Error, properties: [String: AtriyaValue]? = nil) {
        let report = errorReport(error, properties: properties)
        client?.record(type: "error", name: report.name, properties: report.properties.propertyValues)
    }

    /// Name and properties of a handled error: domain, code and type only.
    static func errorReport(_ error: any Error, properties: [String: AtriyaValue]?) -> (name: String, properties: [String: AtriyaValue]) {
        let bridged = error as NSError
        var merged = properties ?? [:]
        merged["kind"] = "error"
        merged["errorType"] = .string(String(reflecting: type(of: error)))
        merged["errorDomain"] = .string(bridged.domain)
        merged["errorCode"] = .int(bridged.code)
        return ("\(bridged.domain) \(bridged.code)", merged)
    }

    /// Links this install to a user of your app. Later events carry the user
    /// ID, and the user shows up in the dashboard's user list. Ignored in
    /// anonymous mode. The call is kept and sent again until it arrives,
    /// also across launches; user IDs are cut to 256 characters, and an
    /// email address the backend wouldn't accept is left out.
    public static func identify(
        userId: String,
        email: String? = nil,
        name: String? = nil,
        properties: [String: AtriyaValue]? = nil
    ) {
        client?.identify(userId: userId, email: email, name: name, properties: properties)
    }

    /// Forgets the user set by `identify`, e.g. on logout. The anonymous
    /// install ID stays.
    public static func reset() {
        client?.userId = nil
    }

    /// Stops recording until `optIn()` is called. The choice is remembered
    /// across launches, also when made before `start(apiKey:baseURL:options:)`.
    /// Drops what is waiting and forgets the install and user ID; after
    /// `optIn()` the app counts as a new install.
    public static func optOut() {
        setOptedOut(true)
    }

    public static func optIn() {
        setOptedOut(false)
    }

    public static var isOptedOut: Bool {
        client?.isOptedOut ?? AtriyaClient.isOptedOut(in: .standard)
    }

    /// Where the opt-out is kept in the standard user defaults. An app that
    /// syncs its settings between devices (e.g. through iCloud's key-value
    /// store) can sync this key too, so the opt-out applies on all of them:
    /// Atriya reads it before recording and before sending.
    public static let optOutKey = "io.atriya.optedOut"

    private static func setOptedOut(_ optedOut: Bool) {
        if let client {
            client.isOptedOut = optedOut
        } else {
            AtriyaClient.setOptedOut(optedOut, in: .standard)
        }
    }

    /// Deletes everything the SDK keeps on this device – install and user ID,
    /// the last app version, and events and `identify` calls still waiting
    /// – e.g. for an app's "Delete All Data". The opt-out stays as it is.
    /// Without an opt-out, recording goes on as for a new install.
    public static func deleteLocalData() {
        if let client {
            client.deleteLocalData()
        } else {
            AtriyaClient.deleteLocalData(in: .standard)
        }
    }

    /// Sends all waiting events now – unless the last attempts failed or the
    /// server asked to wait; then the SDK tries again by itself after a pause.
    public static func flush() async {
        await client?.queue.flush()
    }
}
