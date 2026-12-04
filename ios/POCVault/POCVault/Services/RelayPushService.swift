import Foundation
import UIKit
import UserNotifications

/// Where a tapped notification should take the user.
enum RelayPushRoute: Equatable {
    case handoff(nodeID: String)
    case job(nodeID: String, jobID: String)
    case machine(nodeID: String)
    case pager(incidentID: String?)
    case none
}

/// APNs registration and routing.
///
/// The routing payload is content-free — a node id, an event type, a timestamp
/// and a sequence, under a top-level `relay` key (`cloud/src/apns.js` sends
/// `{aps, relay}`). Everything this file reads comes from there.
///
/// The banner beside it (`aps.alert`) is not content-free, and deliberately so:
/// a handoff banner names the repository and the branch, because a
/// notification that cannot say WHICH session is ready is not worth the
/// interruption. That is the whole of it — `cloud/src/notify.js` `bannerFor` is
/// the single place that decides the text, and no transcript, prompt, manifest
/// or credential is ever in it. Job details are still loaded from the node over
/// mTLS after the tap.
@MainActor
final class RelayPushService: NSObject, ObservableObject, UNUserNotificationCenterDelegate {

    private static let approveAction = "RELAY_APPROVE"
    private static let denyAction = "RELAY_DENY"
    nonisolated static let pagerAckAction = "RELAY_PAGER_ACK"
    nonisolated static let pagerSnoozeAction = "RELAY_PAGER_SNOOZE_15M"
    nonisolated static let pagerResolveAction = "RELAY_PAGER_RESOLVE"

    @Published private(set) var pendingRoute: RelayPushRoute?
    @Published private(set) var isRegistered = false

    private let accountStore: RelayAccountStore
    private let authBaseURL: URL
    private let session: URLSession
    private let codexClient: CodexClient
    private let identityStore: ClientIdentityStore?
    private let powerPush: RelayPowerPushSubscribing
    private let pagerClient: RelayPagerAPI
    /// The token iOS handed us before an account session existed. Registration
    /// needs a bearer token, and the token only arrives once per launch, so it
    /// is held here until sign-in makes the call possible.
    private var pendingDeviceToken: Data?
    /// The latest APNs token, kept for the paired machine's power pushes,
    /// which need no account and so never wait on `pendingDeviceToken`.
    private var deviceToken: Data?
    /// Called when a power push (paused, ready) arrives while the app is open,
    /// so a switch on screen follows the machine instead of waiting on a poll.
    var onMachinePowerPush: (() -> Void)?
    /// Called when a pager incident or resolution push arrives while open or
    /// after a lock-screen Ack/Snooze/Resolve completes.
    var onPagerPush: (() -> Void)?
    /// node | wake token | APNs token of the last successful power
    /// subscription. A re-pair rotates the wake token, which the server
    /// answers by dropping every subscriber, so the key includes it.
    private var powerSubscriptionKey: String?
    private var pagerSubscriptionKey: String?

    init(
        accountStore: RelayAccountStore,
        codexClient: CodexClient,
        identityStore: ClientIdentityStore? = nil,
        powerPush: RelayPowerPushSubscribing = RelayPowerClient(baseURL: AppConfiguration.authBaseURL),
        pagerClient: RelayPagerAPI = RelayPagerClient(baseURL: AppConfiguration.authBaseURL),
        authBaseURL: URL = AppConfiguration.authBaseURL,
        session: URLSession = .shared
    ) {
        self.accountStore = accountStore
        self.codexClient = codexClient
        self.identityStore = identityStore
        self.powerPush = powerPush
        self.pagerClient = pagerClient
        self.authBaseURL = authBaseURL
        self.session = session
        super.init()
        identityStore?.onWakeCredentialStored = { [weak self] in
            Task { @MainActor in await self?.wakeCredentialStored() }
        }
        identityStore?.onWakeCredentialDiscarding = { [weak self] nodeID, token in
            Task { @MainActor in await self?.unsubscribeFromMachinePower(nodeID: nodeID, wakeToken: token) }
        }
    }

