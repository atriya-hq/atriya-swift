import Foundation

/// An event waiting to be sent. Persisted as-is when the app goes to the
/// background, so it survives termination and is sent on the next launch –
/// except MetricKit's reports (`isDiagnostic`).
struct QueuedEvent: Codable, Sendable, Equatable {
    /// Goes out with the event, so the backend can tell an event that
    /// arrives twice – e.g. sent once more after the app was stopped before
    /// it could note the delivery.
    var id = UUID()
    var type: String
    var name: String?
    var value: Double?
    var path: String?
    var properties: [String: PropertyValue]?
    var userId: String?
    /// The install ID; none in anonymous mode.
    var visitorId: String?
    /// When the event happened on this device. Never sent directly: the batch
    /// carries `offsetMs` instead, so a wrong device clock doesn't matter.
    var occurredAt: Date
    /// A report from MetricKit: a crash, hang or other diagnostic, or the app
    /// exits of a day. Its properties may take `Limits.diagnosticJSON`, and it
    /// waits in memory only – never written to the device, in any mode.
    var isDiagnostic = false

    private enum CodingKeys: String, CodingKey {
        case id, type, name, value, path, properties, userId, visitorId, occurredAt
    }

    /// The event as the backend accepts it: strings cut to its limits, no
    /// numbers JSON can't hold (NaN, infinity), properties within 8 KB
    /// (32 KB for MetricKit's reports).
    func limited() -> QueuedEvent {
        var event = self
        event.type = type.truncated(toUTF16: Limits.type)
        event.name = name?.truncated(toUTF16: Limits.name)
        event.value = value.flatMap { $0.isFinite ? $0 : nil }
        event.path = path?.truncated(toUTF16: Limits.path)
        event.properties = Limits.properties(
            properties, limit: isDiagnostic ? Limits.diagnosticJSON : Limits.propertiesJSON
        )
        event.userId = userId?.truncated(toUTF16: Limits.userId)
        event.visitorId = visitorId?.truncated(toUTF16: Limits.visitorId)
        return event
    }
}

extension QueuedEvent {
    // In an extension, so the memberwise initializer stays. Queues written by
    // 0.1.4 and older keep the ID next to the event instead of in it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        type = try container.decode(String.self, forKey: .type)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        value = try container.decodeIfPresent(Double.self, forKey: .value)
        path = try container.decodeIfPresent(String.self, forKey: .path)
        properties = try container.decodeIfPresent([String: PropertyValue].self, forKey: .properties)
        userId = try container.decodeIfPresent(String.self, forKey: .userId)
        visitorId = try container.decodeIfPresent(String.self, forKey: .visitorId)
        occurredAt = try container.decode(Date.self, forKey: .occurredAt)
    }
}

/// An `identify` call waiting to be sent – kept and retried like events.
struct PendingIdentify: Codable, Sendable, Equatable {
    var id = UUID()
    var userId: String
    var email: String?
    var name: String?
    var properties: [String: PropertyValue]?

    /// Within the backend's limits: user ID and name cut, an email address
    /// it would refuse left out (the call goes out without it).
    func limited() -> PendingIdentify {
        var identify = self
        identify.userId = userId.truncated(toUTF16: Limits.userId)
        identify.email = email.flatMap(Limits.checkedEmail)
        identify.name = name?.truncated(toUTF16: Limits.personName)
        identify.properties = Limits.properties(properties)
        return identify
    }

    func payload(apiKey: String) -> IdentifyPayload {
        IdentifyPayload(apiKey: apiKey, userId: userId, email: email, name: name, properties: properties)
    }
}

/// What the backend receives per event (`POST /api/ingest/v1/events`).
struct WireEvent: Encodable, Equatable, Sendable {
    /// The event's own ID (lowercase UUID), the same on every attempt.
    var id: String
    var type: String
    var name: String?
    var value: Double?
    var path: String?
    var properties: [String: PropertyValue]?
    var userId: String?
    var visitorId: String?
    var offsetMs: Int
}

struct WireBatch: Encodable, Sendable {
    var apiKey: String
    var context: DeviceContext
    /// `true` in anonymous mode, so the backend derives a visitor ID per day
    /// and keeps only the country; left out otherwise.
    var anonymous: Bool?
    var events: [WireEvent]

