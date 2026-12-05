import AsyncHTTPClient
import Foundation
import Hummingbird

/// `POST /v1/register` body.
struct RegisterBody: Decodable {
    var deviceId: String
    var apnsToken: String?
    /// StoreKit 2 `Transaction.jwsRepresentation` for the push subscription.
    /// Required on a relay that sells push, the first time a device registers
    /// and whenever its entitlement has lapsed; ignored everywhere else.
    var signedTransaction: String?
    /// The app's RevenueCat App User ID, for a relay that also honours grants
    /// the operator handed out there (`GrantVerifier`). Asked about only when
    /// no active App Store purchase is shown; never read as proof of payment.
    var revenueCatAppUserId: String?
}

/// The body Apple POSTs for an App Store Server Notification V2.
struct AppStoreNotificationEnvelope: Decodable {
    var signedPayload: String
}

/// Why a registration was refused, in a body the app can act on.
struct RegistrationRefusal: Encodable {
    /// `entitlementRequired`, `entitlementInvalid`, `entitlementExpired`,
    /// `deviceLimitReached`, `entitlementUnavailable`.
    var error: String
    var maxDevices: Int?
}

public enum RelayMode: String, Sendable {
    case development
    case production
}

public struct RuntimeConfiguration: Sendable {
    public var mode: RelayMode
    public var authToken: String?
    public var apns: APNsConfiguration?
    /// How long after a device registers its webhooks are kept for
    /// `/v1/pending`; nil keeps every push. See ``buildRouter``.
    public var pendingWindow: TimeInterval?

    /// The window a production relay uses unless `PENDING_WINDOW_SECONDS`
    /// says otherwise. A client registers just before it creates its JMAP
    /// subscription, and the server sends the verification within about a
    /// minute of that, so fifteen leaves room for a slow server.
    public static let defaultProductionPendingWindow: TimeInterval = 15 * 60

