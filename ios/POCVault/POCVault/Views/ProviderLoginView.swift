import SafariServices
import SwiftUI
import WebKit

/// Direct provider sign-in from this iPhone, with no laptop in the loop.
/// Presented as a sheet wherever a machine's coding agent needs connecting
/// (Account & Settings → Coding agents, and the composer's readiness notice).
///
/// Two completion shapes, both driven by `ProviderLoginFlowModel`:
/// - Codex: the sign-in page redirects to the CLI's localhost login server.
///   Nothing listens on this phone, so an in-app browser captures that
///   redirect and Relay replays it on the machine, where the server runs.
/// - Paste-back (Claude Code and the rest): the sign-in page opens by itself
///   in a real Safari view (Google sign-in and saved passwords work there,
///   which an embedded web view breaks); the provider's page shows a code
///   after sign-in, and one tap on the system Paste control hands it to the
///   CLI on the machine. Typing it in stays available as a fallback.
struct ProviderLoginView: View {
    @StateObject private var flow: ProviderLoginFlowModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    @State private var safariTarget: ProviderLoginBrowserTarget?
    @State private var callbackBrowserTarget: ProviderLoginBrowserTarget?
    @State private var didCopyCode = false
    @State private var didCopyError = false
    @State private var showsNoLinkHint = false
    @State private var showsManualEntry = false
    /// The sign-in page opened by itself once for this link; reopening is
    /// the user's call after that.
    @State private var autoOpenedURL: URL?
    /// When present, a sign-in that lost the machine checks its power and
    /// offers Start in place, instead of a Try again that cannot work.
    private let powerModel: RelayMachinePowerModel?
    private let machineName: String

    init(
        client: CodexClient,
        provider: CodexProvider,
        powerModel: RelayMachinePowerModel? = nil,
        machineName: String = RelayMachineLabel.fallback
    ) {
        _flow = StateObject(wrappedValue: ProviderLoginFlowModel(client: client, provider: provider))
        self.powerModel = powerModel
        self.machineName = machineName
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader("Connect \(flow.provider.displayName)") {
                RelayCloseButton(accessibilityLabel: doneButtonTitle, action: { finish() })
                    .accessibilityIdentifier("relay-provider-login-close")
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .relaySheetChrome(detents: [.large])
        .task { await flow.start() }
        .onChange(of: flow.step) { _, newStep in
            // The machine confirmed while the browser was up — bring the
            // native success state forward.
            if newStep == .succeeded || !isWorking(newStep) {
                callbackBrowserTarget = nil
                safariTarget = nil
            }
            openSignInPageOnceIfReady(newStep)
        }
        .sheet(item: $safariTarget) { target in
            ProviderLoginSafariView(url: target.url)
                .ignoresSafeArea()
                .preferredColorScheme(theme.colorScheme)
        }
        .fullScreenCover(item: $callbackBrowserTarget) { target in
            ProviderLoginCallbackBrowser(
                url: target.url,
                title: "\(flow.provider.displayName) sign-in",
                onLocalCallback: { url in
                    callbackBrowserTarget = nil
                    Task { await flow.deliverBrowserCallback(url) }
                },
                onCancel: { callbackBrowserTarget = nil }
            )
            .environment(\.relayTheme, theme)
        }
        .interactiveDismissDisabled(flow.step == .completing)
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
        case .idle, .starting:
            statusColumn(
                symbol: "bolt.horizontal.circle",
                title: "Starting sign-in on your machine",
                detail: "Relay is launching \(flow.provider.displayName)'s own sign-in there. Nothing is stored on this iPhone."
            )
        case .waitingForSignIn(let op):
            signInColumn(op: op)
        case .completing:
            statusColumn(
                symbol: "bolt.horizontal.circle",
                title: "Finishing sign-in",
                detail: "Your machine is completing the \(flow.provider.displayName) sign-in."
            )
        case .succeeded:
            successColumn
        case .failed(let message):
            failureColumn(message: message)
        }
    }

