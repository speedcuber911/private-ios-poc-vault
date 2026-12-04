import SwiftUI

// MARK: - Sidebar View Models

struct RelaySidebarWorkspaceItem: Identifiable, Hashable {
    let id: String
    let workspaceID: String?
    let path: String?
    let title: String
    let branch: String?
    let isWorktree: Bool
    let isDirty: Bool
    let status: RelayStatusBucket
    let prNumber: Int?
    let prState: String?
    let added: Int
    let deleted: Int
    let activeSessionCount: Int
    let recentThread: CodexThreadFeedItem?

    init(
        id: String,
        workspaceID: String? = nil,
        path: String? = nil,
        title: String,
        branch: String? = nil,
        isWorktree: Bool = false,
        isDirty: Bool = false,
        status: RelayStatusBucket = .idle,
        prNumber: Int? = nil,
        prState: String? = nil,
        added: Int = 0,
        deleted: Int = 0,
        activeSessionCount: Int = 0,
        recentThread: CodexThreadFeedItem? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.path = path
        self.title = title
        self.branch = branch
        self.isWorktree = isWorktree
        self.isDirty = isDirty
        self.status = status
        self.prNumber = prNumber
        self.prState = prState
        self.added = added
        self.deleted = deleted
        self.activeSessionCount = activeSessionCount
        self.recentThread = recentThread
    }

    var displayTitle: String {
        if let branch = branch?.trimmedNonEmpty {
            return branch
        }
        return title
    }

    var hasDiffStat: Bool {
        added > 0 || deleted > 0
    }

    var formattedPRState: String? {
        guard let raw = prState?.trimmedNonEmpty else { return nil }
        switch raw.lowercased() {
        case "open": return "Open"
        case "merged": return "Merged"
        case "closed": return "Closed"
        case "draft": return "Draft"
        default: return raw.capitalized
        }
    }

    var prDisplayLabel: String? {
        guard let prNumber else { return nil }
        if let state = formattedPRState {
            return "#\(prNumber) · \(state)"
        }
        return "#\(prNumber)"
    }

    static func fromWorktree(
        _ worktree: RelayWorktreeDescriptor,
        workspaceID: String? = nil,
        status: RelayStatusBucket = .idle,
        pr: RelayGitPRInfo? = nil,
        activeSessionCount: Int = 0,
        recentThread: CodexThreadFeedItem? = nil
    ) -> RelaySidebarWorkspaceItem {
        RelaySidebarWorkspaceItem(
            id: worktree.path,
            workspaceID: workspaceID,
            path: worktree.path,
            title: worktree.branch ?? worktree.name,
            branch: worktree.branch,
            isWorktree: !worktree.isMain,
            isDirty: worktree.dirty,
            status: status,
            prNumber: pr?.number,
            prState: pr?.state,
            added: worktree.added,
            deleted: worktree.deleted,
            activeSessionCount: activeSessionCount,
            recentThread: recentThread
        )
    }

    static func from(_ record: RelayWorkspaceRecord) -> RelaySidebarWorkspaceItem {
        let bucket: RelayStatusBucket
        if record.needsInput {
            bucket = .needsInput
        } else if record.hasRunningThread {
            bucket = .running
        } else if let firstStatus = record.threads.first?.status {
            switch firstStatus {
            case .failed, .timeout: bucket = .error
            case .succeeded: bucket = .done
            default: bucket = .idle
            }
        } else {
            bucket = .idle
        }

        return RelaySidebarWorkspaceItem(
            id: record.id,
            workspaceID: record.workspaceID,
            path: record.path,
            title: record.name,
            branch: record.branch,
            isWorktree: record.isWorktree,
            isDirty: record.dirty,
            status: bucket,
            prNumber: record.pr?.number,
            prState: record.pr?.state,
            added: record.added,
            deleted: record.deleted,
            activeSessionCount: record.threads.filter(\.isActive).count,
            recentThread: record.threads.first
        )
    }
}

/// A sidebar folder header: the folder's own name, and where it lives.
///
/// relayd names a folder it found under its browse root by its whole path
/// ("home / ubuntu / Shiprocket / rocketizer-mono"). Shown as one line, every
/// header began "home / ubuntu /" and the part that tells folders apart was
/// the part truncated away. Lead with the folder, put its parent underneath,
/// and write the home directory as `~`.
struct RelaySidebarFolderHeading: Equatable {
    let title: String
    let location: String?

