import Foundation
import UserNotifications

enum RelayPagerSeverity: String, Codable, CaseIterable, Identifiable, Sendable {
    case p1
    case p2
    case p3

    var id: String { rawValue }

    var label: String {
        switch self {
        case .p1: return "P1"
        case .p2: return "P2"
        case .p3: return "P3"
        }
    }

    var title: String {
        switch self {
        case .p1: return "P1 Critical"
        case .p2: return "P2 High"
        case .p3: return "P3 Info"
        }
    }
}

enum RelayPagerIncidentStatus: String, Codable, Sendable {
    case triggered
    case acknowledged
    case resolved
}

enum RelayPagerStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case open
    case triggered
    case acknowledged
    case resolved

    var id: String { rawValue }

    var label: String {
        switch self {
        case .open: return "Open"
        case .triggered: return "Firing"
        case .acknowledged: return "Acked"
        case .resolved: return "Resolved"
        }
    }
}

enum RelayPagerServiceFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case maya
    case rocketizer
    case cost

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .maya: return "Maya"
        case .rocketizer: return "Rocketizer"
        case .cost: return "Cost"
        }
    }
}

struct RelayPagerCounts: Codable, Equatable, Sendable {
    var triggered: Int = 0
    var acknowledged: Int = 0
    var resolved: Int = 0
    var open: Int = 0
    var p1Open: Int = 0
}

struct RelayPagerIncident: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let dedupKey: String
    let service: String
    let source: String
    let severity: RelayPagerSeverity
    let status: RelayPagerIncidentStatus
    let title: String
    let summary: String
    let region: String
    let alarmName: String?
    let consoleUrl: String?
    let runbookPath: String?
    let occurrenceCount: Int
    let triggeredAt: Double
    let lastEventAt: Double
    let ackedAt: Double?
    let ackedBy: String?
    let snoozedUntil: Double?
    let resolvedAt: Double?
    let resolvedBy: String?
    let escalationStep: Int
    let nextPageAt: Double?

    var triggeredDate: Date { Date(timeIntervalSince1970: triggeredAt / 1000.0) }
    var lastEventDate: Date { Date(timeIntervalSince1970: lastEventAt / 1000.0) }
    var snoozedUntilDate: Date? { snoozedUntil.map { Date(timeIntervalSince1970: $0 / 1000.0) } }

    var serviceDisplayName: String {
        switch service.lowercased() {
        case "maya": return "Maya"
        case "rocketizer": return "Rocketizer"
        case "cost": return "AWS Cost"
        default: return "AWS"
        }
    }
}

struct RelayPagerIncidentEvent: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let actor: String?
    let detail: String?
    let createdAt: Double

    var createdDate: Date { Date(timeIntervalSince1970: createdAt / 1000.0) }
}

struct RelayPagerSilence: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let matchPrefix: String
    let reason: String?
    let startsAt: Double
    let endsAt: Double
    let createdBy: String
    let createdAt: Double

    var endsDate: Date { Date(timeIntervalSince1970: endsAt / 1000.0) }
}

struct RelayPagerRule: Codable, Identifiable, Equatable, Sendable {
    var id: String { alarmKey }
    let alarmKey: String
    let severity: String
    let updatedAt: Double
    let updatedBy: String
}

struct RelayPagerStatusResponse: Codable, Equatable, Sendable {
    let enabled: Bool
    let authorized: Bool
    let counts: RelayPagerCounts
    let activeSilences: [RelayPagerSilence]
    let deviceCount: Int
    let criticalAlertsEnabled: Bool
    let allowedTopicsCount: Int
}

struct RelayPagerIncidentListResponse: Codable, Equatable, Sendable {
    let incidents: [RelayPagerIncident]
    let counts: RelayPagerCounts
}

struct RelayPagerIncidentDetailResponse: Codable, Equatable, Sendable {
    let incident: RelayPagerIncident
    let events: [RelayPagerIncidentEvent]
}

struct RelayPagerMutationResponse: Codable, Equatable, Sendable {
    let incident: RelayPagerIncident
    let counts: RelayPagerCounts
}

enum RelayPagerCredential: Hashable, Sendable {
    case session(String)
    case wake(nodeID: String, token: String)
}

