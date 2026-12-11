import AuthenticationServices
import CryptoKit
import Security
import SwiftUI

struct AuthenticationView: View {
    @ObservedObject var accountStore: RelayAccountStore
    @Environment(\.relayTheme) private var theme

    @State private var mode = Mode.signIn
    @State private var username = ""
    @State private var email = ""
    @State private var password = ""
    @State private var appleNonce = ""
    @State private var appleSignInPending = false

    private enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign in"
        case createAccount = "Create account"

        var id: String { rawValue }
    }

    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case username, email, password
    }

    var body: some View {
        ZStack {
            theme.surface0.ignoresSafeArea()
            RadialGradient(
                colors: [theme.accent.opacity(theme.isDark ? 0.08 : 0.045), Color.clear],
                center: UnitPoint(x: 0.5, y: 0.16),
                startRadius: 10,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Centered in the available height (with extra bottom padding so the block
            // sits just above optical center) and scrollable once the keyboard shrinks it.
            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        brand
                        fields
                            .padding(.top, 36)

                        if let error = accountStore.errorMessage {
                            errorBanner(error)
                                .padding(.top, 16)
                        }

                        actions
                            .padding(.top, 26)
                        modeSwitch
                            .padding(.top, 22)
                    }
                    .frame(maxWidth: 520)
                    .padding(.horizontal, 24)
                    .padding(.top, 24)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: proxy.size.height, alignment: .center)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .preferredColorScheme(theme.colorScheme)
    }

    private var brand: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                Circle()
                    .fill(theme.accent.opacity(theme.isDark ? 0.16 : 0.09))
                    .frame(width: 68, height: 68)
                    .blur(radius: 12)
                RelaySparkEmblem(size: 44, color: theme.accent)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Relay")
                        .font(RelayTheme.editorialSerif(42, weight: .medium))
                        .foregroundStyle(theme.foreground)
                    RelayInfoButton(
                        title: "Relay",
                        message: "Your subscriptions stay on your computer and Relay machine — never on the phone."
                    )
                }
                Text("Continue Codex and Claude Code work from your phone.")
                    .font(RelayTheme.uiFont(16, weight: .regular))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var fields: some View {
        RelaySettingsCard {
            underlineField(
                title: "Username",
                text: $username,
                field: .username,
                contentType: .username,
                keyboard: .asciiCapable
            )

            if mode == .createAccount {
                RelaySettingsDivider().padding(.leading, 16)
                underlineField(
                    title: "Email",
                    text: $email,
                    field: .email,
                    contentType: .emailAddress,
                    keyboard: .emailAddress
                )
            }

            RelaySettingsDivider().padding(.leading, 16)

            SecureField("Password", text: $password)
                .textContentType(mode == .signIn ? .password : .newPassword)
                .submitLabel(.go)
                .onSubmit(submitCredentials)
                .focused($focusedField, equals: .password)
                .font(RelayTheme.uiFont(16))
                .foregroundStyle(theme.foreground)
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .accessibilityIdentifier("relay-password")
        }
    }

    private func underlineField(
        title: String,
        text: Binding<String>,
        field: Field,
        contentType: UITextContentType,
        keyboard: UIKeyboardType
    ) -> some View {
        TextField(title, text: text)
            .textContentType(contentType)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(keyboard)
            .submitLabel(.next)
            .onSubmit {
                switch field {
                case .username:
                    focusedField = mode == .createAccount ? .email : .password
                case .email:
                    focusedField = .password
                case .password:
                    submitCredentials()
                }
            }
            .focused($focusedField, equals: field)
            .font(RelayTheme.uiFont(16))
            .foregroundStyle(theme.foreground)
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .accessibilityIdentifier("relay-\(title.lowercased())")
    }

    private var actions: some View {
        VStack(spacing: 12) {
            // During Apple finish, keep the label and only disable — the Apple
            // slot owns the spinner so two busy indicators don't compete.
            RelayButton(
                mode.rawValue,
                variant: .primary,
                isFullWidth: true,
                isLoading: accountStore.isWorking && !appleSignInPending,
                isDisabled: !credentialsAreValid || accountStore.isWorking,
                action: submitCredentials
            )
            .accessibilityIdentifier("relay-credential-submit")

            if appleSignInPending {
                appleSigningInStatus
            } else {
                SignInWithAppleButton(.continue) { request in
                    let nonce = Self.randomNonce()
                    appleNonce = nonce
                    request.requestedScopes = [.fullName, .email]
                    request.nonce = Self.sha256(nonce)
                } onCompletion: { result in
                    handleAppleCompletion(result)
                }
                // Black-on-dark keeps Apple's button quieter than the ember CTA; the white
                // variants outrank the brand's own primary action on this canvas.
                .signInWithAppleButtonStyle(.black)
                .overlay(Capsule().stroke(theme.isDark ? theme.border.opacity(0.85) : Color.clear, lineWidth: 0.75))
                .frame(height: 52)
                .clipShape(Capsule())
                .disabled(accountStore.isWorking)
                .accessibilityIdentifier("relay-sign-in-with-apple")
            }
        }
    }

    private var appleSigningInStatus: some View {
        HStack(spacing: 10) {
            // Stands in for the black Sign in with Apple button, so it keeps
            // that button's colours in every theme.
            ProgressView()
                .controlSize(.small)
                .tint(.white)
            Text("Signing in…")
                .font(RelayTheme.uiFont(15.5, weight: .medium))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(Color.black, in: Capsule())
        .overlay(Capsule().stroke(theme.isDark ? theme.border.opacity(0.85) : Color.clear, lineWidth: 0.75))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("relay-sign-in-with-apple-pending")
        .accessibilityLabel("Signing in")
    }

    private var modeSwitch: some View {
        HStack(spacing: 6) {
            Text(mode == .signIn ? "New here?" : "Already have an account?")
                .font(RelayTheme.uiFont(14))
                .foregroundStyle(theme.foregroundMuted)
            Button(mode == .signIn ? "Create an account" : "Sign in") {
                mode = mode == .signIn ? .createAccount : .signIn
                accountStore.dismissError()
                password = ""
            }
            .font(RelayTheme.uiFont(14, weight: .semibold))
            .foregroundStyle(theme.accent)
            .buttonStyle(.plain)
        }
        .sensoryFeedback(.selection, trigger: mode)
        .frame(maxWidth: .infinity)
    }

    private func errorBanner(_ text: String) -> some View {
        RelayInlineNotice(text: text)
    }

    private var credentialsAreValid: Bool {
        let validUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3
        let validPassword = password.count >= 8
        if mode == .createAccount {
            return validUsername && validPassword && email.contains("@")
        }
        return validUsername && validPassword
    }

    private func submitCredentials() {
        guard credentialsAreValid, !accountStore.isWorking else { return }
        Task {
            if mode == .signIn {
                await accountStore.signIn(username: username, password: password)
            } else {
                await accountStore.signUp(username: username, email: email, password: password)
            }
        }
    }

    private func handleAppleCompletion(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let authorization):
            guard
                let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                let data = credential.identityToken,
                let identityToken = String(data: data, encoding: .utf8),
                !appleNonce.isEmpty
            else {
                accountStore.errorMessage = "Apple did not return a valid identity token."
                return
            }
            let components = credential.fullName
            appleSignInPending = true
            Task {
                defer { appleSignInPending = false }
                await accountStore.signInWithApple(
                    identityToken: identityToken,
                    nonce: appleNonce,
                    email: credential.email,
                    firstName: components?.givenName,
                    lastName: components?.familyName
                )
            }
        case .failure(let error):
            if let authorizationError = error as? ASAuthorizationError,
               authorizationError.code == .canceled {
                return
            }
            accountStore.errorMessage = error.localizedDescription
        }
    }

    private static func randomNonce(length: Int = 32) -> String {
        let characters = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var result = ""
        var remaining = length
        while remaining > 0 {
            var bytes = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            }
            for byte in bytes where remaining > 0 && Int(byte) < characters.count {
                result.append(characters[Int(byte)])
                remaining -= 1
            }
        }
        return result
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
