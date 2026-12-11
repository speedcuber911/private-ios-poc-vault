import SwiftUI

// MARK: - Workspace Tab Model

struct RelayWorkspaceTabItem: Identifiable, Hashable {
    enum Kind: Hashable {
        case agent(provider: CodexProvider?)
        case terminal
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let status: RelayStatusBucket
    let isActive: Bool

    init(
        id: String,
        kind: Kind,
        title: String,
        subtitle: String? = nil,
        status: RelayStatusBucket = .idle,
        isActive: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.status = status
        self.isActive = isActive
    }

    var isTerminal: Bool {
        if case .terminal = kind { return true }
        return false
    }

    var provider: CodexProvider? {
        if case .agent(let provider) = kind { return provider }
        return nil
    }

    static func from(_ tab: RelayWorkspaceTab, activeTabID: UUID?) -> RelayWorkspaceTabItem {
        let kind: Kind = switch tab.kind {
        case .agent(_, _, let provider, _): .agent(provider: provider)
        case .terminal: .terminal
        }
        let status: RelayStatusBucket
        if tab.needsInput {
            status = .needsInput
        } else if tab.isRunning {
            status = .running
        } else {
            status = .idle
        }
        return RelayWorkspaceTabItem(
            id: tab.id.uuidString,
            kind: kind,
            title: tab.title,
            subtitle: tab.kind.isTerminal ? "Shell" : tab.kind.provider?.displayName,
            status: status,
            isActive: tab.id == activeTabID
        )
    }
}

// MARK: - Workspace Header

/// The chat screen's single top bar.
///
/// ```
/// [≡]  ╭ Conversation title     [2] ⌄ ╮  [✎] [±]
///      ╰ Project · branch             ╯
/// ```
///
/// One row. The tab on screen is drawn as the control that switches it: a
/// filled bar holding the conversation's title and the workspace it runs in,
/// the whole bar one target that opens every agent and terminal open here. A
/// counter appears in it once more than one tab is open. Status is said in
/// words in the second line ("Needs your approval") rather than painted as dots.
struct RelayWorkspaceHeader: View {
    let workspaceName: String
    let projectName: String?
    let activeTab: RelayWorkspaceTabItem?
    let tabs: [RelayWorkspaceTabItem]
    var hasGitChanges: Bool
    var isExplorerOpen: Bool
    var pendingHandoffCount: Int
    var pagerTriggeredCount: Int
    var showsTabStrip: Bool
    /// False while the chat on screen has no folder: there are no changes or
    /// files to show, so the header does not offer them.
    var showsExplorer: Bool

    let onOpenSidebar: () -> Void
    let onToggleExplorer: () -> Void
    var onTapWorkspaceTitle: (() -> Void)?
    var onSelectTab: ((RelayWorkspaceTabItem) -> Void)?
    var onNewAgent: (() -> Void)?
    var onNewTerminal: (() -> Void)?
    var onNewWorktree: (() -> Void)?
    var onRenameTab: ((RelayWorkspaceTabItem, String) -> Void)?
    var onReloadTab: ((RelayWorkspaceTabItem) -> Void)?
    var onCloseTab: ((RelayWorkspaceTabItem) -> Void)?
    var onOpenPreviews: (() -> Void)?
    var onOpenHandoffs: (() -> Void)?
    var onOpenMachineStatus: (() -> Void)?
    var onOpenPager: (() -> Void)?
    /// Set while a chat is on screen: car mode shows that chat.
    var onOpenCarMode: (() -> Void)?

    @Environment(\.relayTheme) private var theme
    @State private var showingTabSwitcher = false