    /// Attach the notification center delegate and action categories synchronously
    /// at launch (without prompting for permission yet) so cold-launch lock-screen
    /// actions (Ack / Snooze / Resolve) and notification taps are never dropped.
    func configureNotificationCenterDelegate() {
#if targetEnvironment(simulator)
        return
#else
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: "RELAY_NEEDS_INPUT",
                actions: [
                    UNNotificationAction(identifier: Self.approveAction, title: "Approve", options: [.foreground]),
                    UNNotificationAction(identifier: Self.denyAction, title: "Deny", options: [.destructive])
                ],
                intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: "RELAY_PAGER_INCIDENT",
                actions: [
                    UNNotificationAction(identifier: Self.pagerAckAction, title: "Acknowledge", options: []),
                    UNNotificationAction(identifier: Self.pagerSnoozeAction, title: "Snooze 15m", options: []),
                    UNNotificationAction(identifier: Self.pagerResolveAction, title: "Resolve", options: [.authenticationRequired])
                ],
                intentIdentifiers: []
            )
        ])
#endif
    }

    /// Ask once, then register with APNs. Declining is a normal outcome: the app
    /// keeps working, it just will not be told when a handoff lands.
    func registerForPushNotifications() {
#if targetEnvironment(simulator)
        return
#else
        configureNotificationCenterDelegate()
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else {
                CodexDiagnostics.log("push_authorization_denied")
                return
            }
            Task { @MainActor in
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
#endif
    }

    /// Registers this device's APNs token with the cloud so the account's pushes
    /// reach it. The token is device-scoped and carries no account data.
    func handleDeviceToken(_ token: Data) async {
        deviceToken = token
        await subscribeToMachinePower()
        await subscribeToPager()
        pendingDeviceToken = token
        guard let sessionToken = accountStore.currentSessionToken else {
            CodexDiagnostics.log("push_register_deferred")
            return
        }

        var request = URLRequest(url: authBaseURL.appendingPathComponent("v1/devices"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "apnsToken": Self.hexToken(from: token),
            "platform": "ios",
            "name": UIDevice.current.name,
            "apnsEnvironment": Self.apnsEnvironment
        ])

        do {
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            isRegistered = (200...299).contains(status)
            if isRegistered { pendingDeviceToken = nil }
            // The token itself is never logged.
            CodexDiagnostics.log("push_register", fields: ["status": String(status)])
        } catch {
            CodexDiagnostics.log("push_register_failed", fields: ["error": String(describing: error)])
        }
    }

    /// Retry a registration that could not run because no account session existed
    /// when APNs delivered the token. Safe to call on every foreground.
    func registerPendingDeviceTokenIfNeeded() async {
        await subscribeToMachinePower()
        await subscribeToPager()
        guard !isRegistered, let token = pendingDeviceToken else { return }
        await handleDeviceToken(token)
    }

    /// Registers this phone with the control plane's on-call pager (silently
    /// skipped for non-operator accounts / nodes). Works signed out when paired
    /// with an allowlisted machine, even while EC2 is stopped.
    func subscribeToPager() async {
        guard let token = deviceToken else { return }
        let creds = pagerCredentials()
        guard !creds.isEmpty else { return }
        let apnsToken = Self.hexToken(from: token)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let criticalEnabled = settings.criticalAlertSetting == .enabled
        let credKey = creds.map { cred -> String in
            switch cred {
            case .session(let t): return "s:\(t.prefix(8))"
            case .wake(let n, let t): return "w:\(n):\(t.prefix(8))"
            }
        }.joined(separator: ",")
        let key = "\(credKey)|\(apnsToken)|\(criticalEnabled)"
        guard key != pagerSubscriptionKey else { return }

        for cred in creds {
            do {
                try await pagerClient.registerDevice(
                    apnsToken: apnsToken,
                    environment: Self.apnsEnvironment,
                    label: UIDevice.current.name,
                    criticalAlerts: criticalEnabled,
                    credential: cred
                )
                pagerSubscriptionKey = key
                CodexDiagnostics.log("pager_push_subscribed")
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                CodexDiagnostics.log("pager_push_subscribe_failed", fields: ["error": String(describing: error)])
                return
            }
        }
    }

    private func pagerCredentials() -> [RelayPagerCredential] {
        var out: [RelayPagerCredential] = []
        if let token = accountStore.currentSessionToken, !token.isEmpty {
            out.append(.session(token))
        }
        if let wake = identityStore?.wakeCredential() {
            out.append(.wake(nodeID: wake.nodeID, token: wake.token))
        }
        return out
    }

    /// Signs this phone up for the paired machine's power pushes: paused when
    /// idle, stopped outside Relay, ready after a start. The wake token from
    /// pairing is the credential, so it works signed out. Idempotent on the
    /// server; skipped here when nothing changed since the last success.
    func subscribeToMachinePower() async {
        guard let token = deviceToken, let credential = identityStore?.wakeCredential() else { return }
        let apnsToken = Self.hexToken(from: token)
        let key = "\(credential.nodeID)|\(credential.token)|\(apnsToken)"
        guard key != powerSubscriptionKey else { return }
        do {
            try await powerPush.subscribePush(nodeID: credential.nodeID, wakeToken: credential.token,
                                              apnsToken: apnsToken, environment: Self.apnsEnvironment)
            powerSubscriptionKey = key
            CodexDiagnostics.log("power_push_subscribed", fields: ["nodeId": credential.nodeID])
        } catch {
            CodexDiagnostics.log("power_push_subscribe_failed", fields: ["error": String(describing: error)])
        }
    }

    /// Best effort, on unpair: the wake token is about to be discarded, and a
    /// phone that no longer holds it must stop hearing about that machine.
    func unsubscribeFromMachinePower(nodeID: String, wakeToken: String) async {
        powerSubscriptionKey = nil
        pagerSubscriptionKey = nil
        guard let token = deviceToken else { return }
        try? await powerPush.unsubscribePush(nodeID: nodeID, wakeToken: wakeToken,
                                             apnsToken: Self.hexToken(from: token))
    }

    /// A wake credential can land after launch (pairing, or the lazy
    /// /v1/power/credential fetch). Subscribe now if APNs already gave us a
    /// token; otherwise ask for one, and the token callback subscribes.
    private func wakeCredentialStored() async {
#if targetEnvironment(simulator)
        return
#else
        if deviceToken == nil {
            RelayAppDelegate.pushService = self
            registerForPushNotifications()
        } else {
            await subscribeToMachinePower()
            await subscribeToPager()
        }
#endif
    }

    func clearPendingRoute() { pendingRoute = nil }

    nonisolated static func hexToken(from token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    /// Which APNs environment this build's device token is valid against.
    ///
    /// A token only works against the environment that minted it. Send a
    /// TestFlight token to the sandbox host (or the reverse) and Apple answers
    /// `400 BadDeviceToken`, which looks exactly like a dead token — the cloud
    /// used to delete it on that basis, and one wrong `APNS_HOST` wiped every
    /// token on the account. The server now routes per device, but only if the
    /// device says which one it is.
    ///
    /// Read from the embedded provisioning profile's `aps-environment`
    /// entitlement, which is the authority: it is what Apple actually issued
    /// the token under. `#if DEBUG` is NOT that authority — a Release build
    /// installed from Xcode still gets a development token, and would lie.
    ///
    /// App Store builds ship no `embedded.mobileprovision`; that absence only
    /// happens for App Store distribution, which is always production.
    static let apnsEnvironment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url) else {
            return "production" // no profile ⇒ App Store build
        }
        // The file is CMS-wrapped; the embedded plist is plain XML inside it,
        // so scan for the entitlement rather than decoding the signature.
        guard let text = String(data: raw, encoding: .ascii),
              let range = text.range(of: "<key>aps-environment</key>") else {
            return "production"
        }
        let tail = text[range.upperBound...].prefix(200)
        return tail.contains("<string>development</string>") ? "development" : "production"
    }()

    /// Pure routing, so the contract is testable without a device.
    nonisolated static func route(from userInfo: [AnyHashable: Any]) -> RelayPushRoute {
        guard let relay = userInfo["relay"] as? [AnyHashable: Any],
              let type = (relay["type"] as? String)?.trimmedNonEmpty else { return .none }

        if type == "pager.incident" || type == "pager.resolved" {
            return .pager(incidentID: (relay["incidentId"] as? String)?.trimmedNonEmpty)
        }
        guard let nodeID = (relay["nodeId"] as? String)?.trimmedNonEmpty else { return .none }

        if type.hasPrefix("handoff.") { return .handoff(nodeID: nodeID) }
        if type.hasPrefix("job."), let jobID = (relay["jobId"] as? String)?.trimmedNonEmpty {
            return .job(nodeID: nodeID, jobID: jobID)
        }
        if type == "node.pressure" || type == "node.unreachable" || type == "node.recovered"
            || type.hasPrefix("power.") {
            return .machine(nodeID: nodeID)
        }
        return .none
    }

    nonisolated static func isPowerPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let relay = userInfo["relay"] as? [AnyHashable: Any],
              let type = relay["type"] as? String else { return false }
        return type.hasPrefix("power.")
    }

    nonisolated static func isPagerPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let relay = userInfo["relay"] as? [AnyHashable: Any],
              let type = relay["type"] as? String else { return false }
        return type.hasPrefix("pager.")
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        if Self.isPowerPush(userInfo) {
            await MainActor.run { self.onMachinePowerPush?() }
        }
        if Self.isPagerPush(userInfo) {
            await MainActor.run { self.onPagerPush?() }
        }
        return [.banner, .list, .sound]
    }

    /// The completion-handler form, not the `async` one, on purpose. UIKit's
    /// block snapshots the scene and asserts it is on the main thread. From an
    /// `async` method Swift calls that block wherever the method finished,
    /// which for a `nonisolated` one is the cooperative pool, and the app
    /// aborts with "Call must be made on main thread".
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        Task { @MainActor in
            await self.handleNotificationResponse(userInfo: userInfo, action: action)
            completionHandler()
        }
    }

    private func handleNotificationResponse(userInfo: [AnyHashable: Any], action: String) async {
        let route = Self.route(from: userInfo)
        guard route != .none else { return }

        if case .pager(let incidentID) = route {
            if let incidentID,
               action == Self.pagerAckAction || action == Self.pagerSnoozeAction || action == Self.pagerResolveAction {
                await handlePagerNotificationAction(action, incidentID: incidentID)
                onPagerPush?()
                return
            }
            onPagerPush?()
            pendingRoute = route
            return
        }

        if case .job(_, let jobID) = route {
            if action == "RELAY_APPROVE" {
                try? await codexClient.decideFirstPendingApproval(jobID: jobID, decision: .accept)
            } else if action == "RELAY_DENY" {
                try? await codexClient.decideFirstPendingApproval(jobID: jobID, decision: .decline)
            }
        }
        pendingRoute = route
    }

    private func handlePagerNotificationAction(_ action: String, incidentID: String) async {
        // Load persisted Keychain credentials directly too so lock-screen background
        // actions still work if the app was cold-launched by iOS before accountStore.restore().
        var creds = pagerCredentials()
        let hasSession = creds.contains {
            if case .session = $0 { return true }
            return false
        }
        if !hasSession, let savedSession = try? RelaySessionTokenStore().load(), !savedSession.isEmpty {
            creds.insert(.session(savedSession), at: 0)
        }
        for cred in creds {
            do {
                let res: RelayPagerMutationResponse
                switch action {
                case Self.pagerAckAction:
                    res = try await pagerClient.ack(incidentID: incidentID, credential: cred)
                case Self.pagerSnoozeAction:
                    res = try await pagerClient.snooze(incidentID: incidentID, minutes: 15, credential: cred)
                case Self.pagerResolveAction:
                    res = try await pagerClient.resolve(incidentID: incidentID, credential: cred)
                default:
                    return
                }
                try? await UNUserNotificationCenter.current().setBadgeCount(max(0, res.counts.triggered))
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                CodexDiagnostics.log("pager_action_failed", fields: ["action": action, "error": String(describing: error)])
                return
            }
        }
    }
}

/// Minimal app delegate: iOS delivers the APNs device token nowhere else.
final class RelayAppDelegate: NSObject, UIApplicationDelegate {
    static weak var pushService: RelayPushService?

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            await Self.pushService?.handleDeviceToken(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        CodexDiagnostics.log("push_token_failed", fields: ["error": String(describing: error)])
    }
}

/// What push registration is keyed on: an account session, a paired machine,
/// or both.
struct PushRegistrationTrigger: Equatable {
    var userID: String?
    var nodeID: String?
}
