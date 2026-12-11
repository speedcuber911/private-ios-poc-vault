import SwiftUI

/// Sculptural 8-ray warm editorial spark emblem — Relay's own calm, Claude-inspired
/// hero mark drawn in native vector geometry (never boxed inside a container).
struct RelaySparkEmblem: View {
    var size: CGFloat = 34
    var color: Color? = nil
    @Environment(\.relayTheme) private var theme

    var body: some View {
        let tint = color ?? theme.accent
        ZStack {
            ForEach(0..<4, id: \.self) { index in
                Capsule()
                    .fill(tint)
                    .frame(width: max(2.2, size * 0.105), height: size * (index % 2 == 0 ? 1.0 : 0.78))
                    .rotationEffect(.degrees(Double(index) * 45))
            }
            Circle()
                .fill(tint)
                .frame(width: size * 0.24, height: size * 0.24)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Native Apple iOS 26 Liquid Glass surface (`glassEffect`) for floating header capsules,
/// circular buttons, and action pills, with a calibrated matte specular fallback on iOS < 26.
struct RelayFloatingChromeModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var fillOpacity: Double = 0.92
    var shadowRadius: CGFloat = 10
    var interactive: Bool = true
    @Environment(\.relayTheme) private var theme

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            content
                .background(theme.surface1.opacity(fillOpacity), in: shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: theme.isDark
                                ? [Color.white.opacity(0.12), Color.white.opacity(0.025)]
                                : [Color.black.opacity(0.06), Color.black.opacity(0.11)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                }
                .shadow(
                    color: Color.black.opacity(theme.isDark ? 0.30 : 0.07),
                    radius: shadowRadius,
                    x: 0,
                    y: 4
                )
        }
    }
}

extension View {
    func relayFloatingChrome<S: InsettableShape>(
        in shape: S,
        fillOpacity: Double = 0.92,
        shadowRadius: CGFloat = 10,
        interactive: Bool = true
    ) -> some View {
        modifier(
            RelayFloatingChromeModifier(
                shape: shape,
                fillOpacity: fillOpacity,
                shadowRadius: shadowRadius,
                interactive: interactive
            )
        )
    }
}

/// Groups sibling Liquid Glass controls inside a native `GlassEffectContainer` on iOS 26+
/// so refractive surfaces share one optical pass and blend smoothly.
struct RelayGlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - RelayButton

/// Canonical Paseo pill button with five semantic variants and two touch sizes.
/// Disabled state applies 0.5 opacity only — never a color shift.
struct RelayButton: View {
    enum Variant {
        case primary
        case secondary
        case outline
        case ghost
        case destructive
    }

    enum Size {
        case regular
        case sm

        var height: CGFloat {
            switch self {
            case .regular: return 48
            case .sm: return 36
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .regular: return 22
            case .sm: return 14
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .regular: return 15.5
            case .sm: return 14
            }
        }

        var iconSize: CGFloat {
            switch self {
            case .regular: return 16
            case .sm: return 14
            }
        }
    }

    let title: String
    let variant: Variant
    let size: Size
    let systemImage: String?
    let isFullWidth: Bool
    let isLoading: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.relayTheme) private var theme
    @Environment(\.isEnabled) private var environmentEnabled

    init(
        _ title: String,
        variant: Variant = .secondary,
        size: Size = .regular,
        systemImage: String? = nil,
        isFullWidth: Bool = false,
        isLoading: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.variant = variant
        self.size = size
        self.systemImage = systemImage
        self.isFullWidth = isFullWidth
        self.isLoading = isLoading
        self.isDisabled = isDisabled
        self.action = action
    }

    private var effectivelyDisabled: Bool {
        isDisabled || isLoading || !environmentEnabled
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(foregroundColor)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: size.iconSize, weight: .semibold))
                }
                Text(title)
                    .font(RelayTheme.uiFont(size.fontSize, weight: variant == .primary ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, size.horizontalPadding)
            .frame(maxWidth: isFullWidth ? .infinity : nil)
            .frame(minHeight: size.height)
        }
        .buttonStyle(
            RelayPillButtonStyle(
                variant: variant,
                theme: theme,
                isDisabled: effectivelyDisabled
            )
        )
        .disabled(effectivelyDisabled)
    }

    private var foregroundColor: Color {
        switch variant {
        case .primary: return theme.accentForeground
        case .secondary, .outline: return theme.foreground
        case .ghost: return theme.foregroundMuted
        case .destructive: return theme.destructiveForeground
        }
    }
}

