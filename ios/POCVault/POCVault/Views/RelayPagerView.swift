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
                RelaySheetHeader("On-Call Pager", onClose: onDismiss) {
                    Button {
                        showingControls = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 17.5, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .frame(width: 38, height: 38)
                            .relayFloatingChrome(in: Circle(), fillOpacity: 0.92, shadowRadius: 8)
                            .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Pager controls")
                    .accessibilityIdentifier("relay-pager-controls")
                }
                headerBanner
                filterBar
                Rectangle()
                    .fill(theme.border.opacity(0.6))
                    .frame(height: 0.5)
                incidentList
            }
            .background(theme.surface0.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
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
                    .relaySheetChrome(detents: [.medium, .large])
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
                        .font(.system(size: 17, weight: .medium))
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

            if let error = store.errorMessage, !store.incidents.isEmpty {
                HStack(spacing: RelaySpace.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(theme.statusDanger)
                    Text(error)
                        .font(RelayTheme.footnoteFont)
                        .foregroundStyle(theme.foreground)
                        .fixedSize(horizontal: false, vertical: true)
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
        VStack(spacing: 10) {
            RelaySegmentedControl(
                segments: [
                    .init(RelayPagerStatusFilter.open, "Open", badge: store.counts.open > 0 ? "\(store.counts.open)" : nil),
                    .init(RelayPagerStatusFilter.triggered, "Firing", badge: store.counts.triggered > 0 ? "\(store.counts.triggered)" : nil),
                    .init(RelayPagerStatusFilter.acknowledged, "Acked"),
                    .init(RelayPagerStatusFilter.resolved, "Resolved")
                ],
                selection: store.selectedStatus,
                height: 38,
                style: .pill
            ) { next in
                store.selectedStatus = next
            }
            .sensoryFeedback(.selection, trigger: store.selectedStatus)
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RelayPagerServiceFilter.allCases) { svc in
                        let selected = store.selectedService == svc
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                store.selectedService = svc
                            }
                        } label: {
                            Text(svc.label)
                                .font(RelayTheme.uiFont(13.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? theme.accentForeground : theme.foregroundMuted)
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(
                                    selected ? theme.accent : theme.surface1,
                                    in: Capsule()
                                )
                                .overlay {
                                    if !selected {
                                        Capsule()
                                            .strokeBorder(theme.border.opacity(0.65), lineWidth: 0.6)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .sensoryFeedback(.selection, trigger: store.selectedService)
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var incidentList: some View {
        if store.isLoading && store.incidents.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .tint(theme.accent)
                Text("Loading incidents…")
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                Spacer()
            }
        } else if store.incidents.isEmpty && store.errorMessage != nil {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(theme.statusDangerTint)
                                .frame(width: 68, height: 68)
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(theme.statusDanger)
                        }
                        Text("Control plane unreachable")
                            .font(RelayTheme.editorialSerif(24, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .multilineTextAlignment(.center)
                        Text(store.errorMessage ?? "Could not reach Relay control plane to check active alerts.")
                            .font(RelayTheme.uiFont(14.5, weight: .regular))
                            .foregroundStyle(theme.foregroundMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 32)
                        RelayButton("Retry", variant: .primary, size: .regular) {
                            Task { await store.refresh() }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
                .refreshable {
                    await store.refresh()
                }
            }
        } else if store.incidents.isEmpty {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(theme.statusSuccessTint)
                                .frame(width: 68, height: 68)
                            Image(systemName: "checkmark.shield")
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(theme.statusSuccess)
                        }
                        Text(store.selectedStatus == .resolved ? "No resolved incidents" : "All quiet")
                            .font(RelayTheme.editorialSerif(25, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .multilineTextAlignment(.center)
                        Text("CloudWatch & ECS alerts from AWS SNS arrive here even when \(machineName) is off.")
                            .font(RelayTheme.uiFont(14.5, weight: .regular))
                            .foregroundStyle(theme.foregroundMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 32)
                        RelayButton("Send test page", variant: .secondary, size: .regular) {
                            showingControls = true
                        }
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
                .refreshable {
                    await store.refresh()
                }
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
                    .listRowSeparator(.hidden)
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
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if incident.status == .triggered {
                        Button("Ack", action: onAck)
                            .font(RelayTheme.uiFont(12.5, weight: .semibold))
                            .foregroundStyle(theme.accentForeground)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .background(theme.accent, in: Capsule())
                            .contentShape(Capsule())
                            .buttonStyle(.plain)
                    } else if incident.status == .acknowledged {
                        Button("Resolve", action: onResolve)
                            .font(RelayTheme.uiFont(12.5, weight: .semibold))
                            .foregroundStyle(theme.statusSuccess)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .background(theme.statusSuccessTint, in: Capsule())
                            .contentShape(Capsule())
                            .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
            .padding(16)
            .background(theme.surface1, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: incident.status == .triggered && incident.severity == .p1
                                ? [theme.statusDanger.opacity(0.65), theme.statusDanger.opacity(0.28)]
                                : [theme.isDark ? Color.white.opacity(0.08) : theme.border, theme.border.opacity(0.6)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: incident.status == .triggered && incident.severity == .p1 ? 1.0 : 0.65
                    )
            }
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
        .toolbar(.visible, for: .navigationBar)
        .task {
            await loadDetail()
        }
        .refreshable {
            await loadDetail()
        }
    }

    private var detailSeverityColor: Color {
        switch active.severity {
        case .p1: return theme.statusDanger
        case .p2: return theme.statusWarning
        case .p3: return theme.foregroundMuted
        }
    }

    private var detailSeverityTint: Color {
        switch active.severity {
        case .p1: return theme.statusDangerTint
        case .p2: return theme.statusWarningTint
        case .p3: return theme.surface2
        }
    }

    private var summaryCard: some View {
        RelaySettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(active.severity.title)
                        .font(RelayTheme.uiFont(12, weight: .bold))
                        .foregroundStyle(detailSeverityColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(detailSeverityTint, in: Capsule())

                    Text(active.status.rawValue.capitalized)
                        .font(RelayTheme.uiFont(12.5, weight: .semibold))
                        .foregroundStyle(theme.foregroundMuted)

                    Spacer(minLength: 8)

                    Text("\(active.serviceDisplayName) · \(active.region)")
                        .font(RelayTheme.footnoteFont)
                        .foregroundStyle(theme.foregroundExtraMuted)
                        .lineLimit(1)
                }

                Text(active.title)
                    .font(RelayTheme.editorialSerif(22, weight: .medium))
                    .foregroundStyle(theme.foreground)

                Text(active.summary)
                    .font(RelayTheme.monoFont(12.5))
                    .foregroundStyle(theme.foregroundMuted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(theme.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.border.opacity(0.65), lineWidth: 0.6)
                    }

                HStack(spacing: 14) {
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
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        if active.status != .resolved {
            HStack(spacing: 10) {
                if active.status == .triggered {
                    Button {
                        Task {
                            await store.ack(incidentID: active.id)
                            await loadDetail()
                        }
                    } label: {
                        Label("Acknowledge", systemImage: "checkmark.circle.fill")
                            .font(RelayTheme.uiFont(14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .foregroundStyle(theme.accentForeground)
                            .background(theme.accent, in: Capsule())
                            .contentShape(Capsule())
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
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: active.status == .triggered ? nil : .infinity, minHeight: 46)
                        .foregroundStyle(theme.foreground)
                        .relayFloatingChrome(in: Capsule())
                }

                Button {
                    Task {
                        await store.resolve(incidentID: active.id)
                        await loadDetail()
                    }
                } label: {
                    Label("Resolve", systemImage: "checkmark.seal.fill")
                        .font(RelayTheme.uiFont(14, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: active.status == .triggered ? nil : .infinity, minHeight: 46)
                        .foregroundStyle(theme.statusSuccess)
                        .background(theme.statusSuccessTint, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var wakeMachineCard: some View {
        RelaySettingsCard {
            HStack(spacing: 14) {
                Image(systemName: "power")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.statusWarning)
                    .frame(width: 34, height: 34)
                    .background(theme.statusWarningTint, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(machineName) is off")
                        .font(RelayTheme.uiFont(15, weight: .medium))
                        .foregroundStyle(theme.foreground)
                    Text("Wake it from Relay to investigate in chat or terminal.")
                        .font(RelayTheme.footnoteFont)
                        .foregroundStyle(theme.foregroundMuted)
                }
                Spacer()
                Button("Start") {
                    Task { await powerModel.start() }
                }
                .font(RelayTheme.uiFont(13.5, weight: .semibold))
                .foregroundStyle(theme.accentForeground)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.accent, in: Capsule())
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var linksCard: some View {
        if active.consoleUrl != nil || active.runbookPath != nil {
            RelaySettingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    if let urlStr = active.consoleUrl, let url = URL(string: urlStr) {
                        Button {
                            openURL(url)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(theme.accent)
                                    .frame(width: 24)
                                Text("Open in AWS CloudWatch")
                                    .font(RelayTheme.uiFont(15, weight: .medium))
                                    .foregroundStyle(theme.foreground)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(theme.foregroundExtraMuted)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if active.consoleUrl != nil && active.runbookPath != nil {
                        RelaySettingsDivider().padding(.leading, 52)
                    }
                    if let runbook = active.runbookPath {
                        HStack(spacing: 12) {
                            Image(systemName: "book")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(theme.foregroundMuted)
                                .frame(width: 24)
                            Text("Runbook: \(runbook)")
                                .font(RelayTheme.monoFont(12.5))
                                .foregroundStyle(theme.foregroundMuted)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                    }
                }
            }
        }
    }

    private var timelineCard: some View {
        RelaySettingsSection("Timeline", flush: true) {
            RelaySettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    if isLoading && events.isEmpty {
                        ProgressView()
                            .tint(theme.accent)
                    } else if events.isEmpty {
                        Text("No timeline events recorded yet.")
                            .font(RelayTheme.footnoteFont)
                            .foregroundStyle(theme.foregroundMuted)
                    } else {
                        ForEach(events) { event in
                            HStack(alignment: .top, spacing: 12) {
                                Circle()
                                    .fill(theme.accent.opacity(0.85))
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(event.kind.capitalized)
                                            .font(RelayTheme.uiFont(14, weight: .medium))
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
                .padding(16)
            }
        }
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
        VStack(spacing: 0) {
            RelaySheetHeader("Pager controls", onClose: { dismiss() })

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    RelaySettingsSection("Test delivery") {
                        RelaySettingsCard {
                            HStack(spacing: 10) {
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
                                            .frame(maxWidth: .infinity, minHeight: 40)
                                            .foregroundStyle(sev == .p1 ? theme.statusDanger : theme.foreground)
                                            .background(
                                                sev == .p1 ? theme.statusDangerTint : theme.surface2,
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(sendingTest)
                                }
                            }
                            .padding(14)
                        }
                    }

                    RelaySettingsSection("Quick mute") {
                        RelaySettingsCard {
                            HStack(spacing: 10) {
                                ForEach([("15m", 15), ("1h", 60), ("4h", 240)], id: \.1) { label, mins in
                                    Button {
                                        Task {
                                            await store.createSilence(matchPrefix: "*", durationMinutes: mins, reason: "Muted from Relay iOS")
                                        }
                                    } label: {
                                        Text("Mute \(label)")
                                            .font(RelayTheme.uiFont(13.5, weight: .medium))
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .foregroundStyle(theme.foreground)
                                            .background(theme.surface2, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(14)

                            ForEach(store.activeSilences) { silence in
                                RelaySettingsDivider().padding(.leading, 16)
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(silence.matchPrefix == "*" ? "All alarms" : silence.matchPrefix)
                                            .font(RelayTheme.uiFont(15, weight: .medium))
                                            .foregroundStyle(theme.foreground)
                                        Text("Ends \(silence.endsDate, style: .time)")
                                            .font(RelayTheme.footnoteFont)
                                            .foregroundStyle(theme.foregroundMuted)
                                    }
                                    Spacer()
                                    Button("End", role: .destructive) {
                                        Task { await store.deleteSilence(id: silence.id) }
                                    }
                                    .font(RelayTheme.uiFont(13.5, weight: .semibold))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                            }
                        }
                    }

                    RelaySettingsSection("Notification readiness", flush: true) {
                        RelaySettingsCard {
                            statusRow("Alerts permission", ok: authStatus == .authorized || authStatus == .provisional, detail: authStatus == .authorized ? "Allowed" : "Check iOS Settings")
                            RelaySettingsDivider().padding(.leading, 48)
                            statusRow("Time-Sensitive (breaks Focus)", ok: timeSensitiveSetting == .enabled, detail: timeSensitiveSetting == .enabled ? "Enabled" : "Allow in Focus")
                            RelaySettingsDivider().padding(.leading, 48)
                            statusRow(
                                "Critical Alerts (breaks Silent)",
                                ok: criticalAlertSetting == .enabled && store.criticalAlertsEnabledOnServer,
                                detail: criticalAlertSetting == .enabled
                                    ? (store.criticalAlertsEnabledOnServer ? "Active" : "Disabled on server")
                                    : "Pending entitlement"
                            )
                            RelaySettingsDivider().padding(.leading, 48)
                            statusRow("Registered pager devices", ok: store.deviceCount > 0, detail: "\(store.deviceCount)")
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
        .background(theme.surface0.ignoresSafeArea())
        .task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            authStatus = settings.authorizationStatus
            timeSensitiveSetting = settings.timeSensitiveSetting
            criticalAlertSetting = settings.criticalAlertSetting
        }
    }

    private func statusRow(_ label: String, ok: Bool, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ok ? theme.statusSuccess : theme.statusWarning)
                .frame(width: 20)
            Text(label)
                .font(RelayTheme.uiFont(14.5, weight: .regular))
                .foregroundStyle(theme.foreground)
            Spacer(minLength: 8)
            Text(detail)
                .font(RelayTheme.footnoteFont)
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}