    public init(environment: [String: String]) throws {
        let modeValue = environment["RELAY_MODE"]?.lowercased() ?? "development"
        guard let mode = RelayMode(rawValue: modeValue) else {
            throw ConfigurationError.invalidMode(modeValue)
        }
        self.mode = mode
        authToken = environment["RELAY_AUTH_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        apns = try APNsConfiguration.validated(environment: environment)
        if mode == .production {
            guard authToken != nil else { throw ConfigurationError.productionRequiresAuthToken }
            guard apns != nil else { throw ConfigurationError.productionRequiresAPNs }
        }
        // Development keeps every push, because there `/v1/pending` is the
        // only way a push reaches anyone. 0 asks for the same in production.
        if let value = environment["PENDING_WINDOW_SECONDS"], !value.isEmpty {
            guard let seconds = Int(value), seconds >= 0 else {
                throw ConfigurationError.invalidPendingWindow(value)
            }
            pendingWindow = seconds == 0 ? nil : TimeInterval(seconds)
        } else {
            pendingWindow = mode == .production ? Self.defaultProductionPendingWindow : nil
        }
    }

    public enum ConfigurationError: Error, Equatable {
        case invalidMode(String)
        case productionRequiresAuthToken
        case productionRequiresAPNs
        case invalidPendingWindow(String)
    }
}

/// Whether a request carries the configured bearer token.
///
/// Constant-time comparison: a token checked with `==` leaks its prefix to
/// anyone willing to time the responses.
public func isAuthorized(_ request: Request, token: String?) -> Bool {
    guard let token else { return true }
    guard let header = request.headers[.authorization],
        header.hasPrefix("Bearer ")
    else { return false }
    let presented = Array(header.dropFirst("Bearer ".count).utf8)
    let expected = Array(token.utf8)
    guard presented.count == expected.count else { return false }
    var difference: UInt8 = 0
    for (a, b) in zip(presented, expected) { difference |= a ^ b }
    return difference == 0
}

/// Builds the relay router, for any request context: the container's
/// `BasicRequestContext` or the Lambda's `BasicLambdaRequestContext`.
///
/// Endpoints:
/// - `POST /v1/register`            device registration (deviceId, apnsToken?)
/// - `POST /v1/push/:deviceId`      Stalwart's PushSubscription webhook target
/// - `GET  /v1/pending/:deviceId`   returns and clears the queue (the app's
///                                  verification poll)
/// - `GET  /healthz`                liveness
/// - `GET  /readyz`                 persistence readiness
///
/// `pendingWindow` limits which webhooks are kept for `/v1/pending` to those
/// arriving within that long of the device's latest registration: the window
/// in which a client is waiting for its subscription's verification. Every
/// push after that went to APNs, and keeping it as well only cost a write and
/// held a payload nobody would read. Nil keeps every push, as a development
/// relay must.
public func buildRouter<Context: RequestContext>(
    context: Context.Type = BasicRequestContext.self,
    store: any RelayStorage,
    sender: any PushSender,
    authToken: String? = nil,
    entitlements: EntitlementPolicy? = nil,
    pendingWindow: TimeInterval? = nil,
    now: @escaping @Sendable () -> Date = { .now }
) -> Router<Context> {
    let router = Router(context: Context.self)
    router.add(middleware: ErrorLoggingMiddleware())

    router.get("healthz") { _, _ in
        "ok"
    }

    router.get("readyz") { _, _ -> Response in
        guard await store.isReady() else {
            return Response(status: .serviceUnavailable)
        }
        return Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: "ready")))
    }

    router.get("v1/capabilities") { _, _ -> Response in
        let capabilities: [String: Any] = [
            "protocol": "jmap-apns-relay",
            "protocolVersion": 1,
            "features": ["encryptedForwarding", "plaintextMetadata", "pendingPoll", "unregister"]
                + (entitlements == nil ? [] : ["appStoreEntitlement"]),
            "limits": [
                "maxWebhookBytes": RelayLimits.maxWebhookBytes,
                "maxAPNsPayloadBytes": APNsSender.maximumPayloadBytes,
                "maxPendingPerDevice": RelayLimits.maxPendingPerDevice,
            ].merging(pendingWindow.map { ["pendingWindowSeconds": Int($0)] } ?? [:]) { $1 },
        ]
        let data = try JSONSerialization.data(withJSONObject: capabilities)
        return Response(
            status: .ok,
            headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(data: data))
        )
    }

    router.post("v1/register") { request, context -> Response in
        // Without this anyone who can reach the relay can claim any device id,
        // or re-point an existing one at their own APNs token and take over
        // its notifications. Encryption stops them reading anything; only
        // authentication stops them redirecting it.
        guard isAuthorized(request, token: authToken) else {
            throw HTTPError(.unauthorized)
        }
        let body = try await request.decode(as: RegisterBody.self, context: context)
        guard !body.deviceId.isEmpty, body.deviceId.count <= RelayLimits.maxDeviceIdLength else {
            throw HTTPError(.badRequest)
        }
        guard let entitlements else {
            let stored = try await store.register(DeviceRegistration(deviceId: body.deviceId, apnsToken: body.apnsToken, registeredAt: now()))
            logRegistration(sent: body.apnsToken, stored: stored)
            return Response(status: .noContent)
        }
        let existing = try await store.registration(deviceId: body.deviceId)
        let paid = Payment.Failure.self
        // 1. The App Store: Apple's signature is the only proof of payment.
        var purchase: Entitlement?
        var purchaseRefusal: Payment.Failure?
        if let proof = body.signedTransaction {
            do {
                purchase = try await store.upsertEntitlement(
                    entitlements.verifier.verify(.signedTransaction(proof))
                )
            } catch let error as EntitlementError {
                relayLog("[push] registration of \(body.deviceId): App Store proof refused: \(error)")
                if case .retryable = error { purchaseRefusal = paid.unavailable } else { purchaseRefusal = paid.invalid }
            }
        } else if let id = existing?.entitlementId, !id.hasPrefix(Entitlement.grantPrefix),
            let stored = try await store.entitlement(id: id)
        {
            // A re-registration (new APNs token, every launch) rides on the
            // entitlement already proven; StoreKit is not asked again.
            purchase = stored
        }
        var chosen = purchase.flatMap { $0.isActive(at: now(), grace: entitlements.grace) ? $0 : nil }

        // 2. Otherwise a grant the operator handed out, if this relay takes them.
        var grantUnavailable = false
        if chosen == nil, let grants = entitlements.grants, let customer = body.revenueCatAppUserId {
            switch try await resolveGrant(
                customer: customer, existing: existing, grants: grants, store: store,
                recheck: entitlements.grantRecheck, now: now()
            ) {
            case .active(let grant):
                chosen = grant
                relayLog("[push] registration of \(body.deviceId) uses grant \(grant.originalTransactionId)")
            case .none:
                break
            case .unavailable(let reason):
                relayLog("[push] registration of \(body.deviceId): grant lookup failed: \(reason)")
                grantUnavailable = true
            }
        }

        guard let entitlement = chosen else {
            // Asking again can help only when something couldn't answer.
            if grantUnavailable || purchaseRefusal == paid.unavailable {
                return refusal(.serviceUnavailable, "entitlementUnavailable")
            }
            if purchaseRefusal == paid.invalid {
                return refusal(.init(code: 402, reasonPhrase: "Payment Required"), "entitlementInvalid")
            }
            if let purchase {
                relayLog(
                    "[push] registration of \(body.deviceId) refused: "
                        + lapseSummary(purchase, proofSent: body.signedTransaction != nil)
                )
                return refusal(.init(code: 402, reasonPhrase: "Payment Required"), "entitlementExpired")
            }
            relayLog("[push] registration of \(body.deviceId) refused: no purchase shown")
            return refusal(.init(code: 402, reasonPhrase: "Payment Required"), "entitlementRequired")
        }
        // The device itself never counts against its own limit, so
        // re-registering is always allowed.
        let others = try await store.devices(entitlementId: entitlement.originalTransactionId)
            .filter { $0 != body.deviceId }
        guard others.count < entitlements.maxDevicesPerEntitlement else {
            relayLog("[push] \(entitlement.originalTransactionId) is at its device limit")
            return refusal(.forbidden, "deviceLimitReached", maxDevices: entitlements.maxDevicesPerEntitlement)
        }
        let stored = try await store.register(
            DeviceRegistration(
                deviceId: body.deviceId,
                apnsToken: body.apnsToken,
                registeredAt: now(),
                entitlementId: entitlement.originalTransactionId
            )
        )
        logRegistration(sent: body.apnsToken, stored: stored)
        return Response(status: .noContent)
    }

    // App Store Server Notifications V2. Unauthenticated like the webhook,
    // and for the same reason — Apple sends what it sends — but nothing here
    // is taken on trust: the payload is verified against Apple's root, and
    // anything that fails is refused. Apple retries non-2xx, which is what a
    // transient verification failure should get.
    if let entitlements {
        router.post("v1/appstore/notifications") { request, context -> Response in
            let envelope = try await request.decode(as: AppStoreNotificationEnvelope.self, context: context)
            do {
                if let entitlement = try await entitlements.verifier.verifyNotification(
                    signedPayload: envelope.signedPayload
                ) {
                    let stored = try await store.upsertEntitlement(entitlement)
                    relayLog(
                        "[push] entitlement \(stored.originalTransactionId) now "
                            + (stored.isActive(at: now(), grace: entitlements.grace) ? "active" : "inactive")
                    )
                }
                return Response(status: .ok)
            } catch EntitlementError.retryable(let reason) {
                relayLog("[push] App Store notification deferred: \(reason)")
                return Response(status: .serviceUnavailable)
            } catch let error as EntitlementError {
                relayLog("[push] App Store notification rejected: \(error)")
                return Response(status: .badRequest)
            }
        }
    }

    router.delete("v1/register/:deviceId") { request, context -> Response in
        guard isAuthorized(request, token: authToken) else {
            throw HTTPError(.unauthorized)
        }
        let deviceId = try context.parameters.require("deviceId")
        guard try await store.unregister(deviceId: deviceId) else {
            throw HTTPError(.notFound)
        }
        return Response(status: .noContent)
    }

    router.post("v1/push/:deviceId") { request, context -> Response in
        // Deliberately unauthenticated: this is the URL Stalwart was given,
        // and Stalwart sends what it sends. The unguessable device id is the
        // capability. An attacker who learns one can enqueue noise — which,
        // once payloads are encrypted, the app discards as undecryptable.
        let deviceId = try context.parameters.require("deviceId")
        guard let registration = try await store.registration(deviceId: deviceId) else {
            throw HTTPError(.notFound)
        }
        let buffer = try await request.body.collect(upTo: RelayLimits.maxWebhookBytes)
        // Bytes, not a String: an encrypted body is binary, and `readString`
        // returns nil for it — which silently turned every encrypted push
        // into an empty payload.
        let body = Data(buffer.readableBytesView)
        let push = PendingPush(
            body: body,
            contentEncoding: request.headers[.contentEncoding]
        )
        // Kept for the poll only while the device may be waiting for its
        // verification (see `pendingWindow`). A re-registration (every launch,
        // every new token) opens the window again.
        let awaitingVerification = pendingWindow.map {
            now().timeIntervalSince(registration.registeredAt) < $0
        } ?? true
        if awaitingVerification {
            try await store.enqueue(deviceId: deviceId, push: push)
        }
        // Queued whether or not anyone has paid: the subscription's
        // verification code has to reach the app's poll even before anyone
        // pays, or the app could never finish setting push up. What payment
        // buys is the APNs leg.
        if let entitlements {
            let active: Bool
            if let id = registration.entitlementId, var entitlement = try await store.entitlement(id: id) {
                if let grants = entitlements.grants, entitlement.isGrant, entitlement.revokedAt == nil,
                    let due = entitlement.expiresAt, due <= now()
                {
                    entitlement = await recheckGrant(entitlement, grants: grants, store: store, recheck: entitlements.grantRecheck, now: now())
                }
                active = entitlement.isActive(at: now(), grace: entitlements.grace)
            } else {
                active = false
            }
            guard active else {
                // 200 still: the URL is alive, and a non-2xx would only make
                // the server retry something that is not going to change.
                return Response(status: .ok)
            }
        }
        let outcome = await sender.send(push, to: registration)
        if case .invalidToken(let reason) = outcome, let token = registration.apnsToken {
            try await store.invalidateAPNsToken(deviceId: deviceId, token: token)
            relayLog("[push] removed invalid APNs token for \(deviceId): \(reason)")
        } else if case .permanentFailure(let reason) = outcome {
            relayLog("[push] permanent delivery failure for \(deviceId): \(reason)")
        } else if case .transientFailure(let reason) = outcome {
            relayLog("[push] transient delivery failure for \(deviceId): \(reason)")
        }
        // 200 tells Stalwart the push URL is alive.
        return Response(status: .ok)
    }

    router.get("v1/pending/:deviceId") { request, context -> Response in
        // The dev poll hands back everything queued for a device; before
        // encryption that was readable mail metadata, so it takes the same
        // token as registration.
        guard isAuthorized(request, token: authToken) else {
            throw HTTPError(.unauthorized)
        }
        let deviceId = try context.parameters.require("deviceId")
        guard try await store.registration(deviceId: deviceId) != nil else {
            throw HTTPError(.notFound)
        }
        let drained = try await store.drain(deviceId: deviceId)
        let data = try JSONEncoder().encode(drained)
        return Response(
            status: .ok,
            headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(data: data))
        )
    }

    return router
}