    private func signInColumn(op: RelayHarnessOp) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 22) {
                    Spacer(minLength: 12)

                    RelayProviderMark(provider: flow.provider, size: 40)

                    VStack(spacing: 10) {
                        Text("Sign in to \(flow.provider.displayName)")
                            .font(RelayTheme.editorialSerif(28, weight: .medium))
                            .foregroundStyle(theme.foreground)
                            .multilineTextAlignment(.center)
                        Text(signInDetail(op: op))
                            .font(RelayTheme.uiFont(14.5))
                            .foregroundStyle(theme.foregroundMuted)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let code = op.userCode {
                        Button {
                            UIPasteboard.general.string = code
                            didCopyCode = true
                        } label: {
                            RelaySettingsCard {
                                VStack(spacing: 6) {
                                    Text(code)
                                        .font(RelayTheme.monoFont(30, weight: .semibold))
                                        .tracking(2)
                                        .foregroundStyle(theme.isDark ? theme.accentBright : theme.accent)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                    Text(didCopyCode ? "Copied" : "Tap to copy, then enter it on the sign-in page")
                                        .font(RelayTheme.uiFont(12))
                                        .foregroundStyle(theme.foregroundMuted)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .padding(.horizontal, 12)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("relay-provider-login-code")
                    }

                    if op.verificationURL == nil {
                        VStack(spacing: 12) {
                            HStack(spacing: 10) {
                                ProgressView().tint(theme.accent)
                                Text(flow.progressDetail ?? "Waiting for the sign-in link from your machine…")
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(theme.foregroundMuted)
                            }

                            if let tail = flow.terminalTail {
                                // The machine's own words beat any guess: whatever the
                                // login command printed instead of a link is the
                                // diagnosis, so put it on the sheet.
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("From your machine:")
                                        .font(RelayTheme.uiFont(11, weight: .semibold))
                                        .foregroundStyle(theme.foregroundExtraMuted)
                                    Text(tail)
                                        .font(RelayTheme.monoFont(11.5))
                                        .foregroundStyle(theme.foregroundMuted)
                                        .lineLimit(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(12)
                                .background(theme.surface1, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(theme.border, lineWidth: 0.75)
                                }
                                .accessibilityIdentifier("relay-provider-login-terminal-tail")
                            } else if showsNoLinkHint, flow.isUsingTerminalEngine {
                                Text("The machine's terminal hasn't produced any output yet.")
                                    .font(RelayTheme.uiFont(12.5))
                                    .foregroundStyle(theme.statusWarning)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("relay-provider-login-no-output")
                            }

                            if showsNoLinkHint {
                                // The CLI started but never printed a link relayd could
                                // scrape — usually an outdated Relay build on the
                                // machine, or a login command that needs configuring
                                // there. The Terminal path works regardless.
                                Text(relayInlineMarkdown: "Still nothing? You can also open this folder's Terminal and run `\(flow.terminalLoginCommand)` — the link and code appear right there.")
                                    .font(RelayTheme.uiFont(12.5))
                                    .foregroundStyle(theme.statusWarning)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("relay-provider-login-stall-hint")
                            }
                        }
                        .task {
                            try? await Task.sleep(for: .seconds(20))
                            if !Task.isCancelled { showsNoLinkHint = true }
                        }
                    } else if flow.usesLocalCallback || op.userCode != nil {
                        RelayButton("Open sign-in page", variant: .primary, isFullWidth: true) {
                            openSignInPage(op: op)
                        }
                        .accessibilityIdentifier("relay-provider-login-open")
                    } else {
                        pasteBackControls(op: op)
                    }

                    Spacer(minLength: 16)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    /// Back from the sign-in page with the code copied: one tap on the system
    /// Paste control (no permission prompt, no typing) finishes the sign-in.
    private func pasteBackControls(op: RelayHarnessOp) -> some View {
        VStack(spacing: 14) {
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in await flow.submitPasted(strings) }
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(theme.accent)
            .accessibilityIdentifier("relay-provider-login-paste-button")

            if let pasteError = flow.pasteError {
                Text(pasteError)
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.statusDanger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("relay-provider-login-paste-error")
            }

            RelayButton("Open sign-in page again", variant: .outline, isFullWidth: true) {
                openSignInPage(op: op)
            }
            .accessibilityIdentifier("relay-provider-login-open")

            if showsManualEntry {
                VStack(spacing: 10) {
                    RelaySettingsCard {
                        TextField("Code from the sign-in page", text: $flow.pastedCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(RelayTheme.monoFont(15))
                            .foregroundStyle(theme.foreground)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .accessibilityIdentifier("relay-provider-login-paste")
                    }

                    RelayButton(
                        "Complete sign-in",
                        variant: .primary,
                        isFullWidth: true,
                        isDisabled: flow.pastedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        Task { await flow.submitPastedCode() }
                    }
                    .accessibilityIdentifier("relay-provider-login-complete")
                }
            } else {
                Button("Type the code instead") { showsManualEntry = true }
                    .font(RelayTheme.uiFont(13.5, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .buttonStyle(.plain)
                    .frame(minHeight: RelayHitTarget.minimum)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("relay-provider-login-type-instead")
            }
        }
    }

    private var successColumn: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(theme.accent)
            Text("\(flow.provider.displayName) is connected")
                .font(RelayTheme.editorialSerif(28, weight: .medium))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)
            Text("The session lives on your machine. You can start working from this iPhone right away.")
                .font(RelayTheme.uiFont(14.5))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            RelayButton("Done", variant: .primary, isFullWidth: true) { finish() }
                .padding(.top, 4)
                .accessibilityIdentifier("relay-provider-login-done")
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    @ViewBuilder
    private func failureColumn(message: String) -> some View {
        if flow.failedForConnectivity, let powerModel {
            ProviderLoginMachineAwareFailure(
                powerModel: powerModel,
                machineName: machineName,
                providerName: flow.provider.displayName,
                message: message,
                onRetry: { retry() },
                onDismiss: { finish() },
                plainFailure: { plainFailureColumn(message: message) }
            )
        } else {
            plainFailureColumn(message: message)
        }
    }

    private func retry() {
        didCopyError = false
        autoOpenedURL = nil
        Task { await flow.start() }
    }

    private func plainFailureColumn(message: String) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(theme.statusDanger)
                    Text(message)
                        .font(RelayTheme.uiFont(15))
                        .foregroundStyle(theme.foreground)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("relay-provider-login-error")
                    Button {
                        UIPasteboard.general.string = message
                        didCopyError = true
                    } label: {
                        Label(didCopyError ? "Copied" : "Copy error details", systemImage: "doc.on.doc")
                            .font(RelayTheme.uiFont(14, weight: .medium))
                            .frame(minHeight: RelayHitTarget.minimum)
                    }
                    .foregroundStyle(theme.accent)
                    .accessibilityIdentifier("relay-provider-login-copy-error")
                    RelayButton("Try again", variant: .primary, isFullWidth: true) {
                        retry()
                    }
                    RelayButton("Not now", variant: .outline, isFullWidth: true) { finish() }
                }
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func statusColumn(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(theme.accent)
            Text(title)
                .font(RelayTheme.editorialSerif(28, weight: .medium))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(RelayTheme.uiFont(14.5))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView().tint(theme.accent)
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private func signInDetail(op: RelayHarnessOp) -> String {
        if flow.usesLocalCallback {
            return "Sign in with your own \(flow.provider.displayName) account. When the page finishes, Relay hands the result to your machine automatically."
        }
        if op.userCode != nil {
            return "Open the sign-in page and enter the code below. Your machine confirms as soon as the provider approves it."
        }
        if flow.provider == .antigravity {
            return "Sign in with your Google account for Antigravity and copy the code the page shows. Then come back and tap Paste."
        }
        return "Sign in with your own \(flow.provider.displayName) account and copy the code the page shows. Then come back and tap Paste."
    }

    /// Paste-back sign-ins open the provider's page the moment the machine
    /// hands over the link, so the first thing the user sees is the sign-in
    /// itself rather than a button that leads to it.
    private func openSignInPageOnceIfReady(_ step: ProviderLoginFlowModel.Step) {
        guard case .waitingForSignIn(let op) = step,
              !flow.usesLocalCallback, op.userCode == nil,
              let url = op.verificationURL, url != autoOpenedURL else { return }
        autoOpenedURL = url
        safariTarget = ProviderLoginBrowserTarget(url: url)
    }

    private var doneButtonTitle: String {
        flow.step == .succeeded ? "Done" : "Cancel"
    }

    private func openSignInPage(op: RelayHarnessOp) {
        guard let url = op.verificationURL else { return }
        didCopyCode = false
        if flow.usesLocalCallback {
            callbackBrowserTarget = ProviderLoginBrowserTarget(url: url)
        } else {
            safariTarget = ProviderLoginBrowserTarget(url: url)
        }
    }

    private func finish() {
        switch flow.step {
        case .starting, .waitingForSignIn:
            // Leaving mid-flow frees the machine's login slot immediately
            // instead of letting the abandoned CLI wait out its timeout.
            Task { await flow.cancel() }
        case .idle, .completing, .succeeded, .failed:
            break
        }
        dismiss()
    }

    private func isWorking(_ step: ProviderLoginFlowModel.Step) -> Bool {
        switch step {
        case .starting, .waitingForSignIn, .completing:
            return true
        case .idle, .succeeded, .failed:
            return false
        }
    }
}

/// A sign-in that lost the machine. The usual cause is not the phone's
/// network but the machine itself: idle auto-stop turned it off, or relayd
/// restarted and dropped the in-memory login. Read power first, then show
/// the one action that can work: Start while it is off, wait while it is
/// starting, and Sign in again once it is back.
private struct ProviderLoginMachineAwareFailure<Plain: View>: View {
    @ObservedObject var powerModel: RelayMachinePowerModel
    let machineName: String
    let providerName: String
    let message: String
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @ViewBuilder let plainFailure: () -> Plain

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Group {
            if powerModel.isDown {
                VStack(spacing: 18) {
                    Spacer()
                    RelayMachineDownView(
                        powerModel: powerModel,
                        machineName: machineName,
                        purpose: "the \(providerName) sign-in"
                    )
                    RelayButton("Not now", variant: .outline, isFullWidth: true, action: onDismiss)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .accessibilityIdentifier("relay-provider-login-machine-down")
            } else if powerModel.isWarmingUp {
                backOnColumn(detail: "\(machineName) just came back on. Give it a few seconds, then sign in again.")
            } else {
                plainFailure()
            }
        }
        // The failure is the moment to ask EC2, not whenever the shared
        // model last polled: the machine may have stopped seconds ago.
        .task { await powerModel.refresh() }
    }

    private func backOnColumn(detail: String) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "power")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(theme.accent)
            Text(detail)
                .font(RelayTheme.uiFont(15))
                .foregroundStyle(theme.foregroundMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("relay-provider-login-machine-back")
            RelayButton("Sign in again", variant: .primary, isFullWidth: true, action: onRetry)
            RelayButton("Not now", variant: .outline, isFullWidth: true, action: onDismiss)
            Spacer()
        }
        .padding(.horizontal, 24)
    }
}

private struct ProviderLoginBrowserTarget: Identifiable {
    let id = UUID()
    let url: URL
}

/// Real-Safari context for paste-back sign-ins (provider SSO pages reject
/// bare web views; SFSafariViewController is a first-class browser).
private struct ProviderLoginSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// In-app browser for the Codex-style flow. It exists for exactly one
/// capability Safari cannot offer: intercepting the provider's redirect to
/// its localhost login server (nothing listens on the phone) and handing that
/// URL — which carries the OAuth authorization code — back to be replayed on
/// the machine.
private struct ProviderLoginCallbackBrowser: View {
    let url: URL
    let title: String
    let onLocalCallback: (URL) -> Void
    let onCancel: () -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        NavigationStack {
            ProviderLoginWebView(url: url, onLocalCallback: onLocalCallback)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
        }
        .preferredColorScheme(theme.colorScheme)
    }
}

private struct ProviderLoginWebView: UIViewRepresentable {
    let url: URL
    let onLocalCallback: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLocalCallback: onLocalCallback)
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onLocalCallback: (URL) -> Void
        private var didCapture = false

        init(onLocalCallback: @escaping (URL) -> Void) {
            self.onLocalCallback = onLocalCallback
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url,
               ProviderLoginFlowModel.isLocalLoginCallback(url),
               !didCapture {
                didCapture = true
                decisionHandler(.cancel)
                onLocalCallback(url)
                return
            }
            decisionHandler(.allow)
        }
    }
}