    static func make(name: String, rootPath: String?) -> RelaySidebarFolderHeading {
        let segments = name
            .components(separatedBy: " / ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let path = rootPath?.trimmedNonEmpty.flatMap { $0.hasPrefix("/") ? $0 : nil }

        let title: String
        if let last = segments.last {
            title = last
        } else if let path, let last = lastComponent(of: path) {
            title = last
        } else {
            title = name
        }

        let location: String?
        if let path {
            location = parentLocation(of: path)
        } else if segments.count > 1 {
            location = abbreviated("/" + segments.dropLast().joined(separator: "/"))
        } else {
            location = nil
        }
        return RelaySidebarFolderHeading(title: title, location: location)
    }

    /// `/home/<user>`, `/Users/<user>` and `/root` read as `~`.
    static func abbreviated(_ path: String) -> String {
        for prefix in ["/home/", "/Users/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            guard let user = rest.split(separator: "/", omittingEmptySubsequences: false).first,
                  !user.isEmpty else { return path }
            return "~" + rest.dropFirst(user.count)
        }
        if path == "/root" || path.hasPrefix("/root/") {
            return "~" + path.dropFirst("/root".count)
        }
        return path
    }

    private static func trimmed(_ path: String) -> String {
        var path = path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func lastComponent(of path: String) -> String? {
        let path = trimmed(path)
        guard path != "/" else { return nil }
        return path.split(separator: "/").last.map(String.init)
    }

    /// The folder's parent, or nothing for `/` and the home directory itself.
    private static func parentLocation(of path: String) -> String? {
        let path = trimmed(path)
        guard path != "/", abbreviated(path) != "~" else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? nil : abbreviated(parent)
    }
}

struct RelaySidebarProjectGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let rootPath: String?
    let colorIndex: Int?
    let workspaces: [RelaySidebarWorkspaceItem]

    init(
        id: String,
        name: String,
        rootPath: String? = nil,
        colorIndex: Int? = nil,
        workspaces: [RelaySidebarWorkspaceItem]
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.colorIndex = colorIndex
        self.workspaces = workspaces
    }

    /// What the sidebar header shows for this folder.
    var heading: RelaySidebarFolderHeading {
        RelaySidebarFolderHeading.make(name: name, rootPath: rootPath)
    }

    static func from(_ project: RelayProjectRecord) -> RelaySidebarProjectGroup {
        RelaySidebarProjectGroup(
            id: project.id,
            name: project.name,
            rootPath: project.rootPath,
            colorIndex: nil,
            workspaces: project.workspaces.map(RelaySidebarWorkspaceItem.from)
        )
    }

    /// Derives Projects -> Workspaces directly from `StatusFeedViewModel.feedItems` so the
    /// sidebar always shows real live data even before worktrees are fetched or configured.
    static func fallbackProjects(
        from feedItems: [CodexThreadFeedItem],
        approvals: [CodexApproval] = []
    ) -> [RelaySidebarProjectGroup] {
        guard !feedItems.isEmpty else { return [] }

        let approvalJobIDs = Set(approvals.map(\.jobId))
        var groupedOrder: [String] = []
        var groupedItems: [String: [CodexThreadFeedItem]] = [:]

        for item in feedItems {
            let groupKey = item.workspaceID?.trimmedNonEmpty
                ?? item.folderPath?.trimmedNonEmpty
                ?? item.workspaceLabel
            if groupedItems[groupKey] == nil {
                groupedOrder.append(groupKey)
            }
            groupedItems[groupKey, default: []].append(item)
        }

        return groupedOrder.compactMap { key in
            guard let items = groupedItems[key], let latest = items.first else { return nil }
            let projectName = latest.workspaceLabel.trimmedNonEmpty ?? key
            let rootPath = latest.folderPath

            // Group distinct folders inside the same workspace if worktree paths are present.
            var folderOrder: [String] = []
            var byFolder: [String: [CodexThreadFeedItem]] = [:]
            for item in items {
                let folderKey = item.folderPath ?? key
                if byFolder[folderKey] == nil {
                    folderOrder.append(folderKey)
                }
                byFolder[folderKey, default: []].append(item)
            }

            let workspaces: [RelaySidebarWorkspaceItem] = folderOrder.compactMap { folderKey in
                guard let folderItems = byFolder[folderKey], let topItem = folderItems.first else {
                    return nil
                }
                let activeCount = folderItems.filter(\.isActive).count
                let bucket = dominantStatus(for: folderItems, approvalJobIDs: approvalJobIDs)
                let folderPath = topItem.folderPath
                let isWorktree = folderOrder.count > 1 && folderKey != rootPath
                let title: String
                if isWorktree, let folderPath {
                    title = URL(fileURLWithPath: folderPath).lastPathComponent
                } else {
                    title = "main"
                }

                return RelaySidebarWorkspaceItem(
                    id: "\(key)::\(folderKey)",
                    workspaceID: topItem.workspaceID,
                    path: folderPath,
                    title: title,
                    branch: nil,
                    isWorktree: isWorktree,
                    isDirty: false,
                    status: bucket,
                    prNumber: nil,
                    prState: nil,
                    added: 0,
                    deleted: 0,
                    activeSessionCount: activeCount,
                    recentThread: topItem
                )
            }

            return RelaySidebarProjectGroup(
                id: key,
                name: projectName,
                rootPath: rootPath,
                colorIndex: nil,
                workspaces: workspaces
            )
        }
    }

    private static func dominantStatus(
        for items: [CodexThreadFeedItem],
        approvalJobIDs: Set<String>
    ) -> RelayStatusBucket {
        if items.contains(where: { item in
            item.status == .waitingForApproval
                || (item.jobID.map { approvalJobIDs.contains($0) } ?? false)
        }) {
            return .needsInput
        }
        if items.contains(where: \.isActive) {
            return .running
        }
        if let first = items.first {
            switch first.status {
            case .failed, .timeout:
                return .error
            case .succeeded:
                return .done
            default:
                return .idle
            }
        }
        return .idle
    }
}

// MARK: - New Workspace Request

struct RelayNewWorkspaceRequest: Equatable, Hashable {
    enum Isolation: String, CaseIterable, Identifiable {
        case projectDirectory
        case newGitWorktree

        var id: String { rawValue }

        var title: String {
            switch self {
            case .projectDirectory: return "Project directory"
            case .newGitWorktree: return "New git worktree"
            }
        }

        var subtitle: String {
            switch self {
            case .projectDirectory: return "Work directly in the main project folder"
            case .newGitWorktree: return "Create an isolated branch and directory"
            }
        }
    }

    enum LaunchMode: String, CaseIterable, Identifiable {
        case agent
        case terminal

        var id: String { rawValue }

        var title: String {
            switch self {
            case .agent: return "Agent"
            case .terminal: return "Terminal"
            }
        }

        var systemImage: String {
            switch self {
            case .agent: return "bubble.left.and.bubble.right"
            case .terminal: return "terminal"
            }
        }
    }

    let projectID: String?
    let projectName: String
    let projectRootPath: String?
    let isolation: Isolation
    let branchName: String?
    let baseBranch: String?
    let launchMode: LaunchMode
}

// MARK: - Workspaces Sidebar

/// Paseo-inspired Projects -> Workspaces left sidebar (`surfaceSidebar`, calm precision).
/// Renders grouped projects and worktrees with fixed-rail live status indicators, PR badges,
/// diff stats, long-press row actions, searchable sessions, and a fixed multi-host footer.
struct RelayWorkspacesSidebar: View {
    @ObservedObject var feed: StatusFeedViewModel
    @ObservedObject var nodeStore: RelayNodeStore
    var identityStore: ClientIdentityStore?
    var powerModel: RelayMachinePowerModel?
    var projects: [RelaySidebarProjectGroup]
    var selectedWorkspaceID: String?
    var selectedWorkspacePath: String?
    var selectedThreadID: String?
    var pendingHandoffCount: Int
    var pagerTriggeredCount: Int

    let onSelectWorkspace: (RelaySidebarWorkspaceItem) -> Void
    let onSelectThread: (CodexThreadFeedItem) -> Void
    var onNewAgent: ((RelaySidebarWorkspaceItem) -> Void)?
    var onOpenTerminal: ((RelaySidebarWorkspaceItem) -> Void)?
    var onViewChanges: ((RelaySidebarWorkspaceItem) -> Void)?
    var onArchiveWorkspace: ((RelaySidebarWorkspaceItem) -> Void)?
    var onCreateWorkspace: ((RelayNewWorkspaceRequest) -> Void)?
    var onNewChat: (() -> Void)?
    var onOpenSessions: (() -> Void)?
    var onBrowseFolders: (() -> Void)?
    var onOpenHandoffs: (() -> Void)?
    var onOpenPager: (() -> Void)?
    var onSelectHost: ((RelayPairedNode) -> Void)?
    var onAddHost: (() -> Void)?
    let onOpenSettings: () -> Void

    @Environment(\.relayTheme) private var theme

    private enum SidebarSheet: Identifiable {
        case hostSwitcher
        case newWorkspace(project: RelaySidebarProjectGroup?, isolation: RelayNewWorkspaceRequest.Isolation)

        var id: String {
            switch self {
            case .hostSwitcher:
                return "host-switcher"
            case .newWorkspace(let project, let isolation):
                return "new-workspace-\(project?.id ?? "none")-\(isolation.rawValue)"
            }
        }
    }

