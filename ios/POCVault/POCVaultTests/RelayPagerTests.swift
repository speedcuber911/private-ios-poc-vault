import UserNotifications
import XCTest
@testable import POCVault

private actor FakePagerAPI: RelayPagerAPI {
    var statusResponses: [RelayPagerCredential: Result<RelayPagerStatusResponse, Error>] = [:]
    var incidents: [RelayPagerIncident] = []
    var ackedIDs: [String] = []
    var snoozed: [(String, Int)] = []
    var resolvedIDs: [String] = []
    var registeredTokens: [String] = []
    var silences: [RelayPagerSilence] = []

    func setStatus(_ result: Result<RelayPagerStatusResponse, Error>, for cred: RelayPagerCredential) {
        statusResponses[cred] = result
    }

    func setIncidents(_ list: [RelayPagerIncident]) {
        incidents = list
    }

    func status(credential: RelayPagerCredential) async throws -> RelayPagerStatusResponse {
        if let res = statusResponses[credential] {
            return try res.get()
        }
        return RelayPagerStatusResponse(
            enabled: true,
            authorized: true,
            counts: countsNow(),
            activeSilences: silences,
            deviceCount: 1,
            criticalAlertsEnabled: false,
            allowedTopicsCount: 4
        )
    }

    func listIncidents(
        status: RelayPagerStatusFilter,
        service: RelayPagerServiceFilter,
        limit: Int,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerIncidentListResponse {
        RelayPagerIncidentListResponse(incidents: incidents, counts: countsNow())
    }

    func incidentDetail(id: String, credential: RelayPagerCredential) async throws -> RelayPagerIncidentDetailResponse {
        guard let inc = incidents.first(where: { $0.id == id }) else { throw RelayPagerError.notFound }
        return RelayPagerIncidentDetailResponse(incident: inc, events: [])
    }

    func ack(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        ackedIDs.append(incidentID)
        let updated = updateStatus(id: incidentID, to: .acknowledged)
        return RelayPagerMutationResponse(incident: updated, counts: countsNow())
    }

    func snooze(incidentID: String, minutes: Int, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        snoozed.append((incidentID, minutes))
        let updated = incidents.first(where: { $0.id == incidentID })!
        return RelayPagerMutationResponse(incident: updated, counts: countsNow())
    }

    func resolve(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        resolvedIDs.append(incidentID)
        let updated = updateStatus(id: incidentID, to: .resolved)
        return RelayPagerMutationResponse(incident: updated, counts: countsNow())
    }

    func registerDevice(
        apnsToken: String,
        environment: String,
        label: String?,
        criticalAlerts: Bool,
        credential: RelayPagerCredential
    ) async throws {
        registeredTokens.append(apnsToken)
    }

    func unregisterDevice(apnsToken: String, credential: RelayPagerCredential) async throws {}

    func createSilence(
        matchPrefix: String,
        durationMinutes: Int,
        reason: String?,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerSilence {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let s = RelayPagerSilence(
            id: "sil-1",
            matchPrefix: matchPrefix,
            reason: reason,
            startsAt: nowMs,
            endsAt: nowMs + Double(durationMinutes) * 60_000,
            createdBy: "owner",
            createdAt: nowMs
        )
        silences.append(s)
        return s
    }

    func deleteSilence(id: String, credential: RelayPagerCredential) async throws {
        silences.removeAll { $0.id == id }
    }

    func listRules(credential: RelayPagerCredential) async throws -> [RelayPagerRule] { [] }

    func upsertRule(alarmKey: String, severity: String, credential: RelayPagerCredential) async throws -> RelayPagerRule {
        RelayPagerRule(alarmKey: alarmKey, severity: severity, updatedAt: 0, updatedBy: "owner")
    }

    func deleteRule(alarmKey: String, credential: RelayPagerCredential) async throws {}

    func sendTestPage(severity: RelayPagerSeverity, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let inc = RelayPagerIncident(
            id: "inc-test",
            dedupKey: "test:1",
            service: "maya",
            source: "test",
            severity: severity,
            status: .triggered,
            title: "Test page",
            summary: "Test summary",
            region: "ap-south-1",
            alarmName: "relay-pager-test",
            consoleUrl: nil,
            runbookPath: nil,
            occurrenceCount: 1,
            triggeredAt: nowMs,
            lastEventAt: nowMs,
            ackedAt: nil,
            ackedBy: nil,
            snoozedUntil: nil,
            resolvedAt: nil,
            resolvedBy: nil,
            escalationStep: 0,
            nextPageAt: nil
        )
        incidents.insert(inc, at: 0)
        return RelayPagerMutationResponse(incident: inc, counts: countsNow())
    }

    private func updateStatus(id: String, to status: RelayPagerIncidentStatus) -> RelayPagerIncident {
        let old = incidents.first(where: { $0.id == id })!
        let next = RelayPagerIncident(
            id: old.id,
            dedupKey: old.dedupKey,
            service: old.service,
            source: old.source,
            severity: old.severity,
            status: status,
            title: old.title,
            summary: old.summary,
            region: old.region,
            alarmName: old.alarmName,
            consoleUrl: old.consoleUrl,
            runbookPath: old.runbookPath,
            occurrenceCount: old.occurrenceCount,
            triggeredAt: old.triggeredAt,
            lastEventAt: old.lastEventAt,
            ackedAt: status == .acknowledged ? 1000 : old.ackedAt,
            ackedBy: status == .acknowledged ? "owner" : old.ackedBy,
            snoozedUntil: nil,
            resolvedAt: status == .resolved ? 2000 : old.resolvedAt,
            resolvedBy: status == .resolved ? "owner" : old.resolvedBy,
            escalationStep: old.escalationStep,
            nextPageAt: nil
        )
        if let idx = incidents.firstIndex(where: { $0.id == id }) {
            incidents[idx] = next
        }
        return next
    }

    private func countsNow() -> RelayPagerCounts {
        let triggered = incidents.filter { $0.status == .triggered }.count
        let acked = incidents.filter { $0.status == .acknowledged }.count
        let resolved = incidents.filter { $0.status == .resolved }.count
        let p1Open = incidents.filter { $0.severity == .p1 && $0.status != .resolved }.count
        return RelayPagerCounts(triggered: triggered, acknowledged: acked, resolved: resolved, open: triggered + acked, p1Open: p1Open)
    }
}

final class RelayPagerTests: XCTestCase {
    func testPushRoutingForPagerIncidentAndResolved() {
        let incPayload: [AnyHashable: Any] = [
            "relay": [
                "type": "pager.incident",
                "incidentId": "inc-42",
                "severity": "p1",
                "dedupKey": "cw:ap-south-1:maya-run-start-refused"
            ]
        ]
        XCTAssertTrue(RelayPushService.isPagerPush(incPayload))
        XCTAssertEqual(RelayPushService.route(from: incPayload), .pager(incidentID: "inc-42"))

        let resolvedPayload: [AnyHashable: Any] = [
            "relay": [
                "type": "pager.resolved",
                "incidentId": "inc-42"
            ]
        ]
        XCTAssertTrue(RelayPushService.isPagerPush(resolvedPayload))
        XCTAssertEqual(RelayPushService.route(from: resolvedPayload), .pager(incidentID: "inc-42"))
    }

    @MainActor
    func testPagerStoreFallsBackToWakeCredentialAndAppliesAckAndResolve() async {
        let api = FakePagerAPI()
        let sessionCred = RelayPagerCredential.session("non-admin-token")
        let wakeCred = RelayPagerCredential.wake(nodeID: "node-1", token: "wake-token-1234567890")
        await api.setStatus(.failure(RelayPagerError.forbidden), for: sessionCred)
        let nowMs = Date().timeIntervalSince1970 * 1000
        let sample = RelayPagerIncident(
            id: "inc-1",
            dedupKey: "cw:ap-south-1:maya-safety-alert",
            service: "maya",
            source: "cloudwatch",
            severity: .p1,
            status: .triggered,
            title: "maya-safety-alert",
            summary: "Safety alert triggered",
            region: "ap-south-1",
            alarmName: "maya-safety-alert",
            consoleUrl: "https://ap-south-1.console.aws.amazon.com/cloudwatch",
            runbookPath: "docs/hermes/alerts.md",
            occurrenceCount: 1,
            triggeredAt: nowMs,
            lastEventAt: nowMs,
            ackedAt: nil,
            ackedBy: nil,
            snoozedUntil: nil,
            resolvedAt: nil,
            resolvedBy: nil,
            escalationStep: 0,
            nextPageAt: nowMs + 120_000
        )
        await api.setIncidents([sample])

        let suiteName = "relay.pager.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RelayPagerStore(client: api, defaults: defaults) { [sessionCred, wakeCred] }
        await store.refresh()

        XCTAssertTrue(store.isAuthorized)
        XCTAssertEqual(store.incidents.count, 1)
        XCTAssertEqual(store.counts.triggered, 1)
        XCTAssertEqual(store.counts.p1Open, 1)

        await store.ack(incidentID: "inc-1")
        XCTAssertEqual(store.counts.triggered, 0)
        XCTAssertEqual(store.counts.acknowledged, 1)
        XCTAssertEqual(store.incidents.first?.status, .acknowledged)

        await store.resolve(incidentID: "inc-1")
        XCTAssertEqual(store.counts.open, 0)
        XCTAssertTrue(store.incidents.isEmpty)
    }

    @MainActor
    func testPagerStoreKeepsAccessAndSurfacesErrorWhenControlPlaneIsUnreachable() async {
        let suiteName = "relay.pager.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let api = FakePagerAPI()
        let wakeCred = RelayPagerCredential.wake(nodeID: "node-1", token: "wake-token-1234567890")

        // First launch succeeds -> persists authorization
        let firstLaunch = RelayPagerStore(client: api, defaults: defaults) { [wakeCred] }
        await firstLaunch.refresh()
        XCTAssertTrue(firstLaunch.isAuthorized)
        XCTAssertNil(firstLaunch.errorMessage)

        // Second launch when poc-ec2 is unreachable -> keeps isAuthorized=true and sets errorMessage
        await api.setStatus(.failure(RelayPagerError.networkFailure), for: wakeCred)
        let outageLaunch = RelayPagerStore(client: api, defaults: defaults) { [wakeCred] }
        XCTAssertTrue(outageLaunch.isAuthorized)
        await outageLaunch.refresh()
        XCTAssertTrue(outageLaunch.isAuthorized)
        XCTAssertNotNil(outageLaunch.errorMessage)

        // Explicit 403 clears authorization cleanly
        await api.setStatus(.failure(RelayPagerError.forbidden), for: wakeCred)
        await outageLaunch.refresh()
        XCTAssertFalse(outageLaunch.isAuthorized)
    }

    // MARK: - Notification responses
    //
    // UIKit's completion block for a notification response snapshots the scene
    // and asserts it is on the main thread. TestFlight build 120 aborted there
    // ("Call must be made on main thread") because the handler finished on the
    // cooperative pool. These drive the Objective-C entry point UIKit calls.

    @MainActor
    func testNotificationTapCompletesOnTheMainThread() async throws {
        let suiteName = "relay.pager.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = try makePushService(pager: FakePagerAPI(), identityStore: ClientIdentityStore(defaults: defaults), defaults: defaults)

        // A job-finished banner the app posted itself carries no `relay` key.
        let local = try makeNotificationResponse(userInfo: ["codexCompletionKey": "job-1"])
        let localOnMain = await completesOnMainThread(service, local)
        XCTAssertTrue(localOnMain, "an unrouted notification still completes on the main thread")
        XCTAssertNil(service.pendingRoute)

        let handoff = try makeNotificationResponse(userInfo: ["relay": ["type": "handoff.ready", "nodeId": "node-1"]])
        let handoffOnMain = await completesOnMainThread(service, handoff)
        XCTAssertTrue(handoffOnMain, "a routed push completes on the main thread")
        XCTAssertEqual(service.pendingRoute, .handoff(nodeID: "node-1"), "the route is set before UIKit is told we are done")
    }

    @MainActor
    func testPagerLockScreenAcknowledgeCompletesOnTheMainThread() async throws {
        let suiteName = "relay.pager.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let api = FakePagerAPI()
        let wakeCred = RelayPagerCredential.wake(nodeID: "node-1", token: "wake-token-1234567890")
        let page = try await api.sendTestPage(severity: .p1, credential: wakeCred)
        let identityStore = ClientIdentityStore(defaults: defaults)
        identityStore.storeWakeToken("wake-token-1234567890", nodeID: "node-1")
        let service = try makePushService(pager: api, identityStore: identityStore, defaults: defaults)
        var pagerRefreshes = 0
        service.onPagerPush = { pagerRefreshes += 1 }

        let response = try makeNotificationResponse(
            userInfo: ["relay": ["type": "pager.incident", "incidentId": page.incident.id]],
            actionIdentifier: RelayPushService.pagerAckAction
        )
        let onMain = await completesOnMainThread(service, response)

        XCTAssertTrue(onMain, "a background action completes on the main thread")
        let acked = await api.ackedIDs
        XCTAssertEqual(acked, [page.incident.id], "the acknowledgement is sent before UIKit is told we are done")
        XCTAssertEqual(pagerRefreshes, 1)
        XCTAssertNil(service.pendingRoute, "a lock-screen action does not open the pager")
    }

    @MainActor
    private func makePushService(
        pager: RelayPagerAPI,
        identityStore: ClientIdentityStore,
        defaults: UserDefaults
    ) throws -> RelayPushService {
        let cloud = try XCTUnwrap(URL(string: "https://cloud.test"))
        let accountStore = RelayAccountStore(
            client: RelayAuthClient(baseURL: cloud), identityStore: identityStore, defaults: defaults
        )
        return RelayPushService(
            accountStore: accountStore,
            codexClient: CodexClient(baseURL: try XCTUnwrap(URL(string: "https://node.test")), identityStore: identityStore),
            identityStore: identityStore,
            pagerClient: pager,
            authBaseURL: cloud
        )
    }

    /// Calls the delegate the way UIKit does and reports the thread the
    /// completion block ran on.
    @MainActor
    private func completesOnMainThread(_ service: RelayPushService, _ response: UNNotificationResponse) async -> Bool {
        let delegate: UNUserNotificationCenterDelegate = service
        return await withCheckedContinuation { continuation in
            delegate.userNotificationCenter?(.current(), didReceive: response, withCompletionHandler: {
                continuation.resume(returning: Thread.isMainThread)
            })
        }
    }

    /// Neither class has a public initializer; these are the factories the
    /// system itself builds a response with.
    private func makeNotificationResponse(
        userInfo: [AnyHashable: Any],
        actionIdentifier: String = UNNotificationDefaultActionIdentifier
    ) throws -> UNNotificationResponse {
        let content = UNMutableNotificationContent()
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let makeNotification = NSSelectorFromString("notificationWithRequest:date:")
        let makeResponse = NSSelectorFromString("responseWithNotification:actionIdentifier:")
        let notificationClass: AnyObject = UNNotification.self
        let responseClass: AnyObject = UNNotificationResponse.self
        guard notificationClass.responds(to: makeNotification), responseClass.responds(to: makeResponse) else {
            throw XCTSkip("This OS no longer offers the UNNotificationResponse factories.")
        }
        let notification = try XCTUnwrap(
            notificationClass.perform(makeNotification, with: request, with: Date())?.takeUnretainedValue() as? UNNotification
        )
        return try XCTUnwrap(
            responseClass.perform(makeResponse, with: notification, with: actionIdentifier)?.takeUnretainedValue()
                as? UNNotificationResponse
        )
    }
}
