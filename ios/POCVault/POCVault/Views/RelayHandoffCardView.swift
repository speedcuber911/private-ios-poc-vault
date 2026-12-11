import SwiftUI

/// A session handed over from a Mac, waiting to be picked up here.
///
/// A quiet session summary with one clear continuation action.
struct RelayHandoffCardView: View {
    let card: RelayHandoffCard
    let manifest: RelayHandoffManifest?
    let isContinuing: Bool
    let onContinue: () -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        RelaySettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                header

                Text(card.title)
                    .font(RelayTheme.editorialSerif(20, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .fixedSize(horizontal: false, vertical: true)

                Text(sourceSummary)
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .lineLimit(2)

                if let diffstat = manifest?.diffstat {
                    Text(diffstat)
                        .font(RelayTheme.monoFont(11.5))
                        .foregroundStyle(theme.foregroundMuted)
                }

                if let excerpt = manifest?.excerpt {
                    Text(excerpt)
                        .font(RelayTheme.uiFont(13.5, weight: .regular))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }

                failureNotice

                if card.isActionable {
                    RelayButton(continueTitle, variant: .primary, size: .regular, isFullWidth: true, isLoading: isContinuing) {
                        onContinue()
                    }
                    .padding(.top, 4)
                    .accessibilityIdentifier("relay-handoff-continue")
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(sessionProvider.relayPresentation.title) handoff, \(card.statusLabel)")
    }

    private var header: some View {
        HStack(spacing: 8) {
            RelayProviderBadge(provider: sessionProvider, style: .capsule, size: 9)
            Spacer(minLength: 6)
            Text(card.statusLabel)
                .font(RelayTheme.uiFont(11, weight: .semibold))
                .foregroundStyle(statusColor)
        }
    }

    /// A failure is never silent: the sentence, the remedy, and the node's own
    /// reason token so nothing is hidden behind the translation.
    @ViewBuilder private var failureNotice: some View {
        if let summary = card.failureSummary {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary)
                    .font(RelayTheme.uiFont(13))
                    .foregroundStyle(theme.statusDanger)
                    .fixedSize(horizontal: false, vertical: true)
                if let advice = card.failureAdvice {
                    Text(advice)
                        .font(RelayTheme.uiFont(12))
                        .foregroundStyle(theme.foregroundMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let reason = card.error {
                    Text(reason)
                        .font(AppTheme.monoFont(size: 10))
                        .foregroundStyle(theme.foregroundExtraMuted)
                }
            }
            .padding(.top, 2)
        }
    }

    /// A handoff that has already been continued keeps its Continue action —
    /// the node allows another run once the last job ends — but says so, rather
    /// than pretending this is the first pickup.
    private var continueTitle: String {
        if isContinuing { return "Starting \(sessionProvider.relayPresentation.title)" }
        return card.lastJobID == nil
            ? "Continue with \(sessionProvider.relayPresentation.title)"
            : "Continue again with \(sessionProvider.relayPresentation.title)"
    }

    /// Repository, source computer, and freshness are the useful parts of a
    /// handoff. The opaque transport branch deliberately never reaches the UI.
    private var sourceSummary: String {
        var parts = [card.subtitle]
        if let machine = manifest?.machine {
            parts.append("from \(machine)")
        }
        if let date = card.updatedAt ?? card.createdAt {
            parts.append(RelayRelativeTime.string(for: date))
        }
        return parts.joined(separator: " · ")
    }

    /// The harness the laptop session belonged to, from the manifest; the
    /// runner provider is the fallback before the manifest has loaded.
    private var sessionProvider: CodexProvider {
        if let harness = manifest?.harness {
            return CodexProvider(rawProvider: harness)
        }
        return card.provider ?? .codex
    }

    private var statusColor: Color {
        switch card.state {
        case .failed:
            return theme.statusDanger
        case .importing:
            return theme.statusWarning
        // The palette has no success color on purpose: a finished state is cream.
        case .ready, .unknown:
            return AppTheme.textSecondary
        }
    }
}

/// One session still living on the user's Mac. Not resumable from here — the
/// index is metadata only — so the row offers the honest affordance: start
/// fresh on the sandbox, and the section says what to run over there.
struct RelayMacSessionRow: View {
    let session: RelayMacSession
    let onStartFresh: () -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Button(action: onStartFresh) {
            HStack(spacing: 12) {
                RelayProviderMark(provider: provider, size: 16)
                    .frame(width: 34, height: 34)
                    .background(theme.surface2, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(theme.border.opacity(0.75), lineWidth: 0.65)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.displayTitle)
                        .font(RelayTheme.uiFont(14.5, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        RelayProviderBadge(provider: provider, style: .plain, size: 8)
                        Text(metadata)
                            .font(RelayTheme.monoFont(11))
                            .foregroundStyle(theme.foregroundExtraMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                Text("Start \(provider.relayPresentation.title)")
                    .font(RelayTheme.uiFont(12.5, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Start a new \(provider.relayPresentation.title) session from \(session.displayTitle)")
    }

    private var provider: CodexProvider { CodexProvider(rawProvider: session.harness) }

    private var metadata: String {
        guard let date = session.lastActiveDate else { return session.repo }
        let age = RelayRelativeTime.string(for: date)
        return session.repo.isEmpty ? age : "\(session.repo) · \(age)"
    }
}