/// Logs any error a handler throws, then answers 500 for one that is not
/// already an HTTP response.
///
/// On Lambda this is the difference between a diagnosable failure and none:
/// the Function URL adapter hands an escaped error straight to the Lambda
/// runtime, which records a function error, logs nothing, and the caller
/// (Stalwart) sees a bare 502.
struct ErrorLoggingMiddleware<Context: RequestContext>: RouterMiddleware {
    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        do {
            return try await next(request, context)
        } catch let error as HTTPResponseError {
            // 404 for an unknown device is routine; anything 5xx is not.
            if error.status.code >= 500 {
                relayLog("[push] \(request.method) \(request.uri.path) → \(error.status.code): \(error)")
            }
            throw error
        } catch {
            relayLog("[push] \(request.method) \(request.uri.path) failed: \(String(reflecting: error))")
            return Response(status: .internalServerError)
        }
    }
}

/// One line per registration, saying what the device sent and what the relay
/// now holds. A registration used to leave no trace at all, so a device whose
/// token had gone missing could only be found by its skipped pushes.
func logRegistration(sent: String?, stored: DeviceRegistration) {
    relayLog("[push] registered \(stored.deviceId): \(registrationSummary(sent: sent, stored: stored.apnsToken))")
}

/// `token …a1b2c3 sent`, `no token sent, kept …a1b2c3`, or
/// `no token sent, none stored`. Only the last six characters of a token are
/// logged: enough to tell one from its replacement, not enough to address it.
func registrationSummary(sent: String?, stored: String?) -> String {
    switch (sent, stored) {
    case (.some(let token), _): "token \(tokenSuffix(token)) sent"
    case (nil, .some(let token)): "no token sent, kept \(tokenSuffix(token))"
    case (nil, nil): "no token sent, none stored"
    }
}