    init(apiKey: String, context: DeviceContext, events: [QueuedEvent], sentAt: Date, anonymous: Bool = false) {
        self.apiKey = apiKey
        self.context = context
        self.anonymous = anonymous ? true : nil
        self.events = events
            .sorted { $0.occurredAt < $1.occurredAt }
            .map { event in
                let offset = sentAt.timeIntervalSince(event.occurredAt) * 1000
                return WireEvent(
                    id: event.id.uuidString.lowercased(),
                    type: event.type,
                    name: event.name,
                    value: event.value,
                    path: event.path,
                    properties: event.properties,
                    userId: event.userId,
                    visitorId: event.visitorId,
                    // A clock set far back must not overflow Int.
                    offsetMs: offset.isFinite ? Int(min(max(offset, 0), 1e15).rounded()) : 0
                )
            }
    }
}

/// Screen names become paths ("Timer" → "/Timer"), so screens show up like
/// pages in the dashboard: top screens, entry/exit, funnels and goals.
func screenPath(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
}

/// What the backend accepts (`apps/backend/src/routes/ingest.ts`). It counts
/// strings in UTF-16 code units, like JavaScript's `length`; anything longer
/// would get the event refused.
enum Limits {
    static let type = 64
    static let name = 256
    static let path = 2048
    static let userId = 256
    static let visitorId = 128
    static let emailLength = 256
    static let personName = 128
    static let os = 32
    static let osVersion = 32
    static let deviceModel = 64
    static let appVersion = 64
    static let sdk = 64
    /// The backend takes up to 8 KB of JSON per event's properties; a little
    /// is kept free because Swift and JavaScript write numbers differently.
    static let propertiesJSON = 8 * 1024 - 256
    /// MetricKit's reports may take up to 32 KB, less the same margin: the
    /// stacks of all threads of a crash (servers from the release that goes
    /// with SDK 0.2.0).
    static let diagnosticJSON = 32 * 1024 - 256

    /// Shortest a long text is cut to before the property is left out.
    private static let shortestCut = 64

    /// Properties that fit: numbers JSON can't hold are left out, then the
    /// largest values are shortened (texts) or left out until the rest fits.
    static func properties(_ properties: [String: PropertyValue]?, limit: Int = propertiesJSON) -> [String: PropertyValue]? {
        guard var kept = properties?.filter({ $0.value.isJSONNumberSafe }), !kept.isEmpty else { return nil }
        guard jsonLength(kept) > limit else { return kept }
        // `{"a":1,"b":2}`: each entry on its own, plus braces and commas – so
        // every entry is measured once instead of the whole set after each cut.
        let entries = kept
            .map { (key: $0.key, length: jsonLength([$0.key: $0.value]) - 2) }
            .sorted { $0.length > $1.length }
        var total = 2 + entries.reduce(0) { $0 + $1.length } + entries.count - 1
        for entry in entries where total > limit {
            let excess = total - limit
            if case .string(let text) = kept[entry.key], text.utf16.count - excess >= shortestCut {
                let shortened = PropertyValue.string(text.truncated(toUTF16: text.utf16.count - excess))
                kept[entry.key] = shortened
                total -= entry.length - (jsonLength([entry.key: shortened]) - 2)
            } else {
                kept[entry.key] = nil
                total -= entry.length + (kept.isEmpty ? 0 : 1)
            }
        }
        return kept.isEmpty ? nil : kept
    }

    /// The address as the backend checks it (zod's email pattern), else nil.
    static func checkedEmail(_ address: String) -> String? {
        let pattern = #"^(?!\.)(?!.*\.\.)([A-Za-z0-9_'+\-\.]*)[A-Za-z0-9_+-]@([A-Za-z0-9][A-Za-z0-9\-]*\.)+[A-Za-z]{2,}$"#
        guard address.utf16.count <= emailLength, address.range(of: pattern, options: .regularExpression) != nil else {
            return nil
        }
        return address
    }

    /// The length the backend measures: `JSON.stringify(properties).length`.
    static func jsonLength(_ properties: [String: PropertyValue]) -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(properties) else { return Int.max }
        return String(decoding: data, as: UTF8.self).utf16.count
    }
}

extension String {
    /// At most `limit` UTF-16 code units, cut between characters.
    func truncated(toUTF16 limit: Int) -> String {
        guard utf16.count > limit else { return self }
        var length = 0
        var end = startIndex
        for character in self {
            let width = character.utf16.count
            if length + width > limit { break }
            length += width
            end = index(end, offsetBy: 1)
        }
        return String(self[..<end])
    }
}
