import AsyncHTTPClient
import Foundation
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

@testable import RelayCore

/// A grant source the test controls: aliases resolve to an original id, as
/// RevenueCat's do.
private actor StubGrants: GrantVerifier {
    struct Customer {
        var originalId: String
        var grant: Date??  // nil: no grant; .some(nil): no end date
    }
    var customers: [String: Customer] = [:]
    var failing = false
    private(set) var lookups = 0

    func set(_ alias: String, original: String, grant: Date??) {
        customers[alias] = Customer(originalId: original, grant: grant)
        if alias != original { customers[original] = Customer(originalId: original, grant: grant) }
    }
    func fail(_ value: Bool) { failing = value }

    func activeGrant(customerId: String) async throws -> PromotionalGrant? {
        lookups += 1
        if failing { throw EntitlementError.retryable("stub outage") }
        guard let customer = customers[customerId], let grant = customer.grant else { return nil }
        return PromotionalGrant(customerId: customer.originalId, endsAt: grant)
    }
}

private actor Deliveries: PushSender {
    private(set) var devices: [String] = []
    func send(_ push: PendingPush, to registration: DeviceRegistration) async -> DeliveryOutcome {
        devices.append(registration.deviceId)
        return .delivered
    }
}

@Suite struct GrantTests {
    let clock = Clock()
    static let recheck: TimeInterval = 3600
    static let grace: TimeInterval = 60

    private func makeApp(store: any RelayStorage, sender: any PushSender, grants: StubGrants, maxDevices: Int = 2)
        -> Application<RouterResponder<BasicRequestContext>>
    {
        let policy = EntitlementPolicy(
            verifier: StubVerifier(), maxDevicesPerEntitlement: maxDevices, grace: Self.grace,
            grants: grants, grantRecheck: Self.recheck
        )
        let clock = self.clock
        return Application(
            router: buildRouter(store: store, sender: sender, authToken: "s3cret", entitlements: policy, now: { clock.now })
        )
    }

    private func register(
        _ client: some TestClientProtocol, _ device: String, proof: String? = nil, customer: String? = nil
    ) async throws -> (HTTPResponse.Status, String) {
        var body: [String: String] = ["deviceId": device, "apnsToken": "tok"]
        if let proof { body["signedTransaction"] = proof }
        if let customer { body["revenueCatAppUserId"] = customer }
        let response = try await client.execute(
            uri: "/v1/register", method: .post,
            headers: [.authorization: "Bearer s3cret", .contentType: "application/json"],
            body: ByteBuffer(data: try JSONSerialization.data(withJSONObject: body))
        )
        return (response.status, String(buffer: response.body))
    }

    private func push(_ client: some TestClientProtocol, _ device: String) async throws {
        let status = try await client.execute(
            uri: "/v1/push/\(device)", method: .post, body: ByteBuffer(string: #"{"@type":"StateChange"}"#)
        ).status
        #expect(status == .ok)
    }

    @Test(arguments: StoreKind.allCases)
    func aGrantUnlocksPushWithoutAPurchase(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let sender = Deliveries()
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: sender, grants: grants).test(.router) { client in
            let status1 = try await register(client, "d1", customer: "alias").0
            #expect(status1 == .noContent)
            try await push(client, "d1")
        }
        // Stored under the original id, so every alias of the customer shares it.
        #expect(try await store.registration(deviceId: "d1")?.entitlementId == "grant:orig")
        #expect(await sender.devices == ["d1"])
    }