func tokenSuffix(_ token: String) -> String { "…" + token.suffix(6) }

/// Why the App Store path turned a registration away.
enum Payment {
    enum Failure: Equatable {
        case invalid
        case unavailable
    }
}

enum GrantResolution {
    case active(Entitlement)
    case none
    case unavailable(String)
}

/// A device's grant: the one it is registered with while that is still
/// fresh, otherwise whatever the grant source says now.
func resolveGrant(
    customer: String, existing: DeviceRegistration?, grants: any GrantVerifier,
    store: any RelayStorage, recheck: TimeInterval, now: Date
) async throws -> GrantResolution {
    if let id = existing?.entitlementId, id.hasPrefix(Entitlement.grantPrefix),
        let stored = try await store.entitlement(id: id), stored.revokedAt == nil,
        let due = stored.expiresAt, due > now
    {
        return .active(stored)
    }
    do {
        guard let grant = try await grants.activeGrant(customerId: customer) else { return .none }
        if let endsAt = grant.endsAt, endsAt <= now { return .none }
        let stored = try await store.upsertEntitlement(.grant(grant, checkedAt: now, recheck: recheck))
        return .active(stored)
    } catch EntitlementError.retryable(let reason) {
        return .unavailable(reason)
    }
}

/// Asks the grant source again about a grant that is due. Keeps the stored
/// answer when the source can't be reached: the policy's grace then decides,
/// so an outage costs nobody push for the first hour.
func recheckGrant(
    _ entitlement: Entitlement, grants: any GrantVerifier, store: any RelayStorage,
    recheck: TimeInterval, now: Date
) async -> Entitlement {
    guard let customer = entitlement.grantCustomerId else { return entitlement }
    do {
        if let grant = try await grants.activeGrant(customerId: customer), grant.endsAt.map({ $0 > now }) ?? true {
            return try await store.upsertEntitlement(.grant(grant, checkedAt: now, recheck: recheck))
        }
        relayLog("[push] grant \(entitlement.originalTransactionId) ended")
        return try await store.upsertEntitlement(.endedGrant(customerId: customer, at: now))
    } catch {
        relayLog("[push] grant \(entitlement.originalTransactionId) recheck failed: \(error)")
        return entitlement
    }
}

