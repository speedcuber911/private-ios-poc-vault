import SwiftUI

@MainActor
final class RelayMachineMonitorModel: ObservableObject {
    @Published var stats: RelayMachineStats?
    @Published var errorMessage: String?
    @Published var isLoading = false
    @Published var unsupported = false

    init(stats: RelayMachineStats? = nil) {
        self.stats = stats
    }

    /// Runs inside SwiftUI's visibility- and scene-bound `.task`. There is no
    /// model-owned background task: leaving Usage or backgrounding the app
    /// cancels the consumer, which closes the daemon's SSE connection.
    func monitor(client: CodexClient) async {
        if stats == nil { isLoading = true }
        defer { isLoading = false }

        var retryDelay = 1.0
        while !Task.isCancelled {
            do {
                for try await event in client.streamMachineStats() {
                    guard !Task.isCancelled else { return }
                    apply(event)
                    retryDelay = 1
                }
                guard !Task.isCancelled else { return }
            } catch let error as CodexClientError where error.isGenericRouteNotFound {
                // One-release compatibility for a linked machine that has the
                // snapshot route but predates its SSE companion.
                await pollLegacySnapshot(client: client)
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = "Relay couldn't reach your machine. Reconnecting…"
            }

            do {
                try await Task.sleep(for: .seconds(retryDelay))
            } catch {
                return
            }
            retryDelay = min(retryDelay * 2, 10)
        }
    }

    func refresh(client: CodexClient) async {
        if stats == nil { isLoading = true }
        defer { isLoading = false }
        do {
            if let next = try await client.fetchMachineStats() {
                stats = next
                errorMessage = nil
                unsupported = false
            } else {
                unsupported = true
                errorMessage = nil
            }
        } catch {
            errorMessage = "Relay couldn't reach your machine."
        }
    }

    private func apply(_ event: RelayMachineStatsStreamEvent) {
        switch event {
        case .snapshot(let next):
            stats = next
        case .sample(let next):
            stats = stats?.mergingLiveSample(next) ?? next
        }
        isLoading = false
        errorMessage = nil
        unsupported = false
    }

    private func pollLegacySnapshot(client: CodexClient) async {
        while !Task.isCancelled {
            await refresh(client: client)
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
        }
    }
}