    @Test(arguments: StoreKind.allCases)
    func aPurchaseIsUsedBeforeAnyGrant(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: Deliveries(), grants: grants).test(.router) { client in
            let status2 = try await register(client, "d1", proof: "valid:sub1:3600", customer: "alias").0
            #expect(status2 == .noContent)
        }
        #expect(try await store.registration(deviceId: "d1")?.entitlementId == "sub1")
        #expect(await grants.lookups == 0)
    }

    @Test(arguments: StoreKind.allCases)
    func aLapsedPurchaseFallsBackToAGrant(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: Deliveries(), grants: grants).test(.router) { client in
            let status3 = try await register(client, "d1", proof: "valid:sub1:60").0
            #expect(status3 == .noContent)
            clock.advance(by: 60 + Self.grace + 1)
            let status4 = try await register(client, "d1").0
            #expect(status4.code == 402)
            let status5 = try await register(client, "d1", customer: "alias").0
            #expect(status5 == .noContent)
        }
        #expect(try await store.registration(deviceId: "d1")?.entitlementId == "grant:orig")
    }

    @Test(arguments: StoreKind.allCases)
    func withoutAGrantTheRefusalsStayAsTheyWere(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.set("past", original: "past", grant: .some(clock.now.addingTimeInterval(-1)))
        try await makeApp(store: store, sender: Deliveries(), grants: grants).test(.router) { client in
            let (unknown, unknownBody) = try await register(client, "d1", customer: "nobody")
            #expect(unknown.code == 402)
            #expect(unknownBody.contains("entitlementRequired"))
            let (ended, _) = try await register(client, "d1", customer: "past")
            #expect(ended.code == 402)

            let status6 = try await register(client, "d2", proof: "valid:sub1:60").0

            #expect(status6 == .noContent)
            clock.advance(by: 60 + Self.grace + 1)
            let (expired, expiredBody) = try await register(client, "d2", customer: "nobody")
            #expect(expired.code == 402)
            #expect(expiredBody.contains("entitlementExpired"))
        }
    }

    @Test(arguments: StoreKind.allCases)
    func aGrantSourceOutageAsksTheAppToRetry(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.fail(true)
        try await makeApp(store: store, sender: Deliveries(), grants: grants).test(.router) { client in
            let (status, body) = try await register(client, "d1", customer: "alias")
            #expect(status == .serviceUnavailable)
            #expect(body.contains("entitlementUnavailable"))
        }
    }

    @Test(arguments: StoreKind.allCases)
    func aFreshGrantIsNotAskedAboutOnEveryRegistration(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: Deliveries(), grants: grants).test(.router) { client in
            for _ in 0..<3 {
                let status7 = try await register(client, "d1", customer: "alias").0
                #expect(status7 == .noContent)
            }
            clock.advance(by: Self.recheck + 1)
            let status8 = try await register(client, "d1", customer: "alias").0
            #expect(status8 == .noContent)
        }
        #expect(await grants.lookups == 2)
    }

    /// The operator removes a grant and nothing tells the relay: the next
    /// push after the recheck interval asks, and delivery stops.
    @Test(arguments: StoreKind.allCases)
    func aRemovedGrantStopsAtTheNextRecheck(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let sender = Deliveries()
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: sender, grants: grants).test(.router) { client in
            let status9 = try await register(client, "d1", customer: "alias").0
            #expect(status9 == .noContent)
            await grants.set("alias", original: "orig", grant: nil)
            try await push(client, "d1")  // still trusted
            clock.advance(by: Self.recheck + 1)
            try await push(client, "d1")  // asks, learns it ended
            try await push(client, "d1")  // doesn't ask again
        }
        #expect(await sender.devices == ["d1"])
        #expect(await grants.lookups == 2)
        let stored = try #require(try await store.entitlement(id: "grant:orig"))
        #expect(stored.revokedAt != nil)
    }

    @Test(arguments: StoreKind.allCases)
    func aRecheckDuringAnOutageKeepsTheGrantThroughTheGrace(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let sender = Deliveries()
        let grants = StubGrants()
        await grants.set("alias", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: sender, grants: grants).test(.router) { client in
            let status10 = try await register(client, "d1", customer: "alias").0
            #expect(status10 == .noContent)
            await grants.fail(true)
            clock.advance(by: Self.recheck + 1)
            try await push(client, "d1")  // inside the grace
            clock.advance(by: Self.grace)
            try await push(client, "d1")  // past it
            await grants.fail(false)
            try await push(client, "d1")  // answered again
        }
        #expect(await sender.devices == ["d1", "d1"])
    }

    @Test(arguments: StoreKind.allCases)
    func aGrantCountsDevicesLikeASubscription(_ kind: StoreKind) async throws {
        let store = try kind.make(now: { [clock] in clock.now })
        let grants = StubGrants()
        await grants.set("a1", original: "orig", grant: .some(nil))
        await grants.set("a2", original: "orig", grant: .some(nil))
        try await makeApp(store: store, sender: Deliveries(), grants: grants, maxDevices: 1).test(.router) { client in
            let status11 = try await register(client, "d1", customer: "a1").0
            #expect(status11 == .noContent)
            let (limited, body) = try await register(client, "d2", customer: "a2")
            #expect(limited == .forbidden)
            #expect(body.contains("deviceLimitReached"))
        }
    }

    @Test func aStoredGrantIsTrustedUntilTheEarlierOfItsEndAndTheRecheck() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let soon = now.addingTimeInterval(600)
        let unlimited = Entitlement.grant(.init(customerId: "c", endsAt: nil), checkedAt: now, recheck: 3600)
        #expect(unlimited.expiresAt == now.addingTimeInterval(3600))
        #expect(unlimited.originalTransactionId == "grant:c")
        #expect(unlimited.grantCustomerId == "c")
        let dated = Entitlement.grant(.init(customerId: "c", endsAt: soon), checkedAt: now, recheck: 3600)
        #expect(dated.expiresAt == soon)
        #expect(!Entitlement(originalTransactionId: "200001", productId: "p", expiresAt: nil, signedAt: now).isGrant)
    }

    /// RevenueCat's subscription objects, shaped as the live API returned them.
    @Test func onlyAnActivePromotionalSubscriptionIsAGrant() throws {
        // Decoded from JSON shaped as the live API returned it.
        let json = #"""
        {"items": [
          {"store": "app_store", "status": "active", "gives_access": true, "ends_at": 1796501748000},
          {"store": "promotional", "status": "expired", "gives_access": false, "ends_at": 1796415326687, "product_id": null},
          {"store": "promotional", "status": "active", "gives_access": true, "ends_at": 1800000000000},
          {"store": "promotional", "status": "active", "gives_access": true, "ends_at": null}
        ], "next_page": null, "object": "list"}
        """#
        let page = try JSONDecoder().decode(RevenueCatGrantVerifier.Page.self, from: Data(json.utf8))
        let (appStore, removed, month, forever) = (page.items[0], page.items[1], page.items[2], page.items[3])

        #expect(RevenueCatGrantVerifier.activeGrant(customerId: "c", subscriptions: [appStore, removed]) == nil)
        #expect(
            RevenueCatGrantVerifier.activeGrant(customerId: "c", subscriptions: [appStore, removed, month])
                == PromotionalGrant(customerId: "c", endsAt: Date(timeIntervalSince1970: 1_800_000_000))
        )
        #expect(
            RevenueCatGrantVerifier.activeGrant(customerId: "c", subscriptions: [month, forever])
                == PromotionalGrant(customerId: "c", endsAt: nil)
        )
    }

    /// The deployed key had the file's trailing newline, so no lookup was sent.
    @Test func aKeyStoredWithANewlineIsTrimmed() async throws {
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let verifier = try RevenueCatGrantVerifier.fromEnvironment(
            ["REVENUECAT_API_KEY": "sk_x\n", "REVENUECAT_PROJECT_ID": " proj1\n"], httpClient: client
        )
        try await client.shutdown()
        #expect(verifier?.apiKey == "sk_x")
        #expect(verifier?.projectId == "proj1")
    }

    @Test func aFailedLookupNeverRepeatsTheKey() async throws {
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        // A newline inside the key: refused while building the request.
        let verifier = RevenueCatGrantVerifier(
            httpClient: client, apiKey: "sk_topsecret\nrest", projectId: "proj1",
            baseURL: "http://127.0.0.1:1"
        )
        var reason = ""
        do {
            _ = try await verifier.activeGrant(customerId: "c")
        } catch EntitlementError.retryable(let message) {
            reason = message
        }
        try await client.shutdown()
        #expect(reason.hasPrefix("RevenueCat unreachable: "))
        #expect(!reason.contains("topsecret"))
    }

    @Test func revenueCatIsOnlyConfiguredWithBothSettings() throws {
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        defer { try? client.syncShutdown() }
        #expect(try RevenueCatGrantVerifier.fromEnvironment([:], httpClient: client) == nil)
        #expect(throws: RevenueCatGrantVerifier.ConfigurationError.incomplete) {
            try RevenueCatGrantVerifier.fromEnvironment(["REVENUECAT_API_KEY": "sk_x"], httpClient: client)
        }
        let verifier = try #require(
            try RevenueCatGrantVerifier.fromEnvironment(
                ["REVENUECAT_API_KEY": "sk_x", "REVENUECAT_PROJECT_ID": "proj1"], httpClient: client
            )
        )
        #expect(verifier.projectId == "proj1")
        #expect(!RevenueCatGrantVerifier.isPlausibleCustomerId(""))
        #expect(!RevenueCatGrantVerifier.isPlausibleCustomerId(String(repeating: "a", count: 101)))
        #expect(RevenueCatGrantVerifier.isPlausibleCustomerId("$RCAnonymousID:94fd20bbbfa64b59b6acd15d3270f7a4"))
    }
}

/// Against the real RevenueCat API, only when asked:
///
///     REVENUECAT_LIVE_KEY_FILE=~/.config/orcamail/revenuecat-v2-key \
///     REVENUECAT_LIVE_PROJECT=proj… REVENUECAT_LIVE_CUSTOMER='$RCAnonymousID:…' \
///       swift test --filter RevenueCatLiveTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["REVENUECAT_LIVE_KEY_FILE"] != nil))
struct RevenueCatLiveTests {
    @Test func looksUpARealCustomer() async throws {
        let environment = ProcessInfo.processInfo.environment
        let keyPath = try #require(environment["REVENUECAT_LIVE_KEY_FILE"])
        let key = try String(contentsOfFile: (keyPath as NSString).expandingTildeInPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let project = try #require(environment["REVENUECAT_LIVE_PROJECT"])
        let customer = try #require(environment["REVENUECAT_LIVE_CUSTOMER"])
        let client = HTTPClient(eventLoopGroupProvider: .singleton)
        let verifier = RevenueCatGrantVerifier(httpClient: client, apiKey: key, projectId: project)
        let grant = try await verifier.activeGrant(customerId: customer)
        let unknown = try await verifier.activeGrant(customerId: "$RCAnonymousID:00000000000000000000000000000000")
        try await client.shutdown()
        print("[live] grant for \(customer): \(grant.map { "\($0.customerId) until \($0.endsAt.map { "\($0)" } ?? "no end")" } ?? "none")")
        // An unknown customer is "no grant", never an error.
        #expect(unknown == nil)
    }
}