private struct RelayPillButtonStyle: ButtonStyle {
    let variant: RelayButton.Variant
    let theme: RelayThemePalette
    let isDisabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDisabled
        configuration.label
            .foregroundStyle(labelColor(pressed: pressed))
            .background(backgroundColor(pressed: pressed), in: Capsule())
            .overlay {
                if variant == .outline {
                    Capsule()
                        .strokeBorder(theme.borderAccent, lineWidth: 0.85)
                } else if variant == .secondary {
                    Capsule()
                        .strokeBorder(topRimGradient, lineWidth: 0.75)
                } else if variant == .primary && !isDisabled {
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
                }
            }
            .overlay {
                if pressed && (variant == .primary || variant == .secondary || variant == .destructive) {
                    Capsule()
                        .fill(theme.interactionHighlight)
                }
            }
            .contentShape(Capsule())
            .opacity(isDisabled ? 0.5 : (pressed ? 0.88 : 1.0))
            .animation(.easeOut(duration: 0.12), value: pressed)
    }

    private func labelColor(pressed: Bool) -> Color {
        switch variant {
        case .primary: return theme.accentForeground
        case .secondary, .outline: return theme.foreground
        case .ghost: return pressed ? theme.foreground : theme.foregroundMuted
        case .destructive: return theme.destructiveForeground
        }
    }

    private func backgroundColor(pressed: Bool) -> Color {
        switch variant {
        case .primary: return theme.accent
        case .secondary: return theme.surface2
        case .outline: return pressed ? theme.interactionHighlight : .clear
        case .ghost: return pressed ? theme.interactionHighlight : .clear
        case .destructive: return theme.destructive
        }
    }
}