    init(
        workspaceName: String,
        projectName: String? = nil,
        activeTab: RelayWorkspaceTabItem? = nil,
        tabs: [RelayWorkspaceTabItem] = [],
        hasGitChanges: Bool = false,
        isExplorerOpen: Bool = false,
        pendingHandoffCount: Int = 0,
        pagerTriggeredCount: Int = 0,
        showsTabStrip: Bool = true,
        showsExplorer: Bool = true,
        onOpenSidebar: @escaping () -> Void,
        onToggleExplorer: @escaping () -> Void,
        onTapWorkspaceTitle: (() -> Void)? = nil,
        onSelectTab: ((RelayWorkspaceTabItem) -> Void)? = nil,
        onNewAgent: (() -> Void)? = nil,
        onNewTerminal: (() -> Void)? = nil,
        onNewWorktree: (() -> Void)? = nil,
        onRenameTab: ((RelayWorkspaceTabItem, String) -> Void)? = nil,
        onReloadTab: ((RelayWorkspaceTabItem) -> Void)? = nil,
        onCloseTab: ((RelayWorkspaceTabItem) -> Void)? = nil,
        onOpenPreviews: (() -> Void)? = nil,
        onOpenHandoffs: (() -> Void)? = nil,
        onOpenMachineStatus: (() -> Void)? = nil,
        onOpenPager: (() -> Void)? = nil,
        onOpenCarMode: (() -> Void)? = nil
    ) {
        self.workspaceName = workspaceName
        self.projectName = projectName
        self.activeTab = activeTab
        self.tabs = tabs
        self.hasGitChanges = hasGitChanges
        self.isExplorerOpen = isExplorerOpen
        self.pendingHandoffCount = pendingHandoffCount
        self.pagerTriggeredCount = pagerTriggeredCount
        self.showsTabStrip = showsTabStrip
        self.showsExplorer = showsExplorer
        self.onOpenSidebar = onOpenSidebar
        self.onToggleExplorer = onToggleExplorer
        self.onTapWorkspaceTitle = onTapWorkspaceTitle
        self.onSelectTab = onSelectTab
        self.onNewAgent = onNewAgent
        self.onNewTerminal = onNewTerminal
        self.onNewWorktree = onNewWorktree
        self.onRenameTab = onRenameTab
        self.onReloadTab = onReloadTab
        self.onCloseTab = onCloseTab
        self.onOpenPreviews = onOpenPreviews
        self.onOpenHandoffs = onOpenHandoffs
        self.onOpenMachineStatus = onOpenMachineStatus
        self.onOpenPager = onOpenPager
        self.onOpenCarMode = onOpenCarMode
    }

    private var resolvedActiveTab: RelayWorkspaceTabItem? {
        activeTab ?? tabs.first(where: \.isActive) ?? tabs.first
    }

    private var title: String {
        resolvedActiveTab?.title.trimmedNonEmpty ?? "New chat"
    }

    /// "Project · branch", dropping either part when it repeats the other.
    private var workspaceLine: String {
        let workspace = workspaceName.trimmedNonEmpty
        let project = projectName?.trimmedNonEmpty
        switch (project, workspace) {
        case let (project?, workspace?) where project.caseInsensitiveCompare(workspace) != .orderedSame:
            return "\(project) · \(workspace)"
        case let (project?, _):
            return project
        case let (nil, workspace?):
            return workspace
        default:
            return "Workspace"
        }
    }

    private var status: RelayStatusBucket {
        resolvedActiveTab?.status ?? .idle
    }

    /// Every tab the switcher can list; an empty workspace still lists the
    /// conversation on screen.
    private var effectiveSheetTabs: [RelayWorkspaceTabItem] {
        if !tabs.isEmpty {
            return tabs
        }
        if let resolvedActiveTab {
            return [resolvedActiveTab]
        }
        return []
    }