    @State private var isSearchVisible = false
    @State private var showingInlineSessions = false
    @State private var searchText = ""
    @State private var activeSheet: SidebarSheet?
    @State private var pendingAddHost = false
    @State private var pendingSelectHost: RelayPairedNode?
    @State private var workspacePendingArchive: RelaySidebarWorkspaceItem?

    init(
        feed: StatusFeedViewModel,
        nodeStore: RelayNodeStore,
        identityStore: ClientIdentityStore? = nil,
        powerModel: RelayMachinePowerModel? = nil,
        projects: [RelaySidebarProjectGroup] = [],
        selectedWorkspaceID: String? = nil,
        selectedWorkspacePath: String? = nil,
        selectedThreadID: String? = nil,
        pendingHandoffCount: Int = 0,
        pagerTriggeredCount: Int = 0,
        onSelectWorkspace: @escaping (RelaySidebarWorkspaceItem) -> Void,
        onSelectThread: @escaping (CodexThreadFeedItem) -> Void,
        onNewAgent: ((RelaySidebarWorkspaceItem) -> Void)? = nil,
        onOpenTerminal: ((RelaySidebarWorkspaceItem) -> Void)? = nil,
        onViewChanges: ((RelaySidebarWorkspaceItem) -> Void)? = nil,
        onArchiveWorkspace: ((RelaySidebarWorkspaceItem) -> Void)? = nil,
        onCreateWorkspace: ((RelayNewWorkspaceRequest) -> Void)? = nil,
        onNewChat: (() -> Void)? = nil,
        onOpenSessions: (() -> Void)? = nil,
        onBrowseFolders: (() -> Void)? = nil,
        onOpenHandoffs: (() -> Void)? = nil,
        onOpenPager: (() -> Void)? = nil,
        onSelectHost: ((RelayPairedNode) -> Void)? = nil,
        onAddHost: (() -> Void)? = nil,
        onOpenSettings: @escaping () -> Void
    ) {
        self.feed = feed
        self.nodeStore = nodeStore
        self.identityStore = identityStore
        self.powerModel = powerModel
        self.projects = projects
        self.selectedWorkspaceID = selectedWorkspaceID
        self.selectedWorkspacePath = selectedWorkspacePath
        self.selectedThreadID = selectedThreadID
        self.pendingHandoffCount = pendingHandoffCount
        self.pagerTriggeredCount = pagerTriggeredCount
        self.onSelectWorkspace = onSelectWorkspace
        self.onSelectThread = onSelectThread
        self.onNewAgent = onNewAgent
        self.onOpenTerminal = onOpenTerminal
        self.onViewChanges = onViewChanges
        self.onArchiveWorkspace = onArchiveWorkspace
        self.onCreateWorkspace = onCreateWorkspace
        self.onNewChat = onNewChat
        self.onOpenSessions = onOpenSessions
        self.onBrowseFolders = onBrowseFolders
        self.onOpenHandoffs = onOpenHandoffs
        self.onOpenPager = onOpenPager
        self.onSelectHost = onSelectHost
        self.onAddHost = onAddHost
        self.onOpenSettings = onOpenSettings
    }

