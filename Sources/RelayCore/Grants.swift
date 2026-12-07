import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1

/// Free access the operator handed out by hand, as opposed to a purchase.
///
/// The App Store stays the only proof that someone *paid*: a grant is never
/// read as a purchase, and a purchase is never read from anywhere but
/// Apple's signature. What a grant source answers is narrower: "the operator
/// gave this customer free access until …".
public struct PromotionalGrant: Sendable, Equatable {
    /// The customer the grant belongs to, as the source names it (RevenueCat's
    /// original App User ID; an alias the app sent resolves to it).
    public var customerId: String
    /// When it ends. Nil: no end date.
    public var endsAt: Date?

    public init(customerId: String, endsAt: Date?) {
        self.customerId = customerId
        self.endsAt = endsAt
    }
}

/// Where the relay asks about grants.
public protocol GrantVerifier: Sendable {
    /// The customer's active grant, or nil when there is none (including an
    /// unknown customer). Throws `EntitlementError.retryable` when the source
    /// could not answer.
    func activeGrant(customerId: String) async throws -> PromotionalGrant?
}

extension Entitlement {
    /// Grants are stored as entitlements under this prefix, so device limits,
    /// retention and the push path treat them like any other.
    public static let grantPrefix = "grant:"
    public static let grantProductId = "promotional"

    public var isGrant: Bool { originalTransactionId.hasPrefix(Self.grantPrefix) }

    /// The customer a grant entitlement belongs to.
    public var grantCustomerId: String? {
        isGrant ? String(originalTransactionId.dropFirst(Self.grantPrefix.count)) : nil
    }

    public static func grantId(customerId: String) -> String { grantPrefix + customerId }

    /// A grant as the relay stores it. `expiresAt` is when it must be asked
    /// about again, never later than the grant's own end: a grant the
    /// operator removes has to stop, and nothing tells the relay it did.
    public static func grant(_ grant: PromotionalGrant, checkedAt now: Date, recheck: TimeInterval) -> Entitlement {
        let nextCheck = now.addingTimeInterval(recheck)
        return Entitlement(
            originalTransactionId: grantId(customerId: grant.customerId),
            productId: grantProductId,
            expiresAt: min(grant.endsAt ?? nextCheck, nextCheck),
            signedAt: now
        )
    }

    /// A grant the source no longer reports. Revoked rather than expired, so
    /// the push path stops asking until the device registers again.
    public static func endedGrant(customerId: String, at now: Date) -> Entitlement {
        Entitlement(
            originalTransactionId: grantId(customerId: customerId),
            productId: grantProductId,
            expiresAt: now,
            revokedAt: now,
            signedAt: now
        )
    }
}

/// RevenueCat promotional entitlements, read with a read-only REST API v2 key.
///
/// Only subscriptions whose `store` is `promotional` count. RevenueCat also
/// reports App Store purchases, but those the relay checks with Apple itself.
public struct RevenueCatGrantVerifier: GrantVerifier {
    public static let baseURL = "https://api.revenuecat.com/v2"
    /// RevenueCat App User IDs are at most 100 characters.
    static let maxCustomerIdLength = 100
    static let requestTimeout: TimeAmount = .seconds(5)
    static let maxPages = 5

    let httpClient: HTTPClient
    let apiKey: String
    public let projectId: String
    let baseURL: String

    public init(httpClient: HTTPClient, apiKey: String, projectId: String, baseURL: String = Self.baseURL) {
        self.httpClient = httpClient
        self.apiKey = apiKey
        self.projectId = projectId
        self.baseURL = baseURL
    }

    /// `REVENUECAT_API_KEY` and `REVENUECAT_PROJECT_ID` together turn grants
    /// on; either alone is a configuration error. Surrounding whitespace is
    /// dropped: a key stored from a file usually ends with a newline, which
    /// no HTTP header may carry.
    public static func fromEnvironment(_ environment: [String: String], httpClient: HTTPClient) throws -> RevenueCatGrantVerifier? {
        func value(_ name: String) -> String? {
            environment[name].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
        }
        let key = value("REVENUECAT_API_KEY")
        let project = value("REVENUECAT_PROJECT_ID")
        switch (key, project) {
        case (nil, nil): return nil
        case let (key?, project?): return RevenueCatGrantVerifier(httpClient: httpClient, apiKey: key, projectId: project)
        default: throw ConfigurationError.incomplete
        }
    }