    var body: some View {
        VStack(spacing: 0) {
            RelayGlassGroup(spacing: 12) {
                HStack(spacing: 10) {
                    Button(action: onOpenSidebar) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.92))
                            .frame(width: 44, height: 44)
                            .relayFloatingChrome(in: Circle(), fillOpacity: 0.90, shadowRadius: 8)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open workspaces")
                    .accessibilityIdentifier("relay-header-menu")

                    titleButton

                    if pagerTriggeredCount > 0, let onOpenPager {
                        Button(action: onOpenPager) {
                            HStack(spacing: 5) {
                                Image(systemName: "bell.badge.fill")
                                    .font(.system(size: 15.5, weight: .semibold))
                                Text("\(min(pagerTriggeredCount, 99))")
                                    .font(RelayTheme.uiFont(13, weight: .bold))
                            }
                            .foregroundStyle(theme.destructiveForeground)
                            .padding(.horizontal, 11)
                            .frame(height: 38)
                            .background(theme.destructive, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: RelayHitTarget.minimum)
                        .accessibilityLabel("On-Call Pager, \(pagerTriggeredCount) firing")
                        .accessibilityIdentifier("relay-header-pager")
                    }

                    trailingActionGroup
                }
            }
            .padding(.horizontal, 14)
            .frame(height: Self.barHeight)
        }
        .background(theme.surface0)
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [theme.surface0, theme.surface0.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 18)
            .offset(y: 18)
            .allowsHitTesting(false)
        }
        .sheet(isPresented: $showingTabSwitcher) {
            RelayWorkspaceTabSwitcherSheet(
                workspaceName: workspaceName,
                projectName: projectName,
                tabs: effectiveSheetTabs,
                activeTabID: resolvedActiveTab?.id,
                onSelectTab: { tab in
                    showingTabSwitcher = false
                    onSelectTab?(tab)
                },
                onNewAgent: onNewAgent.map { action in
                    {
                        showingTabSwitcher = false
                        action()
                    }
                },
                onNewTerminal: onNewTerminal.map { action in
                    {
                        showingTabSwitcher = false
                        action()
                    }
                },
                onRenameTab: onRenameTab,
                onReloadTab: { tab in
                    showingTabSwitcher = false
                    onReloadTab?(tab)
                },
                onCloseTab: onCloseTab,
                onNewWorktree: dismissingSwitcher(onNewWorktree),
                onOpenPreviews: dismissingSwitcher(onOpenPreviews),
                onOpenHandoffs: dismissingSwitcher(onOpenHandoffs),
                onOpenMachineStatus: dismissingSwitcher(onOpenMachineStatus)
            )
            .relaySheetChrome(detents: [.medium, .large])
        }
    }

    private func dismissingSwitcher(_ action: (() -> Void)?) -> (() -> Void)? {
        guard let action else { return nil }
        return {
            showingTabSwitcher = false
            // Let the sheet finish dismissing before the next presentation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { action() }
        }
    }

    // MARK: Title

    /// 62pt floating Apple iOS 26 navigation bar with balanced Liquid Glass controls.
    private static let barHeight: CGFloat = 62

    /// Unified floating Liquid Glass action capsule on the trailing edge (matching
    /// iOS 26 / Apple HIG grouped toolbar pills).
    @ViewBuilder
    private var trailingActionGroup: some View {
        let count = (onOpenCarMode != nil ? 1 : 0) + (onNewAgent != nil ? 1 : 0) + (showsExplorer ? 1 : 0)
        if count > 0 {
            HStack(spacing: 0) {
                if let onOpenCarMode {
                    Button(action: onOpenCarMode) {
                        Image(systemName: "car")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.84))
                            .frame(width: count == 1 ? 44 : 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Car mode")
                    .accessibilityIdentifier("relay-header-car-mode")
                }

                if let onNewAgent {
                    Button(action: onNewAgent) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.92))
                            .frame(width: count == 1 ? 44 : 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New chat")
                    .accessibilityIdentifier("relay-header-new-chat")
                }

                if showsExplorer {
                    explorerToggleButton(compact: count > 1)
                }
            }
            .padding(.horizontal, count > 1 ? 5 : 0)
            .frame(height: 44)
            .relayFloatingChrome(in: Capsule(), fillOpacity: 0.90, shadowRadius: 8)
        }
    }

    /// Centered editorial title switcher floating cleanly between the left and right controls.
    private var titleButton: some View {
        Button {
            showingTabSwitcher = true
        } label: {
            VStack(alignment: .center, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(RelayTheme.uiFont(16, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if tabs.count > 1 {
                        tabCountBadge
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.foregroundExtraMuted)
                }

                statusLine
                    .font(RelayTheme.uiFont(12, weight: .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: RelayHitTarget.minimum, alignment: .center)
            .contentShape(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
        }
        .buttonStyle(RelayHeaderSwitcherButtonStyle(theme: theme))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(workspaceLine)")
        .accessibilityValue(tabs.count > 1 ? "\(tabs.count) tabs open" : "")
        .accessibilityHint("Switch tabs or start a new chat or terminal")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("relay-header-tab-switcher")
    }

    /// Where the tab runs, or what it is waiting on, in words.
    @ViewBuilder
    private var statusLine: some View {
        switch status {
        case .running:
            HStack(spacing: 5) {
                RelayStatusRing(isActive: true, size: 9, lineWidth: 1.3)
                Text("Working")
            }
            .foregroundStyle(theme.foregroundMuted)
        case .needsInput:
            Text("Needs your approval")
                .foregroundStyle(theme.statusWarning)
        case .error:
            Text("Failed")
                .foregroundStyle(theme.statusDanger)
        case .idle, .done:
            workspaceLineView
                .foregroundStyle(theme.foregroundMuted)
        }
    }

    /// "Project · branch" where the branch, the more specific half, keeps its
    /// width and the project name shortens first.
    @ViewBuilder
    private var workspaceLineView: some View {
        let workspace = workspaceName.trimmedNonEmpty
        if let project = projectName?.trimmedNonEmpty, let workspace,
           project.caseInsensitiveCompare(workspace) != .orderedSame {
            HStack(spacing: 0) {
                Text(project)
                    .truncationMode(.tail)
                Text(" · ")
                    .fixedSize()
                Text(workspace)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
        } else {
            Text(workspaceLine)
        }
    }

    /// Quiet tabular count beside the title when multiple tabs are open.
    private var tabCountBadge: some View {
        Text("\(tabs.count)")
            .font(RelayTheme.uiFont(12, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(theme.foregroundMuted)
            .padding(.horizontal, 6)
            .frame(minHeight: 19)
            .background(theme.surface2, in: Capsule())
            .fixedSize()
            .accessibilityHidden(true)
    }

    // MARK: Explorer

    /// Explorer diff/files glyph tucked into the floating trailing capsule.
    /// Glows warm terracotta when uncommitted changes exist or the drawer is open.
    private func explorerToggleButton(compact: Bool) -> some View {
        Button(action: onToggleExplorer) {
            Image(systemName: "plus.forwardslash.minus")
                .font(.system(size: 18.5, weight: .semibold))
                .foregroundStyle((hasGitChanges || isExplorerOpen) ? theme.accent : theme.foreground.opacity(0.84))
                .frame(width: compact ? 40 : 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasGitChanges ? "Changes and files, uncommitted changes" : "Changes and files")
        .accessibilityIdentifier("relay-header-explorer-toggle")
    }
}

// MARK: - Workspace Tab Switcher Sheet

/// Every agent and terminal open in the workspace, plus the workspace's other
/// destinations. One menu per row (rename, reload, close) instead of a menu and
/// a close button competing for the same edge.
struct RelayWorkspaceTabSwitcherSheet: View {
    let workspaceName: String
    let projectName: String?
    let tabs: [RelayWorkspaceTabItem]
    let activeTabID: String?
    let onSelectTab: (RelayWorkspaceTabItem) -> Void
    var onNewAgent: (() -> Void)?
    var onNewTerminal: (() -> Void)?
    var onRenameTab: ((RelayWorkspaceTabItem, String) -> Void)?
    var onReloadTab: ((RelayWorkspaceTabItem) -> Void)?
    var onCloseTab: ((RelayWorkspaceTabItem) -> Void)?
    var onNewWorktree: (() -> Void)? = nil
    var onOpenPreviews: (() -> Void)? = nil
    var onOpenHandoffs: (() -> Void)? = nil
    var onOpenMachineStatus: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    @State private var tabBeingRenamed: RelayWorkspaceTabItem?
    @State private var renameDraft: String = ""

    private var agentTabs: [RelayWorkspaceTabItem] {
        tabs.filter { !$0.isTerminal }
    }

    private var terminalTabs: [RelayWorkspaceTabItem] {
        tabs.filter(\.isTerminal)
    }

    private var subtitle: String {
        [projectName, workspaceName]
            .compactMap { $0?.trimmedNonEmpty }
            .reduce(into: [String]()) { parts, part in
                if !parts.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) {
                    parts.append(part)
                }
            }
            .joined(separator: " · ")
    }

    private var hasMoreActions: Bool {
        onNewWorktree != nil || onOpenPreviews != nil || onOpenHandoffs != nil
            || onOpenMachineStatus != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Tabs",
                subtitle: subtitle,
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if onNewAgent != nil || onNewTerminal != nil {
                        HStack(spacing: 10) {
                            if let onNewAgent {
                                RelayButton(
                                    "New chat",
                                    variant: .primary,
                                    size: .regular,
                                    systemImage: "square.and.pencil",
                                    isFullWidth: true,
                                    action: onNewAgent
                                )
                                .accessibilityIdentifier("relay-tab-switcher-new-agent")
                            }

                            if let onNewTerminal {
                                RelayButton(
                                    "New terminal",
                                    variant: .secondary,
                                    size: .regular,
                                    systemImage: "terminal",
                                    isFullWidth: true,
                                    action: onNewTerminal
                                )
                                .accessibilityIdentifier("relay-tab-switcher-new-terminal")
                            }
                        }
                        .padding(.bottom, RelaySpace.xl)
                    }

                    if tabs.isEmpty {
                        Text("Nothing is open in this workspace.")
                            .font(RelayTheme.subheadlineFont)
                            .foregroundStyle(theme.foregroundMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, RelaySpace.lg)
                            .padding(.bottom, RelaySpace.xxl)
                    } else {
                        if !agentTabs.isEmpty {
                            RelaySettingsSection("Chats") {
                                RelaySettingsCard {
                                    ForEach(Array(agentTabs.enumerated()), id: \.element.id) { index, tab in
                                        tabRow(tab, showsTopDivider: index > 0)
                                    }
                                }
                            }
                        }

                        if !terminalTabs.isEmpty {
                            RelaySettingsSection("Terminals") {
                                RelaySettingsCard {
                                    ForEach(Array(terminalTabs.enumerated()), id: \.element.id) { index, tab in
                                        tabRow(tab, showsTopDivider: index > 0)
                                    }
                                }
                            }
                        }
                    }

                    if hasMoreActions {
                        RelaySettingsSection("Workspace", flush: true) {
                            RelaySettingsCard {
                                moreActionRows
                            }
                        }
                    }
                }
                .padding(.horizontal, RelaySpace.lg)
                .padding(.top, RelaySpace.xs)
                .padding(.bottom, RelaySpace.xxl)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(theme.surface0.ignoresSafeArea())
        .preferredColorScheme(theme.colorScheme)
        .alert("Rename tab", isPresented: Binding(
            get: { tabBeingRenamed != nil },
            set: { if !$0 { tabBeingRenamed = nil } }
        )) {
            TextField("Tab name", text: $renameDraft)
            Button("Save") {
                if let tab = tabBeingRenamed,
                   let trimmed = renameDraft.trimmedNonEmpty {
                    onRenameTab?(tab, trimmed)
                }
                tabBeingRenamed = nil
            }
            Button("Cancel", role: .cancel) {
                tabBeingRenamed = nil
            }
        }
    }

    @ViewBuilder
    private var moreActionRows: some View {
        let actions: [(title: String, icon: String, action: (() -> Void)?)] = [
            ("New worktree", "arrow.triangle.branch", onNewWorktree),
            ("Previews", "rectangle.on.rectangle", onOpenPreviews),
            ("Handoffs from desktop", "laptopcomputer.and.iphone", onOpenHandoffs),
            ("Machine status", "gauge.with.dots.needle.33percent", onOpenMachineStatus)
        ]
        let available = actions.filter { $0.action != nil }
        ForEach(Array(available.enumerated()), id: \.element.title) { index, item in
            RelaySettingsRow(
                item.title,
                systemImage: item.icon,
                showsChevron: true,
                showsTopDivider: index > 0,
                action: item.action
            )
        }
    }

    private func tabRow(_ tab: RelayWorkspaceTabItem, showsTopDivider: Bool) -> some View {
        let isSelected = tab.id == activeTabID || (activeTabID == nil && tab.isActive)

        return VStack(spacing: 0) {
            if showsTopDivider {
                RelaySettingsDivider().padding(.leading, 64)
            }

            HStack(spacing: 0) {
                Button {
                    onSelectTab(tab)
                } label: {
                    HStack(spacing: RelaySpace.md) {
                        tabGlyph(tab)
                            .frame(width: 36, height: 36)
                            .background(theme.surface2, in: Circle())

                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.title.trimmedNonEmpty ?? "New chat")
                                .font(RelayTheme.uiFont(16, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let detail = detailLine(for: tab) {
                                Text(detail.text)
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(detail.color)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 16.5, weight: .semibold))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    .padding(.leading, RelaySpace.lg)
                    .padding(.trailing, RelaySpace.sm)
                    .padding(.vertical, RelaySpace.md)
                    .frame(minHeight: 58, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if hasTabActions {
                    Menu {
                        tabActions(tab)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18.5, weight: .medium))
                            .foregroundStyle(theme.foregroundMuted)
                            .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, RelaySpace.xs)
                    .accessibilityLabel("Options for \(tab.title)")
                }
            }
            .contentShape(.interaction, Rectangle())
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
            .contextMenu {
                if hasTabActions {
                    tabActions(tab)
                }
            }
        }
    }

    private var hasTabActions: Bool {
        onRenameTab != nil || onReloadTab != nil || onCloseTab != nil
    }

    /// Rename, reload and close: behind the row's "…" and its long-press alike.
    @ViewBuilder
    private func tabActions(_ tab: RelayWorkspaceTabItem) -> some View {
        if onRenameTab != nil {
            Button {
                renameDraft = tab.title
                tabBeingRenamed = tab
            } label: {
                Label("Rename", systemImage: "pencil")
            }
        }

        if let onReloadTab {
            Button {
                onReloadTab(tab)
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
        }

        if let onCloseTab {
            Divider()
            Button(role: .destructive) {
                onCloseTab(tab)
            } label: {
                Label("Close tab", systemImage: "xmark")
            }
        }
    }

    @ViewBuilder
    private func tabGlyph(_ tab: RelayWorkspaceTabItem) -> some View {
        switch tab.status {
        case .running:
            RelayStatusRing(isActive: true, size: 16, lineWidth: 1.8)
        default:
            switch tab.kind {
            case .terminal:
                Image(systemName: "terminal")
                    .font(.system(size: RelayIconSize.md, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
            case .agent(let provider):
                if let provider {
                    RelayProviderMark(provider: provider, size: 18, tint: theme.foregroundMuted)
                } else {
                    Image(systemName: "bubble.left")
                        .font(.system(size: RelayIconSize.md, weight: .medium))
                        .foregroundStyle(theme.foregroundMuted)
                }
            }
        }
    }

    private func detailLine(for tab: RelayWorkspaceTabItem) -> (text: String, color: Color)? {
        switch tab.status {
        case .running:
            return ("Working", theme.foregroundMuted)
        case .needsInput:
            return ("Needs your approval", theme.statusWarning)
        case .error:
            return ("Failed", theme.statusDanger)
        case .idle, .done:
            guard let subtitle = tab.subtitle?.trimmedNonEmpty else { return nil }
            return (subtitle, theme.foregroundMuted)
        }
    }
}

// MARK: - Button Styles

/// Unboxed header title switcher: rests transparently on the canvas and fills
/// softly only while pressed.
private struct RelayHeaderSwitcherButtonStyle: ButtonStyle {
    let theme: RelayThemePalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
                    .fill(configuration.isPressed ? theme.interactionHighlight : Color.clear)
            }
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct RelayExplorerGlyphButtonStyle: ButtonStyle {
    let theme: RelayThemePalette
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? theme.interactionHighlight : Color.clear,
                in: Circle().inset(by: 4)
            )
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
