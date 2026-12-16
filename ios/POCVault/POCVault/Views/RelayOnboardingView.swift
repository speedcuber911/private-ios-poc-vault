import SwiftUI

/// One screen for first launch. The camera is only requested after choosing Scan.
struct RelayOnboardingView: View {
    @ObservedObject var accountStore: RelayAccountStore
    @ObservedObject var nodeStore: RelayNodeStore
    @ObservedObject var identityStore: ClientIdentityStore
    let authClient: RelayAuthClient

    @Environment(\.relayTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pairing: PairingMethod?
    @State private var showingHelp = false
    @State private var copied = false

    private enum PairingMethod: String, Identifiable {
        case scan, link
        var id: String { rawValue }
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        RelaySparkEmblem(size: 23)
                        Text("Relay")
                            .font(RelayTheme.editorialSerif(25, weight: .semibold))
                        Spacer()
                        Button { showingHelp = true } label: {
                            Image(systemName: "questionmark.circle")
                                .font(.title2)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.foregroundMuted)
                        .accessibilityLabel("Setup help")
                        .accessibilityIdentifier("relay-onboarding-help")
                    }
                    .padding(.trailing, -10)

                    Spacer(minLength: 14)
                    if !typeSize.isAccessibilitySize && proxy.size.height > 480 {
                        RelayPairingIllustration()
                            .aspectRatio(350 / 222, contentMode: .fit)
                            .frame(maxHeight: min(268, proxy.size.height * 0.32))
                            .frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                        Spacer(minLength: 18)
                    }

                    Text("Pair your computer")
                        .font(RelayTheme.editorialSerif(35, weight: .medium))
                        .tracking(-0.7)
                        .accessibilityAddTraits(.isHeader)
                    Text("Work with Codex, Claude Code and other coding agents from your iPhone.")
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(theme.foregroundMuted)
                        .padding(.top, 10)
                    Text("Run in a terminal on your computer or server")
                        .font(.subheadline.weight(.medium))
                        .padding(.top, 28)
                    command
                        .padding(.top, 10)

                    Spacer(minLength: 30)
                    Button { pairing = .scan } label: {
                        Label("Scan QR code", systemImage: "qrcode.viewfinder")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .padding(.horizontal, 14)
                            .background(theme.foreground, in: Capsule())
                            .foregroundStyle(theme.surface0)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("relay-onboarding-continue")
                    Button("Use a pairing link") { pairing = .link }
                        .font(.callout.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .padding(.top, 6)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("relay-onboarding-link")
                }
                .foregroundStyle(theme.foreground)
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
                .frame(maxWidth: 480, minHeight: proxy.size.height)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(theme.surface0.ignoresSafeArea())
        .fullScreenCover(item: $pairing) { method in
            NodePairingView(
                identityStore: identityStore,
                nodeStore: nodeStore,
                accountStore: accountStore,
                authClient: authClient,
                useCamera: method == .scan,
                onDismiss: { pairing = nil }
            )
            .environment(\.relayTheme, theme)
        }
        .sheet(isPresented: $showingHelp) { setupHelp }
        .preferredColorScheme(theme.colorScheme)
    }

    private var command: some View {
        Button {
            UIPasteboard.general.string = "relayd pair"
            copied = true
        } label: {
            HStack(spacing: 12) {
                Text("$").foregroundStyle(theme.accentBright)
                Text("relayd pair")
                Spacer(minLength: 4)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? theme.statusSuccess : theme.foregroundMuted)
                    .accessibilityHidden(true)
            }
            .font(.body.monospaced())
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
            .background(theme.surface1, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(theme.borderAccent) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Command copied" : "Copy command, relayd pair")
        .accessibilityIdentifier("relay-onboarding-command")
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }

    private var setupHelp: some View {
        VStack(spacing: 0) {
            RelaySheetHeader("Setup help") {
                RelayCloseButton(accessibilityLabel: "Close") { showingHelp = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    helpSection("What do I need?", "A computer or server running relayd, Relay’s background service. Make sure it’s awake and reachable from your iPhone. A Relay account is optional.")
                    helpSection("Where’s the QR code?", "Run relayd pair in a terminal on that machine. If the command is missing, check that relayd is installed or ask whoever set up your machine.")
                    helpSection("Can’t scan the code?", "Copy the full Link from the terminal and choose Use a pairing link. Keep it private. Each link works once and expires in 15 minutes.")
                    helpSection("What happens next?", "Compare the code on your iPhone with the one in the terminal. Your phone connects directly to the machine. You can sign in to Codex or Claude Code in Settings.")
                }
                .padding(24)
                .frame(maxWidth: 520, alignment: .leading)
            }
        }
        .foregroundStyle(theme.foreground)
        .background(theme.surface0.ignoresSafeArea())
        .presentationDragIndicator(.visible)
    }

    private func helpSection(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(detail).font(.body).foregroundStyle(theme.foregroundMuted).lineSpacing(3)
        }
    }
}

/// A terminal and phone drawn in the same oblique projection. All coordinates
/// are in a 350 × 222 drawing space, including the keyboard and cable.
private struct RelayPairingIllustration: View {
    @Environment(\.relayTheme) private var theme

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 350, y: size.height / 222)
            let ink = theme.foreground
            let paper = theme.surface0
            let edge = ink.opacity(0.72)
            let shade = ink.opacity(0.35)
            let accent = theme.accentBright

