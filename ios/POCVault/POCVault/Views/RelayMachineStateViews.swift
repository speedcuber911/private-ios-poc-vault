import SwiftUI

/// A paired machine's name for sentences, with "Your machine" standing in when
/// the app has no name for it (a personal install configured by file).
enum RelayMachineLabel {
    static let fallback = "Your machine"

    /// The name where it does not start the sentence.
    static func inSentence(_ name: String) -> String {
        name == fallback ? "your machine" : name
    }
}

/// What a screen that needs the machine shows while EC2 says it is not
/// serving: off, on its way up, or on its way down. It reads the app's one
/// power model, so every tab agrees with Settings about whether the machine
/// is on, and offers the one useful action, Start, where the user already is.
struct RelayMachineDownView: View {
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String
    /// What the screen would show once the machine is up, in the user's
    /// words: "your chats", "this folder".
    let purpose: String

    @Environment(\.relayTheme) private var theme

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(theme.surface2)
                    .frame(width: 60, height: 60)
                    .overlay {
                        Circle()
                            .strokeBorder(theme.border.opacity(0.8), lineWidth: 0.65)
                    }
                Image(systemName: powerModel.status == .off ? "power" : "bolt.horizontal.circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(powerModel.status == .off ? theme.accent : theme.statusWarning)
            }
            .padding(.bottom, 4)

            Text(title)
                .font(RelayTheme.editorialSerif(28, weight: .medium))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(RelayTheme.uiFont(15, weight: .regular))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if powerModel.status == .off {
                RelayButton("Start machine", variant: .primary, size: .regular, systemImage: "power") {
                    Task { await powerModel.start() }
                }
                .padding(.top, 8)
                .accessibilityIdentifier("relay-machine-start")
            } else {
                ProgressView()
                    .tint(theme.accent)
                    .padding(.top, 8)
            }
            if let notice = powerModel.notice {
                Text(notice)
                    .font(RelayTheme.uiFont(13.5, weight: .regular))
                    .foregroundStyle(theme.statusDanger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-machine-down")
    }

    private var title: String {
        switch powerModel.status {
        case .starting: return "Starting \(RelayMachineLabel.inSentence(machineName))"
        case .stopping: return "\(machineName) is stopping"
        default: return "\(machineName) is off"
        }
    }

    private var detail: String {
        switch powerModel.status {
        case .starting:
            return "This usually takes under a minute. \(purpose.prefix(1).uppercased() + purpose.dropFirst()) will appear once it is up."
        case .stopping:
            return "Start it again once it has stopped."
        default:
            if powerModel.autoStopEnabled == true {
                return "Start it to see \(purpose). It turns itself off again after an hour with nothing running."
            }
            return "Start it to see \(purpose)."
        }
    }
}

/// One line over content that is still worth reading while the machine is
/// down (the saved Chats list): what state it is in, and Start. Typographic,
/// never a dot (Editorial Ember rule 5).
struct RelayMachineDownBanner: View {
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String

    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "power")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.statusWarning)
                .frame(width: 28, height: 28)
                .background(theme.statusWarningTint, in: Circle())
            Text(label)
                .font(RelayTheme.uiFont(14, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if powerModel.status == .off {
                Button {
                    Task { await powerModel.start() }
                } label: {
                    Text("Start")
                        .font(RelayTheme.uiFont(13.5, weight: .semibold))
                        .foregroundStyle(theme.accentForeground)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(theme.accent, in: Capsule())
                        .frame(minWidth: RelayHitTarget.minimum, minHeight: RelayHitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("relay-machine-start")
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(theme.accent)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.border.opacity(0.75), lineWidth: 0.6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-machine-down-banner")
    }

    private var label: String {
        switch powerModel.status {
        case .starting: return "Starting \(RelayMachineLabel.inSentence(machineName))"
        case .stopping: return "\(machineName) is stopping"
        default: return "\(machineName) is off"
        }
    }
}

/// The composer's line while the machine is down. Sending still works: the
/// request starts the machine first, which the line says up front.
struct RelayComposerMachineState {
    let status: RelayMachinePowerModel.Status
    let machineName: String
    let onStart: () -> Void

    var message: String {
        switch status {
        case .starting: return "Starting \(RelayMachineLabel.inSentence(machineName))…"
        case .stopping: return "\(machineName) is stopping."
        default: return "\(machineName) is off. Start it, or send and Relay starts it first."
        }
    }
}

/// Under a run the provider refused for its sign-in (a revoked or expired
/// token): the next step is signing in again, so it is right there, in the
/// composer's readiness-line style.
struct RelaySignInAgainRow: View {
    let provider: CodexProvider
    let action: () -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.statusWarning)
            Text("\(provider.displayName) is signed out on this machine.")
                .font(RelayTheme.uiFont(13.5, weight: .medium))
                .foregroundStyle(theme.foregroundMuted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: action) {
                Text("Sign in")
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .foregroundStyle(theme.accentForeground)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(theme.accent, in: Capsule())
                    .frame(minWidth: RelayHitTarget.minimum, minHeight: RelayHitTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("relay-job-sign-in")
        }
        .accessibilityElement(children: .contain)
    }
}
