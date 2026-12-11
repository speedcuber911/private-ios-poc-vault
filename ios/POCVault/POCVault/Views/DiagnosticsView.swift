import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var identityStore: ClientIdentityStore
    @ObservedObject var nodeStore: RelayNodeStore
    var showsNavigationChrome = true

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var checks: [DiagnosticCheck] = []

    var body: some View {
        Group {
            if showsNavigationChrome {
                contentBody
                    .relaySheetChrome(detents: [.medium, .large])
            } else {
                contentBody
                    .background(theme.surface0.ignoresSafeArea())
                    .preferredColorScheme(theme.colorScheme)
            }
        }
    }

    private var contentBody: some View {
        VStack(spacing: 0) {
            if showsNavigationChrome {
                RelaySheetHeader(
                    "Diagnostics",
                    subtitle: AppConfiguration.runtimeMode,
                    onClose: { dismiss() }
                ) {
                    Button {
                        refreshChecks()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.88))
                            .frame(width: 38, height: 38)
                            .relayFloatingChrome(in: Circle(), fillOpacity: 0.92, shadowRadius: 8)
                            .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh diagnostics")
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !showsNavigationChrome {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Health")
                                .font(RelayTheme.editorialSerif(24, weight: .medium))
                                .foregroundStyle(theme.foreground)
                            Text(AppConfiguration.runtimeMode)
                                .font(RelayTheme.footnoteFont)
                                .foregroundStyle(theme.foregroundMuted)
                        }
                        .padding(.horizontal, 6)
                    }

                    RelaySettingsSection("Checks", flush: true) {
                        RelaySettingsCard {
                            ForEach(Array(checks.enumerated()), id: \.element.id) { index, check in
                                if index > 0 {
                                    RelaySettingsDivider().padding(.leading, 66)
                                }
                                DiagnosticRow(check: check)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, showsNavigationChrome ? 28 : 110)
            }
            .scrollBounceBehavior(.basedOnSize)
            .refreshable {
                refreshChecks()
            }
            .onAppear(perform: refreshChecks)
        }
    }

    private func refreshChecks() {
        let node = nodeStore.pairedNode
        let isPersonalInstall = node == nil && AppConfiguration.hasConfiguredPersonalInstall
        let host = identityStore.pinnedHost ?? node?.host
        let hasPinnedCA = identityStore.pinnedCACertificate != nil
        let hasDeviceToken = host.flatMap { identityStore.deviceToken(for: $0) } != nil
        let linkReady = hasPinnedCA && hasDeviceToken
        let cloudConnected = node?.registeredAccountID != nil

        let machineDetail = node?.nodeName ?? (isPersonalInstall ? "Linked computer" : "No machine paired")
        let addressDetail = node?.apiBaseURL.absoluteString
            ?? (isPersonalInstall ? AppConfiguration.codexBaseURL.absoluteString : "No address")
        let linkDetail: String
        if linkReady {
            linkDetail = "Pinned CA, device token"
        } else if AppConfiguration.isSimulatorFixtureRun {
            linkDetail = "Simulator fixture (local HTTP)"
        } else if isPersonalInstall {
            linkDetail = "Configured via support settings"
        } else {
            linkDetail = "Pairing material missing"
        }

        checks = [
            DiagnosticCheck(
                title: "Runtime",
                detail: AppConfiguration.runtimeMode,
                isPassing: true
            ),
            DiagnosticCheck(
                title: "Machine",
                detail: machineDetail,
                isPassing: nodeStore.hasMachine
            ),
            DiagnosticCheck(
                title: "Address",
                detail: addressDetail,
                isPassing: node != nil || isPersonalInstall
            ),
            DiagnosticCheck(
                title: "Link",
                detail: linkDetail,
                isPassing: linkReady || isPersonalInstall
            ),
            DiagnosticCheck(
                title: "Relay cloud",
                detail: cloudConnected ? "Connected" : "Not connected — optional",
                isPassing: true
            )
        ]
    }
}

private struct DiagnosticCheck: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let isPassing: Bool
}

private struct DiagnosticRow: View {
    let check: DiagnosticCheck
    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle()
                    .fill(check.isPassing ? theme.statusSuccessTint : theme.statusDangerTint)
                    .frame(width: 36, height: 36)
                Image(systemName: check.isPassing ? "checkmark" : "exclamationmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(check.isPassing ? theme.statusSuccess : theme.statusDanger)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(check.title)
                    .font(RelayTheme.uiFont(16, weight: .medium))
                    .foregroundStyle(theme.foreground)
                Text(check.detail)
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            RelayStatusBadge(
                check.isPassing ? "OK" : "Check",
                bucket: check.isPassing ? .done : .error,
                compact: true
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
    }
}
