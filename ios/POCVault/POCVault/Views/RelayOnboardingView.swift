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

    @State private var page = 0
    @State private var showingPairing = false

    private let pages = [
        OnboardingPage(
            icon: "rectangle.connected.to.line.below",
            title: "Your machine, from your phone",
            detail: "Start and continue Codex, Claude Code, Antigravity or Kimi work on hardware you already own, without keeping a laptop open."
        ),
        OnboardingPage(
            icon: "lock.shield",
            title: "Nothing in the middle",
            detail: "The phone talks straight to your machine over a connection it verifies against the certificate authority in your pairing code. Your files and your agent sessions never pass through Relay."
        ),
        OnboardingPage(
            icon: "qrcode.viewfinder",
            title: "One command to connect",
            detail: "Install relayd on your computer or server and run `relayd pair`. Scan the code it prints and you're working. An account is optional — add one later for laptop handoff and notifications."
        )
    ]

    var body: some View {
        ZStack {
            AppTheme.canvasGradient.ignoresSafeArea()
            VStack(spacing: RelaySpace.lg) {
                HStack(alignment: .center) {
                    Text("Relay")
                        .font(RelayTheme.uiFont(20, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    if page < pages.count - 1 {
                        Button("Skip") {
                            withAnimation(.easeInOut) { page = pages.count - 1 }
                        }
                        .font(RelayTheme.uiFont(15, weight: .medium))
                        .foregroundStyle(AppTheme.textSecondary)
                        .frame(minWidth: RelayHitTarget.minimum, minHeight: RelayHitTarget.minimum)
                        .accessibilityIdentifier("relay-onboarding-skip")
                    }
                }
                .frame(height: RelayHitTarget.minimum)
                .padding(.horizontal, RelaySpace.xxl)
                .padding(.top, RelaySpace.sm)

                TabView(selection: $page) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { index, item in
                        VStack(spacing: RelaySpace.xl) {
                            Spacer()
                            Image(systemName: item.icon)
                                .font(.system(size: 30, weight: .regular))
                                .foregroundStyle(AppTheme.textPrimary)
                                .frame(width: 72, height: 72)
                                .background(
                                    RelayThemeRuntime.palette.surface1,
                                    in: RoundedRectangle(cornerRadius: RelayRadius.lg + 2, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: RelayRadius.lg + 2, style: .continuous)
                                        .strokeBorder(AppTheme.hairline, lineWidth: 1)
                                }
                            VStack(spacing: RelaySpace.md) {
                                Text(item.title)
                                    .font(RelayTheme.uiFont(26, weight: .semibold))
                                    .foregroundStyle(AppTheme.textPrimary)
                                    .multilineTextAlignment(.center)
                                Text(relayInlineMarkdown: item.detail)
                                    .font(RelayTheme.uiFont(16))
                                    .foregroundStyle(AppTheme.textSecondary)
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, RelaySpace.xxxl)
                            Spacer()
                        }
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                // Where you are in three steps, as a short progress track.
                HStack(spacing: 6) {
                    ForEach(pages.indices, id: \.self) { index in
                        Capsule()
                            .fill(index == page ? AppTheme.textPrimary : AppTheme.hairlineStrong)
                            .frame(width: index == page ? 20 : 8, height: 4)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: page)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Step \(page + 1) of \(pages.count)")

                Button {
                    if page == pages.count - 1 {
                        showingPairing = true
                    } else {
                        withAnimation(.easeInOut) { page += 1 }
                    }
                } label: {
                    Text(page == pages.count - 1 ? "Connect your machine" : "Continue")
                }
                .buttonStyle(RelayPrimaryButtonStyle())
                .padding(.horizontal, RelaySpace.xxl)
                .padding(.bottom, RelaySpace.xl)
                .accessibilityIdentifier("relay-onboarding-continue")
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
        }
        .preferredColorScheme(RelayThemeRuntime.palette.colorScheme)
    }

    private struct OnboardingPage {
        let icon: String
        let title: String
        let detail: String
    }
}
