import SwiftUI
import UserNotifications

struct RelayPagerView: View {
    @ObservedObject var store: RelayPagerStore
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String
    var initialIncidentID: String? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.relayTheme) private var theme
    @State private var selectedIncident: RelayPagerIncident?
    @State private var showingControls = false
    @State private var didOpenInitial = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerBanner
                filterBar
                Divider().background(theme.border)
                incidentList
            }
            .background(theme.surface0.ignoresSafeArea())
            .navigationTitle("On-Call Pager")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let onDismiss {
                        Button("Done", action: onDismiss)
                            .foregroundStyle(theme.foreground)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingControls = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(theme.foreground)
                    }
                    .accessibilityLabel("Pager controls")
                    .accessibilityIdentifier("relay-pager-controls")
                }
            }
            .navigationDestination(item: $selectedIncident) { incident in
                RelayPagerIncidentDetailView(
                    incident: incident,
                    store: store,
                    powerModel: powerModel,
                    machineName: machineName
                )
            }
            .sheet(isPresented: $showingControls) {
                RelayPagerControlsSheet(store: store)
                    .environment(\.relayTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
            }
            .task {
                await store.refresh()
                await openInitialIncidentIfNeeded()
            }
            .onChange(of: store.selectedStatus) { _, _ in
                Task { await store.refresh() }
            }
            .onChange(of: store.selectedService) { _, _ in
                Task { await store.refresh() }
            }
        }
        .preferredColorScheme(theme.colorScheme)
    }

    @ViewBuilder
    private var headerBanner: some View {
        VStack(spacing: RelaySpace.xs) {
            if !store.activeSilences.isEmpty {
                HStack(spacing: RelaySpace.sm) {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.statusWarning)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Alerts muted (\(store.activeSilences.count))")
                            .font(RelayTheme.uiFont(13, weight: .semibold))
                            .foregroundStyle(theme.foreground)
                        if let first = store.activeSilences.first {
                            Text("Until \(first.endsDate, style: .time) · \(first.matchPrefix == "*" ? "All alarms" : first.matchPrefix)")
                                .font(RelayTheme.footnoteFont)
                                .foregroundStyle(theme.foregroundMuted)
                        }
                    }
                    Spacer()
                    Button("Manage") { showingControls = true }
                        .font(RelayTheme.uiFont(13, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
                .padding(.horizontal, RelaySpace.md)
                .padding(.vertical, RelaySpace.sm)
                .background(theme.statusWarningTint, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
                .padding(.horizontal, RelaySpace.md)
                .padding(.top, RelaySpace.sm)
            }

            if let error = store.errorMessage {
                HStack(spacing: RelaySpace.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(theme.statusDanger)
                    Text(error)
                        .font(RelayTheme.footnoteFont)
                        .foregroundStyle(theme.foreground)
                    Spacer()
                }
                .padding(.horizontal, RelaySpace.md)
                .padding(.vertical, RelaySpace.sm)
                .background(theme.statusDangerTint, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
                .padding(.horizontal, RelaySpace.md)
                .padding(.top, RelaySpace.xs)
            }
        }
    }

    private var filterBar: some View {
        VStack(spacing: RelaySpace.sm) {
            Picker("Status", selection: $store.selectedStatus) {
                Text(store.counts.open > 0 ? "Open (\(store.counts.open))" : "Open")
                    .tag(RelayPagerStatusFilter.open)
                Text(store.counts.triggered > 0 ? "Firing (\(store.counts.triggered))" : "Firing")
                    .tag(RelayPagerStatusFilter.triggered)
                Text("Acked").tag(RelayPagerStatusFilter.acknowledged)
                Text("Resolved").tag(RelayPagerStatusFilter.resolved)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, RelaySpace.md)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: RelaySpace.xs) {
                    ForEach(RelayPagerServiceFilter.allCases) { svc in
                        let selected = store.selectedService == svc
                        Button {
                            store.selectedService = svc
                        } label: {
                            Text(svc.label)
                                .font(RelayTheme.uiFont(13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.accentForeground : theme.foregroundMuted)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? theme.accent : theme.surface1,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, RelaySpace.md)
            }
        }
        .padding(.vertical, RelaySpace.sm)
    }

    @ViewBuilder
    private var incidentList: some View {
        if store.isLoading && store.incidents.isEmpty {
            VStack(spacing: RelaySpace.sm) {
                Spacer()
                ProgressView()
                Text("Loading incidents…")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                Spacer()
            }
        } else if store.incidents.isEmpty && store.errorMessage != nil {
            VStack(spacing: RelaySpace.sm) {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(theme.statusDanger)
                Text("Control plane unreachable")
                    .font(RelayTheme.uiFont(17, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                Text(store.errorMessage ?? "Could not reach Relay control plane to check active alerts.")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, RelaySpace.xl)
                Button("Retry") {
                    Task { await store.refresh() }
                }
                .font(RelayTheme.uiFont(14, weight: .semibold))
                .foregroundStyle(theme.accentForeground)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(theme.accent, in: Capsule())
                .padding(.top, RelaySpace.xs)
                Spacer()
            }
        } else if store.incidents.isEmpty {
            VStack(spacing: RelaySpace.sm) {
                Spacer()
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(theme.statusSuccess)
                Text(store.selectedStatus == .resolved ? "No resolved incidents" : "All quiet")
                    .font(RelayTheme.uiFont(17, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                Text("CloudWatch & ECS alerts from AWS SNS arrive here even when \(machineName) is off.")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, RelaySpace.xl)
                Button("Send test page") {
                    showingControls = true
                }
                .font(RelayTheme.uiFont(14, weight: .medium))
                .foregroundStyle(theme.accent)
                .padding(.top, RelaySpace.xs)
                Spacer()
            }
        } else {
            List {
                ForEach(store.incidents) { incident in
                    RelayPagerIncidentRow(
                        incident: incident,
                        onOpen: { selectedIncident = incident },
                        onAck: { Task { await store.ack(incidentID: incident.id) } },
                        onResolve: { Task { await store.resolve(incidentID: incident.id) } }
                    )
                    .listRowBackground(theme.surface0)
                    .listRowSeparatorTint(theme.border)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        if incident.status == .triggered {
                            Button {
                                Task { await store.ack(incidentID: incident.id) }
                            } label: {
                                Label("Ack", systemImage: "checkmark.circle")
                            }
                            .tint(theme.statusWarning)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if incident.status != .resolved {
                            Button {
                                Task { await store.resolve(incidentID: incident.id) }
                            } label: {
                                Label("Resolve", systemImage: "checkmark.seal")
                            }
                            .tint(theme.statusSuccess)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable {
                await store.refresh()
            }
        }
    }

    private func openInitialIncidentIfNeeded() async {
        guard !didOpenInitial, let id = initialIncidentID?.trimmedNonEmpty else { return }
        didOpenInitial = true
        if let found = store.incidents.first(where: { $0.id == id }) {
            selectedIncident = found
            return
        }
        if let detail = await store.fetchDetail(incidentID: id) {
            selectedIncident = detail.incident
        }
    }
}

private struct RelayPagerIncidentRow: View {
    let incident: RelayPagerIncident
    let onOpen: () -> Void
    let onAck: () -> Void
    let onResolve: () -> Void

    @Environment(\.relayTheme) private var theme

    private var severityColor: Color {
        switch incident.severity {
        case .p1: return theme.statusDanger
        case .p2: return theme.statusWarning
        case .p3: return theme.foregroundMuted
        }
    }

    private var severityTint: Color {
        switch incident.severity {
        case .p1: return theme.statusDangerTint
        case .p2: return theme.statusWarningTint
        case .p3: return theme.surface2
        }
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: RelaySpace.xs) {
                HStack(spacing: RelaySpace.xs) {
                    Text(incident.severity.label)
                        .font(RelayTheme.uiFont(11, weight: .bold))
                        .foregroundStyle(severityColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(severityTint, in: Capsule())

                    statusBadge

                    if incident.occurrenceCount > 1 {
                        Text("×\(incident.occurrenceCount)")
                            .font(RelayTheme.uiFont(11, weight: .semibold))
                            .foregroundStyle(theme.foregroundMuted)
                    }

                    Spacer()

                    Text(incident.lastEventDate, style: .relative)
                        .font(RelayTheme.footnoteFont)
                        .foregroundStyle(theme.foregroundExtraMuted)
                }

                Text(incident.title)
                    .font(RelayTheme.uiFont(15, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(incident.summary)
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: RelaySpace.sm) {
                    Text("\(incident.serviceDisplayName) · \(incident.region)")
                        .font(RelayTheme.uiFont(11.5))
                        .foregroundStyle(theme.foregroundExtraMuted)

                    Spacer()

                    if incident.status == .triggered {
                        Button("Ack", action: onAck)
                            .font(RelayTheme.uiFont(12.5, weight: .semibold))
                            .foregroundStyle(theme.accentForeground)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(theme.accent, in: Capsule())
                            .buttonStyle(.plain)
                    } else if incident.status == .acknowledged {
                        Button("Resolve", action: onResolve)
                            .font(RelayTheme.uiFont(12.5, weight: .semibold))
                            .foregroundStyle(theme.statusSuccess)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(theme.statusSuccessTint, in: Capsule())
                            .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
            .padding(RelaySpace.md)
            .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
                    .stroke(incident.status == .triggered && incident.severity == .p1 ? theme.statusDanger.opacity(0.55) : theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch incident.status {
        case .triggered:
            Text(incident.snoozedUntilDate.map { $0 > Date() ? "Snoozed" : "Firing" } ?? "Firing")
                .font(RelayTheme.uiFont(11, weight: .semibold))
                .foregroundStyle(theme.statusDanger)
        case .acknowledged:
            Text("Acked")
                .font(RelayTheme.uiFont(11, weight: .semibold))
                .foregroundStyle(theme.statusWarning)
        case .resolved:
            Text("Resolved")
                .font(RelayTheme.uiFont(11, weight: .semibold))
                .foregroundStyle(theme.statusSuccess)
        }
    }
}

struct RelayPagerIncidentDetailView: View {
    let incident: RelayPagerIncident
    @ObservedObject var store: RelayPagerStore
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String

    @Environment(\.relayTheme) private var theme
    @Environment(\.openURL) private var openURL
    @State private var current: RelayPagerIncident?
    @State private var events: [RelayPagerIncidentEvent] = []
    @State private var isLoading = false

    private var active: RelayPagerIncident { current ?? incident }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RelaySpace.md) {
                summaryCard
                actionBar
                if powerModel.isDown {
                    wakeMachineCard
                }
                linksCard
                timelineCard
            }
            .padding(RelaySpace.md)
        }
        .background(theme.surface0.ignoresSafeArea())
        .navigationTitle(active.severity.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadDetail()
        }
        .refreshable {
            await loadDetail()
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: RelaySpace.sm) {
            HStack {
                Text(active.severity.title)
                    .font(RelayTheme.uiFont(12, weight: .bold))
                    .foregroundStyle(active.severity == .p1 ? theme.statusDanger : theme.statusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(active.severity == .p1 ? theme.statusDangerTint : theme.statusWarningTint, in: Capsule())

                Text(active.status.rawValue.capitalized)
                    .font(RelayTheme.uiFont(12, weight: .semibold))
                    .foregroundStyle(theme.foregroundMuted)

                Spacer()

                Text("\(active.serviceDisplayName) · \(active.region)")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundExtraMuted)
            }

            Text(active.title)
                .font(RelayTheme.uiFont(18, weight: .semibold))
                .foregroundStyle(theme.foreground)

            Text(active.summary)
                .font(RelayTheme.monoFont(12.5))
                .foregroundStyle(theme.foregroundMuted)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(RelaySpace.sm)
                .background(theme.surface2, in: RoundedRectangle(cornerRadius: RelayRadius.sm, style: .continuous))

            HStack(spacing: RelaySpace.md) {
                Label {
                    Text(active.triggeredDate, style: .relative)
                } icon: {
                    Image(systemName: "clock")
                }
                if active.occurrenceCount > 1 {
                    Label("\(active.occurrenceCount) occurrences", systemImage: "repeat")
                }
                if active.escalationStep > 0 {
                    Label("Step \(active.escalationStep)", systemImage: "bell.badge")
                }
            }
            .font(RelayTheme.footnoteFont)
            .foregroundStyle(theme.foregroundExtraMuted)
        }
        .padding(RelaySpace.md)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous).stroke(theme.border, lineWidth: 1))
    }

    @ViewBuilder
    private var actionBar: some View {
        if active.status != .resolved {
            HStack(spacing: RelaySpace.sm) {
                if active.status == .triggered {
                    Button {
                        Task {
                            await store.ack(incidentID: active.id)
                            await loadDetail()
                        }
                    } label: {
                        Label("Acknowledge", systemImage: "checkmark.circle.fill")
                            .font(RelayTheme.uiFont(14, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(theme.accentForeground)
                            .background(theme.accent, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Menu {
                    Button("Snooze 15 min") {
                        Task { await store.snooze(incidentID: active.id, minutes: 15); await loadDetail() }
                    }
                    Button("Snooze 1 hour") {
                        Task { await store.snooze(incidentID: active.id, minutes: 60); await loadDetail() }
                    }
                    Button("Snooze 4 hours") {
                        Task { await store.snooze(incidentID: active.id, minutes: 240); await loadDetail() }
                    }
                } label: {
                    Label("Snooze", systemImage: "moon.zzz")
                        .font(RelayTheme.uiFont(14, weight: .medium))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .foregroundStyle(theme.foreground)
                        .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous).stroke(theme.border, lineWidth: 1))
                }

                Button {
                    Task {
                        await store.resolve(incidentID: active.id)
                        await loadDetail()
                    }
                } label: {
                    Label("Resolve", systemImage: "checkmark.seal.fill")
                        .font(RelayTheme.uiFont(14, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .foregroundStyle(theme.statusSuccess)
                        .background(theme.statusSuccessTint, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var wakeMachineCard: some View {
        HStack(spacing: RelaySpace.md) {
            Image(systemName: "power")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(theme.statusWarning)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(machineName) is off")
                    .font(RelayTheme.uiFont(14, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                Text("Wake it from Relay to investigate in chat or terminal.")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
            }
            Spacer()
            Button("Start") {
                Task { await powerModel.start() }
            }
            .font(RelayTheme.uiFont(13, weight: .semibold))
            .foregroundStyle(theme.accentForeground)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(theme.accent, in: Capsule())
            .buttonStyle(.plain)
        }
        .padding(RelaySpace.md)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous).stroke(theme.border, lineWidth: 1))
    }

    @ViewBuilder
    private var linksCard: some View {
        if active.consoleUrl != nil || active.runbookPath != nil {
            VStack(alignment: .leading, spacing: RelaySpace.xs) {
                if let urlStr = active.consoleUrl, let url = URL(string: urlStr) {
                    Button {
                        openURL(url)
                    } label: {
                        HStack {
                            Label("Open in AWS CloudWatch", systemImage: "arrow.up.right.square")
                                .font(RelayTheme.uiFont(14, weight: .medium))
                                .foregroundStyle(theme.foreground)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.foregroundExtraMuted)
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
                if let runbook = active.runbookPath {
                    HStack {
                        Label("Runbook: \(runbook)", systemImage: "book")
                            .font(RelayTheme.monoFont(12))
                            .foregroundStyle(theme.foregroundMuted)
                        Spacer()
                    }
                }
            }
            .padding(RelaySpace.md)
            .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous).stroke(theme.border, lineWidth: 1))
        }
    }

    private var timelineCard: some View {
        VStack(alignment: .leading, spacing: RelaySpace.sm) {
            Text("Timeline")
                .font(RelayTheme.uiFont(14, weight: .semibold))
                .foregroundStyle(theme.foreground)

            if isLoading && events.isEmpty {
                ProgressView()
            } else if events.isEmpty {
                Text("No timeline events recorded yet.")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
            } else {
                ForEach(events) { event in
                    HStack(alignment: .top, spacing: RelaySpace.sm) {
                        Circle()
                            .fill(theme.foregroundExtraMuted)
                            .frame(width: 6, height: 6)
                            .padding(.top, 6)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(event.kind.capitalized)
                                    .font(RelayTheme.uiFont(13, weight: .semibold))
                                    .foregroundStyle(theme.foreground)
                                if let actor = event.actor {
                                    Text("· \(actor)")
                                        .font(RelayTheme.footnoteFont)
                                        .foregroundStyle(theme.foregroundExtraMuted)
                                }
                                Spacer()
                                Text(event.createdDate, style: .time)
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(theme.foregroundExtraMuted)
                            }
                            if let detail = event.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(theme.foregroundMuted)
                            }
                        }
                    }
                }
            }
        }
        .padding(RelaySpace.md)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous).stroke(theme.border, lineWidth: 1))
    }

    private func loadDetail() async {
        isLoading = true
        defer { isLoading = false }
        if let detail = await store.fetchDetail(incidentID: active.id) {
            current = detail.incident
            events = detail.events
        }
    }
}

private struct RelayPagerControlsSheet: View {
    @ObservedObject var store: RelayPagerStore
    @Environment(\.relayTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var authStatus: UNAuthorizationStatus = .notDetermined
    @State private var timeSensitiveSetting: UNNotificationSetting = .notSupported
    @State private var criticalAlertSetting: UNNotificationSetting = .notSupported
    @State private var sendingTest = false

    var body: some View {
        NavigationStack {
            List {
                Section("Test Pager Delivery") {
                    HStack(spacing: RelaySpace.sm) {
                        ForEach(RelayPagerSeverity.allCases) { sev in
                            Button {
                                sendingTest = true
                                Task {
                                    await store.sendTestPage(severity: sev)
                                    sendingTest = false
                                    dismiss()
                                }
                            } label: {
                                Text(sev.label)
                                    .font(RelayTheme.uiFont(14, weight: .semibold))
                                    .frame(maxWidth: .infinity, minHeight: 38)
                                    .foregroundStyle(sev == .p1 ? theme.statusDanger : theme.foreground)
                                    .background(sev == .p1 ? theme.statusDangerTint : theme.surface2, in: RoundedRectangle(cornerRadius: RelayRadius.sm, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(sendingTest)
                        }
                    }
                    .listRowBackground(theme.surface1)
                }

                Section("Quick Mute (Maintenance)") {
                    HStack(spacing: RelaySpace.sm) {
                        ForEach([("15m", 15), ("1h", 60), ("4h", 240)], id: \.1) { label, mins in
                            Button {
                                Task {
                                    await store.createSilence(matchPrefix: "*", durationMinutes: mins, reason: "Muted from Relay iOS")
                                }
                            } label: {
                                Text("Mute \(label)")
                                    .font(RelayTheme.uiFont(13, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 36)
                                    .foregroundStyle(theme.foreground)
                                    .background(theme.surface2, in: RoundedRectangle(cornerRadius: RelayRadius.sm, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowBackground(theme.surface1)

                    ForEach(store.activeSilences) { silence in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(silence.matchPrefix == "*" ? "All alarms" : silence.matchPrefix)
                                    .font(RelayTheme.uiFont(14, weight: .medium))
                                    .foregroundStyle(theme.foreground)
                                Text("Ends \(silence.endsDate, style: .time)")
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(theme.foregroundMuted)
                            }
                            Spacer()
                            Button("End", role: .destructive) {
                                Task { await store.deleteSilence(id: silence.id) }
                            }
                            .font(RelayTheme.uiFont(13, weight: .semibold))
                        }
                        .listRowBackground(theme.surface1)
                    }
                }

                Section("Notification Readiness") {
                    statusRow("Alerts permission", ok: authStatus == .authorized || authStatus == .provisional, detail: authStatus == .authorized ? "Allowed" : "Check iOS Settings")
                    statusRow("Time-Sensitive (breaks Focus)", ok: timeSensitiveSetting == .enabled, detail: timeSensitiveSetting == .enabled ? "Enabled" : "Allow in Focus Settings")
                    statusRow("Critical Alerts (breaks Silent)", ok: criticalAlertSetting == .enabled && store.criticalAlertsEnabledOnServer, detail: criticalAlertSetting == .enabled ? "Active" : "Pending Apple entitlement")
                    statusRow("Registered pager devices", ok: store.deviceCount > 0, detail: "\(store.deviceCount)")
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.surface0)
            .navigationTitle("Pager Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                authStatus = settings.authorizationStatus
                timeSensitiveSetting = settings.timeSensitiveSetting
                criticalAlertSetting = settings.criticalAlertSetting
            }
        }
    }

    private func statusRow(_ label: String, ok: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(ok ? theme.statusSuccess : theme.statusWarning)
            Text(label)
                .font(RelayTheme.uiFont(14))
                .foregroundStyle(theme.foreground)
            Spacer()
            Text(detail)
                .font(RelayTheme.footnoteFont)
                .foregroundStyle(theme.foregroundMuted)
        }
        .listRowBackground(theme.surface1)
    }
}