struct RelayMachineMonitorView: View {
    let client: CodexClient
    var identityStore: ClientIdentityStore? = nil
    let machineName: String
    var showsDismissButton = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.relayTheme) private var theme
    @StateObject private var model: RelayMachineMonitorModel
    /// The app's one power model, shared with Settings.
    @ObservedObject var powerModel: RelayMachinePowerModel
    @State private var showingStopPower = false
    @State private var showingResize = false

    /// `initialStats` seeds the first frame (previews and snapshot tests);
    /// live data replaces it as soon as the stream opens.
    init(
        client: CodexClient,
        identityStore: ClientIdentityStore? = nil,
        powerModel: RelayMachinePowerModel,
        machineName: String,
        showsDismissButton: Bool = false,
        initialStats: RelayMachineStats? = nil
    ) {
        self.client = client
        self.identityStore = identityStore
        self.powerModel = powerModel
        self.machineName = machineName
        self.showsDismissButton = showsDismissButton
        _model = StateObject(wrappedValue: RelayMachineMonitorModel(stats: initialStats))
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsDismissButton {
                RelaySheetHeader("Machine usage", onClose: { dismiss() })
            }
            Group {
                if let stats = model.stats, !isKnownStopped {
                    usageScroll(stats)
                } else if model.unsupported {
                    statusPage(
                        status: "Unavailable",
                        warn: false,
                        info: Self.unsupportedInfo,
                        message: "This machine's Relay service is too old to report usage. Update relayd, then open Usage again."
                    )
                } else if let errorMessage = model.errorMessage {
                    statusPage(
                        status: unreachableStatusLabel,
                        warn: !isPowerStatePending && powerModel.status != .off,
                        info: canControlPower ? Self.powerInfo : Self.usageInfo,
                        message: isPowerStatePending
                            ? "Checking whether this machine is on…"
                            : powerModel.status == .off
                                ? "This machine is off. Turn it on with the switch above."
                                : errorMessage,
                        isWorking: isPowerStatePending || errorMessage.hasSuffix("…"),
                        showsRetry: !isPowerStatePending
                    )
                } else {
                    statusPage(
                        status: "Connecting",
                        warn: false,
                        info: Self.usageInfo,
                        message: "Reading this machine…",
                        isWorking: true,
                        showsRetry: false
                    )
                }
            }
        }
        .background(theme.surface0.ignoresSafeArea())
        .tint(theme.accent)
        .navigationTitle("Machine usage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(showsDismissButton ? .hidden : .visible, for: .navigationBar)
        .refreshable {
            await model.refresh(client: client)
            await powerModel.refresh()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.monitor(client: client)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await powerModel.watch()
        }
        .task(id: powerModel.resize?.stage) {
            await powerModel.waitForResize()
        }
        .confirmationDialog(
            "Stop \(machineName)?",
            isPresented: $showingStopPower,
            titleVisibility: .visible
        ) {
            Button("Stop machine", role: .destructive) {
                Task { await powerModel.stop() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Runs stop. Pairing stays on disk. Start it again from this phone when you need it.")
        }
        .sheet(isPresented: $showingResize) {
            resizeSheet
                .environment(\.relayTheme, theme)
        }
        .modifier(RelayResizeProgressPresenter(model: powerModel))
        .preferredColorScheme(theme.colorScheme)
    }

    // MARK: - btop-style usage (canvas "B · One screen")

    private func usageScroll(_ stats: RelayMachineStats) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RelaySpace.md) {
                compactHeader(stats)
                if !stats.firingAlerts.isEmpty {
                    attention(stats)
                }
                cpuBox(stats)
                HStack(alignment: .top, spacing: 12) {
                    memoryBox(stats)
                    diskBox(stats)
                }
                .fixedSize(horizontal: false, vertical: true)
                if stats.showsNetwork {
                    networkBox(stats)
                }
                if let processes = stats.processes, !processes.isEmpty {
                    processBox(processes)
                }
                Text("\(stats.jobs.active) runs active · \(stats.jobs.queued) queued")
                    .font(RelayTheme.footnoteFont)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(theme.foregroundMuted)
                    .padding(.horizontal, RelaySpace.xs)
                    .padding(.top, RelaySpace.xs)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
    }

    private func compactHeader(_ stats: RelayMachineStats) -> some View {
        let headline = headline(stats)
        return statusHeader(
            status: headline.text,
            warn: headline.warn,
            name: stats.host.hostname ?? machineName,
            info: Self.usageInfo
        )
    }

    /// The caps line over the machine name. The last sample outlives the
    /// machine that sent it, so "Reachable" and an uptime are only claimed
    /// while samples are still arriving and EC2 does not say otherwise.
    private func headline(_ stats: RelayMachineStats) -> (text: String, warn: Bool) {
        if canControlPower {
            switch powerModel.status {
            case .off: return ("Off", false)
            case .starting: return ("Starting", false)
            case .stopping: return ("Stopping", false)
            case .loading, .unknown, .unavailable, .on: break
            }
        }
        if model.errorMessage != nil {
            return ("Unreachable", true)
        }
        let status = stats.firingAlerts.isEmpty ? "Reachable" : "Under load"
        let text = RelayMachineStats.uptimeText(stats.host.uptimeSec).map { "\(status) · up \($0)" } ?? status
        return (text, !stats.firingAlerts.isEmpty)
    }

    private func instanceRow(_ instanceType: String) -> some View {
        Button {
            showingResize = true
        } label: {
            HStack(spacing: 10) {
                Text(instanceType)
                    .font(RelayTheme.monoFont(13.5, weight: .medium))
                    .foregroundStyle(theme.foreground)
                Spacer(minLength: 8)
                if let resize = powerModel.resize, resize.isActive {
                    Text("Changing to \(resize.targetType)")
                        .font(RelayTheme.monoFont(12.5))
                        .foregroundStyle(theme.accent)
                } else if let price = priceLine(instanceType) {
                    Text(price)
                        .font(RelayTheme.monoFont(12.5))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundExtraMuted)
            }
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { Rectangle().fill(theme.border.opacity(0.65)).frame(height: 0.5) }
        .accessibilityLabel("Machine size, \(instanceType)")
        .accessibilityHint("Shows sizes and prices")
        .accessibilityIdentifier("relay-usage-instance")
    }

    private var resizeSheet: some View {
        VStack(spacing: 0) {
            RelaySheetHeader("Machine size", onClose: { showingResize = false })
            ScrollView {
                RelaySettingsCard {
                    RelayMachineSizeControl(model: powerModel)
                        .padding(16)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .relaySheetChrome(detents: [.medium, .large])
    }

    private func cpuBox(_ stats: RelayMachineStats) -> some View {
        let cores = stats.cpu.cores ?? []
        let coreHistory = stats.cpu.coreHistory ?? []
        let dense = cores.count > 16
        let loads = [stats.cpu.load1, stats.cpu.load5, stats.cpu.load15]
            .compactMap { $0.map { String(format: "%.2f", $0) } }
        return RelayMonitorBox(number: 1, title: "CPU", systemImage: "cpu", trailing: stats.lastUpdatedText) {
            RelayDotGraph(
                values: series(stats, \.cpuPercent, current: stats.cpu.usedPercent),
                maximum: 100,
                rows: 4,
                fill: .height(RelayHeat.load(isDark: theme.isDark))
            )
            if !cores.isEmpty {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: dense ? 4 : 2),
                    alignment: .leading,
                    spacing: 6
                ) {
                    ForEach(cores.indices, id: \.self) { index in
                        coreCell(
                            index: index,
                            value: cores[index],
                            history: coreHistory.indices.contains(index) ? coreHistory[index].compactMap { $0 } : [],
                            dense: dense
                        )
                    }
                }
            }
            HStack(spacing: 10) {
                Text("total")
                    .foregroundStyle(theme.foregroundMuted)
                    .frame(width: 38, alignment: .leading)
                RelayMeter(percent: stats.cpu.usedPercent, segments: 24)
                Text(stats.cpu.usedPercent.map(RelayMachineStats.percentText) ?? "—")
                    .foregroundStyle(isFiring(stats, .cpu) ? theme.statusWarning : theme.foreground)
                    .contentTransition(.numericText())
                    .frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text(stats.cpu.count.map { "\($0) cores" } ?? "")
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !loads.isEmpty {
                    Text("load \(loads.joined(separator: " "))")
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .foregroundStyle(theme.foregroundMuted)
        }
    }

    private func coreCell(index: Int, value: Double?, history: [Double], dense: Bool) -> some View {
        let color = RelayHeat.load(isDark: theme.isDark).color(at: min(1, (value ?? 0) / 100 + 0.1))
        return HStack(spacing: 6) {
            Text("C\(index)")
                .foregroundStyle(theme.foregroundMuted)
                .frame(width: dense ? 28 : 22, alignment: .leading)
            if dense {
                Spacer(minLength: 0)
            } else {
                RelayDotGraph(values: history, maximum: 100, rows: 1, fill: .solid(color))
            }
            Text(value.map(RelayMachineStats.percentText) ?? "—")
                .foregroundStyle(dense ? color : theme.foreground)
                .frame(width: 34, alignment: .trailing)
        }
        .font(RelayTheme.monoFont(11))
        .frame(height: 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Core \(index), \(value.map(RelayMachineStats.percentText) ?? "no reading")")
    }

    private func memoryBox(_ stats: RelayMachineStats) -> some View {
        let used = stats.memory.usedPercent
        return RelayMonitorBox(
            number: 2,
            title: "Memory",
            systemImage: "memorychip",
            trailing: stats.memory.totalBytes.map { RelayMachineStats.shortBytesText($0) },
            spacing: 7,
            horizontalPadding: 12
        ) {
            meterLabel("used", "\(RelayMachineStats.shortBytesText(stats.memory.usedBytes)) \(used.map(RelayMachineStats.percentText) ?? "—")")
            RelayMeter(percent: used, segments: 14)
            meterLabel(
                "avail",
                "\(RelayMachineStats.shortBytesText(stats.memory.availableBytes)) \(used.map { RelayMachineStats.percentText(100 - $0) } ?? "—")"
            )
            .padding(.top, 3)
            RelayMeter(percent: used.map { 100 - $0 }, segments: 14, flat: theme.foregroundMuted)
        }
    }

    private func diskBox(_ stats: RelayMachineStats) -> some View {
        RelayMonitorBox(
            number: 3,
            title: "Disk",
            systemImage: "internaldrive",
            trailing: stats.disk.path,
            spacing: 7,
            horizontalPadding: 12
        ) {
            meterLabel(
                "used",
                "\(RelayMachineStats.shortBytesText(stats.disk.usedBytes))/\(RelayMachineStats.shortBytesText(stats.disk.totalBytes))"
            )
            RelayMeter(percent: stats.disk.usedPercent, segments: 14)
            if stats.showsDiskIO {
                meterLabel("r", RelayMachineStats.shortRateText(stats.io?.readBytesPerSec))
                    .padding(.top, 3)
                meterLabel("w", RelayMachineStats.shortRateText(stats.io?.writeBytesPerSec))
            } else {
                meterLabel("free", RelayMachineStats.shortBytesText(stats.disk.freeBytes))
                    .padding(.top, 3)
            }
        }
    }

    private func meterLabel(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(theme.foregroundMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .foregroundStyle(theme.foreground)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func networkBox(_ stats: RelayMachineStats) -> some View {
        let inbound = series(stats, \.netRxBytesPerSec, current: stats.network?.rxBytesPerSec)
        let outbound = series(stats, \.netTxBytesPerSec, current: stats.network?.txBytesPerSec)
        return RelayMonitorBox(number: 4, title: "Network", systemImage: "network") {
            HStack(alignment: .center, spacing: 12) {
                VStack(spacing: 0) {
                    RelayDotGraph(values: inbound, maximum: peak(inbound), rows: 2, fill: .height(RelayHeat.inbound(isDark: theme.isDark)))
                    Rectangle().fill(theme.border.opacity(0.65)).frame(height: 0.5)
                    RelayDotGraph(values: outbound, maximum: peak(outbound), rows: 2, inverted: true, fill: .height(RelayHeat.outbound(isDark: theme.isDark)))
                }
                VStack(alignment: .trailing, spacing: 14) {
                    Text("▼ \(RelayMachineStats.rateText(stats.network?.rxBytesPerSec))")
                        .contentTransition(.numericText())
                    Text("▲ \(RelayMachineStats.rateText(stats.network?.txBytesPerSec))")
                        .contentTransition(.numericText())
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(theme.foreground)
                .frame(width: 108, alignment: .trailing)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Download \(RelayMachineStats.rateText(stats.network?.rxBytesPerSec)), upload \(RelayMachineStats.rateText(stats.network?.txBytesPerSec))")
            }
        }
    }

    private func processBox(_ processes: [RelayMachineStats.Process]) -> some View {
        RelayMonitorBox(number: 5, title: "Processes", systemImage: "list.bullet.rectangle", trailing: "by CPU", spacing: 0) {
            processRow(pid: "pid", name: "program", graph: nil, cpu: "cpu%", memory: "mem", header: true)
            ForEach(processes) { process in
                let history = (process.history ?? []).compactMap { $0 }
                let cpu = process.cpuPercent ?? 0
                processRow(
                    pid: "\(process.pid)",
                    name: process.name,
                    graph: RelayDotGraph(
                        values: history,
                        maximum: max((history.max() ?? 0) * 1.2, 5),
                        rows: 1,
                        fill: .solid(RelayHeat.load(isDark: theme.isDark).color(at: min(1, cpu / 40 + 0.1)))
                    ),
                    cpu: String(format: "%.1f", cpu),
                    memory: RelayMachineStats.shortBytesText(process.memBytes),
                    header: false
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(process.name), process \(process.pid), \(String(format: "%.1f", cpu)) percent CPU, \(RelayMachineStats.shortBytesText(process.memBytes)) memory")
            }
        }
    }

    private func processRow(
        pid: String,
        name: String,
        graph: RelayDotGraph?,
        cpu: String,
        memory: String,
        header: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Text(pid)
                .foregroundStyle(theme.foregroundMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 42, alignment: .leading)
            Text(name)
                .foregroundStyle(header ? theme.foregroundMuted : theme.foreground)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if let graph { graph } else { Color.clear }
            }
            .frame(width: 52, height: 14)
            Text(cpu)
                .foregroundStyle(header ? theme.foregroundMuted : theme.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 40, alignment: .trailing)
            Text(memory)
                .foregroundStyle(theme.foregroundMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 44, alignment: .trailing)
        }
        .font(RelayTheme.monoFont(12))
        .frame(height: header ? 22 : 26)
        .overlay(alignment: .top) {
            if !header {
                Rectangle().fill(theme.border.opacity(0.65)).frame(height: 0.5)
            }
        }
    }

    private func series(
        _ stats: RelayMachineStats,
        _ keyPath: KeyPath<RelayMachineStats.Sample, Double?>,
        current: Double?
    ) -> [Double] {
        let values = stats.history.compactMap { $0[keyPath: keyPath] }
        if values.isEmpty, let current { return [current] }
        return values
    }

    /// Rate graphs scale to their own recent peak, like btop's auto-scaling.
    private func peak(_ values: [Double]) -> Double {
        max((values.suffix(160).max() ?? 0) * 1.1, 1)
    }

    private func priceLine(_ instanceType: String) -> String? {
        guard
            let hourly = powerModel.pricing?.hourly(for: instanceType),
            let monthly = powerModel.pricing?.monthly(for: instanceType)
        else { return nil }
        return "\(Self.price(hourly, maximumDigits: 4))/hr · \(Self.price(monthly, maximumDigits: 2))/mo"
    }

    private static func price(_ value: Double, maximumDigits: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = maximumDigits
        return formatter.string(from: NSNumber(value: value)) ?? "$\(value)"
    }

    private func powerSwitch(showsLabel: Bool) -> some View {
        RelayMachinePowerSwitch(
            model: powerModel,
            onStarted: {
                await waitForMachine()
            },
            confirmStop: { showingStopPower = true },
            accessibilityIdentifier: "relay-usage-power",
            showsLabel: showsLabel
        )
    }

    /// Usage without numbers to show: the machine as a card (name, state,
    /// power), then one line saying why and what happens next.
    private func statusPage(
        status: String,
        warn: Bool,
        info: String,
        message: String? = nil,
        isWorking: Bool = false,
        showsRetry: Bool = true
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RelaySpace.lg) {
                statusHeader(status: status, warn: warn, info: info)

                if let message {
                    RelaySettingsCard {
                        HStack(alignment: .center, spacing: 12) {
                            if isWorking {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(theme.accent)
                            } else {
                                Image(systemName: warn ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(warn ? theme.statusWarning : theme.foregroundMuted)
                            }
                            Text(message)
                                .font(RelayTheme.uiFont(14.5))
                                .foregroundStyle(theme.foregroundMuted)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                    }
                }

                if showsRetry {
                    RelayButton("Try again", variant: .secondary, size: .regular, systemImage: "arrow.clockwise", isFullWidth: true) {
                        Task { await model.refresh(client: client) }
                    }
                }

                if let notice = powerModel.notice {
                    Text(notice)
                        .font(RelayTheme.subheadlineFont)
                        .foregroundStyle(theme.statusDanger)
                        .padding(.horizontal, RelaySpace.xs)
                }
            }
            .padding(.horizontal, RelaySpace.lg)
            .padding(.top, RelaySpace.md)
            .padding(.bottom, RelaySpace.xxxl)
        }
    }

    /// The machine as one card: a tile, its name, its state in words, and —
    /// where this phone can control it — the power switch and size.
    private func statusHeader(
        status: String,
        warn: Bool,
        name: String? = nil,
        uptime: String? = nil,
        updated: String? = nil,
        info: String
    ) -> some View {
        RelaySettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(theme.accent.opacity(0.14))
                            .frame(width: 40, height: 40)
                            .overlay {
                                Circle()
                                    .strokeBorder(theme.accent.opacity(0.28), lineWidth: 0.65)
                            }
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(alignment: .center, spacing: 6) {
                            Text(name ?? machineName)
                                .font(RelayTheme.uiFont(17, weight: .semibold))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            RelayInfoButton(title: "Usage", message: info)
                        }
                        HStack(spacing: 5) {
                            Text(status)
                                .foregroundStyle(warn ? theme.statusWarning : theme.foregroundMuted)
                            if let uptime {
                                Text("· up \(uptime)")
                                    .foregroundStyle(theme.foregroundMuted)
                            }
                            if let updated {
                                Text("· \(updated)")
                                    .foregroundStyle(theme.foregroundExtraMuted)
                                    .monospacedDigit()
                            }
                        }
                        .font(RelayTheme.footnoteFont)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)

                if canControlPower {
                    RelaySettingsDivider()
                    powerSwitch(showsLabel: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    if let instanceType = powerModel.instanceType {
                        instanceRow(instanceType)
                            .padding(.horizontal, 16)
                    }
                }
            }
        }
    }

    private func attention(_ stats: RelayMachineStats) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.statusWarning)
                RelayCapsLabel(text: "Needs attention", color: theme.statusWarning, size: 11)
            }
            ForEach(stats.firingAlerts) { alert in
                Text(alert.firingCopy)
                    .font(RelayTheme.uiFont(14.5, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(theme.statusWarningTint, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.statusWarning.opacity(0.28), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
    }

    private func isFiring(_ stats: RelayMachineStats, _ kind: RelayMachineStats.Alert.Kind) -> Bool {
        stats.alerts.contains { $0.kind == kind && $0.state == .firing }
    }

    private var canControlPower: Bool { identityStore?.wakeCredential() != nil }

    /// Usage can fail because the machine is stopped or because it is simply
    /// unreachable, and only the power read tells us which. Say nothing until
    /// that read lands.
    private var unreachableStatusLabel: String {
        guard !isPowerStatePending else { return "Checking" }
        return powerModel.status == .off ? "Off" : "Unreachable"
    }

    private var isPowerStatePending: Bool {
        canControlPower && !powerModel.status.isResolved
    }

    /// EC2 says stopped and the stream has gone with it: the graphs on screen
    /// are the machine's last minutes, not its present.
    private var isKnownStopped: Bool {
        canControlPower && powerModel.status == .off && model.errorMessage != nil
    }

    private func waitForMachine() async {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            await model.refresh(client: client)
            if model.stats != nil { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    static let usageInfo =
        "Numbers stay on this computer. Relay notifies your phone when something stays high or the machine goes quiet, and only if this machine is connected to your account."

    static let powerInfo =
        "Start and stop use a wake token this phone received when it paired. No Relay account. Jobs and files still go only to this machine."

    static let unsupportedInfo =
        "This machine's Relay service is too old to report usage. Update relayd on that computer, then open Usage again."
}

// MARK: - btop-style primitives

/// A hairline box with its title set into the top border — btop's panel
/// frame, drawn in Relay's tokens. The superscript number is the panel's
/// index, as in btop's hotkeys.
struct RelayMonitorBox<Content: View>: View {
    let number: Int
    let title: String
    var systemImage: String? = nil
    var trailing: String? = nil
    var spacing: CGFloat = 10
    var horizontalPadding: CGFloat = 14
    @ViewBuilder let content: Content

    @Environment(\.relayTheme) private var theme

    var body: some View {
        RelaySettingsCard {
            VStack(alignment: .leading, spacing: RelaySpace.md) {
                HStack(alignment: .center, spacing: 8) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                    Text(title)
                        .font(RelayTheme.sectionFont)
                        .foregroundStyle(theme.foregroundMuted)
                    Spacer(minLength: 10)
                    if let trailing {
                        Text(trailing)
                            .font(RelayTheme.footnoteFont)
                            .foregroundStyle(theme.foregroundExtraMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                VStack(alignment: .leading, spacing: spacing) { content }
                    .font(RelayTheme.subheadlineFont)
                    .monospacedDigit()
            }
            .padding(.vertical, RelaySpace.lg)
            .padding(.horizontal, max(horizontalPadding, RelaySpace.md))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// btop's braille graph as a dot matrix: every column is one sample, newest
/// at the right, each `row` four dots tall. Drawn in a Canvas rather than
/// braille glyphs so width and spacing never depend on font fallback.
struct RelayDotGraph: View {
    enum Fill {
        case height(RelayHeat.Ramp)
        case solid(Color)
    }

    let values: [Double]
    let maximum: Double
    let rows: Int
    var inverted = false
    let fill: Fill

    private static let pitch: CGFloat = 3.5
    private static let dot: CGFloat = 2.2

    var body: some View {
        Canvas { context, size in
            let pitch = Self.pitch
            let inset = (pitch - Self.dot) / 2
            let columns = max(1, Int(size.width / pitch))
            let levels = rows * 4
            let visible = Array(values.suffix(columns))
            let firstColumn = columns - visible.count
            let heights = visible.map { value -> Int in
                guard maximum > 0, value.isFinite, value > 0 else { return 0 }
                return min(levels, max(1, Int((value / maximum * Double(levels)).rounded())))
            }
            for level in 0..<levels {
                var path = Path()
                for (index, height) in heights.enumerated() where level < height {
                    let x = size.width - CGFloat(columns - (firstColumn + index)) * pitch + inset
                    let y = inverted
                        ? CGFloat(level) * pitch + inset
                        : size.height - CGFloat(level + 1) * pitch + inset
                    path.addEllipse(in: CGRect(x: x, y: y, width: Self.dot, height: Self.dot))
                }
                guard !path.isEmpty else { continue }
                let color: Color
                switch fill {
                case .height(let ramp): color = ramp.color(at: (Double(level) + 0.5) / Double(levels))
                case .solid(let solid): color = solid
                }
                context.fill(path, with: .color(color))
            }
        }
        .frame(height: CGFloat(rows * 4) * Self.pitch)
        .accessibilityHidden(true)
    }
}

/// btop's segmented meter. Filled segments take the heat color of their own
/// position, so a bar reddens only as it reaches the top of its range.
struct RelayMeter: View {
    let percent: Double?
    var segments = 24
    var flat: Color? = nil

    @Environment(\.relayTheme) private var theme

    var body: some View {
        let ramp = RelayHeat.load(isDark: theme.isDark)
        let unfilled = theme.foreground.opacity(theme.isDark ? 0.09 : 0.12)
        Canvas { context, size in
            let gap: CGFloat = 2
            let count = max(segments, 1)
            let width = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
            let value = max(0, min(100, percent ?? 0))
            var filled = Int((value / 100 * Double(count)).rounded())
            if value > 0, filled < 1 { filled = 1 }
            for index in 0..<count {
                let rect = CGRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: size.height)
                let color = index < filled
                    ? (flat ?? ramp.color(at: Double(index) / Double(max(count - 1, 1))))
                    : unfilled
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
            }
        }
        .frame(height: 9)
        .accessibilityHidden(true)
    }
}

/// Editorial Ember's answer to btop's green→red: muted neutral at rest, ochre,
/// then terracotta, then crimson only when a resource is genuinely saturated.
enum RelayHeat {
    struct Ramp {
        let stops: [(position: Double, rgb: UInt32)]

        func color(at t: Double) -> Color {
            let t = max(0, min(1, t.isFinite ? t : 0))
            guard var lower = stops.first else { return .primary }
            for upper in stops.dropFirst() {
                if t <= upper.position {
                    let span = upper.position - lower.position
                    let f = span > 0 ? (t - lower.position) / span : 0
                    return Self.mix(lower.rgb, upper.rgb, f)
                }
                lower = upper
            }
            return Self.mix(lower.rgb, lower.rgb, 0)
        }

        private static func mix(_ a: UInt32, _ b: UInt32, _ f: Double) -> Color {
            func channel(_ value: UInt32, _ shift: UInt32) -> Double { Double((value >> shift) & 0xFF) / 255 }
            return Color(
                red: channel(a, 16) + (channel(b, 16) - channel(a, 16)) * f,
                green: channel(a, 8) + (channel(b, 8) - channel(a, 8)) * f,
                blue: channel(a, 0) + (channel(b, 0) - channel(a, 0)) * f
            )
        }
    }

    static let load = Ramp(stops: [(0, 0x9C968B), (0.4, 0xE0B25C), (0.7, 0xD4804A), (1, 0xD9574B)])
    static let inbound = Ramp(stops: [(0, 0x8A6A4E), (1, 0xE8965C)])
    static let outbound = Ramp(stops: [(0, 0x7D776E), (1, 0xEDE8DF)])

    static let loadLight = Ramp(stops: [(0, 0x7A746A), (0.4, 0xB8821E), (0.7, 0xC45D35), (1, 0xB83A30)])
    static let inboundLight = Ramp(stops: [(0, 0x7B5A3C), (1, 0xC86443)])
    static let outboundLight = Ramp(stops: [(0, 0x8C857A), (1, 0x2E2C28)])

    static func load(isDark: Bool) -> Ramp { isDark ? load : loadLight }
    static func inbound(isDark: Bool) -> Ramp { isDark ? inbound : inboundLight }
    static func outbound(isDark: Bool) -> Ramp { isDark ? outbound : outboundLight }
}