            func line(_ points: [CGPoint], _ color: Color, _ width: CGFloat = 1) {
                let path = Path { $0.addLines(points) }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func panel(_ frame: CGRect, _ radius: CGFloat, fill: Color, stroke: Color = .clear, width: CGFloat = 1) {
                let path = Path(roundedRect: frame, cornerRadius: radius, style: .continuous)
                context.fill(path, with: .color(fill))
                context.stroke(path, with: .color(stroke), lineWidth: width)
            }

            // A faint printed dot field, fading at the edges of the desk.
            for y in stride(from: 9, to: 222, by: 9) {
                for x in stride(from: 4, to: 350, by: 9) {
                    let distance = hypot(Double(x - 175) / 178, Double(y - 130) / 108)
                    guard distance < 1 else { continue }
                    context.fill(Path(ellipseIn: CGRect(x: CGFloat(x), y: CGFloat(y), width: 1.5, height: 1.5)),
                                 with: .color(ink.opacity(0.28 * (1 - distance * distance))))
                }
            }

            let cable = Path { p in
                p.move(to: CGPoint(x: 158, y: 111))
                p.addCurve(to: CGPoint(x: 218, y: 121), control1: CGPoint(x: 207, y: 98), control2: CGPoint(x: 239, y: 96))
                p.addCurve(to: CGPoint(x: 206, y: 164), control1: CGPoint(x: 196, y: 145), control2: CGPoint(x: 190, y: 156))
                p.addCurve(to: CGPoint(x: 275, y: 178), control1: CGPoint(x: 233, y: 176), control2: CGPoint(x: 278, y: 216))
            }
            context.stroke(cable, with: .color(theme.accent), lineWidth: 3.5)
            context.stroke(cable, with: .color(accent), lineWidth: 1.2)

            // Computer shell and cooling vents.
            context.drawLayer { context in
                context.concatenate(CGAffineTransform(a: 1, b: -0.25, c: 0, d: 1, tx: 51, ty: 66))
                for offset in stride(from: -36, through: 0, by: 2) {
                    let x = CGFloat(offset)
                    let rect = CGRect(x: x, y: x * 0.73, width: 114, height: 106)
                    let shell = Path(roundedRect: rect, cornerRadius: 7)
                    context.fill(shell, with: .color(paper))
                    context.stroke(shell, with: .color(offset == -36 ? edge : ink.opacity(0.13)), lineWidth: 1)
                }
            }
            for i in 0..<6 {
                let x = CGFloat(i) * 3.5 + 21
                let y = 104 + (x - 21) * 0.48
                line([CGPoint(x: x, y: y), CGPoint(x: x, y: y + 20)], shade, 1.45)
            }
            let desk = context
            context.concatenate(CGAffineTransform(a: 1, b: -0.25, c: 0, d: 1, tx: 51, ty: 66))
            panel(CGRect(x: 5, y: 98, width: 104, height: 14), 4, fill: theme.surface2, stroke: shade)
            panel(CGRect(x: 0, y: 0, width: 114, height: 106), 7, fill: theme.surface1, stroke: edge, width: 1.5)
            panel(CGRect(x: 10, y: 10, width: 94, height: 67), 9, fill: theme.surface2, stroke: shade)
            panel(CGRect(x: 14, y: 14, width: 86, height: 59), 7, fill: paper, stroke: edge)
            line([CGPoint(x: 26, y: 28), CGPoint(x: 32, y: 33), CGPoint(x: 26, y: 38)], accent, 2.4)
            line([CGPoint(x: 38, y: 38), CGPoint(x: 46, y: 38)], accent, 2.4)
            for (i, length) in [49, 61, 37].enumerated() {
                let y = CGFloat(48 + i * 6)
                line([CGPoint(x: 26, y: y), CGPoint(x: 26 + CGFloat(length), y: y)], shade, 1.5)
            }
            panel(CGRect(x: 12, y: 87, width: 7, height: 7), 1.5, fill: accent)
            line([CGPoint(x: 65, y: 90), CGPoint(x: 98, y: 90)], edge, 2.5)
            context = desk

            context.concatenate(CGAffineTransform(a: 1, b: -0.25, c: 0.91, d: 0.51, tx: 65, ty: 186))
            for y in [7, 0] {
                panel(CGRect(x: 0, y: y, width: 118, height: 39), 4, fill: theme.surface1, stroke: edge)
            }
            for row in 0..<4 {
                for col in 0..<12 where row < 3 || !(3...8).contains(col) {
                    let key = CGRect(x: 6 + col * 9, y: 5 + row * 8, width: 7, height: 6)
                    panel(key, 1, fill: row == 0 && col == 0 ? accent : shade)
                }
            }
            panel(CGRect(x: 33, y: 29, width: 52, height: 6), 1, fill: shade)
            context = desk

            context.concatenate(CGAffineTransform(a: 1, b: 0.27, c: 0, d: 1, tx: 243, ty: 52))
            for i in (0...5).reversed() {
                let x = CGFloat(i)
                panel(CGRect(x: x, y: -x * 0.7, width: 64, height: 120), 11,
                      fill: theme.surface1, stroke: i == 5 || i == 0 ? edge : shade)
            }
            panel(CGRect(x: 4, y: 4, width: 56, height: 112), 8, fill: paper, stroke: shade)
            panel(CGRect(x: 22, y: 9, width: 20, height: 5), 2.5, fill: shade)
            line([CGPoint(x: 22, y: 111), CGPoint(x: 42, y: 111)], shade, 1.5)
            for i in 0..<4 {
                let angle = CGFloat(i) * .pi / 4
                let r: CGFloat = i.isMultiple(of: 2) ? 17 : 13
                let dx = r * cos(angle), dy = r * sin(angle)
                line([CGPoint(x: 32 - dx, y: 60 - dy), CGPoint(x: 32 + dx, y: 60 + dy)], accent, 3.8)
            }
            context = desk
        }
    }
}