    private var effectiveProjects: [RelaySidebarProjectGroup] {
        if !projects.isEmpty {
            return projects
        }
        return RelaySidebarProjectGroup.fallbackProjects(
            from: feed.feedItems,
            approvals: feed.approvals
        )
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isFiltering: Bool {
        !trimmedQuery.isEmpty
    }

    private var filteredProjects: [RelaySidebarProjectGroup] {
        guard isFiltering else { return effectiveProjects }
        return effectiveProjects.compactMap { project in
            if project.name.localizedCaseInsensitiveContains(trimmedQuery) {
                return project
            }
            let matchingWorkspaces = project.workspaces.filter { workspace in
                workspace.displayTitle.localizedCaseInsensitiveContains(trimmedQuery)
                    || workspace.title.localizedCaseInsensitiveContains(trimmedQuery)
                    || (workspace.recentThread?.title.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
            }
            guard !matchingWorkspaces.isEmpty else { return nil }
            return RelaySidebarProjectGroup(
                id: project.id,
                name: project.name,
                rootPath: project.rootPath,
                colorIndex: project.colorIndex,
                workspaces: matchingWorkspaces
            )
        }
    }

    private var filteredSessions: [CodexThreadFeedItem] {
        guard isFiltering else { return feed.feedItems }
        return feed.feedItems.filter { item in
            item.title.localizedCaseInsensitiveContains(trimmedQuery)
                || item.workspaceLabel.localizedCaseInsensitiveContains(trimmedQuery)
                || item.preview.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var activeSessionTotal: Int {
        feed.feedItems.filter(\.isActive).count
    }

    /// "Not refreshed since 4:12 PM" — the list is on screen but could not be
    /// brought up to date.
    private var staleListLabel: String {
        guard let asOf = feed.staleListAsOf else { return "Not refreshed" }
        return "Not refreshed since \(asOf.formatted(date: .omitted, time: .shortened))"
    }

    private var activeHostName: String {
        if let name = nodeStore.pairedNode?.nodeName.trimmedNonEmpty {
            return name
        }
        if AppConfiguration.hasConfiguredPersonalInstall {
            return AppConfiguration.codexBaseURL.host ?? "Linked machine"
        }
        return "No host"
    }

    private var activeHostStatusBucket: RelayStatusBucket {
        guard nodeStore.hasMachine else { return .idle }
        guard let powerModel else { return .done }
        switch powerModel.status {
        case .on, .unknown, .unavailable:
            return .done
        case .starting, .stopping, .loading:
            return .needsInput
        case .off:
            return .error
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            ScrollView {
                // Spacing is set per block: a pinned folder header sits 2 pt
                // above its first row, which stack spacing would widen.
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if showingInlineSessions || isFiltering {
                        sessionsSearchContent
                    } else {
                        projectsContent
                    }

                    if feed.isListStale {
                        Label(staleListLabel, systemImage: "clock.arrow.circlepath")
                            .font(RelayTheme.footnoteFont)
                            .foregroundStyle(theme.foregroundExtraMuted)
                            .padding(.horizontal, RelaySpace.md)
                            .padding(.top, RelaySpace.xs)
                    }
                }
                .padding(.horizontal, RelaySpace.sm)
                .padding(.top, RelaySpace.md)
                .padding(.bottom, RelaySpace.xl)
            }
            .scrollDismissesKeyboard(.interactively)

            footerSection
        }
        .background(theme.surfaceSidebar.ignoresSafeArea(edges: .vertical))
        .accessibilityIdentifier("relay-workspaces-sidebar")
        .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
            switch sheet {
            case .hostSwitcher:
                RelayHostSwitcherSheet(
                    nodeStore: nodeStore,
                    identityStore: identityStore,
                    powerModel: powerModel,
                    onSelectHost: { host in
                        pendingSelectHost = host
                        activeSheet = nil
                    },
                    onAddHost: {
                        pendingAddHost = true
                        activeSheet = nil
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .newWorkspace(let preselectedProject, let initialIsolation):
                RelayNewWorkspaceSheet(
                    projects: effectiveProjects,
                    preselectedProject: preselectedProject,
                    initialIsolation: initialIsolation,
                    onSubmit: { request in
                        activeSheet = nil
                        if let onCreateWorkspace {
                            onCreateWorkspace(request)
                        } else {
                            onNewChat?()
                        }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .confirmationDialog(
            "Archive \(workspacePendingArchive?.displayTitle ?? "workspace")?",
            isPresented: Binding(
                get: { workspacePendingArchive != nil },
                set: { if !$0 { workspacePendingArchive = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = workspacePendingArchive {
                Button("Archive workspace", role: .destructive) {
                    workspacePendingArchive = nil
                    onArchiveWorkspace?(target)
                }
            }
            Button("Cancel", role: .cancel) {
                workspacePendingArchive = nil
            }
        } message: {
            Text("This workspace has uncommitted changes. Archiving removes the worktree directory from disk.")
        }
    }

    // MARK: - Header Actions

    /// Top of the sidebar: one switch between the two ways to find work
    /// (by workspace, or every session newest-first) and a search field that
    /// covers both.
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: RelaySpace.md) {
            HStack(spacing: RelaySpace.sm) {
                sidebarModePicker

                RelayToolbarIconButton(
                    systemImage: isSearchVisible ? "xmark" : "magnifyingglass",
                    accessibilityLabel: isSearchVisible ? "Close search" : "Search sessions and workspaces",
                    iconSize: 16,
                    isSelected: isSearchVisible,
                    isMuted: true
                ) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        if isSearchVisible {
                            searchText = ""
                            isSearchVisible = false
                        } else {
                            isSearchVisible = true
                        }
                    }
                }
                .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
            }

            if isSearchVisible {
                HStack(spacing: RelaySpace.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(theme.foregroundMuted)

                    TextField(
                        "Search",
                        text: $searchText,
                        prompt: Text("Search workspaces and sessions")
                            .foregroundStyle(theme.foregroundExtraMuted)
                    )
                    .font(RelayTheme.calloutFont)
                    .foregroundStyle(theme.foreground)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("relay-sidebar-search")

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(theme.foregroundExtraMuted)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, RelaySpace.md)
                .padding(.trailing, RelaySpace.xs)
                .frame(height: 40)
                .background(theme.fieldFill, in: RoundedRectangle(cornerRadius: RelayRadius.sm + 2, style: .continuous))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if pendingHandoffCount > 0, let onOpenHandoffs {
                Button(action: onOpenHandoffs) {
                    HStack(spacing: RelaySpace.md) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(theme.foregroundMuted)
                            .frame(width: 22, alignment: .center)

                        Text("Handoffs from desktop")
                            .font(RelayTheme.calloutFont)
                            .foregroundStyle(theme.foreground)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        RelayStatusBadge("\(pendingHandoffCount)", bucket: .needsInput, compact: true)
                    }
                    .padding(.horizontal, RelaySpace.md)
                    .frame(minHeight: RelayHitTarget.minimum)
                    .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.sm + 2, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(RelaySidebarPressStyle(highlight: theme.surfaceSidebarHover))
                .accessibilityIdentifier("relay-sidebar-handoffs")
            }
        }
        .padding(.leading, RelaySpace.md)
        .padding(.trailing, RelaySpace.xs)
        .padding(.top, RelaySpace.sm)
        .padding(.bottom, RelaySpace.md)
    }

    /// "Workspaces | Sessions" as one segmented control, so it is clear these
    /// are two views of the same list rather than a button and a destination.
    private var sidebarModePicker: some View {
        RelaySegmentedControl(
            segments: [
                .init(false, "Workspaces", accessibilityIdentifier: "relay-sidebar-workspaces"),
                .init(
                    true,
                    "Sessions",
                    badge: activeSessionTotal > 0 ? "\(activeSessionTotal)" : nil,
                    accessibilityIdentifier: "relay-sidebar-sessions"
                )
            ],
            selection: showingInlineSessions
        ) { showSessions in
            if !showSessions {
                showingInlineSessions = false
            } else if let onOpenSessions {
                onOpenSessions()
            } else {
                showingInlineSessions = true
            }
        }
    }

    // MARK: - Projects -> Workspaces Tree

    @ViewBuilder
    private var projectsContent: some View {
        if effectiveProjects.isEmpty {
            VStack(alignment: .leading, spacing: RelaySpace.md) {
                Text("No workspaces yet")
                    .font(RelayTheme.headlineFont)
                    .foregroundStyle(theme.foreground)
                RelayButton("New workspace", variant: .secondary, size: .sm, systemImage: "plus") {
                    presentNewWorkspace(for: nil, isolation: .projectDirectory)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, RelaySpace.md)
            .padding(.top, RelaySpace.sm)
        } else {
            // The header stays pinned while its rows scroll under it, so a
            // long list of worktrees never loses the folder it belongs to.
            ForEach(effectiveProjects) { project in
                Section {
                    projectRows(project)
                        .padding(.bottom, RelaySpace.sm * 2)
                } header: {
                    // The bottom inset keeps a row sliding under the pinned
                    // header clear of the location line.
                    projectHeader(project)
                        .padding(.bottom, RelaySpace.xs)
                        .padding(.horizontal, RelaySpace.sm)
                        .background(theme.surfaceSidebar)
                        .padding(.horizontal, -RelaySpace.sm)
                }
            }
        }
    }

    /// Unpinned, for the search results.
    private func projectSection(_ project: RelaySidebarProjectGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            projectHeader(project)
            projectRows(project)
        }
        .padding(.bottom, RelaySpace.sm)
    }

    private func projectHeader(_ project: RelaySidebarProjectGroup) -> some View {
        let heading = project.heading
        return HStack(spacing: RelaySpace.md - 2) {
            RelayProjectIcon(
                name: heading.title,
                seed: project.rootPath ?? project.name,
                colorIndex: project.colorIndex,
                size: 22
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(heading.title)
                    .font(RelayTheme.uiFont(15, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let location = heading.location {
                    Text(location)
                        .font(RelayTheme.monoFont(11.5))
                        .foregroundStyle(theme.foregroundExtraMuted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            Button {
                presentNewWorkspace(for: project, isolation: .newGitWorktree)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(theme.foregroundMuted)
                    .frame(width: RelayHitTarget.minimum, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RelaySidebarIconPressStyle(highlight: theme.interactionHighlight))
            .accessibilityLabel("New workspace in \(heading.title)")
        }
        .padding(.leading, RelaySpace.sm + 2)
        .frame(minHeight: 44)
        .accessibilityIdentifier("relay-sidebar-project-\(project.id)")
    }

    private func projectRows(_ project: RelaySidebarProjectGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(project.workspaces) { workspace in
                workspaceRow(workspace, in: project)
            }
        }
    }

    private func workspaceRow(
        _ workspace: RelaySidebarWorkspaceItem,
        in project: RelaySidebarProjectGroup
    ) -> some View {
        let selected = isWorkspaceSelected(workspace)
        let shape = RoundedRectangle(cornerRadius: RelayRadius.sm + 2, style: .continuous)

        // The whole row is the target; its actions are a long-press away, so
        // the list reads as names and facts rather than a column of buttons.
        return Button {
            onSelectWorkspace(workspace)
        } label: {
            HStack(alignment: .top, spacing: RelaySpace.md - 2) {
                // Fixed leading rail — no horizontal shift across states.
                workspaceLeadingIndicator(workspace, isSelected: selected)
                    .frame(width: 22, height: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 3) {
                    Text(workspace.displayTitle)
                        .font(RelayTheme.uiFont(15, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? theme.foreground : theme.foregroundMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if hasMetaLine(for: workspace) {
                        workspaceMetaLine(workspace)
                    }
                }
            }
            .padding(.leading, RelaySpace.sm + 2)
            .padding(.trailing, RelaySpace.md)
            .padding(.vertical, RelaySpace.sm + 2)
            .frame(maxWidth: .infinity, minHeight: RelayHitTarget.minimum, alignment: .leading)
            .background(selected ? theme.surfaceSidebarSelected : Color.clear, in: shape)
            .contentShape(.interaction, Rectangle())
            .contentShape(.contextMenuPreview, shape)
        }
        .buttonStyle(RelaySidebarPressStyle(highlight: theme.surfaceSidebarHover))
        .contextMenu { workspaceActions(workspace, in: project) }
        .accessibilityIdentifier("relay-sidebar-workspace-\(workspace.id)")
    }

    @ViewBuilder
    private func workspaceActions(
        _ workspace: RelaySidebarWorkspaceItem,
        in project: RelaySidebarProjectGroup
    ) -> some View {
        Button {
            if let onNewAgent {
                onNewAgent(workspace)
            } else {
                onSelectWorkspace(workspace)
            }
        } label: {
            Label("New chat", systemImage: "square.and.pencil")
        }

        if let onOpenTerminal {
            Button {
                onOpenTerminal(workspace)
            } label: {
                Label("Open terminal", systemImage: "terminal")
            }
        }

        if let onViewChanges {
            Button {
                onViewChanges(workspace)
            } label: {
                Label("View changes", systemImage: "plus.forwardslash.minus")
            }
        }

        Button {
            presentNewWorkspace(for: project, isolation: .newGitWorktree)
        } label: {
            Label("New worktree", systemImage: "arrow.triangle.branch")
        }

        if workspace.isWorktree, onArchiveWorkspace != nil {
            Divider()
            Button(role: .destructive) {
                handleArchiveRequest(workspace)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
        }
    }

    /// The rail says what kind of workspace this is (the project folder or a
    /// worktree), and only changes for work in progress or work waiting on you.
    @ViewBuilder
    private func workspaceLeadingIndicator(
        _ workspace: RelaySidebarWorkspaceItem,
        isSelected: Bool
    ) -> some View {
        switch workspace.status {
        case .running:
            RelayStatusRing(isActive: true, size: 13, lineWidth: 1.5)
        case .needsInput:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.statusWarning)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.statusDanger)
        case .idle, .done:
            Image(systemName: workspace.isWorktree ? "arrow.triangle.branch" : "folder")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isSelected ? theme.foregroundMuted : theme.foregroundExtraMuted)
        }
    }

    private func hasMetaLine(for workspace: RelaySidebarWorkspaceItem) -> Bool {
        if workspace.status == .needsInput { return true }
        if workspace.prDisplayLabel != nil { return true }
        if workspace.hasDiffStat { return true }
        if workspace.activeSessionCount > 1 { return true }
        if let title = workspace.recentThread?.title.trimmedNonEmpty,
           title.caseInsensitiveCompare(workspace.displayTitle) != .orderedSame {
            return true
        }
        return false
    }

    /// One line of facts, in priority order: waiting on you, the pull request,
    /// the uncommitted diff — else the latest conversation's title.
    @ViewBuilder
    private func workspaceMetaLine(_ workspace: RelaySidebarWorkspaceItem) -> some View {
        HStack(spacing: 6) {
            if workspace.status == .needsInput {
                Text("Needs approval")
                    .foregroundStyle(theme.statusWarning)
                    .lineLimit(1)
            }

            if let prLabel = workspace.prDisplayLabel {
                if workspace.status == .needsInput {
                    metaSeparator
                }
                HStack(spacing: 3) {
                    Image(systemName: prIconName(for: workspace.prState))
                        .font(.system(size: 10, weight: .semibold))
                    Text(prLabel)
                        .lineLimit(1)
                }
                .foregroundStyle(theme.foregroundMuted)
                .fixedSize()
            }

            if workspace.hasDiffStat {
                if workspace.status == .needsInput || workspace.prDisplayLabel != nil {
                    metaSeparator
                }
                RelayDiffStatView(additions: workspace.added, deletions: workspace.deleted)
            }

            if workspace.status != .needsInput,
               workspace.prDisplayLabel == nil,
               !workspace.hasDiffStat {
                if let previewTitle = workspace.recentThread?.title.trimmedNonEmpty,
                   previewTitle.caseInsensitiveCompare(workspace.displayTitle) != .orderedSame {
                    Text(previewTitle)
                        .foregroundStyle(theme.foregroundExtraMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if workspace.activeSessionCount > 1 {
                    Text("\(workspace.activeSessionCount) running")
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                }
            }
        }
        .font(RelayTheme.footnoteFont)
    }

    private var metaSeparator: some View {
        Text("·").foregroundStyle(theme.foregroundExtraMuted)
    }

    private func prIconName(for state: String?) -> String {
        switch state?.lowercased() {
        case "merged": return "arrow.triangle.merge"
        default: return "arrow.triangle.pull"
        }
    }

    private func prColor(for state: String?) -> Color {
        switch state?.lowercased() {
        case "open": return theme.statusSuccess
        case "merged": return theme.statusMerged
        case "closed": return theme.statusDanger
        default: return theme.foregroundMuted
        }
    }

    private func isWorkspaceSelected(_ workspace: RelaySidebarWorkspaceItem) -> Bool {
        if let selectedPath = selectedWorkspacePath?.trimmedNonEmpty,
           let itemPath = workspace.path?.trimmedNonEmpty {
            return selectedPath == itemPath
        }
        if let selectedWorkspaceID = selectedWorkspaceID?.trimmedNonEmpty {
            if let itemWorkspaceID = workspace.workspaceID?.trimmedNonEmpty,
               itemWorkspaceID == selectedWorkspaceID {
                return true
            }
            if workspace.id == selectedWorkspaceID {
                return true
            }
        }
        if let recent = workspace.recentThread,
           Self.matchesSessionSelection(recent, selectedID: selectedThreadID) {
            return true
        }
        return false
    }

    nonisolated static func matchesSessionSelection(_ item: CodexThreadFeedItem, selectedID: String?) -> Bool {
        guard let selected = selectedID?.trimmedNonEmpty else { return false }
        if item.id == selected { return true }
        if let sessionID = item.sessionID?.trimmedNonEmpty, sessionID == selected { return true }
        if let jobID = item.jobID?.trimmedNonEmpty, jobID == selected { return true }
        return false
    }

    // MARK: - Search & All Sessions Inline Content

    @ViewBuilder
    private var sessionsSearchContent: some View {
        if isFiltering && !filteredProjects.isEmpty {
            VStack(alignment: .leading, spacing: RelaySpace.xs) {
                sidebarSectionLabel("Workspaces")

                ForEach(filteredProjects) { project in
                    projectSection(project)
                }
            }
            .padding(.bottom, RelaySpace.sm)
        }

        VStack(alignment: .leading, spacing: 2) {
            if isFiltering {
                sidebarSectionLabel("Sessions")
                    .padding(.top, filteredProjects.isEmpty ? 0 : RelaySpace.xs)
            }

            if filteredSessions.isEmpty {
                Text(isFiltering ? "No matching sessions" : "No sessions yet")
                    .font(RelayTheme.subheadlineFont)
                    .foregroundStyle(theme.foregroundMuted)
                    .padding(.horizontal, RelaySpace.md)
                    .padding(.vertical, RelaySpace.lg)
            } else {
                ForEach(filteredSessions) { item in
                    sessionRow(item)
                }
            }
        }
        .padding(.bottom, RelaySpace.sm)
    }

    private func sidebarSectionLabel(_ title: String) -> some View {
        Text(title)
            .font(RelayTheme.sectionFont)
            .foregroundStyle(theme.foregroundMuted)
            .padding(.horizontal, RelaySpace.md - 2)
            .padding(.bottom, RelaySpace.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private func sessionRow(_ item: CodexThreadFeedItem) -> some View {
        let isSelected = Self.matchesSessionSelection(item, selectedID: selectedThreadID)
        let bucket = statusBucket(for: item)

        return Button {
            onSelectThread(item)
        } label: {
            HStack(alignment: .top, spacing: RelaySpace.md - 2) {
                Group {
                    if bucket == .running {
                        RelayStatusRing(isActive: true, size: 13, lineWidth: 1.5)
                    } else if bucket == .needsInput {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.statusWarning)
                    } else {
                        RelayProviderMark(provider: provider(for: item), size: 15)
                    }
                }
                .frame(width: 22, height: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(RelayTheme.uiFont(15, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? theme.foreground : theme.foreground.opacity(0.88))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 5) {
                        Text(item.workspaceLabel)
                            .lineLimit(1)
                        if item.status == .waitingForApproval {
                            Text("·")
                            Text("Needs approval")
                                .foregroundStyle(theme.statusWarning)
                        } else if item.isActive {
                            Text("·")
                            Text("Working")
                        } else if item.status == .failed || item.status == .timeout {
                            Text("·")
                            Text(item.status?.label ?? "Failed")
                                .foregroundStyle(theme.statusDanger)
                        } else if let updatedAt = item.updatedAt {
                            Text("·")
                            Text(RelayRelativeTime.short(updatedAt))
                                .fixedSize()
                        }
                    }
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                }
            }
            .padding(.horizontal, RelaySpace.sm + 2)
            .padding(.vertical, RelaySpace.sm + 2)
            .frame(maxWidth: .infinity, minHeight: RelayHitTarget.minimum, alignment: .leading)
            .background(
                isSelected ? theme.surfaceSidebarSelected : Color.clear,
                in: RoundedRectangle(cornerRadius: RelayRadius.sm + 2, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(RelaySidebarPressStyle(highlight: theme.surfaceSidebarHover))
        .accessibilityIdentifier("relay-recent-chat-\(item.id)")
    }

    private func provider(for item: CodexThreadFeedItem) -> CodexProvider {
        switch item.source {
        case .thread(let thread): return thread.provider
        case .pendingJob(let job): return job.provider
        }
    }

    private func statusBucket(for item: CodexThreadFeedItem) -> RelayStatusBucket {
        if item.status == .waitingForApproval { return .needsInput }
        if item.isActive { return .running }
        if item.status == .failed || item.status == .timeout { return .error }
        if item.status == .succeeded { return .done }
        return .idle
    }

    // MARK: - Fixed Footer

    private var footerSection: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            HStack(spacing: 0) {
                Button {
                    activeSheet = .hostSwitcher
                } label: {
                    HStack(spacing: RelaySpace.sm + 2) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(theme.foregroundMuted)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(activeHostName)
                                .font(RelayTheme.uiFont(15, weight: .medium))
                                .foregroundStyle(theme.foreground)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let state = activeHostStateWord {
                                Text(state.text)
                                    .font(RelayTheme.footnoteFont)
                                    .foregroundStyle(state.color)
                                    .lineLimit(1)
                            }
                        }

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.foregroundExtraMuted)
                    }
                    .padding(.horizontal, RelaySpace.sm + 2)
                    .frame(minHeight: RelayHitTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RelaySidebarPressStyle(highlight: theme.interactionHighlight))
                .accessibilityLabel("Machine: \(activeHostName)\(activeHostStateWord.map { ", \($0.text)" } ?? "")")
                .accessibilityHint("Switch paired machine")
                .accessibilityIdentifier("relay-sidebar-host-pill")

                Spacer(minLength: RelaySpace.xs)

                // Everything that adds or opens work, behind one "+".
                Menu {
                    Button {
                        if effectiveProjects.isEmpty, let onNewChat, onCreateWorkspace == nil {
                            onNewChat()
                        } else {
                            presentNewWorkspace(for: effectiveProjects.first, isolation: .projectDirectory)
                        }
                    } label: {
                        Label("New workspace", systemImage: "plus.rectangle.on.folder")
                    }
                    if let onBrowseFolders {
                        Button(action: onBrowseFolders) {
                            Label("Browse folders", systemImage: "folder")
                        }
                        .accessibilityIdentifier("relay-sidebar-browse-folders")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(theme.foregroundMuted)
                        .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Add")
                .accessibilityIdentifier("relay-new-chat")

                if let onOpenPager {
                    Button(action: onOpenPager) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: pagerTriggeredCount > 0 ? "bell.badge.fill" : "bell")
                                .font(.system(size: 17, weight: .regular))
                                .foregroundStyle(pagerTriggeredCount > 0 ? theme.statusDanger : theme.foregroundMuted)
                                .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                            if pagerTriggeredCount > 0 {
                                Text("\(min(pagerTriggeredCount, 99))")
                                    .font(RelayTheme.uiFont(10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(theme.statusDanger, in: Capsule())
                                    .offset(x: -4, y: 6)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RelaySidebarPressStyle(highlight: theme.interactionHighlight))
                    .accessibilityLabel(pagerTriggeredCount > 0 ? "On-Call Pager, \(pagerTriggeredCount) firing" : "On-Call Pager")
                    .accessibilityIdentifier("relay-sidebar-pager")
                }

                RelayToolbarIconButton(
                    systemImage: "gearshape",
                    accessibilityLabel: "Settings",
                    iconSize: 17,
                    weight: .regular,
                    isMuted: true,
                    hitSize: RelayHitTarget.minimum,
                    action: onOpenSettings
                )
                .frame(width: RelayHitTarget.minimum, height: RelayHitTarget.minimum)
                .accessibilityIdentifier("relay-sidebar-settings")
            }
            .padding(.horizontal, RelaySpace.sm)
            .padding(.vertical, RelaySpace.sm)
            .background(theme.surfaceSidebar)
        }
    }

    /// The machine's state in words, only when it is not simply on — an
    /// "online" dot on every launch said nothing.
    private var activeHostStateWord: (text: String, color: Color)? {
        guard nodeStore.hasMachine else { return ("Not paired", theme.foregroundMuted) }
        guard let powerModel else { return nil }
        switch powerModel.status {
        case .on, .unknown, .unavailable, .loading:
            return nil
        case .starting:
            return ("Starting…", theme.statusWarning)
        case .stopping:
            return ("Stopping…", theme.statusWarning)
        case .off:
            return ("Off", theme.foregroundMuted)
        }
    }

    // MARK: - Helpers

    private func presentNewWorkspace(
        for project: RelaySidebarProjectGroup?,
        isolation: RelayNewWorkspaceRequest.Isolation
    ) {
        activeSheet = .newWorkspace(
            project: project ?? effectiveProjects.first,
            isolation: isolation
        )
    }

    private func handleSheetDismiss() {
        if pendingAddHost {
            pendingAddHost = false
            onAddHost?()
        } else if let host = pendingSelectHost {
            pendingSelectHost = nil
            if let onSelectHost {
                onSelectHost(host)
            } else if host.nodeID != nodeStore.activeHostID {
                identityStore?.activateHostMaterial(for: host.host ?? host.nodeID)
                nodeStore.selectHost(id: host.nodeID)
            }
        }
    }

    private func handleArchiveRequest(_ workspace: RelaySidebarWorkspaceItem) {
        // Paseo design rule §14: confirm archive only when worktree has uncommitted changes.
        if workspace.isDirty {
            workspacePendingArchive = workspace
        } else {
            onArchiveWorkspace?(workspace)
        }
    }
}

// MARK: - New Workspace / Worktree Sheet

struct RelayNewWorkspaceSheet: View {
    let projects: [RelaySidebarProjectGroup]
    let preselectedProject: RelaySidebarProjectGroup?
    let initialIsolation: RelayNewWorkspaceRequest.Isolation
    let onSubmit: (RelayNewWorkspaceRequest) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    @State private var selectedProjectID: String
    @State private var customProjectName: String = ""
    @State private var isolation: RelayNewWorkspaceRequest.Isolation
    @State private var branchName: String = ""
    @State private var baseBranch: String = "main"
    @State private var launchMode: RelayNewWorkspaceRequest.LaunchMode = .agent

    init(
        projects: [RelaySidebarProjectGroup],
        preselectedProject: RelaySidebarProjectGroup? = nil,
        initialIsolation: RelayNewWorkspaceRequest.Isolation = .newGitWorktree,
        onSubmit: @escaping (RelayNewWorkspaceRequest) -> Void
    ) {
        self.projects = projects
        self.preselectedProject = preselectedProject
        self.initialIsolation = initialIsolation
        self.onSubmit = onSubmit
        let initialID = preselectedProject?.id ?? projects.first?.id ?? ""
        _selectedProjectID = State(initialValue: initialID)
        _isolation = State(initialValue: initialIsolation)
    }

    private var selectedProject: RelaySidebarProjectGroup? {
        projects.first(where: { $0.id == selectedProjectID }) ?? preselectedProject ?? projects.first
    }

    private var canSubmit: Bool {
        if selectedProject != nil { return true }
        return !customProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "New workspace",
                subtitle: selectedProject?.name,
                systemImage: "folder.badge.plus",
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    RelaySettingsSection("Project") {
                        RelaySettingsCard {
                            if projects.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Project name")
                                        .font(RelayTheme.uiFont(13, weight: .medium))
                                        .foregroundStyle(theme.foregroundMuted)
                                    TextField("e.g. my-app", text: $customProjectName)
                                        .font(RelayTheme.uiFont(15, weight: .regular))
                                        .foregroundStyle(theme.foreground)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                            } else {
                                ForEach(Array(projects.enumerated()), id: \.element.id) { index, project in
                                    let isSelected = project.id == selectedProjectID
                                    RelaySettingsRow(
                                        project.name,
                                        subtitle: project.rootPath,
                                        showsTopDivider: index > 0,
                                        action: { selectedProjectID = project.id }
                                    ) {
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(theme.foreground)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    RelaySettingsSection("Isolation") {
                        RelaySettingsCard {
                            ForEach(Array(RelayNewWorkspaceRequest.Isolation.allCases.enumerated()), id: \.element.id) { index, option in
                                let isSelected = isolation == option
                                RelaySettingsRow(
                                    option.title,
                                    subtitle: option.subtitle,
                                    systemImage: option == .projectDirectory ? "folder" : "arrow.triangle.branch",
                                    iconColor: isSelected ? theme.foreground : theme.foregroundMuted,
                                    showsTopDivider: index > 0,
                                    action: { isolation = option }
                                ) {
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(theme.accentBright)
                                    }
                                }
                            }
                        }
                    }

                    if isolation == .newGitWorktree {
                        RelaySettingsSection("Git branch") {
                            RelaySettingsCard {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Branch name")
                                        .font(RelayTheme.uiFont(13, weight: .medium))
                                        .foregroundStyle(theme.foregroundMuted)
                                    TextField("Optional — auto-generated if blank", text: $branchName)
                                        .font(RelayTheme.monoFont(14, weight: .regular))
                                        .foregroundStyle(theme.foreground)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)

                                RelaySettingsDivider()

                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Base branch")
                                        .font(RelayTheme.uiFont(13, weight: .medium))
                                        .foregroundStyle(theme.foregroundMuted)
                                    TextField("main", text: $baseBranch)
                                        .font(RelayTheme.monoFont(14, weight: .regular))
                                        .foregroundStyle(theme.foreground)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                            }
                        }
                    }

                    RelaySettingsSection("Launch", flush: true) {
                        HStack(spacing: 8) {
                            ForEach(RelayNewWorkspaceRequest.LaunchMode.allCases) { mode in
                                let selected = launchMode == mode
                                Button {
                                    launchMode = mode
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: mode.systemImage)
                                            .font(.system(size: 14, weight: .regular))
                                        Text(mode.title)
                                            .font(RelayTheme.uiFont(14, weight: .medium))
                                    }
                                    .foregroundStyle(selected ? theme.foreground : theme.foregroundMuted)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(
                                        selected ? theme.surface3 : theme.surface1,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(selected ? theme.borderAccent : theme.border, lineWidth: 1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)

            // Primary action bar
            VStack(spacing: 0) {
                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)

                HStack(spacing: 10) {
                    RelayButton("Cancel", variant: .outline) {
                        dismiss()
                    }
                    RelayButton(
                        launchMode == .agent ? "Start agent" : "Open terminal",
                        variant: .primary,
                        isFullWidth: true,
                        isDisabled: !canSubmit
                    ) {
                        let resolvedName = selectedProject?.name
                            ?? customProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let request = RelayNewWorkspaceRequest(
                            projectID: selectedProject?.id,
                            projectName: resolvedName,
                            projectRootPath: selectedProject?.rootPath,
                            isolation: isolation,
                            branchName: branchName.trimmedNonEmpty,
                            baseBranch: baseBranch.trimmedNonEmpty,
                            launchMode: launchMode
                        )
                        onSubmit(request)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(theme.surface0)
            }
        }
        .background(theme.surface0.ignoresSafeArea())
        .preferredColorScheme(theme.colorScheme)
    }
}

// MARK: - Compact Multi-Host Switcher Sheet

struct RelayHostSwitcherSheet: View {
    @ObservedObject var nodeStore: RelayNodeStore
    var identityStore: ClientIdentityStore?
    var powerModel: RelayMachinePowerModel?
    let onSelectHost: (RelayPairedNode) -> Void
    let onAddHost: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var showingStopConfirm = false

    private var activeHostName: String {
        nodeStore.pairedNode?.nodeName.trimmedNonEmpty ?? "this machine"
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Machines",
                subtitle: "Where your agents run",
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: RelaySpace.xxl) {
                    RelaySettingsCard {
                        if nodeStore.hosts.isEmpty {
                            if AppConfiguration.hasConfiguredPersonalInstall {
                                machineRow(
                                    name: "Linked computer",
                                    address: AppConfiguration.codexBaseURL.host ?? AppConfiguration.codexBaseURL.absoluteString,
                                    isLocal: isLocalHost(AppConfiguration.codexBaseURL),
                                    isActive: true,
                                    state: stateWord(isActive: true),
                                    action: { dismiss() }
                                )
                            }
                        } else {
                            ForEach(Array(nodeStore.hosts.enumerated()), id: \.element.id) { index, host in
                                let isActive = host.nodeID == nodeStore.activeHostID
                                if index > 0 {
                                    RelaySettingsDivider().padding(.leading, 60)
                                }
                                machineRow(
                                    name: host.nodeName,
                                    address: host.apiBaseURL.host ?? host.apiBaseURL.absoluteString,
                                    isLocal: isLocalHost(host.apiBaseURL),
                                    colorIndex: host.colorIndex,
                                    isActive: isActive,
                                    state: stateWord(isActive: isActive),
                                    action: { onSelectHost(host) }
                                )
                            }
                        }

                        if !nodeStore.hosts.isEmpty || AppConfiguration.hasConfiguredPersonalInstall {
                            RelaySettingsDivider().padding(.leading, 60)
                        }

                        Button(action: onAddHost) {
                            HStack(spacing: RelaySpace.md) {
                                Image(systemName: "plus")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(theme.foregroundMuted)
                                    .frame(width: 32, height: 32)
                                Text("Add a machine")
                                    .font(RelayTheme.uiFont(16))
                                    .foregroundStyle(theme.foreground)
                                Spacer()
                            }
                            .padding(.horizontal, RelaySpace.lg)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RelaySidebarPressStyle(highlight: theme.interactionHighlight))
                        .accessibilityIdentifier("relay-host-switcher-add-host")
                    }

                    if let powerModel, (identityStore?.wakeCredential() != nil || powerModel.status != .unavailable) {
                        RelaySettingsSection("Power and size", flush: true) {
                            RelaySettingsCard {
                                RelayMachinePowerSwitch(
                                    model: powerModel,
                                    confirmStop: { showingStopConfirm = true },
                                    accessibilityIdentifier: "relay-host-switcher-power"
                                )
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)

                                RelaySettingsDivider()

                                RelayMachineSizeControl(model: powerModel)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)

                                if powerModel.autoStopEnabled != nil || !powerModel.status.isResolved {
                                    RelaySettingsDivider()
                                    RelayMachineAutoStopToggle(model: powerModel)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                }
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
        .confirmationDialog(
            "Stop \(activeHostName)?",
            isPresented: $showingStopConfirm,
            titleVisibility: .visible
        ) {
            Button("Stop machine", role: .destructive) {
                guard let powerModel else { return }
                Task { await powerModel.stop() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Runs stop. Pairing stays on disk. Start it again from this phone when you need it.")
        }
    }

    private func machineRow(
        name: String,
        address: String,
        isLocal: Bool,
        colorIndex: Int? = nil,
        isActive: Bool,
        state: (text: String, color: Color)?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: RelaySpace.md) {
                RelayProjectIcon(
                    name: name,
                    colorIndex: colorIndex,
                    systemImage: isLocal ? "desktopcomputer" : "server.rack",
                    size: 32
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(RelayTheme.uiFont(16, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(address)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let state {
                            Text("·")
                            Text(state.text)
                                .foregroundStyle(state.color)
                                .fixedSize()
                        }
                    }
                    .font(RelayTheme.footnoteFont)
                    .foregroundStyle(theme.foregroundMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.foreground)
                }
            }
            .padding(.horizontal, RelaySpace.lg)
            .padding(.vertical, RelaySpace.md)
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(RelaySidebarPressStyle(highlight: theme.interactionHighlight))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func stateWord(isActive: Bool) -> (text: String, color: Color)? {
        guard isActive, let powerModel else { return nil }
        switch powerModel.status {
        case .off: return ("Off", theme.foregroundMuted)
        case .starting: return ("Starting…", theme.statusWarning)
        case .stopping: return ("Stopping…", theme.statusWarning)
        case .on, .unknown, .unavailable, .loading: return nil
        }
    }

    private func statusBucket(for host: RelayPairedNode, isActive: Bool) -> RelayStatusBucket {
        guard isActive else { return .idle }
        guard let powerModel else { return .done }
        switch powerModel.status {
        case .on, .unknown, .unavailable: return .done
        case .starting, .stopping, .loading: return .needsInput
        case .off: return .error
        }
    }

    private func isLocalHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".local")
            || host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host.hasPrefix("192.168.")
            || host.hasPrefix("10.")
    }
}

// MARK: - Sidebar Press Styles

private struct RelaySidebarPressStyle: ButtonStyle {
    let highlight: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? highlight : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

private struct RelaySidebarIconPressStyle: ButtonStyle {
    let highlight: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? highlight : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