private extension RelayPillButtonStyle {
    var topRimGradient: LinearGradient {
        LinearGradient(
            colors: theme.isDark
                ? [Color.white.opacity(0.14), Color.white.opacity(0.02)]
                : [Color.black.opacity(0.04), Color.black.opacity(0.09)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - RelaySegmentedControl

extension RelayThemePalette {
    /// The recessed track behind a compact pill segmented control.
    var segmentTrack: Color { isDark ? surface0 : surface2 }
    /// The selected segment, cleanly lifted above its track with tonal contrast only.
    var segmentSelected: Color { isDark ? surface2 : surface1 }
    /// The recessed well behind search and filter fields.
    var fieldFill: Color { isDark ? surface1 : Color.black.opacity(0.045) }
}

/// Shared navigation & value switcher: `.underline` draws a borderless editorial
/// tab strip (sidebar, explorer) without chunky pill troughs; `.pill` draws a
/// quiet recessed tonal selector for compact settings values.
struct RelaySegmentedControl<Value: Hashable>: View {
    enum Style {
        case pill
        case underline
    }

    struct Segment {
        let value: Value
        let title: String
        var badge: String? = nil
        var accessibilityIdentifier: String? = nil

        init(_ value: Value, _ title: String, badge: String? = nil, accessibilityIdentifier: String? = nil) {
            self.value = value
            self.title = title
            self.badge = badge
            self.accessibilityIdentifier = accessibilityIdentifier
        }
    }

    let segments: [Segment]
    let selection: Value
    var height: CGFloat = 34
    var style: Style = .pill
    let onSelect: (Value) -> Void

    @Environment(\.relayTheme) private var theme
    @Namespace private var underlineNamespace

    var body: some View {
        switch style {
        case .pill:
            HStack(spacing: 3) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    pillSegmentButton(segment)
                }
            }
            .padding(3)
            .background(theme.segmentTrack, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        theme.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06),
                        lineWidth: 0.5
                    )
            }

        case .underline:
            HStack(spacing: 20) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    underlineSegmentButton(segment)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func pillSegmentButton(_ segment: Segment) -> some View {
        let isSelected = segment.value == selection
        let button = Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { onSelect(segment.value) }
        } label: {
            HStack(spacing: 5) {
                Text(segment.title)
                    .font(RelayTheme.uiFont(14, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? theme.foreground : theme.foregroundMuted)
                if let badge = segment.badge {
                    Text(badge)
                        .font(RelayTheme.uiFont(12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? theme.accent : theme.foregroundExtraMuted)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background {
                if isSelected {
                    Capsule()
                        .fill(theme.segmentSelected)
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: theme.isDark
                                            ? [Color.white.opacity(0.11), Color.white.opacity(0.02)]
                                            : [Color.black.opacity(0.04), Color.black.opacity(0.08)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 0.6
                                )
                        }
                        .shadow(color: Color.black.opacity(theme.isDark ? 0.24 : 0.08), radius: 3, y: 1.5)
                        .matchedGeometryEffect(id: "relay-pill-thumb", in: underlineNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(segment.badge.map { "\(segment.title), \($0)" } ?? segment.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        if let identifier = segment.accessibilityIdentifier {
            button.accessibilityIdentifier(identifier)
        } else {
            button
        }
    }

    @ViewBuilder
    private func underlineSegmentButton(_ segment: Segment) -> some View {
        let isSelected = segment.value == selection
        let button = Button {
            withAnimation(.easeOut(duration: 0.18)) { onSelect(segment.value) }
        } label: {
            HStack(spacing: 5) {
                Text(segment.title)
                    .font(RelayTheme.uiFont(15.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? theme.foreground : theme.foregroundMuted)
                if let badge = segment.badge {
                    Text(badge)
                        .font(RelayTheme.uiFont(12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? theme.accent : theme.foregroundExtraMuted)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: max(height, 40))
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule()
                        .fill(theme.accent)
                        .frame(height: 2)
                        .matchedGeometryEffect(id: "relay-tab-underline", in: underlineNamespace)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(segment.badge.map { "\(segment.title), \($0)" } ?? segment.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        if let identifier = segment.accessibilityIdentifier {
            button.accessibilityIdentifier(identifier)
        } else {
            button
        }
    }
}

// MARK: - RelayToolbarIconButton

/// 40pt circular toolbar icon control with `interactionHighlight` press/selected fill.
struct RelayToolbarIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var iconSize: CGFloat = RelayIconSize.nav
    var weight: Font.Weight = .medium
    var isSelected: Bool = false
    var isMuted: Bool = false
    var tint: Color? = nil
    var isDisabled: Bool = false
    /// The square that answers taps around the 40pt disc. Set it where the
    /// button fills a 44pt slot, so the whole slot is the target, not the disc.
    var hitSize: CGFloat? = nil
    let action: () -> Void

    @Environment(\.relayTheme) private var theme
    @Environment(\.isEnabled) private var environmentEnabled

    private var effectivelyDisabled: Bool {
        isDisabled || !environmentEnabled
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: weight))
                .frame(width: 40, height: 40)
        }
        .buttonStyle(
            RelayToolbarDiscButtonStyle(
                theme: theme,
                isSelected: isSelected,
                isMuted: isMuted,
                tint: tint,
                isDisabled: effectivelyDisabled,
                hitSize: hitSize
            )
        )
        .disabled(effectivelyDisabled)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct RelayToolbarDiscButtonStyle: ButtonStyle {
    let theme: RelayThemePalette
    let isSelected: Bool
    let isMuted: Bool
    let tint: Color?
    let isDisabled: Bool
    var hitSize: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDisabled
        let baseColor = tint ?? (isMuted ? theme.foregroundMuted : theme.foreground)
        let activeColor = (pressed || isSelected) ? (tint ?? theme.foreground) : baseColor

        configuration.label
            .foregroundStyle(activeColor)
            .background(
                (pressed || isSelected) ? theme.interactionHighlight : Color.clear,
                in: Circle()
            )
            .frame(width: hitSize, height: hitSize)
            .contentShape(hitSize == nil ? AnyShape(Circle()) : AnyShape(Rectangle()))
            .opacity(isDisabled ? 0.5 : 1.0)
            .animation(.easeOut(duration: 0.12), value: pressed)
    }
}

// MARK: - Settings Primitives

/// Grouped settings section with a medium-weight structural heading and optional info popover.
struct RelaySettingsSection<Trailing: View, Content: View>: View {
    let title: String
    let info: String?
    let flush: Bool
    let trailing: Trailing
    let content: Content

    @Environment(\.relayTheme) private var theme
    @State private var showingInfo = false

    init(
        _ title: String,
        info: String? = nil,
        flush: Bool = false,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.info = info
        self.flush = flush
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 5) {
                Text(title)
                    .font(RelayTheme.uiFont(13, weight: .semibold))
                    .tracking(0.15)
                    .foregroundStyle(theme.foregroundMuted)
                    .accessibilityAddTraits(.isHeader)

                if let info, !info.isEmpty {
                    Button {
                        showingInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(theme.foregroundExtraMuted)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About \(title)")
                    .popover(isPresented: $showingInfo, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(title)
                                .font(RelayTheme.editorialSerif(19, weight: .medium))
                                .foregroundStyle(theme.foreground)
                            Text(relayInlineMarkdown: info)
                                .font(RelayTheme.uiFont(14, weight: .regular))
                                .foregroundStyle(theme.foregroundMuted)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(18)
                        .frame(width: 290, alignment: .leading)
                        .background(theme.surface1)
                        .presentationBackground(theme.surface1)
                        .presentationCompactAdaptation(.popover)
                        .preferredColorScheme(theme.colorScheme)
                    }
                }

                Spacer(minLength: 8)

                trailing
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 22)

            VStack(alignment: .leading, spacing: RelaySpace.md) {
                content
            }
        }
        .padding(.bottom, flush ? 0 : 22)
    }
}

extension RelaySettingsSection where Trailing == EmptyView {
    init(
        _ title: String,
        info: String? = nil,
        flush: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title, info: info, flush: flush, trailing: { EmptyView() }, content: content)
    }
}

/// Single `surface1` tonal grouped card with subtle Apple top-edge specular sheen.
struct RelaySettingsCard<Content: View>: View {
    let content: Content

    @Environment(\.relayTheme) private var theme

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surface1)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: theme.isDark
                            ? [Color.white.opacity(0.085), Color.white.opacity(0.015)]
                            : [Color.black.opacity(0.05), Color.black.opacity(0.09)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        }
    }
}

/// Whisper-fine 0.5pt hairline separating rows inside a `RelaySettingsCard`.
struct RelaySettingsDivider: View {
    @Environment(\.relayTheme) private var theme

    var body: some View {
        Rectangle()
            .fill(theme.border.opacity(0.75))
            .frame(height: 0.5)
    }
}

/// Canonical settings row with leading icon rail, regular-weight title, optional subtitle,
/// trailing slot, and optional disclosure chevron.
struct RelaySettingsRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let isErrorSubtitle: Bool
    let systemImage: String?
    let iconColor: Color?
    let showsChevron: Bool
    let showsTopDivider: Bool
    let action: (() -> Void)?
    let trailing: Trailing

    @Environment(\.relayTheme) private var theme

    init(
        _ title: String,
        subtitle: String? = nil,
        isErrorSubtitle: Bool = false,
        systemImage: String? = nil,
        iconColor: Color? = nil,
        showsChevron: Bool = false,
        showsTopDivider: Bool = false,
        action: (() -> Void)? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isErrorSubtitle = isErrorSubtitle
        self.systemImage = systemImage
        self.iconColor = iconColor
        self.showsChevron = showsChevron
        self.showsTopDivider = showsTopDivider
        self.action = action
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsTopDivider {
                RelaySettingsDivider()
                    .padding(.leading, systemImage != nil ? 66 : 16)
            }

            if let action {
                Button(action: action) {
                    rowContent
                }
                .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
            } else {
                rowContent
            }
        }
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: 14) {
            if let systemImage {
                ZStack {
                    Circle()
                        .fill(iconColor.map { $0.opacity(0.15) } ?? theme.surface2)
                        .frame(width: 36, height: 36)
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    iconColor.map { $0.opacity(0.30) } ?? theme.border.opacity(0.7),
                                    lineWidth: 0.65
                                )
                        }
                    Image(systemName: systemImage)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(iconColor ?? theme.foregroundMuted)
                }
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(RelayTheme.uiFont(15.5, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let subtitle, !subtitle.isEmpty {
                    Text(relayInlineMarkdown: subtitle)
                        .font(RelayTheme.uiFont(13.5, weight: .regular))
                        .foregroundStyle(isErrorSubtitle ? theme.statusDanger : theme.foregroundMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            trailing

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundExtraMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 58, alignment: .leading)
        .contentShape(Rectangle())
    }
}

extension RelaySettingsRow where Trailing == EmptyView {
    init(
        _ title: String,
        subtitle: String? = nil,
        isErrorSubtitle: Bool = false,
        systemImage: String? = nil,
        iconColor: Color? = nil,
        showsChevron: Bool = false,
        showsTopDivider: Bool = false,
        action: (() -> Void)? = nil
    ) {
        self.init(
            title,
            subtitle: subtitle,
            isErrorSubtitle: isErrorSubtitle,
            systemImage: systemImage,
            iconColor: iconColor,
            showsChevron: showsChevron,
            showsTopDivider: showsTopDivider,
            action: action,
            trailing: { EmptyView() }
        )
    }
}

/// A full-width row that tints while pressed; lists and grouped cards use it.
struct RelayRowPressButtonStyle: ButtonStyle {
    let highlight: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? highlight : Color.clear)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Inline Markdown Text

extension Text {
    /// A runtime string with inline markdown (`code`, **bold**, links) drawn as
    /// such — a plain `Text(String)` showed the backticks themselves.
    init(relayInlineMarkdown string: String) {
        // Only strings that use markdown are parsed: the parser also turns bare
        // emails and URLs into tinted links, which plain values must not become.
        let usesMarkdown = string.contains("`") || string.contains("**") || string.contains("](")
        if usesMarkdown, let attributed = try? AttributedString(
            markdown: string,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            self.init(attributed)
        } else {
            self.init(verbatim: string)
        }
    }
}

// MARK: - Relative Time

/// How lists say when something happened: "now", "5m", "2h", "Yesterday",
/// "Tue", "23 May", "23 May 2025" — the shortest form that is still exact
/// enough to find the row you want.
enum RelayRelativeTime {
    /// Abbreviated relative phrasing ("2 hr. ago") — the freshness stamp on Mac
    /// sessions and on the handoff index.
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        formatter.localizedString(for: date, relativeTo: now)
    }

    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    static func short(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400, calendar.isDate(date, inSameDayAs: now) || seconds < 6 * 3600 {
            return "\(Int(seconds / 3600))h"
        }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if seconds < 6 * 86_400 {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// A day, for "since …" phrasing: "today", "yesterday", "13 Aug", "13 Aug 2025".
    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if calendar.isDateInYesterday(date) { return "yesterday" }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

// MARK: - Status Indicators

enum RelayStatusBucket: String, CaseIterable, Equatable, Hashable, Codable {
    case idle
    case running
    case needsInput
    case done
    case error

    func dotColor(in theme: RelayThemePalette) -> Color {
        switch self {
        case .idle: return theme.foregroundExtraMuted
        case .running: return theme.statusDotRunning
        case .needsInput: return theme.statusDotWarning
        case .done: return theme.statusDotSuccess
        case .error: return theme.statusDotDanger
        }
    }

    func statusColor(in theme: RelayThemePalette) -> Color {
        switch self {
        case .idle: return theme.foregroundMuted
        case .running: return theme.statusDotRunning
        case .needsInput: return theme.statusWarning
        case .done: return theme.statusSuccess
        case .error: return theme.statusDanger
        }
    }
}

/// A status mark for states that need the reader's attention.
///
/// Only `needsInput` and `error` draw anything. "Done" and "idle" are the normal
/// state of a row, and painting them (the green "it worked" dot) is noise that
/// buries the rows that actually need you. The frame is kept so rows that rely
/// on a fixed status rail do not shift.
struct RelayStatusDot: View {
    let bucket: RelayStatusBucket
    var size: CGFloat = 6

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Group {
            switch bucket {
            case .needsInput, .error, .running:
                Circle().fill(bucket.dotColor(in: theme))
            case .idle, .done:
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The activity indicator for work in progress: a thin arc turning on a faint
/// track, in the text colour. Phase-synchronized across rows via wall-clock time;
/// stops completely when inactive or reduced motion is enabled.
///
/// `showsCenterDot` is accepted for source compatibility and ignored — the dot
/// made the indicator read as a radio button.
struct RelayStatusRing: View {
    var isActive: Bool = true
    var size: CGFloat = 14
    var lineWidth: CGFloat = 1.7
    var showsCenterDot: Bool = false

    @Environment(\.relayTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var shouldAnimate: Bool {
        isActive && !reduceMotion && scenePhase == .active
    }

    var body: some View {
        TimelineView(.animation(paused: !shouldAnimate)) { context in
            let periodSeconds = 1.0
            let phase = shouldAnimate
                ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: periodSeconds) / periodSeconds
                : 0
            let angle = Angle.degrees(phase * 360)

            ZStack {
                Circle()
                    .stroke(theme.accent.opacity(0.22), lineWidth: lineWidth)

                Circle()
                    .trim(from: 0, to: isActive ? 0.34 : 1)
                    .stroke(
                        theme.accent,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(angle - .degrees(90))
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }
}

/// A quiet count or state label: muted text on a soft fill, no border.
/// Attention states (needs input, error) take their status colour; everything
/// else stays neutral.
struct RelayStatusBadge: View {
    let label: String
    var bucket: RelayStatusBucket = .idle
    var showsDot: Bool = false
    var compact: Bool = false

    @Environment(\.relayTheme) private var theme

    init(
        _ label: String,
        bucket: RelayStatusBucket = .idle,
        showsDot: Bool = false,
        compact: Bool = false
    ) {
        self.label = label
        self.bucket = bucket
        self.showsDot = showsDot
        self.compact = compact
    }

    private var textColor: Color {
        switch bucket {
        case .needsInput: return theme.statusWarning
        case .error: return theme.statusDanger
        case .idle, .running, .done: return theme.foregroundMuted
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if showsDot && bucket == .running {
                RelayStatusRing(isActive: true, size: 9, lineWidth: 1.3)
            }

            Text(label)
                .font(RelayTheme.uiFont(12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(textColor)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .background(theme.surface2, in: Capsule())
        .fixedSize()
    }
}

// MARK: - Identity & Diff Primitives

/// Square monogram tile for a project or host.
///
/// Neutral by default — a project is identified by its name, and a column of
/// red, orange and green tiles competes with the content. A host the user has
/// given a colour (`colorIndex`) keeps it, as a soft tint rather than a solid fill.
struct RelayProjectIcon: View {
    let name: String
    var seed: String? = nil
    var colorIndex: Int? = nil
    var systemImage: String? = nil
    var size: CGFloat = 20

    @Environment(\.relayTheme) private var theme

    private var cornerRadius: CGFloat {
        max(6, (size * 0.30).rounded())
    }

    private var fill: Color {
        if let colorIndex {
            return RelayIdentityColor.color(at: colorIndex).opacity(theme.isDark ? 0.28 : 0.18)
        }
        return theme.surface2
    }

    private var glyphColor: Color {
        if let colorIndex {
            return RelayIdentityColor.foregroundColor(at: colorIndex, isDark: theme.isDark)
        }
        return theme.foreground.opacity(0.9)
    }

    private var initial: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        if let first = trimmed.first {
            return String(first).uppercased()
        }
        return "R"
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(fill)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: theme.isDark
                                    ? [Color.white.opacity(colorIndex == nil ? 0.09 : 0.14), Color.white.opacity(0.02)]
                                    : [Color.black.opacity(0.05), Color.black.opacity(0.09)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.65
                        )
                }

            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: (size * 0.50).rounded(), weight: .medium))
                    .foregroundStyle(glyphColor)
            } else {
                Text(initial)
                    .font(RelayTheme.editorialSerif((size * 0.50).rounded(), weight: .semibold))
                    .foregroundStyle(glyphColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact monospaced diff stat (`+68` in `statusSuccess`, `-23` in `statusDanger`).
struct RelayDiffStatView: View {
    let additions: Int
    let deletions: Int

    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(max(0, additions))")
                .foregroundStyle(theme.statusSuccess)
            Text("-\(max(0, deletions))")
                .foregroundStyle(theme.statusDanger)
        }
        .font(RelayTheme.monoFont(12, weight: .regular))
        .monospacedDigit()
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(additions) additions, \(deletions) deletions")
    }
}

// MARK: - Sheet Header & Empty State

/// Uniform Paseo sheet header: leading icon, medium-weight title, optional subtitle,
/// trailing icon actions, circular close button, separated by a 1pt bottom border.
struct RelaySheetHeader<Actions: View>: View {
    let title: String
    let subtitle: String?
    let systemImage: String?
    let onClose: (() -> Void)?
    let actions: Actions

    @Environment(\.relayTheme) private var theme

    init(
        _ title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        onClose: (() -> Void)? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.onClose = onClose
        self.actions = actions()
    }

    /// `systemImage` is accepted for source compatibility and not drawn: a sheet
    /// is identified by its title, and a glyph beside every title was decoration.
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: RelaySpace.md) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(RelayTheme.editorialSerif(24, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(RelayTheme.footnoteFont)
                            .foregroundStyle(theme.foregroundMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                RelayGlassGroup(spacing: RelaySpace.xs) {
                    HStack(spacing: RelaySpace.xs) {
                        actions

                        if let onClose {
                            RelayCloseButton(action: onClose)
                        }
                    }
                }
            }
            .padding(.leading, RelaySpace.xl)
            .padding(.trailing, RelaySpace.md)
            .padding(.top, RelaySpace.lg + 2)
            .padding(.bottom, RelaySpace.md)
            .frame(minHeight: 66)
            .background(theme.surface0)
        }
    }
}

/// Consistent Apple/Claude matte sheet shell applied across bottom modals.
struct RelaySheetChromeModifier: ViewModifier {
    let detents: Set<PresentationDetent>
    let cornerRadius: CGFloat
    @Environment(\.relayTheme) private var theme

    func body(content: Content) -> some View {
        content
            .background(theme.surface0.ignoresSafeArea())
            .presentationDetents(detents)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(cornerRadius)
            .presentationBackground(theme.surface0)
            .preferredColorScheme(theme.colorScheme)
    }
}

extension View {
    func relaySheetChrome(
        detents: Set<PresentationDetent> = [.medium, .large],
        cornerRadius: CGFloat = 32
    ) -> some View {
        modifier(RelaySheetChromeModifier(detents: detents, cornerRadius: cornerRadius))
    }
}

/// Floating Apple Liquid Glass close button for drawers and sheets: confident xmark
/// inside a 38pt glass circle within a 44pt hit target.
struct RelayCloseButton: View {
    var accessibilityLabel = "Close"
    let action: () -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(theme.foreground.opacity(0.86))
                .frame(width: 38, height: 38)
                .relayFloatingChrome(in: Circle(), fillOpacity: 0.88, shadowRadius: 6)
                .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

extension RelaySheetHeader where Actions == EmptyView {
    init(
        _ title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.init(title, subtitle: subtitle, systemImage: systemImage, onClose: onClose) {
            EmptyView()
        }
    }
}

/// Quiet centered muted noun phrase with at most one ghost action button, zero illustrations.
struct RelayEmptyStateView: View {
    let message: String
    var detail: String? = nil
    var systemImage: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    @Environment(\.relayTheme) private var theme

    init(
        _ message: String,
        detail: String? = nil,
        systemImage: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.message = message
        self.detail = detail
        self.systemImage = systemImage
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .padding(.bottom, 2)
            }

            Text(message)
                .font(RelayTheme.editorialSerif(21, weight: .medium))
                .foregroundStyle(theme.foreground)
                .multilineTextAlignment(.center)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(RelayTheme.uiFont(14.5, weight: .regular))
                    .foregroundStyle(theme.foregroundMuted)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }

            if let actionTitle, let action {
                RelayButton(actionTitle, variant: .secondary, size: .sm, action: action)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