enum RelayPagerError: Error, Equatable, LocalizedError {
    case unauthorized
    case forbidden
    case notFound
    case invalidEndpoint
    case httpFailure(Int)
    case networkFailure

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Sign in or pair an authorized machine to use Relay Pager."
        case .forbidden: return "This account or machine is not authorized for on-call pager alerts."
        case .notFound: return "Incident not found."
        case .invalidEndpoint: return "Could not reach the Relay control plane."
        case .httpFailure(let code): return "Pager request failed (\(code))."
        case .networkFailure: return "Network error reaching Relay control plane."
        }
    }
}

protocol RelayPagerAPI: Sendable {
    func status(credential: RelayPagerCredential) async throws -> RelayPagerStatusResponse
    func listIncidents(
        status: RelayPagerStatusFilter,
        service: RelayPagerServiceFilter,
        limit: Int,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerIncidentListResponse
    func incidentDetail(id: String, credential: RelayPagerCredential) async throws -> RelayPagerIncidentDetailResponse
    func ack(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse
    func snooze(incidentID: String, minutes: Int, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse
    func resolve(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse
    func registerDevice(
        apnsToken: String,
        environment: String,
        label: String?,
        criticalAlerts: Bool,
        credential: RelayPagerCredential
    ) async throws
    func unregisterDevice(apnsToken: String, credential: RelayPagerCredential) async throws
    func createSilence(
        matchPrefix: String,
        durationMinutes: Int,
        reason: String?,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerSilence
    func deleteSilence(id: String, credential: RelayPagerCredential) async throws
    func listRules(credential: RelayPagerCredential) async throws -> [RelayPagerRule]
    func upsertRule(alarmKey: String, severity: String, credential: RelayPagerCredential) async throws -> RelayPagerRule
    func deleteRule(alarmKey: String, credential: RelayPagerCredential) async throws
    func sendTestPage(severity: RelayPagerSeverity, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse
}

/// Talks directly to the always-on Relay control plane (`/v1/pager/*`).
/// Works even when the user's dev EC2 machine is completely stopped.
final class RelayPagerClient: RelayPagerAPI, @unchecked Sendable {
    private let baseURL: URL
    private let session: URLSession

    init(baseURL: URL = AppConfiguration.authBaseURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    func status(credential: RelayPagerCredential) async throws -> RelayPagerStatusResponse {
        try await send(path: "/v1/pager/status", method: "GET", credential: credential)
    }

    func listIncidents(
        status: RelayPagerStatusFilter = .open,
        service: RelayPagerServiceFilter = .all,
        limit: Int = 50,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerIncidentListResponse {
        let query = "status=\(status.rawValue)&service=\(service.rawValue)&limit=\(limit)"
        return try await send(path: "/v1/pager/incidents?\(query)", method: "GET", credential: credential)
    }

    func incidentDetail(id: String, credential: RelayPagerCredential) async throws -> RelayPagerIncidentDetailResponse {
        try await send(path: "/v1/pager/incidents/\(Self.encodeSegment(id))", method: "GET", credential: credential)
    }

    func ack(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        try await send(path: "/v1/pager/incidents/\(Self.encodeSegment(incidentID))/ack", method: "POST", credential: credential)
    }

    func snooze(incidentID: String, minutes: Int, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        struct Body: Encodable { let minutes: Int }
        return try await send(
            path: "/v1/pager/incidents/\(Self.encodeSegment(incidentID))/snooze",
            method: "POST",
            credential: credential,
            body: Body(minutes: minutes)
        )
    }

    func resolve(incidentID: String, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        try await send(path: "/v1/pager/incidents/\(Self.encodeSegment(incidentID))/resolve", method: "POST", credential: credential)
    }

    func registerDevice(
        apnsToken: String,
        environment: String,
        label: String?,
        criticalAlerts: Bool,
        credential: RelayPagerCredential
    ) async throws {
        struct Body: Encodable {
            let apnsToken: String
            let apnsEnvironment: String
            let label: String?
            let criticalAlerts: Bool
        }
        struct OkResponse: Decodable { let ok: Bool }
        let _: OkResponse = try await send(
            path: "/v1/pager/device",
            method: "PUT",
            credential: credential,
            body: Body(apnsToken: apnsToken, apnsEnvironment: environment, label: label, criticalAlerts: criticalAlerts)
        )
    }

    func unregisterDevice(apnsToken: String, credential: RelayPagerCredential) async throws {
        struct Body: Encodable { let apnsToken: String }
        struct OkResponse: Decodable { let ok: Bool }
        let _: OkResponse = try await send(
            path: "/v1/pager/device",
            method: "DELETE",
            credential: credential,
            body: Body(apnsToken: apnsToken)
        )
    }

    func createSilence(
        matchPrefix: String,
        durationMinutes: Int,
        reason: String?,
        credential: RelayPagerCredential
    ) async throws -> RelayPagerSilence {
        struct Body: Encodable {
            let matchPrefix: String
            let durationMinutes: Int
            let reason: String?
        }
        struct Envelope: Decodable { let silence: RelayPagerSilence }
        let res: Envelope = try await send(
            path: "/v1/pager/silences",
            method: "POST",
            credential: credential,
            body: Body(matchPrefix: matchPrefix, durationMinutes: durationMinutes, reason: reason)
        )
        return res.silence
    }

    func deleteSilence(id: String, credential: RelayPagerCredential) async throws {
        struct OkResponse: Decodable { let ok: Bool }
        let _: OkResponse = try await send(
            path: "/v1/pager/silences/\(Self.encodeSegment(id))",
            method: "DELETE",
            credential: credential
        )
    }

    func listRules(credential: RelayPagerCredential) async throws -> [RelayPagerRule] {
        struct Envelope: Decodable { let rules: [RelayPagerRule] }
        let res: Envelope = try await send(path: "/v1/pager/rules", method: "GET", credential: credential)
        return res.rules
    }

    func upsertRule(alarmKey: String, severity: String, credential: RelayPagerCredential) async throws -> RelayPagerRule {
        struct Body: Encodable { let alarmKey: String; let severity: String }
        struct Envelope: Decodable { let rule: RelayPagerRule }
        let res: Envelope = try await send(
            path: "/v1/pager/rules",
            method: "PUT",
            credential: credential,
            body: Body(alarmKey: alarmKey, severity: severity)
        )
        return res.rule
    }

    func deleteRule(alarmKey: String, credential: RelayPagerCredential) async throws {
        struct OkResponse: Decodable { let ok: Bool }
        let _: OkResponse = try await send(
            path: "/v1/pager/rules/\(Self.encodeSegment(alarmKey))",
            method: "DELETE",
            credential: credential
        )
    }

    func sendTestPage(severity: RelayPagerSeverity, credential: RelayPagerCredential) async throws -> RelayPagerMutationResponse {
        struct Body: Encodable { let severity: String }
        return try await send(
            path: "/v1/pager/test",
            method: "POST",
            credential: credential,
            body: Body(severity: severity.rawValue)
        )
    }

    private func send<T: Decodable>(
        path: String,
        method: String,
        credential: RelayPagerCredential,
        body: (any Encodable)? = nil
    ) async throws -> T {
        let root = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(root)\(normalized)") else {
            throw RelayPagerError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch credential {
        case .session(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .wake(let nodeID, let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(nodeID, forHTTPHeaderField: "X-Relay-Node")
        }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayPagerError.networkFailure
        }
        guard let http = response as? HTTPURLResponse else {
            throw RelayPagerError.invalidEndpoint
        }
        switch http.statusCode {
        case 200...299:
            return try JSONDecoder().decode(T.self, from: data)
        case 401:
            throw RelayPagerError.unauthorized
        case 403:
            throw RelayPagerError.forbidden
        case 404:
            throw RelayPagerError.notFound
        default:
            throw RelayPagerError.httpFailure(http.statusCode)
        }
    }

    private static func encodeSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }
}

@MainActor
final class RelayPagerStore: ObservableObject {
    private static let wasAuthorizedDefaultsKey = "relay.pager.wasAuthorized"

    @Published private(set) var isAuthorized = false
    @Published private(set) var isEnabled = false
    @Published private(set) var criticalAlertsEnabledOnServer = false
    @Published private(set) var deviceCount = 0
    @Published private(set) var counts = RelayPagerCounts()
    @Published private(set) var incidents: [RelayPagerIncident] = []
    @Published private(set) var activeSilences: [RelayPagerSilence] = []
    @Published private(set) var isLoading = false
    @Published var selectedStatus: RelayPagerStatusFilter = .open
    @Published var selectedService: RelayPagerServiceFilter = .all
    @Published var errorMessage: String?

    private let client: RelayPagerAPI
    private let defaults: UserDefaults
    private let credentialProvider: @MainActor () -> [RelayPagerCredential]

    init(
        client: RelayPagerAPI = RelayPagerClient(),
        defaults: UserDefaults = .standard,
        credentialProvider: @escaping @MainActor () -> [RelayPagerCredential]
    ) {
        self.client = client
        self.defaults = defaults
        self.credentialProvider = credentialProvider
        // Keep the Pager surface reachable on cold launch even if the control plane
        // is temporarily down, so the operator sees "Control plane unreachable"
        // instead of the button silently disappearing.
        self.isAuthorized = defaults.bool(forKey: Self.wasAuthorizedDefaultsKey)
    }

    func refresh() async {
        let creds = credentialProvider()
        guard !creds.isEmpty else {
            isAuthorized = false
            defaults.set(false, forKey: Self.wasAuthorizedDefaultsKey)
            incidents = []
            counts = RelayPagerCounts()
            return
        }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil

        for cred in creds {
            do {
                let status = try await client.status(credential: cred)
                isAuthorized = status.authorized
                defaults.set(status.authorized, forKey: Self.wasAuthorizedDefaultsKey)
                isEnabled = status.enabled
                criticalAlertsEnabledOnServer = status.criticalAlertsEnabled
                deviceCount = status.deviceCount
                activeSilences = status.activeSilences
                counts = status.counts

                let list = try await client.listIncidents(
                    status: selectedStatus,
                    service: selectedService,
                    limit: 50,
                    credential: cred
                )
                incidents = list.incidents
                counts = list.counts
                updateAppBadge(list.counts.triggered)
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        isAuthorized = false
        defaults.set(false, forKey: Self.wasAuthorizedDefaultsKey)
    }

    func fetchDetail(incidentID: String) async -> RelayPagerIncidentDetailResponse? {
        for cred in credentialProvider() {
            do {
                return try await client.incidentDetail(id: incidentID, credential: cred)
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                errorMessage = error.localizedDescription
                return nil
            }
        }
        return nil
    }

    func ack(incidentID: String) async {
        await mutate { cred in
            try await client.ack(incidentID: incidentID, credential: cred)
        }
    }

    func snooze(incidentID: String, minutes: Int) async {
        await mutate { cred in
            try await client.snooze(incidentID: incidentID, minutes: minutes, credential: cred)
        }
    }

    func resolve(incidentID: String) async {
        await mutate { cred in
            try await client.resolve(incidentID: incidentID, credential: cred)
        }
    }

    func sendTestPage(severity: RelayPagerSeverity) async {
        await mutate { cred in
            try await client.sendTestPage(severity: severity, credential: cred)
        }
    }

    func createSilence(matchPrefix: String, durationMinutes: Int, reason: String?) async {
        errorMessage = nil
        for cred in credentialProvider() {
            do {
                let silence = try await client.createSilence(
                    matchPrefix: matchPrefix,
                    durationMinutes: durationMinutes,
                    reason: reason,
                    credential: cred
                )
                activeSilences.insert(silence, at: 0)
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
    }

    func deleteSilence(id: String) async {
        errorMessage = nil
        for cred in credentialProvider() {
            do {
                try await client.deleteSilence(id: id, credential: cred)
                activeSilences.removeAll { $0.id == id }
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
    }

    private func mutate(
        _ op: (RelayPagerCredential) async throws -> RelayPagerMutationResponse
    ) async {
        errorMessage = nil
        for cred in credentialProvider() {
            do {
                let res = try await op(cred)
                counts = res.counts
                updateAppBadge(res.counts.triggered)
                applyUpdatedIncident(res.incident)
                return
            } catch RelayPagerError.unauthorized, RelayPagerError.forbidden {
                continue
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        errorMessage = RelayPagerError.forbidden.localizedDescription
    }

    private func applyUpdatedIncident(_ updated: RelayPagerIncident) {
        let shouldShow: Bool
        switch selectedStatus {
        case .open:
            shouldShow = updated.status != .resolved
        case .triggered:
            shouldShow = updated.status == .triggered
        case .acknowledged:
            shouldShow = updated.status == .acknowledged
        case .resolved:
            shouldShow = updated.status == .resolved
        }
        if let idx = incidents.firstIndex(where: { $0.id == updated.id }) {
            if shouldShow {
                incidents[idx] = updated
            } else {
                incidents.remove(at: idx)
            }
        } else if shouldShow {
            incidents.insert(updated, at: 0)
        }
    }

    private func updateAppBadge(_ triggeredCount: Int) {
#if !targetEnvironment(simulator)
        UNUserNotificationCenter.current().setBadgeCount(max(0, triggeredCount)) { _ in }
#endif
    }
}
