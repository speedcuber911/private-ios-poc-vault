import SwiftUI
import UIKit

/// In-app QR scanner for CLI device-code linking, with always-visible manual entry.
struct CLILinkScannerView: View {
    @StateObject private var model: CLILinkFlowModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var cameraDenied = false

    init(authClient: RelayAuthClient, bearerToken: String) {
        _model = StateObject(wrappedValue: CLILinkFlowModel(authClient: authClient, bearerToken: bearerToken))
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(scannerTitle, onClose: { dismiss() })
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .relaySheetChrome(detents: [.large])
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .scanning:
            scanningBody
        case .inspecting:
            statusBody(title: "Checking code", detail: "Looking up the computer that requested this link…")
        case .confirm(let machineName, let platform, let client):
            confirmBody(machineName: machineName, platform: platform, client: client)
        case .approving:
            statusBody(title: approvingTitle, detail: approvingDetail)
        case .approved(let machineName, let client):
            approvedBody(machineName: machineName, client: client)
        case .failed(let reason):
            failedBody(reason: reason)
        }
    }

    private var scanningBody: some View {
        ScrollView {
            VStack(spacing: 16) {
                #if !targetEnvironment(simulator)
                ZStack {
                    RelayQRCameraPreview(onCode: { code in
                        Task { await model.submitScannedPayload(code) }
                    }, onDenied: { cameraDenied = true })
                    .frame(maxWidth: .infinity)
                    .frame(height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

                    if cameraDenied {
                        cameraDeniedOverlay
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                #else
                cameraDeniedOverlay
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                #endif

                VStack(alignment: .leading, spacing: 10) {
                    Text("Or type the code")
                        .font(RelayTheme.sectionFont)
                        .foregroundStyle(theme.foregroundMuted)
                        .padding(.horizontal, 4)
                    RelaySettingsCard {
                        TextField("ABCD-EFGH", text: $model.manualCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.continue)
                            .onSubmit {
                                guard !model.manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                                Task { await model.submitManualCode() }
                            }
                            .font(RelayTheme.monoFont(18, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                    }
                    RelayButton(
                        "Continue",
                        variant: .primary,
                        isFullWidth: true,
                        isDisabled: model.manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        Task { await model.submitManualCode() }
                    }
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
    }

    private var cameraDeniedOverlay: some View {
        RelaySettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(theme.accent)
                Text("Camera unavailable")
                    .font(RelayTheme.uiFont(17, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                Text("Relay uses the camera to scan the code shown by the relay CLI. You can still type the code below.")
                    .font(RelayTheme.uiFont(14.5))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: url)
                        .font(RelayTheme.uiFont(15, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(18)
        }
    }

    private func confirmBody(machineName: String?, platform: String?, client: DeviceCodeClient) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(machineName?.isEmpty == false ? machineName! : (client == .web ? "This browser" : "Unknown computer"))
                .font(RelayTheme.editorialSerif(30, weight: .medium))
                .foregroundStyle(theme.foreground)
            Text(platformLabel(platform))
                .font(RelayTheme.uiFont(15))
                .foregroundStyle(theme.foregroundMuted)
            Text(relayInlineMarkdown: client == .web
                 ? "Only continue if you just tapped Sign in with iPhone in this browser."
                 : "Only continue if you just ran `relay login` on this computer.")
                .font(RelayTheme.uiFont(15.5))
                .foregroundStyle(theme.foreground)
                .lineSpacing(3.5)
            Spacer(minLength: 12)
            RelayButton(client == .web ? "Sign in this browser" : "Link computer", variant: .primary, isFullWidth: true) {
                Task { await model.confirmLink() }
            }
            RelayButton("Cancel", variant: .secondary, isFullWidth: true) {
                model.cancelConfirm()
            }
        }
        .padding(24)
    }

    private func statusBody(title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            ProgressView().tint(theme.accent)
            Text(title)
                .font(RelayTheme.editorialSerif(24, weight: .medium))
                .foregroundStyle(theme.foreground)
            Text(detail)
                .font(RelayTheme.uiFont(15))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func approvedBody(machineName: String?, client: DeviceCodeClient) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(theme.accent)
            Text(client == .web ? "Signed in" : "Link approved")
                .font(RelayTheme.editorialSerif(30, weight: .medium))
                .foregroundStyle(theme.foreground)
            Text(relayInlineMarkdown: approvalDetail(machineName, client: client))
                .font(RelayTheme.uiFont(15))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            RelayButton("Done", variant: .primary, isFullWidth: true) { dismiss() }
        }
        .padding(24)
    }

    private func approvalDetail(_ machineName: String?, client: DeviceCodeClient) -> String {
        if client == .web {
            return "This browser is signed in."
        }
        let computer = machineName?.isEmpty == false ? machineName! : "the computer"
        return "Finish `relay login` on \(computer). Account & Settings will show Connected after it receives access."
    }

    private var scannerTitle: String {
        if case .confirm(_, _, .cli) = model.step { return "Link a computer" }
        if case .approved(_, .cli) = model.step { return "Link a computer" }
        if model.step == .approving && model.pendingClient == .cli { return "Link a computer" }
        return "Approve a sign-in"
    }

    private var approvingTitle: String {
        model.pendingClient == .web ? "Signing in" : "Linking"
    }

    private var approvingDetail: String {
        model.pendingClient == .web ? "Signing this browser in…" : "Approving this computer…"
    }

    private func failedBody(reason: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(theme.statusWarning)
            Text("Couldn't link")
                .font(RelayTheme.editorialSerif(28, weight: .medium))
                .foregroundStyle(theme.foreground)
            Text(reason)
                .font(RelayTheme.uiFont(15))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            RelayButton("Try again", variant: .primary, isFullWidth: true) {
                model.resetToScanning()
            }
        }
        .padding(24)
    }

    private func platformLabel(_ platform: String?) -> String {
        switch platform {
        case "macos": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        case "web": return "Web"
        case "other": return "Other platform"
        case .some(let value) where !value.isEmpty: return value
        default: return "Platform unknown"
        }
    }
}
