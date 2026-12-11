import SwiftUI

/// The first thing a new install shows: three cards explaining what Relay is,
/// ending in the single action there is — connect a machine you own.
///
/// There is no account step and no trial fork. Relay hands out no machines, so
/// the only question is which of yours to point the phone at.
struct RelayOnboardingView: View {
    @ObservedObject var accountStore: RelayAccountStore
    @ObservedObject var nodeStore: RelayNodeStore
    @ObservedObject var identityStore: ClientIdentityStore
    let authClient: RelayAuthClient

    @Environment(\.relayTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var showingPairing = false

    private let pages = [
        OnboardingPage(
            kicker: "DIRECT CONTROL",
            icon: "rectangle.connected.to.line.below",
            title: "Your machine,\nfrom your phone",
            detail: "Start and continue Codex, Claude Code, Antigravity or Kimi work on hardware you already own, without keeping a laptop open."
        ),
        OnboardingPage(
            kicker: "END-TO-END PINNED",
            icon: "lock.shield",
            title: "Nothing in\nthe middle",
            detail: "Your phone talks straight to your machine over TLS verified against the CA in your pairing code. Your files and sessions never pass through Relay."
        ),
        OnboardingPage(
            kicker: "PAIR IN SECONDS",
            icon: "qrcode.viewfinder",
            title: "One command\nto connect",
            detail: "Install relayd on your computer or server and run `relayd pair`. Scan the QR code it prints and you're working. An account is completely optional."
        )
    ]

    var body: some View {
        ZStack {
            theme.surface0.ignoresSafeArea()

            // Luminous warm atmospheric ember behind the sculptural hero stage
            RadialGradient(
                colors: [
                    theme.accent.opacity(theme.isDark ? 0.14 : 0.085),
                    theme.accent.opacity(theme.isDark ? 0.04 : 0.02),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.34),
                startRadius: 12,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack(alignment: .center) {
                    HStack(spacing: 9) {
                        RelaySparkEmblem(size: 24, color: theme.accent)
                        Text("Relay")
                            .font(RelayTheme.editorialSerif(26, weight: .medium))
                            .foregroundStyle(theme.foreground)
                    }
                    Spacer()
                    if page < pages.count - 1 {
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                                page = pages.count - 1
                            }
                        } label: {
                            Text("Skip")
                                .font(RelayTheme.uiFont(14.5, weight: .medium))
                                .foregroundStyle(theme.foregroundMuted)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .relayFloatingChrome(in: Capsule(), fillOpacity: 0.88, shadowRadius: 6)
                                .frame(minHeight: RelayHitTarget.minimum)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("relay-onboarding-skip")
                    }
                }
                .frame(height: 48)
                .padding(.horizontal, 22)
                .padding(.top, 10)

                GeometryReader { stageProxy in
                    let isCompactHeight = stageProxy.size.height < 460
                    let outerRingSize: CGFloat = isCompactHeight ? 98 : 126
                    let innerMedallionSize: CGFloat = isCompactHeight ? 78 : 98
                    let glyphSize: CGFloat = isCompactHeight ? 32 : 40

                    TabView(selection: $page) {
                        ForEach(Array(pages.enumerated()), id: \.offset) { index, item in
                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(spacing: isCompactHeight ? 18 : 28) {
                                    // Sculptural Liquid Glass hero medallion
                                    ZStack {
                                        Circle()
                                            .strokeBorder(
                                                LinearGradient(
                                                    colors: [theme.accent.opacity(0.26), theme.accent.opacity(0.03)],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                ),
                                                lineWidth: 1
                                            )
                                            .frame(width: outerRingSize, height: outerRingSize)

                                        ZStack {
                                            Circle()
                                                .fill(
                                                    RadialGradient(
                                                        colors: [theme.accent.opacity(theme.isDark ? 0.18 : 0.10), theme.surface1],
                                                        center: .center,
                                                        startRadius: 4,
                                                        endRadius: innerMedallionSize * 0.58
                                                    )
                                                )

                                            Image(systemName: item.icon)
                                                .font(.system(size: glyphSize, weight: .light))
                                                .foregroundStyle(theme.accent)
                                                .symbolEffect(.bounce, value: page == index)
                                        }
                                        .frame(width: innerMedallionSize, height: innerMedallionSize)
                                        .relayFloatingChrome(in: Circle(), fillOpacity: 0.90, shadowRadius: 16, interactive: false)
                                    }

                                    VStack(spacing: isCompactHeight ? 10 : 12) {
                                        Text(item.kicker)
                                            .font(RelayTheme.uiFont(11.5, weight: .semibold))
                                            .monospacedDigit()
                                            .tracking(1.4)
                                            .foregroundStyle(theme.accent)

                                        Text(item.title)
                                            .font(RelayTheme.editorialSerif(isCompactHeight ? 28 : 34, weight: .regular))
                                            .tracking(-0.45)
                                            .foregroundStyle(theme.foreground)
                                            .multilineTextAlignment(.center)
                                            .lineSpacing(2.5)
                                            .minimumScaleFactor(0.85)
                                            .fixedSize(horizontal: false, vertical: true)

                                        Text(relayInlineMarkdown: item.detail)
                                            .font(RelayTheme.uiFont(isCompactHeight ? 15 : 16, weight: .regular))
                                            .foregroundStyle(theme.foregroundMuted)
                                            .multilineTextAlignment(.center)
                                            .lineSpacing(4)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: 330)
                                            .padding(.top, 2)
                                    }
                                    .padding(.horizontal, 24)
                                }
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, minHeight: stageProxy.size.height, alignment: .center)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .sensoryFeedback(.selection, trigger: page)
                }

                VStack(spacing: 22) {
                    // Precision step progress track
                    HStack(spacing: 7) {
                        ForEach(pages.indices, id: \.self) { index in
                            Capsule()
                                .fill(index == page ? theme.accent : theme.foreground.opacity(0.18))
                                .frame(width: index == page ? 26 : 7, height: 5)
                        }
                    }
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82), value: page)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Step \(page + 1) of \(pages.count)")

                    RelayButton(
                        page == pages.count - 1 ? "Connect your machine" : "Continue",
                        variant: .primary,
                        size: .regular,
                        systemImage: page == pages.count - 1 ? "qrcode.viewfinder" : nil,
                        isFullWidth: true
                    ) {
                        if page == pages.count - 1 {
                            showingPairing = true
                        } else {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                                page += 1
                            }
                        }
                    }
                    .accessibilityIdentifier("relay-onboarding-continue")
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 26)
            }
        }
        .fullScreenCover(isPresented: $showingPairing) {
            NodePairingView(
                identityStore: identityStore,
                nodeStore: nodeStore,
                accountStore: accountStore,
                authClient: authClient,
                onDismiss: { showingPairing = false }
            )
            .environment(\.relayTheme, theme)
        }
        .preferredColorScheme(theme.colorScheme)
    }

    private struct OnboardingPage {
        let kicker: String
        let icon: String
        let title: String
        let detail: String
    }
}