/// Why a known entitlement no longer pays for a registration:
/// `entitlement 123 ended 2026-12-02T21:36:38Z, no proof sent`. Whether the
/// app sent a proof tells a lapsed subscription from a stale one on the device.
func lapseSummary(_ entitlement: Entitlement, proofSent: Bool) -> String {
    let reason: String
    if let revokedAt = entitlement.revokedAt {
        reason = "revoked \(revokedAt.ISO8601Format())"
    } else if let expiresAt = entitlement.expiresAt {
        reason = "ended \(expiresAt.ISO8601Format())"
    } else {
        reason = "inactive"
    }
    return "entitlement \(entitlement.originalTransactionId) \(reason), "
        + (proofSent ? "proof sent" : "no proof sent")
}

private func refusal(_ status: HTTPResponse.Status, _ error: String, maxDevices: Int? = nil) -> Response {
    let body = (try? JSONEncoder().encode(RegistrationRefusal(error: error, maxDevices: maxDevices))) ?? Data()
    return Response(
        status: status,
        headers: [.contentType: "application/json"],
        body: .init(byteBuffer: ByteBuffer(data: body))
    )
}

/// Picks the sender the configuration asks for: real APNs when credentials are
/// present, the log + poll sender otherwise. A key that fails to load is fatal
/// in production and a downgrade, said out loud, in development.
///
/// The client is only used, and only shut down on failure, when APNs is
/// configured. Pass a shared one when something else uses it too.
public func makeSender(
    runtime: RuntimeConfiguration, httpClient client: HTTPClient, ownsClient: Bool = true
) async throws -> any PushSender {
    guard let apnsConfig = runtime.apns else { return LogPushSender() }
    do {
        let sender = try APNsSender(configuration: apnsConfig, httpClient: client)
        relayLog("[push] APNs sender active (topic \(apnsConfig.topic), host \(apnsConfig.host))")
        return sender
    } catch {
        if ownsClient { try? await client.shutdown() }
        if runtime.mode == .production { throw error }
        relayLog("[push] APNs key load failed (\(error)); using development log sender")
        return LogPushSender()
    }
}
