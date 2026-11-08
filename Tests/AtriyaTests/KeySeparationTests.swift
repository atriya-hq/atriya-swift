import Foundation
import Testing
@testable import Atriya

/// ATR-10: install ID, user ID and the last app version were kept under the same names for every
/// key and server – a debug build with a test key and the release build, or two keys in one app,
/// shared them. Now they are kept per server and key; the opt-out still holds for all.
@Suite struct KeySeparationTests {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "atriya-tests-\(UUID())")!
    }

    private func client(_ defaults: UserDefaults, key: String, server: String = "https://intern.atriya.test") -> AtriyaClient {
        var options = Atriya.Options()
        options.trackAppLifecycle = false
        options.reportCrashes = false
        return AtriyaClient(
            apiKey: key,
            baseURL: URL(string: server)!,
            options: options,
            context: .test,
            defaults: defaults,
            transport: MockTransport(fallback: .retryLater),
            storeURL: nil
        )
    }

    @Test func twoKeysKeepTheirOwnInstallAndUser() {
        let defaults = freshDefaults()
        let first = client(defaults, key: "atr_pk_first")
        first.userId = "user-of-first"
        let install = first.visitorId

        let second = client(defaults, key: "atr_pk_second")
        #expect(second.visitorId != install)
        #expect(second.userId == nil)

        // The same key on a test server is a different place too.
        let staging = client(defaults, key: "atr_pk_first", server: "https://staging.atriya.test")
        #expect(staging.visitorId != install)
        #expect(staging.userId == nil)

        // And the first one keeps what it had.
        let again = client(defaults, key: "atr_pk_first", server: "https://intern.atriya.test/")
        #expect(again.visitorId == install)
        #expect(again.userId == "user-of-first")
    }

    @MainActor
    @Test func whatAnEarlierVersionKeptMovesToTheFirstKeyOnce() {
        let defaults = freshDefaults()
        defaults.set("old-install", forKey: "io.atriya.installId")
        defaults.set("old-user", forKey: "io.atriya.userId")
        defaults.set(DeviceContext.test.appVersion, forKey: "io.atriya.lastAppVersion")

        let first = client(defaults, key: "atr_pk_first")
        first.activate()
        #expect(first.visitorId == "old-install")
        #expect(first.userId == "old-user")
        #expect(first.queue.pending.map(\.type).isEmpty, "the same install – no app_install")
        for key in ["io.atriya.installId", "io.atriya.userId", "io.atriya.lastAppVersion"] {
            #expect(defaults.object(forKey: key) == nil, "\(key) moved")
        }

        let second = client(defaults, key: "atr_pk_second")
        second.activate()
        #expect(second.visitorId != "old-install")
        #expect(second.userId == nil)
        #expect(second.queue.pending.map(\.type) == ["app_install"])
    }

    @Test func theOptOutHoldsForEveryKeyAndForgetsAllOfThem() {
        let defaults = freshDefaults()
        let first = client(defaults, key: "atr_pk_first")
        let second = client(defaults, key: "atr_pk_second")
        first.userId = "user-of-first"
        second.userId = "user-of-second"
        _ = first.visitorId
        _ = second.visitorId

        first.isOptedOut = true
        #expect(second.isOptedOut)
        let left = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("io.atriya.") }.sorted()
        #expect(left == ["io.atriya.optedOut"])
    }
}
