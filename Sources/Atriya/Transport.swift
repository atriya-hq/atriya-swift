import Foundation

enum DeliveryResult: Sendable, Equatable {
    case delivered
    /// Network error, rate limit or server error: keep the events and try
    /// later, after a pause that grows with every failed attempt.
    case retryLater
    /// The same, but the server said when (`Retry-After`, in seconds).
    case retryAfter(TimeInterval)
    /// The backend refused the payload (bad key, invalid data). Retrying the
    /// same payload won't help, so it is dropped.
    case rejected
}

struct IdentifyPayload: Encodable, Sendable {
    var apiKey: String
    var userId: String
    var email: String?
    var name: String?
    var properties: [String: PropertyValue]?
}

protocol EventTransport: Sendable {
    func send(_ batch: WireBatch) async -> DeliveryResult
    func identify(_ payload: IdentifyPayload) async -> DeliveryResult
}

struct HTTPTransport: EventTransport {
    let baseURL: URL
    var session: URLSession = HTTPTransport.session

    /// Keeps nothing between requests – no cookies, no cache, nothing shared
    /// with the app's own requests: the backend needs none of it, and nothing
    /// should tie one batch to the next (a cookie set by a proxy, say).
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    func send(_ batch: WireBatch) async -> DeliveryResult {
        await post("api/ingest/v1/events", body: batch)
    }

    func identify(_ payload: IdentifyPayload) async -> DeliveryResult {
        await post("api/ingest/v1/identify", body: payload)
    }

    private func post(_ path: String, body: some Encodable) async -> DeliveryResult {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            // Can't be written as JSON – another attempt won't change that,
            // and keeping it would hold up everything queued behind it.
            return .rejected
        }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .retryLater }
            return Self.result(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        } catch {
            return .retryLater
        }
    }

    static func result(status: Int, retryAfter: String?, now: Date = Date()) -> DeliveryResult {
        switch status {
        case 200..<300:
            return .delivered
        case 408, 429, 500...:
            return retryAfterSeconds(retryAfter, now: now).map(DeliveryResult.retryAfter) ?? .retryLater
        default:
            return .rejected
        }
    }

    /// `Retry-After: 120` or `Retry-After: Wed, 21 Oct 2026 07:28:00 GMT`.
    static func retryAfterSeconds(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) {
            return seconds.isFinite && seconds >= 0 ? seconds : nil
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}