    public enum ConfigurationError: Error, Equatable {
        /// One of `REVENUECAT_API_KEY`, `REVENUECAT_PROJECT_ID` without the other.
        case incomplete
    }

    /// Whether `id` may be sent to RevenueCat as a path segment at all.
    static func isPlausibleCustomerId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= maxCustomerIdLength && !id.contains(where: \.isNewline)
    }

    public func activeGrant(customerId: String) async throws -> PromotionalGrant? {
        guard Self.isPlausibleCustomerId(customerId),
            let segment = customerId.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        let customerURL = "\(baseURL)/projects/\(projectId)/customers/\(segment)"
        // The customer first: an alias resolves to the original id, which is
        // what the grant is stored under.
        guard let customer = try await get(customerURL, as: Customer.self) else { return nil }
        var url = "\(customerURL)/subscriptions"
        var items: [Subscription] = []
        for _ in 0..<Self.maxPages {
            guard let page = try await get(url, as: Page.self) else { break }
            items += page.items
            // Followed only as a path on RevenueCat's own host: the key must
            // never go anywhere a response points it to.
            let path = page.next_page.flatMap { $0.hasPrefix("/v2/") ? $0 : nil }
            guard let path else { break }
            url = "https://api.revenuecat.com\(path)"
        }
        return Self.activeGrant(customerId: customer.id, subscriptions: items)
    }

    struct Customer: Decodable {
        var id: String
    }

    struct Page: Decodable {
        var items: [Subscription]
        var next_page: String?
    }

    /// The fields of a RevenueCat v2 subscription object the relay reads.
    struct Subscription: Decodable, Equatable {
        var store: String?
        var gives_access: Bool?
        /// Milliseconds since 1970; absent or null for no end.
        var ends_at: Double?
    }

    /// The grant among RevenueCat's subscription objects: `store` is
    /// `promotional` and `gives_access` is true. Ends with the latest of them;
    /// one without `ends_at` has no end.
    static func activeGrant(customerId: String, subscriptions: [Subscription]) -> PromotionalGrant? {
        let grants = subscriptions.filter { $0.store == "promotional" && $0.gives_access == true }
        guard !grants.isEmpty else { return nil }
        var endsAt: Date? = .distantPast
        for grant in grants {
            guard let millis = grant.ends_at else {
                endsAt = nil
                break
            }
            endsAt = max(endsAt ?? .distantPast, Date(timeIntervalSince1970: millis / 1000))
        }
        return PromotionalGrant(customerId: customerId, endsAt: endsAt)
    }

    /// GETs a JSON object; nil for 404. Anything else that isn't 2xx is
    /// retryable: a wrong key or a RevenueCat outage must not look like
    /// "no grant" and cost someone push.
    private func get<Body: Decodable>(_ url: String, as: Body.Type) async throws -> Body? {
        var request = HTTPClientRequest(url: url)
        request.headers.add(name: "Authorization", value: "Bearer \(apiKey)")
        request.headers.add(name: "Accept", value: "application/json")
        let response: HTTPClientResponse
        let body: ByteBuffer
        do {
            response = try await httpClient.execute(request, timeout: Self.requestTimeout)
            body = try await response.body.collect(upTo: 1 << 20)
        } catch {
            // Never the error itself: AsyncHTTPClient's can quote the
            // Authorization header, and this reason is logged.
            let kind = (error as? HTTPClientError)?.shortDescription ?? "\(type(of: error))"
            throw EntitlementError.retryable("RevenueCat unreachable: \(kind)")
        }
        if response.status == .notFound { return nil }
        guard (200..<300).contains(response.status.code) else {
            throw EntitlementError.retryable("RevenueCat answered HTTP \(response.status.code)")
        }
        do {
            return try JSONDecoder().decode(Body.self, from: Data(buffer: body))
        } catch {
            throw EntitlementError.retryable("RevenueCat answered something unexpected: \(error)")
        }
    }
}
