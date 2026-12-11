import SwiftUI

@main
struct POCVaultApp: App {
    /// iOS hands the APNs device token to a UIApplicationDelegate and nowhere else.
    @UIApplicationDelegateAdaptor(RelayAppDelegate.self) private var appDelegate
    @StateObject private var identityStore: ClientIdentityStore
    @StateObject private var chatSessionStore: RelayChatSessionStore
    @StateObject private var statusFeedViewModel: StatusFeedViewModel
    @StateObject private var accountStore: RelayAccountStore
    @StateObject private var nodeStore: RelayNodeStore
    @StateObject private var computerLinkStore: RelayComputerLinkStore
    @StateObject private var pushService: RelayPushService
    @StateObject private var pagerStore: RelayPagerStore
    /// The one power model. Settings and Usage both draw their switch from it,
    /// and it is told about the starts and stops it did not issue itself.
    @StateObject private var powerModel: RelayMachinePowerModel
    @StateObject private var themeStore: RelayThemeStore
    @StateObject private var workspaceStore: RelayWorkspaceStore
    private let codexClient: CodexClient
    private let authClient: RelayAuthClient
    private let watchBridge: RelayWatchBridge
    @State private var showingVerificationSheet = false

    init() {
        let identityStore = ClientIdentityStore()
        identityStore.importIdentityFromSetupEnvironmentIfNeeded()
        // One client for the whole app, built at the node the store already
        // restored (a machine paired on a previous launch, else the personal
        // install). Chat, status and the browser all share it, so `retarget`
        // moves every surface at once instead of only the browser's copy.
        let nodeStore = RelayNodeStore()
        if let active = nodeStore.pairedNode {
            identityStore.activateHostMaterial(for: active.host ?? active.nodeID)
        }
        nodeStore.onActiveHostChanged = { [weak identityStore] nextNode in
            identityStore?.activateHostMaterial(for: nextNode?.host ?? nextNode?.nodeID)
        }
        let codexClient = CodexClient(
            baseURL: nodeStore.effectiveBaseURL,
            identityStore: identityStore
        )
        let authClient = RelayAuthClient(baseURL: AppConfiguration.authBaseURL)
        let accountStore = RelayAccountStore(
            client: authClient,
            identityStore: identityStore,
            nodeStore: nodeStore
        )

        _identityStore = StateObject(wrappedValue: identityStore)
        _nodeStore = StateObject(wrappedValue: nodeStore)
        #if DEBUG
        if let rawTheme = ProcessInfo.processInfo.environment["RELAY_UITEST_THEME"]?.trimmedNonEmpty,
           let uitestTheme = RelayThemeID(rawValue: rawTheme.lowercased()) {
            RelayThemeStore.shared.selectedTheme = uitestTheme
        }
        #endif
        _themeStore = StateObject(wrappedValue: RelayThemeStore.shared)
        _workspaceStore = StateObject(wrappedValue: RelayWorkspaceStore())
        // Seeds synchronously from this machine's saved Chats snapshot, so the
        // list paints on the first frame of a cold launch.
        let statusFeedViewModel = StatusFeedViewModel(client: codexClient)
        let chatSessionStore = RelayChatSessionStore(
            client: codexClient,
            completionNotifier: {
#if targetEnvironment(simulator)
                CodexNoopCompletionNotifier()
#else
                CodexLocalNotificationService()
#endif
            }(),
            // The Chats feed is the one owner of the app-wide jobs/threads
            // requests; the completion monitor reads through it.
            activityFeed: statusFeedViewModel
        )
        _chatSessionStore = StateObject(wrappedValue: chatSessionStore)
        _statusFeedViewModel = StateObject(wrappedValue: statusFeedViewModel)
        _accountStore = StateObject(wrappedValue: accountStore)
        _computerLinkStore = StateObject(wrappedValue: RelayComputerLinkStore(
            client: RelayAuthClient(baseURL: AppConfiguration.authBaseURL)
        ))
        let pagerClient = RelayPagerClient(baseURL: AppConfiguration.authBaseURL)
        let pagerStore = RelayPagerStore(client: pagerClient) { [weak accountStore, weak identityStore] in
            var creds: [RelayPagerCredential] = []
            if let token = accountStore?.currentSessionToken, !token.isEmpty {
                creds.append(.session(token))
            }
            if let wake = identityStore?.wakeCredential() {
                creds.append(.wake(nodeID: wake.nodeID, token: wake.token))
            }
            if creds.isEmpty && AppConfiguration.isSimulatorFixtureRun {
                creds.append(.session("relay-simulator-session"))
            }
            return creds
        }
        _pagerStore = StateObject(wrappedValue: pagerStore)
        let pushService = RelayPushService(
            accountStore: accountStore,
            codexClient: codexClient,
            identityStore: identityStore,
            pagerClient: pagerClient
        )
        pushService.onPagerPush = { [weak pagerStore] in
            Task { await pagerStore?.refresh() }
        }
        RelayAppDelegate.pushService = pushService
        #if !targetEnvironment(simulator)
        pushService.configureNotificationCenterDelegate()
        #endif
        _pushService = StateObject(wrappedValue: pushService)
        let powerModel = RelayMachinePowerModel()
        powerModel.configure(identityStore: identityStore)
        codexClient.onMachineWake = { [weak powerModel] isWaking in
            Task { @MainActor in
                if isWaking {
                    powerModel?.machineWakeBegan()
                } else {
                    powerModel?.machineWakeEnded()
                }
            }
        }
        // A power push says the machine just stopped or came up.
        pushService.onMachinePowerPush = { [weak powerModel] in
            Task { await powerModel?.refresh() }
        }
        _powerModel = StateObject(wrappedValue: powerModel)
        self.codexClient = codexClient
        self.authClient = authClient
        self.watchBridge = RelayWatchBridge(client: codexClient, nodes: nodeStore,
            identityStore: identityStore, powerModel: powerModel)
    }

    var body: some Scene {
        WindowGroup {
            phaseContent
            .environment(\.relayTheme, themeStore.palette)
            .environmentObject(themeStore)
            .tint(themeStore.palette.accent)
            .preferredColorScheme(themeStore.colorScheme)
            // Repointing happens here rather than in `body`: constructing a client
            // per body evaluation leaked a URLSession every time SwiftUI re-ran it.
            .onChange(of: nodeStore.effectiveBaseURL, initial: true) { previousURL, newBaseURL in
                identityStore.activateHostMaterial(for: nodeStore.pairedNode?.host ?? nodeStore.pairedNode?.nodeID)
                codexClient.retarget(baseURL: newBaseURL)
                statusFeedViewModel.switchMachine(to: newBaseURL)
                if previousURL != newBaseURL {
                    workspaceStore.reset()
                    chatSessionStore.reset()
                }
            }
            // A machine unpaired from this phone takes its saved Chats list with it,
            // while switching between paired hosts preserves each host's cached snapshot.
            .onChange(of: nodeStore.pairedNode?.apiBaseURL) { previousURL, currentURL in
                guard let previousURL, previousURL != currentURL else { return }
                guard !nodeStore.hosts.contains(where: { $0.apiBaseURL == previousURL }) else { return }
                statusFeedViewModel.forgetSnapshot(for: previousURL)
            }
            .task {
                await accountStore.restore()
                #if DEBUG
                await applyAuthenticationUITestHooks()
                #endif
            }
        }
    }

    /// What the app shows is decided by whether there is a MACHINE, not by
    /// whether there is an account.
    ///
    /// Relay hands out no machines, so an account buys handoff, push and
    /// `relay login` approval and nothing else — and gating the product behind
    /// a sign-up for a machine the user brought themselves is asking them to
    /// register with a middleman they do not need. Signed out with a paired
    /// machine is a first-class state; the account screen now lives inside
    /// Settings.
    @ViewBuilder
    private var phaseContent: some View {
        if accountStore.phase == .restoring {
            RelayRestoringView()
        } else if !nodeStore.hasMachine {
            RelayOnboardingView(
                accountStore: accountStore,
                nodeStore: nodeStore,
                identityStore: identityStore,
                authClient: authClient
            )
        } else {
            POCVaultRootView(
                statusFeedViewModel: statusFeedViewModel,
                chatSessionStore: chatSessionStore,
                accountStore: accountStore,
                identityStore: identityStore,
                nodeStore: nodeStore,
                computerLinkStore: computerLinkStore,
                codexClient: codexClient,
                authClient: authClient,
                pushService: pushService,
                pagerStore: pagerStore,
                powerModel: powerModel,
                workspaceStore: workspaceStore,
                themeStore: themeStore
            )
            // Keep the root shell alive across host switches so active modals
            // finish dismissing cleanly instead of tearing down mid-transition.
            .id(accountStore.user?.id ?? "signed-out")
            // Comparing the confirmation code is presented HERE, not from the
            // pairing screen, because that screen does not outlive its own
            // success: adopting the node flips `hasMachine` and this router
            // replaces the onboarding stack the sheet was attached to. Driving
            // it from the store also means backgrounding the app mid-comparison
            // resumes the check instead of silently skipping it. Deferring
            // slightly lets any pairing or Settings sheet finish dismissing so
            // UIKit does not drop the verification presentation.
            .task(id: nodeStore.pendingVerificationCode) {
                guard nodeStore.pendingVerificationCode != nil else {
                    showingVerificationSheet = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, nodeStore.pendingVerificationCode != nil else { return }
                showingVerificationSheet = true
            }
            .sheet(isPresented: Binding(
                get: { showingVerificationSheet && nodeStore.pendingVerificationCode != nil },
                set: { presented in
                    showingVerificationSheet = presented
                    if !presented { nodeStore.confirmVerification() }
                }
            )) {
                if let code = nodeStore.pendingVerificationCode {
                    NodeVerificationView(
                        nodeStore: nodeStore,
                        code: code,
                        onUnpair: {
                            showingVerificationSheet = false
                            if let key = nodeStore.pairedNode?.host ?? nodeStore.pairedNode?.nodeID {
                                identityStore.discardPairedMaterial(for: key)
                            } else {
                                identityStore.discardPairedMaterial()
                            }
                            nodeStore.clear()
                        }
                    )
                    .environment(\.relayTheme, themeStore.palette)
                    .preferredColorScheme(themeStore.colorScheme)
                }
            }
        }
    }

    #if DEBUG
    private func applyAuthenticationUITestHooks() async {
        let env = ProcessInfo.processInfo.environment
        if accountStore.phase == .signedOut,
           let username = env["RELAY_UITEST_CREATE_USERNAME"]?.trimmedNonEmpty,
           let email = env["RELAY_UITEST_CREATE_EMAIL"]?.trimmedNonEmpty,
           let password = env["RELAY_UITEST_CREATE_PASSWORD"]?.trimmedNonEmpty {
            await accountStore.signUp(username: username, email: email, password: password)
        }
    }
    #endif
}

private struct RelayRestoringView: View {
    var body: some View {
        ZStack {
            AppTheme.canvasGradient.ignoresSafeArea()
            ProgressView()
                .tint(AppTheme.textSecondary)
                .accessibilityLabel("Restoring Relay session")
        }
        .preferredColorScheme(RelayThemeRuntime.palette.colorScheme)
    }
}

/// Navigation routes of the root file browser stack.
enum BrowserRoute: Hashable {
    case folder(path: String)
    case file(entry: CodexWorkspaceDirectoryEntry)
}

private enum RelayRootTab: Hashable {
    case workspaces
    case previews
    case sessions
    case settings
}

/// When the Chats list is on screen, and so worth polling.
private struct RelayChatsPolling: Equatable {
    let tab: RelayRootTab
    let sceneIsActive: Bool
    let sidebarIsOpen: Bool
    /// EC2 says the machine is off or in motion: nothing would answer.
    let machineIsDown: Bool
}

/// When the app-wide job monitor runs. A monitor request that finds the
/// machine down would start it, so it pauses while the machine is down.
private struct RelayMonitorTrigger: Equatable {
    let foldersHidden: Bool
    let machineIsDown: Bool
}

private struct RelayTerminalLaunch: Identifiable {
    let id = UUID()
    let workspaceID: String
    let workspaceName: String
}

struct POCVaultRootView: View {
    @ObservedObject var statusFeedViewModel: StatusFeedViewModel
    @ObservedObject var chatSessionStore: RelayChatSessionStore
    @ObservedObject var accountStore: RelayAccountStore
    @ObservedObject var identityStore: ClientIdentityStore
    @ObservedObject var nodeStore: RelayNodeStore
    @ObservedObject var computerLinkStore: RelayComputerLinkStore
    let codexClient: CodexClient
    let authClient: RelayAuthClient
    @ObservedObject var pushService: RelayPushService
    @ObservedObject var pagerStore: RelayPagerStore
    /// Observed here, not just passed through: whether the machine is up
    /// decides what Chats, Folders and Previews show and whether they poll.
    @ObservedObject var powerModel: RelayMachinePowerModel
    @ObservedObject var workspaceStore: RelayWorkspaceStore
    @ObservedObject var themeStore: RelayThemeStore

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var panelController = RelayMobilePanelController()
    @State private var browserPath: [BrowserRoute] = []
    /// Restoring is a launch-time act, not an on-appear one: returning to the
    /// Workspaces tab must not yank the user back to a folder they just left.
    @State private var didRestoreBrowserPath = false
    @State private var chatLaunch: RelayChatLaunch?
    @State private var chatLaunchesByID: [UUID: RelayChatLaunch] = [:]
    @State private var terminalSessionsByTabID: [UUID: RelayTerminalSessionModel] = [:]
    @State private var workspaceFilesByPath: [String: [String]] = [:]
    @State private var explorerInitialTab: RelayExplorerTab = .changes
    @State private var terminalLaunch: RelayTerminalLaunch?
    @State private var pendingTerminalLaunch: RelayTerminalLaunch?
    @State private var pendingDiagnostics = false
    @State private var pendingMachineMonitor = false
    @State private var pendingBrowseFolders = false
    @State private var pendingAddHost = false
    /// Raised when a handoff push is tapped: the threads list is where handoff
    /// cards live, so that is where the tap has to land.
    @State private var opensThreadsForHandoff = false
    /// The header's car button: the chat on screen, drawn for driving.
    @State private var showingCarMode = false
    @State private var carModeStashedPrompt: String?
    @State private var carModeStashedAttachments: [RelayDraftAttachment] = []
    @State private var selectedRootTab = RelayRootTab.sessions
    @State private var showingSidebar = false
    @State private var showingWorkspacePicker = false
    @State private var showingAddHost = false
    @State private var worktreeAlertMessage: String?
    @State private var lastChatFolderPath: String?
    @State private var lastChatWorkspaceID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingDiagnostics = false
    @State private var showingMachineMonitor = false
    @State private var showingPager = false
    @State private var pendingPagerIncidentID: String?

    private var theme: RelayThemePalette { themeStore.palette }

    /// The real folder path currently in focus, or nil when no folder has been chosen yet.
    /// Never fabricates a hardcoded default workspace path that may not exist on the machine.
    private var activeWorkspacePath: String? {
        if let path = chatLaunch?.viewModel.workspacePath?.trimmedNonEmpty { return path }
        if let path = lastChatFolderPath?.trimmedNonEmpty { return path }
        if let selected = workspaceStore.selectedWorkspacePath?.trimmedNonEmpty { return selected }
        if let first = workspaceStore.projects.first?.workspaces.first?.path { return first }
        return nil
    }

    /// The real folder bound to the chat currently on screen (never falling back to an
    /// unrelated first project so a root chat stays cleanly unbound until the user picks one).
    private var activeChatFolderPath: String? {
        chatLaunch?.viewModel.workspacePath?.trimmedNonEmpty
            ?? lastChatFolderPath?.trimmedNonEmpty
    }

    /// Key used strictly for in-memory per-workspace tab lists; never sent to the server.
    private var activeWorkspaceTabKey: String {
        if let path = activeWorkspacePath { return path }
        if let id = activeWorkspaceID { return "workspace:\(id)" }
        return RelayChatSessionStore.rootKey
    }

    private var activeWorkspaceRecord: RelayWorkspaceRecord? {
        if let path = activeWorkspacePath, let byPath = workspaceStore.workspace(forPath: path) {
            return byPath
        }
        if let id = lastChatWorkspaceID?.trimmedNonEmpty ?? chatLaunch?.viewModel.workspaceID?.trimmedNonEmpty {
            return workspaceStore.workspace(forID: id)
        }
        return nil
    }

    /// The workspace the sidebar marks: the folder the chat on screen runs in,
    /// or one the user picked. Never the first-workspace fallback, so a chat
    /// with no folder leaves the list unmarked instead of pointing elsewhere.
    private var sidebarSelectedWorkspacePath: String? {
        chatLaunch?.viewModel.workspacePath?.trimmedNonEmpty
            ?? lastChatFolderPath?.trimmedNonEmpty
            ?? workspaceStore.selectedWorkspacePath?.trimmedNonEmpty
    }

    private var sidebarSelectedWorkspaceID: String? {
        sidebarSelectedWorkspacePath.flatMap { workspaceStore.workspace(forPath: $0)?.workspaceID }
            ?? chatLaunch?.viewModel.workspaceID?.trimmedNonEmpty
            ?? lastChatWorkspaceID
    }

    private var activeWorkspaceDisplayName: String {
        if let record = activeWorkspaceRecord {
            return record.displayBranch.trimmedNonEmpty ?? record.name
        }
        if let path = activeWorkspacePath {
            let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let last = trimmed.split(separator: "/").last { return String(last) }
        }
        return "No folder"
    }

    private var activeProjectDisplayName: String? {
        if let record = activeWorkspaceRecord {
            return record.projectName == activeWorkspaceDisplayName ? nil : record.projectName
        }
        return nil
    }

    private var activeWorkspaceID: String? {
        if let id = activeWorkspaceRecord?.workspaceID?.trimmedNonEmpty { return id }
        if let id = chatLaunch?.viewModel.workspaceID?.trimmedNonEmpty { return id }
        if let id = lastChatWorkspaceID?.trimmedNonEmpty { return id }
        return nil
    }

    private var activeWorkspaceTabs: [RelayWorkspaceTab] {
        workspaceStore.tabs(for: activeWorkspaceTabKey)
    }

    private var activeWorkspaceTab: RelayWorkspaceTab? {
        workspaceStore.activeTab(for: activeWorkspaceTabKey)
    }

    private var headerTabItems: [RelayWorkspaceTabItem] {
        let activeID = activeWorkspaceTab?.id
        return activeWorkspaceTabs.map { tab in
            var item = RelayWorkspaceTabItem.from(tab, activeTabID: activeID)
            if case .agent(let launchID, _, _, _) = tab.kind,
               let launch = chatLaunchesByID[launchID] {
                // A live conversation names its own tab; a stored title only
                // stands in for a tab whose chat has not loaded yet.
                let vm = launch.viewModel
                let title = vm.hasConversationContent ? vm.tabTitle : (tab.title.trimmedNonEmpty ?? vm.tabTitle)
                item = RelayWorkspaceTabItem(
                    id: tab.id.uuidString,
                    kind: .agent(provider: vm.currentSessionProvider ?? tab.kind.provider),
                    title: title,
                    subtitle: (vm.currentSessionProvider ?? tab.kind.provider)?.relayPresentation.title,
                    status: vm.tabStatus,
                    isActive: tab.id == activeID
                )
            }
            return item
        }
    }

    /// The tab the header names, built from the conversation on screen.
    private func liveActiveTabItem(for viewModel: RelayChatViewModel) -> RelayWorkspaceTabItem {
        let fallbackID = chatLaunch?.id ?? "relay-active-chat"
        let id = headerTabItems.first(where: { $0.isActive })?.id ?? fallbackID
        return RelayWorkspaceTabItem(
            id: id,
            kind: .agent(provider: viewModel.currentSessionProvider ?? viewModel.selectedTaskProvider),
            title: viewModel.tabTitle,
            status: viewModel.tabStatus,
            isActive: true
        )
    }

    private var activeWorkspaceHasGitChanges: Bool {
        if let path = activeWorkspacePath, let status = workspaceStore.gitStatus(for: path) {
            return status.dirty || status.added > 0 || status.deleted > 0
        }
        return activeWorkspaceRecord?.hasChanges ?? false
    }

    // The root is split into layers (presentations → state observers → background
    // work) so each stays small enough for the type checker; one 300-line modifier
    // chain no longer compiles in reasonable time.
    var body: some View {
        backgroundWorkShell
    }

    private var presentedShell: some View {
        chatShell
        .environment(\.relayTheme, theme)
        .tint(theme.accent)
        .preferredColorScheme(themeStore.colorScheme)
        .sheet(isPresented: Binding(
            get: { selectedRootTab != .sessions },
            set: { if !$0 { selectedRootTab = .sessions } }
        ), onDismiss: {
            if let launch = pendingTerminalLaunch {
                pendingTerminalLaunch = nil
                terminalLaunch = launch
            } else if pendingDiagnostics {
                pendingDiagnostics = false
                showingDiagnostics = true
            } else if pendingMachineMonitor {
                pendingMachineMonitor = false
                showingMachineMonitor = true
            } else if pendingAddHost {
                pendingAddHost = false
                panelController.showCenter()
                showingAddHost = true
            }
        }) {
            RelaySecondaryDestinationView(
                selectedRootTab: $selectedRootTab,
                browserPath: $browserPath,
                didRestoreBrowserPath: $didRestoreBrowserPath,
                accountStore: accountStore,
                nodeStore: nodeStore,
                identityStore: identityStore,
                computerLinkStore: computerLinkStore,
                codexClient: codexClient,
                authClient: authClient,
                powerModel: powerModel,
                pushService: pushService,
                openPreviewSourceJob: openPreviewSourceJob,
                onOpenChat: { path, workspaceID in
                    openNewSession(folderPath: path, workspaceID: workspaceID)
                },
                onOpenConversation: { openSession($0) },
                onOpenTerminal: { workspaceID, workspaceName in
                    pendingTerminalLaunch = RelayTerminalLaunch(workspaceID: workspaceID, workspaceName: workspaceName)
                    selectedRootTab = .sessions
                },
                onOpenDiagnostics: {
                    pendingDiagnostics = true
                    selectedRootTab = .sessions
                },
                onOpenMachineMonitor: {
                    pendingMachineMonitor = true
                    selectedRootTab = .sessions
                }
            )
            .relaySheetChrome(detents: [.large])
            .environment(\.relayTheme, theme)
            .tint(theme.accent)
        }
        .sheet(isPresented: $showingWorkspacePicker, onDismiss: {
            if pendingBrowseFolders {
                pendingBrowseFolders = false
                openDestination(.workspaces)
            } else if pendingAddHost {
                pendingAddHost = false
                panelController.showCenter()
                showingAddHost = true
            }
        }) {
            RelayChatProjectPicker(
                client: codexClient,
                onBrowseAllFolders: {
                    pendingBrowseFolders = true
                    showingWorkspacePicker = false
                },
                onChoose: { workspace in
                    startChat(in: workspace)
                    showingWorkspacePicker = false
                }
            )
            .environment(\.relayTheme, theme)
            .preferredColorScheme(themeStore.colorScheme)
        }
        .sheet(isPresented: $showingAddHost) {
            NodePairingView(
                identityStore: identityStore,
                nodeStore: nodeStore,
                accountStore: accountStore,
                authClient: authClient,
                onDismiss: { showingAddHost = false }
            )
            .relaySheetChrome(detents: [.large])
            .environment(\.relayTheme, theme)
        }
        .fullScreenCover(item: $terminalLaunch) { launch in
            RelayTerminalView(
                client: codexClient,
                workspaceID: launch.workspaceID,
                workspaceName: launch.workspaceName,
                onResizeRequest: { id, cols, rows in
                    Task { try? await codexClient.resizeTerminal(id: id, cols: cols, rows: rows) }
                },
                onDismiss: { terminalLaunch = nil }
            )
            .environment(\.relayTheme, theme)
            .preferredColorScheme(themeStore.colorScheme)
        }
        .sheet(isPresented: $showingDiagnostics) {
            DiagnosticsView(
                identityStore: identityStore,
                nodeStore: nodeStore
            )
            .relaySheetChrome(detents: [.large])
            .environment(\.relayTheme, theme)
        }
        .sheet(isPresented: $showingMachineMonitor) {
            NavigationStack {
                RelayMachineMonitorView(
                    client: codexClient,
                    identityStore: identityStore,
                    powerModel: powerModel,
                    machineName: nodeStore.pairedNode?.nodeName ?? "Machine",
                    showsDismissButton: true
                )
            }
            .relaySheetChrome(detents: [.large])
            .environment(\.relayTheme, theme)
        }
        .sheet(isPresented: $showingPager, onDismiss: {
            pendingPagerIncidentID = nil
        }) {
            RelayPagerView(
                store: pagerStore,
                powerModel: powerModel,
                machineName: nodeStore.pairedNode?.nodeName ?? "Machine",
                initialIncidentID: pendingPagerIncidentID,
                onDismiss: { showingPager = false }
            )
            .relaySheetChrome(detents: [.large])
            .environment(\.relayTheme, theme)
        }
        .fullScreenCover(isPresented: $showingCarMode, onDismiss: restoreDraftAfterCarModeRoot) {
            if let launch = chatLaunch {
                RelayCarModeView(
                    viewModel: launch.viewModel,
                    powerModel: powerModel,
                    machineName: machineName,
                    client: codexClient,
                    onSend: { sendFromCarModeRoot($0, in: launch.viewModel) },
                    onStop: { stopActiveRunFromCarMode(in: launch.viewModel) },
                    onStartChatInFolder: { workspace in startChat(in: workspace) },
                    onNewChat: { launch.viewModel.startNewConversation() },
                    onExit: { showingCarMode = false },
                    sessions: statusFeedViewModel.feedItems,
                    preloadedWorkspaces: carModePreloadedWorkspaces,
                    onSelectSession: { item in openSession(item) },
                    onRefreshSessions: {
                        guard !powerModel.isDown else { return }
                        Task { await statusFeedViewModel.refresh() }
                    }
                )
                .environment(\.relayTheme, theme)
                .preferredColorScheme(themeStore.colorScheme)
            } else {
                theme.surface0.ignoresSafeArea()
                    .onAppear { showingCarMode = false }
            }
        }
        .onChange(of: showingCarMode) { _, presenting in
            if presenting { stashDraftForCarModeRoot() }
        }
        .alert("Worktree", isPresented: Binding(
            get: { worktreeAlertMessage != nil },
            set: { if !$0 { worktreeAlertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { worktreeAlertMessage = nil }
        } message: {
            Text(worktreeAlertMessage ?? "")
        }
    }

    private var observedShell: some View {
        presentedShell
        .task {
            identityStore.importIdentityFromSetupEnvironmentIfNeeded()
            if chatLaunch == nil {
                let saved = UserDefaults.standard.dictionary(forKey: chatContextDefaultsKey)
                lastChatFolderPath = saved?["path"] as? String
                lastChatWorkspaceID = saved?["workspace"] as? String
                openNewSession(folderPath: lastChatFolderPath, workspaceID: lastChatWorkspaceID)
            }
            if !powerModel.isDown {
                await statusFeedViewModel.refresh()
                await workspaceStore.refreshProjects(client: codexClient, feedItems: statusFeedViewModel.feedItems)
                adoptLoadedWorkspaceMetadataForActiveChat()
                await refreshWorkspaceContext(for: activeWorkspacePath)
            }
        }
        .onChange(of: panelController.target) { _, newTarget in
            showingSidebar = (newTarget == .leftSidebar)
            if newTarget == .leftSidebar, !powerModel.isDown {
                Task {
                    await statusFeedViewModel.refresh()
                    await workspaceStore.refreshProjects(client: codexClient, feedItems: statusFeedViewModel.feedItems)
                }
            }
        }
        .onChange(of: statusFeedViewModel.feedItems) { _, items in
            workspaceStore.updateFeedItems(items)
        }
        .onChange(of: activeWorkspacePath) { _, path in
            guard !powerModel.isDown, let path else { return }
            Task { await refreshWorkspaceContext(for: path) }
        }
        .onChange(of: nodeStore.pendingVerificationCode) { _, code in
            guard code != nil else { return }
            pendingAddHost = false
            pendingBrowseFolders = false
            showingAddHost = false
            showingWorkspacePicker = false
            showingDiagnostics = false
            showingMachineMonitor = false
            selectedRootTab = .sessions
        }
        .onChange(of: nodeStore.effectiveBaseURL) { oldURL, newURL in
            guard oldURL != newURL else { return }
            let keepSettingsOpen = (selectedRootTab == .settings && nodeStore.pendingVerificationCode == nil)
            browserPath.removeAll()
            didRestoreBrowserPath = false
            chatLaunchesByID.removeAll()
            for session in terminalSessionsByTabID.values {
                session.close()
            }
            terminalSessionsByTabID.removeAll()
            workspaceFilesByPath.removeAll()
            chatLaunch = nil
            showingAddHost = false
            if !keepSettingsOpen {
                selectedRootTab = .sessions
            }

            Task { @MainActor in
                guard nodeStore.effectiveBaseURL == newURL else { return }
                let saved = UserDefaults.standard.dictionary(forKey: chatContextDefaultsKey)
                lastChatFolderPath = saved?["path"] as? String
                lastChatWorkspaceID = saved?["workspace"] as? String
                if keepSettingsOpen {
                    let launch = chatSessionStore.launchNewSession(
                        folderPath: lastChatFolderPath,
                        workspaceID: lastChatWorkspaceID
                    )
                    registerAndActivateChatLaunch(
                        launch,
                        folderPath: lastChatFolderPath,
                        workspaceID: lastChatWorkspaceID
                    )
                } else {
                    openNewSession(folderPath: lastChatFolderPath, workspaceID: lastChatWorkspaceID)
                }

                await powerModel.refresh()
                guard nodeStore.effectiveBaseURL == newURL else { return }
                if !powerModel.isDown {
                    await statusFeedViewModel.refresh()
                    guard nodeStore.effectiveBaseURL == newURL else { return }
                    await workspaceStore.refreshProjects(
                        client: codexClient,
                        feedItems: statusFeedViewModel.feedItems
                    )
                    guard nodeStore.effectiveBaseURL == newURL else { return }
                    adoptLoadedWorkspaceMetadataForActiveChat()
                    await refreshWorkspaceContext(for: activeWorkspacePath)
                }
            }
        }
    }

    private var backgroundWorkShell: some View {
        observedShell
        // Two independent reasons to register for pushes: an account (the
        // session-authed device route, for handoffs and runs) or a paired
        // machine (its power pushes, authorised by the pairing wake token, so
        // no sign-up). Keyed on both, so pairing or signing in re-runs it.
        .task(id: PushRegistrationTrigger(userID: accountStore.user?.id, nodeID: nodeStore.pairedNode?.nodeID)) {
#if targetEnvironment(simulator)
            // Simulator previews use local fixtures and should not interrupt UI
            // review with a notification permission prompt.
            return
#else
            guard accountStore.currentSessionToken != nil || nodeStore.pairedNode != nil else { return }
            RelayAppDelegate.pushService = pushService
            pushService.registerForPushNotifications()
            await pushService.registerPendingDeviceTokenIfNeeded()
#endif
        }
        // A handoff push carries no content — only a node id and an event type —
        // so the tap opens the threads list and the card loads from the node.
        // `initial: true` ensures a cold-launch notification tap captured before
        // POCVaultRootView mounted is still routed immediately.
        .onChange(of: pushService.pendingRoute, initial: true) { _, route in
            handlePendingPushRoute(route)
        }
        .onChange(of: foldersAreHiddenAfterComputerDisconnect) { _, isHidden in
            guard isHidden else { return }
            browserPath.removeAll()
            chatLaunch = nil
        }
        // Signed-in places are account state, so this refresh is skipped
        // entirely when there is no session rather than spinning against a
        // bearer-authenticated route with no bearer.
        .task(id: scenePhase) {
            guard scenePhase == .active,
                  let bearer = accountStore.currentSessionToken,
                  let accountID = accountStore.user?.id else { return }
            await computerLinkStore.refresh(
                bearerToken: bearer,
                accountID: accountID,
                showProgress: !computerLinkStore.hasLoaded
            )
        }
        .task(id: RelayMonitorTrigger(
            foldersHidden: foldersAreHiddenAfterComputerDisconnect,
            machineIsDown: powerModel.isDown
        )) {
            // App-wide job monitor + completion notifications, owned by the session store.
            guard !foldersAreHiddenAfterComputerDisconnect, shouldStartAgentMonitor else { return }
            guard !powerModel.isDown else { return }
            await chatSessionStore.monitorActiveWorkWhileAppIsOpen()
        }
        // Every tab reads the machine's power state from here, so it has to be
        // known from launch, not only once Settings has been opened.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await powerModel.watch()
        }
        // On-call pager status lives on the always-on control plane, independent
        // of whether the paired EC2 machine is running.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await pagerStore.refresh()
        }
        .onChange(of: powerModel.status, initial: true) { _, status in
            codexClient.setMachineKnownDown(status == .off || status == .starting)
        }
        .task(id: RelayChatsPolling(
            tab: selectedRootTab,
            sceneIsActive: scenePhase == .active,
            sidebarIsOpen: showingSidebar,
            machineIsDown: powerModel.isDown
        )) {
            // Keep the sidebar current only while it is actually visible.
            guard selectedRootTab == .sessions, showingSidebar else { return }
            guard scenePhase == .active else { return }
            guard !powerModel.isDown else { return }
            await statusFeedViewModel.pollWhileVisible()
        }
        #if DEBUG
        .task {
            applyUITestHooks()
        }
        #endif
    }

    private var chatShell: some View {
        RelayMobilePanelsContainer(controller: panelController) {
            RelayWorkspacesSidebar(
                feed: statusFeedViewModel,
                nodeStore: nodeStore,
                identityStore: identityStore,
                powerModel: powerModel,
                projects: workspaceStore.projects.map(RelaySidebarProjectGroup.from),
                selectedWorkspaceID: sidebarSelectedWorkspaceID,
                selectedWorkspacePath: sidebarSelectedWorkspacePath,
                selectedThreadID: chatLaunch?.viewModel.nativeSessionID,
                pendingHandoffCount: 0,
                pagerTriggeredCount: pagerStore.counts.triggered,
                onSelectWorkspace: { item in
                    openWorkspaceItem(item)
                },
                onSelectThread: { thread in
                    openSession(thread)
                },
                onNewAgent: { item in
                    openNewSession(folderPath: item.path, workspaceID: item.workspaceID)
                },
                onOpenTerminal: { item in
                    openEmbeddedTerminal(folderPath: item.path, workspaceID: item.workspaceID)
                },
                onViewChanges: { item in
                    let resolvedPath = item.path?.trimmedNonEmpty ?? workspaceStore.path(forWorkspaceID: item.workspaceID)
                    selectWorkspaceContext(folderPath: resolvedPath, workspaceID: item.workspaceID)
                    explorerInitialTab = .changes
                    panelController.openExplorer()
                },
                onArchiveWorkspace: { item in
                    Task { await archiveWorkspaceWorktree(item) }
                },
                onCreateWorkspace: { request in
                    Task { await handleCreateWorkspace(request) }
                },
                onNewChat: {
                    openNewSession(folderPath: activeChatFolderPath, workspaceID: activeWorkspaceID)
                },
                onBrowseFolders: {
                    openDestination(.workspaces)
                },
                onOpenHandoffs: {
                    panelController.showCenter()
                    opensThreadsForHandoff = true
                },
                onOpenPager: pagerStore.isAuthorized ? {
                    panelController.showCenter()
                    pendingPagerIncidentID = nil
                    showingPager = true
                } : nil,
                onSelectHost: { host in
                    identityStore.activateHostMaterial(for: host.host ?? host.nodeID)
                    nodeStore.selectHost(id: host.nodeID)
                    panelController.showCenter()
                    Task { await powerModel.refresh() }
                },
                onAddHost: {
                    if selectedRootTab != .sessions {
                        pendingAddHost = true
                        selectedRootTab = .sessions
                    } else if showingWorkspacePicker {
                        pendingAddHost = true
                        showingWorkspacePicker = false
                    } else {
                        panelController.showCenter()
                        showingAddHost = true
                    }
                },
                onOpenSettings: {
                    openDestination(.settings)
                }
            )
        } center: {
            VStack(spacing: 0) {
                if let launch = chatLaunch, activeWorkspaceTab?.kind.isTerminal != true {
                    // Observed here so the title and status follow the chat as it
                    // streams; the root itself does not observe the chat model.
                    RelayChatModelObserver(viewModel: launch.viewModel) { viewModel in
                        let names = headerWorkspaceNames(for: viewModel)
                        workspaceHeader(
                            activeTab: liveActiveTabItem(for: viewModel),
                            workspaceName: names.workspace,
                            projectName: names.project,
                            showsExplorer: viewModel.projectLabel?.trimmedNonEmpty != nil,
                            onOpenCarMode: { showingCarMode = true }
                        )
                    }
                } else {
                    workspaceHeader(activeTab: headerTabItems.first(where: { $0.isActive }))
                }
                activeWorkspaceSurface
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(theme.surface0.ignoresSafeArea())
        } right: {
            RelayExplorerDrawerView(
                client: codexClient,
                identityStore: identityStore,
                workspacePath: activeWorkspacePath ?? "",
                workspaceName: activeWorkspaceDisplayName,
                workspaceID: activeWorkspaceID,
                workspaceAccessIsAvailable: !foldersAreHiddenAfterComputerDisconnect && !powerModel.isDown,
                initialTab: explorerInitialTab,
                onClose: { panelController.showCenter() },
                onAttachFileToChat: { mention in
                    injectTextIntoActiveComposer(mention)
                    panelController.showCenter()
                },
                onSendReviewComment: { comment in
                    injectTextIntoActiveComposer(comment)
                    panelController.showCenter()
                },
                onOpenJob: { job in
                    panelController.showCenter()
                    openPreviewSourceJob(job)
                },
                onHorizontalDragActive: { active in
                    panelController.horizontalScrollBlocked = active
                }
            )
            .id("\(activeWorkspacePath ?? "")|\(explorerInitialTab.rawValue)")
        }
    }

    /// The folder the header names is the one the chat on screen runs in, so the
    /// header and the chat can never disagree about where the agent works.
    private func headerWorkspaceNames(for viewModel: RelayChatViewModel) -> (workspace: String, project: String?) {
        if let path = viewModel.workspacePath?.trimmedNonEmpty,
           let record = workspaceStore.workspace(forPath: path) {
            let workspace = record.displayBranch.trimmedNonEmpty ?? record.name
            return (workspace, record.projectName == workspace ? nil : record.projectName)
        }
        if let label = viewModel.projectLabel?.trimmedNonEmpty {
            return (label, nil)
        }
        // A chat with no folder says so, as its own empty state does; naming
        // the first workspace here would claim a folder the agent is not in.
        return ("No folder", nil)
    }

    private func workspaceHeader(
        activeTab: RelayWorkspaceTabItem?,
        workspaceName: String? = nil,
        projectName: String? = nil,
        showsExplorer: Bool = true,
        onOpenCarMode: (() -> Void)? = nil
    ) -> some View {
        let workspaceID = activeWorkspaceID
        return RelayWorkspaceHeader(
            workspaceName: workspaceName ?? activeWorkspaceDisplayName,
            projectName: workspaceName == nil ? activeProjectDisplayName : projectName,
            activeTab: activeTab,
            tabs: headerTabItems,
            hasGitChanges: activeWorkspaceHasGitChanges,
            isExplorerOpen: panelController.target == .rightExplorer,
            pendingHandoffCount: 0,
            pagerTriggeredCount: pagerStore.counts.triggered,
            showsTabStrip: true,
            showsExplorer: showsExplorer,
            onOpenSidebar: { panelController.openSidebar() },
            onToggleExplorer: {
                explorerInitialTab = .changes
                panelController.toggleExplorer()
            },
            onTapWorkspaceTitle: { showingWorkspacePicker = true },
            onSelectTab: { tabItem in
                selectWorkspaceTab(tabItem)
            },
            onNewAgent: {
                openNewSession(folderPath: activeChatFolderPath, workspaceID: workspaceID)
            },
            onNewTerminal: {
                openEmbeddedTerminal(folderPath: activeWorkspacePath, workspaceID: workspaceID)
            },
            onRenameTab: { tabItem, newTitle in
                if let tabUUID = UUID(uuidString: tabItem.id) {
                    workspaceStore.renameTab(tabUUID, title: newTitle, in: activeWorkspaceTabKey)
                }
            },
            onReloadTab: { tabItem in
                reloadWorkspaceTab(tabItem)
            },
            onCloseTab: { tabItem in
                closeWorkspaceTab(tabItem)
            },
            onOpenPreviews: {
                explorerInitialTab = .previews
                panelController.openExplorer()
            },
            onOpenHandoffs: {
                opensThreadsForHandoff = true
            },
            onOpenMachineStatus: {
                showingMachineMonitor = true
            },
            onOpenPager: pagerStore.isAuthorized ? {
                pendingPagerIncidentID = nil
                showingPager = true
            } : nil,
            onOpenCarMode: onOpenCarMode
        )
    }

    @ViewBuilder
    private var activeWorkspaceSurface: some View {
        if let activeTab = activeWorkspaceTab,
           case .terminal(let terminalTabID, let wsID, let title) = activeTab.kind {
            RelayTerminalView(
                session: retainedTerminalSession(for: terminalTabID, workspaceID: wsID, title: title),
                isEmbeddedTab: true,
                onDismiss: { closeWorkspaceTab(RelayWorkspaceTabItem.from(activeTab, activeTabID: activeTab.id)) }
            )
            .id(terminalTabID)
        } else if let launch = chatLaunch {
            RelayChatView(
                viewModel: launch.viewModel,
                client: codexClient,
                identityStore: identityStore,
                onOpenSidebar: { panelController.openSidebar() },
                onNewChat: { openNewSession(folderPath: activeChatFolderPath, workspaceID: activeWorkspaceID) },
                onChooseProject: { showingWorkspacePicker = true },
                threadsRequest: $opensThreadsForHandoff,
                carModeRequest: .constant(false),
                onStartChatInFolder: { workspace in startChat(in: workspace) },
                onBindChatToFolder: { path, workspaceID, card in
                    opensThreadsForHandoff = false
                    openChat(folderPath: path, workspaceID: workspaceID)
                    if let model = chatLaunch?.viewModel { Task { await model.continueHandoff(card) } }
                },
                automaticallyOpensPreviews: false,
                powerModel: powerModel,
                machineName: machineName,
                embedsOwnHeader: false,
                onOpenExplorer: {
                    explorerInitialTab = .changes
                    panelController.openExplorer()
                },
                workspaceFiles: activeWorkspacePath.flatMap { workspaceFilesByPath[$0] } ?? [],
                onForkConversation: { seed in
                    forkCurrentConversation(seed: seed)
                }
            )
            .id(launch.id)
        } else {
            theme.surface0.ignoresSafeArea()
        }
    }

    /// A handoff push carries no content — only a node id and an event type —
    /// so the tap opens the threads list and the card loads from the node.
    private func handlePendingPushRoute(_ route: RelayPushRoute?) {
        guard let route else { return }
        // On-call pager routes live on the control plane and must always open,
        // even when the paired EC2 box is off or disconnected.
        if case .pager(let incidentID) = route {
            pushService.clearPendingRoute()
            pendingPagerIncidentID = incidentID
            selectedRootTab = .sessions
            panelController.showCenter()
            showingPager = true
            return
        }
        guard !foldersAreHiddenAfterComputerDisconnect else { return }
        switch route {
        case .handoff:
            pushService.clearPendingRoute()
            if chatLaunch == nil {
                openChat(folderPath: nil, workspaceID: nil)
            }
            opensThreadsForHandoff = true
        case .machine:
            pushService.clearPendingRoute()
            if selectedRootTab == .sessions {
                showingMachineMonitor = true
            } else {
                pendingMachineMonitor = true
                selectedRootTab = .sessions
            }
        case .job(_, let jobID):
            pushService.clearPendingRoute()
            selectedRootTab = .sessions
            Task { await openFeedItem(forJobID: jobID) }
        case .pager, .none:
            break
        }
    }

    private func openFeedItem(forJobID jobID: String) async {
        await statusFeedViewModel.refresh()
        let match = statusFeedViewModel.feedItems.first { item in
            Self.feedItem(item, matchesJobID: jobID)
        }
        guard let match else {
            statusFeedViewModel.reportRoutingMiss("That run is not in Sessions yet.")
            return
        }
        openSession(match)
    }

    private static func feedItem(_ item: CodexThreadFeedItem, matchesJobID jobID: String) -> Bool {
        switch item.source {
        case .pendingJob(let job):
            return job.id == jobID
        case .thread(let thread):
            return thread.lastJobId == jobID
        }
    }

    private func setSidebar(_ visible: Bool) {
        if visible {
            panelController.openSidebar()
        } else if panelController.target == .leftSidebar {
            panelController.showCenter()
        }
        showingSidebar = visible
    }

    private func openDestination(_ destination: RelayRootTab) {
        setSidebar(false)
        if destination == .workspaces {
            browserPath = lastChatFolderPath.map { [.folder(path: $0)] } ?? []
            didRestoreBrowserPath = true
        }
        selectedRootTab = destination
    }

    private var chatContextDefaultsKey: String { "relay.chatContext.\(nodeStore.effectiveBaseURL.absoluteString)" }

    private func rememberChatContext(folderPath: String?, workspaceID: String?) {
        lastChatFolderPath = folderPath
        lastChatWorkspaceID = workspaceID
        var context: [String: String] = [:]
        context["path"] = folderPath
        context["workspace"] = workspaceID
        UserDefaults.standard.set(context, forKey: chatContextDefaultsKey)
    }

    private var machineName: String {
        nodeStore.pairedNode?.nodeName ?? RelayMachineLabel.fallback
    }

    private var foldersAreHiddenAfterComputerDisconnect: Bool {
        computerLinkStore.suppressesFolderAccess(for: accountStore.user?.id)
    }

    private func openChat(folderPath: String?, workspaceID: String?) {
        panelController.showCenter()
        selectedRootTab = .sessions
        let launch = chatSessionStore.launch(folderPath: folderPath, workspaceID: workspaceID)
        registerAndActivateChatLaunch(launch, folderPath: folderPath, workspaceID: workspaceID)
    }

    /// Preloaded workspaces from the sidebar store so Car Mode's Folders sheet
    /// opens immediately with zero loading spinner.
    private var carModePreloadedWorkspaces: [CodexWorkspace] {
        workspaceStore.projects.flatMap(\.workspaces).map { ws in
            CodexWorkspace(
                id: ws.workspaceID ?? ws.path,
                name: ws.name,
                path: ws.path,
                summary: ws.displayBranch,
                isDefault: false
            )
        }
    }

    /// A new chat in this folder that keeps the agent, effort and draft of the
    /// chat on screen. The folder picker and car mode both start chats here.
    private func startChat(in workspace: CodexWorkspace) {
        let previous = chatLaunch?.viewModel
        let registeredID = (workspace.id != workspace.path) ? workspace.id.trimmedNonEmpty : nil
        let next = chatSessionStore.launchNewSession(
            folderPath: workspace.path, workspaceID: registeredID, preservingDraftFrom: previous
        )
        if let registeredID {
            next.viewModel.adoptWorkspaceID(registeredID, name: workspace.name)
        }
        registerAndActivateChatLaunch(next, folderPath: workspace.path, workspaceID: registeredID)
    }

    private func sendFromCarModeRoot(_ spoken: String, in viewModel: RelayChatViewModel) -> String? {
        if viewModel.needsProjectForTask {
            return "Pick a folder first, then tap Talk."
        }
        guard let provider = viewModel.activeConversationJob?.provider ?? viewModel.selectedChoice?.model.provider else {
            return "No agent is chosen yet. Open the header to pick one."
        }
        guard RelayAIDataConsentStore.hasConsent(for: provider) else {
            return "Allow Relay to send to \(provider.displayName) first."
        }
        let isRunning = viewModel.isStreaming || viewModel.hasActiveConversationJob
        viewModel.prompt = spoken
        if isRunning {
            switch themeStore.sendWhileRunning {
            case .interrupt:
                stopActiveRunFromCarMode(in: viewModel)
                Task { await viewModel.sendCurrentPrompt() }
            case .steer, .queue:
                if viewModel.canSteerConversation && viewModel.draftAttachments.isEmpty {
                    Task { await viewModel.sendActivePrompt(now: themeStore.sendWhileRunning == .steer) }
                } else {
                    Task { await viewModel.sendCurrentPrompt() }
                }
            }
        } else {
            Task { await viewModel.sendCurrentPrompt() }
        }
        return nil
    }

    private func stopActiveRunFromCarMode(in viewModel: RelayChatViewModel) {
        if viewModel.isStreaming {
            viewModel.stopStreaming()
        }
        if let activeJob = viewModel.activeConversationJob {
            Task { await viewModel.cancel(job: activeJob) }
        }
    }

    private func stashDraftForCarModeRoot() {
        guard let viewModel = chatLaunch?.viewModel else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        carModeStashedPrompt = viewModel.prompt
        carModeStashedAttachments = viewModel.draftAttachments
        viewModel.prompt = ""
        viewModel.draftAttachments = []
    }

    private func restoreDraftAfterCarModeRoot() {
        defer {
            carModeStashedPrompt = nil
            carModeStashedAttachments = []
        }
        guard let viewModel = chatLaunch?.viewModel else { return }
        let stashed = carModeStashedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let leftover = viewModel.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stashed.isEmpty {
            viewModel.prompt = leftover.isEmpty || leftover == stashed ? stashed : "\(stashed)\n\n\(leftover)"
        }
        if viewModel.draftAttachments.isEmpty {
            viewModel.draftAttachments = carModeStashedAttachments
        }
    }

    private func openNewSession(folderPath: String?, workspaceID: String?) {
        panelController.showCenter()
        selectedRootTab = .sessions
        let launch = chatSessionStore.launchNewSession(folderPath: folderPath, workspaceID: workspaceID)
        registerAndActivateChatLaunch(launch, folderPath: folderPath, workspaceID: workspaceID)
    }

    /// Resolves a feed item's real folder path using the loaded workspace registry
    /// whenever the feed item carries a `workspaceID` but omitted `cwd` (such as
    /// Antigravity, Kimi, or job-only threads). Legacy global chats (`workspaceID == nil`)
    /// stay unbound (`nil`) so they keep their workspace-root scope.
    private func resolvedFolderPath(
        folderPath: String?,
        workspaceID: String?,
        fallbackPath: String? = nil
    ) -> String? {
        guard let wsID = workspaceID?.trimmedNonEmpty else { return nil }
        return folderPath?.trimmedNonEmpty
            ?? workspaceStore.path(forWorkspaceID: wsID)
            ?? fallbackPath?.trimmedNonEmpty
    }

    private func adoptLoadedWorkspaceMetadataForActiveChat() {
        guard let vm = chatLaunch?.viewModel,
              let path = vm.workspacePath?.trimmedNonEmpty,
              let record = workspaceStore.workspace(forPath: path),
              let wsID = record.workspaceID?.trimmedNonEmpty else { return }
        vm.adoptWorkspaceID(wsID, name: record.projectName)
        if lastChatWorkspaceID == nil {
            rememberChatContext(folderPath: path, workspaceID: wsID)
        }
    }

    private func openSession(
        _ item: CodexThreadFeedItem,
        preferredFolderPath: String? = nil,
        preferredWorkspaceID: String? = nil
    ) {
        panelController.showCenter()
        selectedRootTab = .sessions
        let resolvedWorkspaceID = item.workspaceID?.trimmedNonEmpty ?? preferredWorkspaceID?.trimmedNonEmpty
        let resolvedPath = resolvedFolderPath(
            folderPath: item.folderPath,
            workspaceID: resolvedWorkspaceID,
            fallbackPath: preferredFolderPath
        )
        let launch = chatSessionStore.launch(
            folderPath: resolvedPath,
            workspaceID: resolvedWorkspaceID
        )
        registerAndActivateChatLaunch(
            launch,
            folderPath: resolvedPath,
            workspaceID: resolvedWorkspaceID,
            tabTitle: item.title,
            provider: item.provider,
            threadID: item.sessionID ?? item.id
        )
        Task { await launch.viewModel.openHistoryItem(item) }
    }

    private func openPreviewSourceJob(_ job: CodexJob) {
        panelController.showCenter()
        selectedRootTab = .sessions
        let item = CodexThreadFeedItem(source: .pendingJob(job))
        let resolvedPath = resolvedFolderPath(
            folderPath: item.folderPath,
            workspaceID: item.workspaceID
        )
        let launch = chatSessionStore.launch(
            folderPath: resolvedPath,
            workspaceID: item.workspaceID,
            automaticallyOpensPreviews: false
        )
        registerAndActivateChatLaunch(
            launch,
            folderPath: resolvedPath,
            workspaceID: item.workspaceID,
            tabTitle: item.title,
            provider: item.provider,
            threadID: item.sessionID ?? item.id
        )
        Task { await launch.viewModel.openHistoryItem(item) }
    }

    private func selectWorkspaceContext(folderPath: String?, workspaceID: String?) {
        rememberChatContext(folderPath: folderPath, workspaceID: workspaceID)
        if let path = folderPath?.trimmedNonEmpty {
            workspaceStore.selectedWorkspacePath = path
        }
    }

    private func registerAndActivateChatLaunch(
        _ launch: RelayChatLaunch,
        folderPath: String?,
        workspaceID: String?,
        tabTitle: String? = nil,
        provider: CodexProvider? = nil,
        threadID: String? = nil
    ) {
        selectWorkspaceContext(folderPath: folderPath, workspaceID: workspaceID)
        chatLaunch = launch
        let targetKey = folderPath?.trimmedNonEmpty
            ?? workspaceID?.trimmedNonEmpty.map { "workspace:\($0)" }
            ?? RelayChatSessionStore.rootKey
        let resolvedTitle = tabTitle?.trimmedNonEmpty ?? launch.viewModel.tabTitle
        let launchUUID = chatLaunchesByID.first(where: { $0.value.id == launch.id })?.key ?? UUID()
        chatLaunchesByID[launchUUID] = launch
        _ = workspaceStore.openAgentTab(
            in: targetKey,
            launchID: launchUUID,
            title: resolvedTitle,
            provider: provider ?? launch.viewModel.currentSessionProvider ?? launch.viewModel.selectedTaskProvider,
            threadID: threadID ?? launch.viewModel.nativeSessionID
        )
    }

    private func openWorkspaceItem(_ item: RelaySidebarWorkspaceItem) {
        let resolvedPath = item.path?.trimmedNonEmpty
            ?? workspaceStore.path(forWorkspaceID: item.workspaceID)
        let resolvedWorkspaceID = item.workspaceID?.trimmedNonEmpty
            ?? resolvedPath.flatMap { workspaceStore.workspace(forPath: $0)?.workspaceID }
        selectWorkspaceContext(folderPath: resolvedPath, workspaceID: resolvedWorkspaceID)
        selectedRootTab = .sessions
        panelController.showCenter()
        let tabKey = resolvedPath
            ?? resolvedWorkspaceID.map { "workspace:\($0)" }
            ?? RelayChatSessionStore.rootKey
        if let activeTab = workspaceStore.activeTab(for: tabKey),
           resolvedPath.map({ tab(activeTab, runsIn: $0) }) ?? true {
            selectWorkspaceTab(RelayWorkspaceTabItem.from(activeTab, activeTabID: activeTab.id), in: tabKey)
            return
        }
        if let recent = item.recentThread {
            openSession(recent, preferredFolderPath: resolvedPath, preferredWorkspaceID: resolvedWorkspaceID)
        } else {
            openChat(folderPath: resolvedPath, workspaceID: resolvedWorkspaceID)
        }
    }

    /// A stored chat tab is reused only when its chat runs in that folder. A
    /// chat started before any folder was chosen is filed under the fallback
    /// workspace, and reopening it from that workspace's row would show
    /// "No folder chosen" under the folder the user just picked.
    private func tab(_ tab: RelayWorkspaceTab, runsIn path: String) -> Bool {
        guard case .agent(let launchID, _, _, _) = tab.kind,
              let launch = chatLaunchesByID[launchID] else { return true }
        return launch.viewModel.workspacePath?.trimmedNonEmpty == path
    }

    private func openEmbeddedTerminal(folderPath: String?, workspaceID: String?) {
        let resolvedPath = folderPath?.trimmedNonEmpty ?? activeWorkspacePath
        let resolvedWorkspaceID = workspaceID?.trimmedNonEmpty
            ?? resolvedPath.flatMap { workspaceStore.workspace(forPath: $0)?.workspaceID }
            ?? activeWorkspaceID

        if let wsID = resolvedWorkspaceID {
            let tabKey = resolvedPath ?? "workspace:\(wsID)"
            selectWorkspaceContext(folderPath: resolvedPath, workspaceID: wsID)
            selectedRootTab = .sessions
            panelController.showCenter()
            let tab = workspaceStore.openTerminalTab(in: tabKey, workspaceID: wsID)
            _ = retainedTerminalSession(for: tab.id, workspaceID: wsID, title: tab.title, tabKey: tabKey)
            return
        }

        guard let path = resolvedPath else {
            showingWorkspacePicker = true
            return
        }

        // Folder is known on disk but not yet registered as a workspace ID:
        // register it lazily before opening the PTY session so relayd never sees a bogus ID.
        Task { @MainActor in
            do {
                let workspace = try await codexClient.selectWorkspace(path: path)
                workspaceStore.adoptWorkspaceID(workspace.id, forPath: path)
                selectWorkspaceContext(folderPath: path, workspaceID: workspace.id)
                selectedRootTab = .sessions
                panelController.showCenter()
                let tab = workspaceStore.openTerminalTab(in: path, workspaceID: workspace.id)
                _ = retainedTerminalSession(for: tab.id, workspaceID: workspace.id, title: tab.title, tabKey: path)
            } catch {
                worktreeAlertMessage = error.localizedDescription
            }
        }
    }

    private func retainedTerminalSession(
        for tabID: UUID,
        workspaceID: String,
        title: String,
        tabKey: String? = nil
    ) -> RelayTerminalSessionModel {
        if let existing = terminalSessionsByTabID[tabID] {
            return existing
        }
        let resolvedKey = tabKey ?? activeWorkspaceTabKey
        let session = RelayTerminalSessionModel(
            client: codexClient,
            workspaceID: workspaceID,
            workspaceName: activeWorkspaceDisplayName,
            onTitleChange: { newTitle in
                let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                workspaceStore.renameTab(tabID, title: trimmed, in: resolvedKey)
            },
            onResizeTerminal: { [codexClient] id, cols, rows in
                try? await codexClient.resizeTerminal(id: id, cols: cols, rows: rows)
            }
        )
        terminalSessionsByTabID[tabID] = session
        return session
    }

    private func selectWorkspaceTab(_ tabItem: RelayWorkspaceTabItem, in workspacePath: String? = nil) {
        guard let tabUUID = UUID(uuidString: tabItem.id) else { return }
        let key = workspacePath ?? activeWorkspaceTabKey
        workspaceStore.selectTab(tabUUID, in: key)
        guard let tab = workspaceStore.tabs(for: key).first(where: { $0.id == tabUUID }) else { return }
        switch tab.kind {
        case .agent(let launchID, _, _, _):
            if let launch = chatLaunchesByID[launchID] {
                chatLaunch = launch
                selectWorkspaceContext(folderPath: launch.viewModel.workspacePath, workspaceID: launch.viewModel.workspaceID)
            } else {
                let folderPath = RelayChatSessionStore.workspacePath(forKey: key)
                let wsID = folderPath.flatMap { workspaceStore.workspace(forPath: $0)?.workspaceID }
                    ?? (key.hasPrefix("workspace:") ? String(key.dropFirst("workspace:".count)) : nil)
                let launch = chatSessionStore.launch(folderPath: folderPath, workspaceID: wsID)
                chatLaunch = launch
                chatLaunchesByID[launchID] = launch
                selectWorkspaceContext(folderPath: folderPath, workspaceID: wsID)
            }
        case .terminal(let termID, let wsID, let title):
            _ = retainedTerminalSession(for: termID, workspaceID: wsID, title: title, tabKey: key)
        }
    }

    private func reloadWorkspaceTab(_ tabItem: RelayWorkspaceTabItem) {
        guard let tabUUID = UUID(uuidString: tabItem.id),
              let tab = workspaceStore.tabs(for: activeWorkspaceTabKey).first(where: { $0.id == tabUUID }) else { return }
        switch tab.kind {
        case .agent(let launchID, _, _, _):
            if let launch = chatLaunchesByID[launchID] ?? chatLaunch {
                Task { await launch.viewModel.bootstrap() }
            }
        case .terminal(let termID, _, _):
            terminalSessionsByTabID[termID]?.restart()
        }
    }

    private func closeWorkspaceTab(_ tabItem: RelayWorkspaceTabItem) {
        guard let tabUUID = UUID(uuidString: tabItem.id) else { return }
        if let session = terminalSessionsByTabID.removeValue(forKey: tabUUID) {
            session.close()
        }
        let key = activeWorkspaceTabKey
        workspaceStore.closeTab(tabUUID, in: key)
        if let next = workspaceStore.activeTab(for: key) {
            selectWorkspaceTab(RelayWorkspaceTabItem.from(next, activeTabID: next.id), in: key)
        } else {
            openNewSession(folderPath: activeChatFolderPath, workspaceID: activeWorkspaceID)
        }
    }

    private func injectTextIntoActiveComposer(_ text: String) {
        if let activeTab = activeWorkspaceTab, activeTab.kind.isTerminal {
            if let agentTab = activeWorkspaceTabs.first(where: { $0.kind.isAgent }) {
                selectWorkspaceTab(RelayWorkspaceTabItem.from(agentTab, activeTabID: agentTab.id))
            } else {
                openChat(folderPath: activeChatFolderPath, workspaceID: activeWorkspaceID)
            }
        }
        guard let vm = chatLaunch?.viewModel else { return }
        if vm.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            vm.prompt = text
        } else {
            let separator = vm.prompt.hasSuffix(" ") || vm.prompt.hasSuffix("\n") ? "" : "\n"
            vm.prompt += separator + text
        }
    }

    private func forkCurrentConversation(seed: String) {
        let path = activeChatFolderPath
        let wsID = activeWorkspaceID
        let next = chatSessionStore.launchNewSession(folderPath: path, workspaceID: wsID)
        next.viewModel.prompt = seed
        registerAndActivateChatLaunch(next, folderPath: path, workspaceID: wsID, tabTitle: "Forked agent")
    }

    private func handleCreateWorkspace(_ request: RelayNewWorkspaceRequest) async {
        let projectRoot = request.projectRootPath?.trimmedNonEmpty ?? activeWorkspacePath
        switch request.isolation {
        case .projectDirectory:
            guard let projectRoot else {
                if let customName = request.projectName.trimmedNonEmpty {
                    do {
                        let created = try await codexClient.createWorkspace(parentPath: "", name: customName)
                        if let path = created.path?.trimmedNonEmpty {
                            workspaceStore.adoptWorkspaceID(created.id, forPath: path)
                        }
                        if request.launchMode == .terminal {
                            openEmbeddedTerminal(folderPath: created.path, workspaceID: created.id)
                        } else {
                            openNewSession(folderPath: created.path, workspaceID: created.id)
                        }
                    } catch {
                        worktreeAlertMessage = error.localizedDescription
                    }
                } else {
                    showingWorkspacePicker = true
                }
                return
            }
            let wsID = workspaceStore.workspace(forPath: projectRoot)?.workspaceID
            if request.launchMode == .terminal {
                openEmbeddedTerminal(folderPath: projectRoot, workspaceID: wsID)
            } else {
                openNewSession(folderPath: projectRoot, workspaceID: wsID)
            }
        case .newGitWorktree:
            guard let projectRoot else {
                worktreeAlertMessage = "Choose an existing project folder before creating a git worktree."
                return
            }
            do {
                let created = try await workspaceStore.createWorktree(
                    client: codexClient,
                    projectPath: projectRoot,
                    name: request.branchName?.trimmedNonEmpty,
                    branch: request.branchName?.trimmedNonEmpty,
                    baseBranch: request.baseBranch?.trimmedNonEmpty,
                    action: "branch-off"
                )
                if request.launchMode == .terminal {
                    openEmbeddedTerminal(folderPath: created.path, workspaceID: created.workspaceID)
                } else {
                    openNewSession(folderPath: created.path, workspaceID: created.workspaceID)
                }
            } catch {
                worktreeAlertMessage = error.localizedDescription
            }
        }
    }

    private func archiveWorkspaceWorktree(_ item: RelaySidebarWorkspaceItem) async {
        guard let path = item.path?.trimmedNonEmpty else { return }
        do {
            try await workspaceStore.archiveWorktree(client: codexClient, path: path, force: true)
            await workspaceStore.refreshProjects(client: codexClient, feedItems: statusFeedViewModel.feedItems)
        } catch {
            worktreeAlertMessage = error.localizedDescription
        }
    }

    private func refreshWorkspaceContext(for path: String?) async {
        guard let path = path?.trimmedNonEmpty else { return }
        async let files = codexClient.fetchWorkspaceFilesForAutocomplete(folderPath: path)
        async let gitStatus = workspaceStore.refreshGitStatus(client: codexClient, path: path)
        let loadedFiles = await files
        _ = await gitStatus
        workspaceFilesByPath[path] = loadedFiles
    }

    private var shouldStartAgentMonitor: Bool {
        CodexAgentMonitorPolicy.shouldStartAppMonitor(
            isRunningTests: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        )
    }

    #if DEBUG
    /// Visual-test deep links (compiled out of release builds):
    /// - RELAY_UITEST_THEME=claude|light|midnight|oled|nord|solarized select theme
    /// - RELAY_UITEST_PATH=/abs/folder     push the browser to that folder
    /// - RELAY_UITEST_FILE=/abs/file       push the file route (read-only viewer)
    /// - RELAY_UITEST_CHAT=1               open the chat cover (for RELAY_UITEST_PATH's
    ///   folder when set, else the root); the existing RELAY_UITEST_MODEL /
    ///   RELAY_UITEST_PROMPT / RELAY_UITEST_TASK_PROMPT auto-drive then takes over.
    /// - RELAY_UITEST_OPEN=previews|library|status|account|usage select that tab
    /// - RELAY_UITEST_PANEL=left|center|right|files|previews open Paseo 3-panel surface
    /// - RELAY_UITEST_TERMINAL=1           open an embedded VT100 terminal tab
    /// - RELAY_UITEST_SETTINGS=1           open Paseo Settings sheet
    /// - RELAY_UITEST_CAR_MODE=1           open Car Mode full-screen cover
    /// - RELAY_UITEST_PAGER=1              open On-Call Pager sheet
    /// - RELAY_UITEST_DIAGNOSTICS=1        open Diagnostics sheet
    /// - RELAY_UITEST_PAIRING=1            open Add Host / Node Pairing sheet
    private func applyUITestHooks() {
        let env = ProcessInfo.processInfo.environment
        let hasDedicatedSurface =
            env["RELAY_UITEST_PANEL"]?.trimmedNonEmpty != nil
            || env["RELAY_UITEST_OPEN"]?.trimmedNonEmpty != nil
            || env["RELAY_UITEST_TERMINAL"] == "1"
            || env["RELAY_UITEST_CHAT"] == "1"
            || env["RELAY_UITEST_CAR_MODE"] == "1"
            || env["RELAY_UITEST_SETTINGS"] == "1"
            || env["RELAY_UITEST_PAGER"] == "1"
            || env["RELAY_UITEST_DIAGNOSTICS"] == "1"
            || env["RELAY_UITEST_PAIRING"] == "1"

        let uitestPath = env["RELAY_UITEST_PATH"]?.trimmedNonEmpty
        if let folder = uitestPath {
            browserPath.append(.folder(path: folder))
            selectWorkspaceContext(folderPath: folder, workspaceID: nil)
            if !hasDedicatedSurface {
                selectedRootTab = .workspaces
            }
        }
        if let file = env["RELAY_UITEST_FILE"]?.trimmedNonEmpty,
           let data = try? JSONSerialization.data(withJSONObject: ["path": file, "kind": "file"]),
           let entry = try? JSONDecoder().decode(CodexWorkspaceDirectoryEntry.self, from: data) {
            browserPath.append(.file(entry: entry))
            if !hasDedicatedSurface {
                selectedRootTab = .workspaces
            }
        }
        switch env["RELAY_UITEST_OPEN"] {
        case "previews", "library":
            selectedRootTab = .previews
        case "status":
            selectedRootTab = .sessions
            panelController.openSidebar()
        case "account":
            selectedRootTab = .settings
        case "usage":
            selectedRootTab = .sessions
            showingMachineMonitor = true
        default:
            break
        }
        if env["RELAY_UITEST_CHAT"] == "1" {
            openChat(folderPath: uitestPath, workspaceID: nil)
        }
        if env["RELAY_UITEST_TERMINAL"] == "1" {
            openEmbeddedTerminal(folderPath: uitestPath, workspaceID: nil)
        }
        if env["RELAY_UITEST_SETTINGS"] == "1" {
            selectedRootTab = .settings
        }
        if env["RELAY_UITEST_CAR_MODE"] == "1" {
            selectedRootTab = .sessions
            if let uitestPath {
                openChat(folderPath: uitestPath, workspaceID: nil)
            } else if chatLaunch == nil {
                openChat(folderPath: nil, workspaceID: nil)
            }
            showingCarMode = true
        }
        if env["RELAY_UITEST_PAGER"] == "1" {
            selectedRootTab = .sessions
            showingPager = true
        }
        if env["RELAY_UITEST_DIAGNOSTICS"] == "1" {
            selectedRootTab = .sessions
            showingDiagnostics = true
        }
        if env["RELAY_UITEST_PAIRING"] == "1" {
            selectedRootTab = .sessions
            showingAddHost = true
        }
        if let panel = env["RELAY_UITEST_PANEL"]?.trimmedNonEmpty {
            if let uitestPath {
                openChat(folderPath: uitestPath, workspaceID: nil)
            }
            selectedRootTab = .sessions
            switch panel {
            case "left", "sidebar":
                panelController.openSidebar()
            case "right", "changes":
                explorerInitialTab = .changes
                panelController.openExplorer()
            case "files":
                explorerInitialTab = .files
                panelController.openExplorer()
            case "previews":
                explorerInitialTab = .previews
                panelController.openExplorer()
            default:
                panelController.showCenter()
            }
        }
    }
    #endif
}

/// Re-renders its content whenever the chat model publishes, for chrome that
/// lives outside the chat view but describes it (the header's title and status).
private struct RelayChatModelObserver<Content: View>: View {
    @ObservedObject var viewModel: RelayChatViewModel
    let content: (RelayChatViewModel) -> Content

    init(viewModel: RelayChatViewModel, @ViewBuilder content: @escaping (RelayChatViewModel) -> Content) {
        self.viewModel = viewModel
        self.content = content
    }

    var body: some View {
        content(viewModel)
    }
}

private struct RelaySecondaryDestinationView: View {
    @Binding var selectedRootTab: RelayRootTab
    @Binding var browserPath: [BrowserRoute]
    @Binding var didRestoreBrowserPath: Bool
    @ObservedObject var accountStore: RelayAccountStore
    @ObservedObject var nodeStore: RelayNodeStore
    @ObservedObject var identityStore: ClientIdentityStore
    @ObservedObject var computerLinkStore: RelayComputerLinkStore
    let codexClient: CodexClient
    let authClient: RelayAuthClient
    @ObservedObject var powerModel: RelayMachinePowerModel
    @ObservedObject var pushService: RelayPushService
    let openPreviewSourceJob: (CodexJob) -> Void
    let onOpenChat: (String?, String?) -> Void
    let onOpenConversation: (CodexThreadFeedItem) -> Void
    let onOpenTerminal: (String, String) -> Void
    let onOpenDiagnostics: () -> Void
    let onOpenMachineMonitor: () -> Void

    @ViewBuilder
    var body: some View {
        switch selectedRootTab {
        case .workspaces:
            if foldersAreHiddenAfterComputerDisconnect {
                disconnectedComputerScreen
            } else if powerModel.isDown {
                machineDownScreen(title: "Files", purpose: "its folders")
            } else {
                browserNavigation
            }
        case .previews:
            RelayPreviewsView(
                identityStore: identityStore, client: codexClient,
                workspaceAccessIsAvailable: !foldersAreHiddenAfterComputerDisconnect && !powerModel.isDown,
                onOpenWorkspaces: { selectedRootTab = .workspaces },
                onOpenJob: openPreviewSourceJob,
                onClose: { selectedRootTab = .sessions }
            )
        case .settings:
            AccountSettingsView(
                accountStore: accountStore,
                nodeStore: nodeStore,
                identityStore: identityStore,
                computerLinkStore: computerLinkStore,
                codexClient: codexClient,
                authClient: authClient,
                powerModel: powerModel,
                pushService: pushService,
                onOpenDiagnostics: onOpenDiagnostics,
                onOpenMachineMonitor: onOpenMachineMonitor
            )
        case .sessions:
            EmptyView()
        }
    }

    private var browserNavigation: some View {
        NavigationStack(path: $browserPath) {
            browserScreen(folderPath: nil, isRoot: true)
                .navigationDestination(for: BrowserRoute.self) { route in
                    switch route {
                    case .folder(let path):
                        browserScreen(folderPath: path, isRoot: false)
                    case .file(let entry):
                        FileViewerView(
                            client: codexClient,
                            identityStore: identityStore,
                            entry: entry
                        )
                        .toolbar { secondaryCloseToolbar }
                    }
                }
        }
        .onAppear(perform: restoreBrowserPathIfNeeded)
        .onChange(of: browserPath) { _, path in
            persistBrowserPath(path)
        }
    }

    /// Where the browser reopens.
    ///
    /// Landing at the root every launch is wrong for a machine you actually
    /// work on: the folder you were last in IS the folder you want. The stack
    /// is keyed by machine, because a path from one node means nothing on
    /// another, and it is stored rather than derived because the app is killed
    /// and relaunched far more often than it is repaired.
    private var browserPathDefaultsKey: String {
        "relay.browserPath.\(nodeStore.effectiveBaseURL.absoluteString)"
    }

    /// Only folder routes are kept. A file route carries a decoded directory
    /// entry whose size and mtime go stale between launches, and reopening a
    /// file viewer unprompted is not what "where I left off" means — so the
    /// folders beneath an open file are saved and the viewer itself is not.
    private func persistBrowserPath(_ path: [BrowserRoute]) {
        let folders = path.compactMap { route -> String? in
            guard case .folder(let folderPath) = route else { return nil }
            return folderPath
        }
        UserDefaults.standard.set(folders, forKey: browserPathDefaultsKey)
    }

    private func restoreBrowserPathIfNeeded() {
        guard !didRestoreBrowserPath else { return }
        didRestoreBrowserPath = true
        guard browserPath.isEmpty,
              !foldersAreHiddenAfterComputerDisconnect,
              let folders = UserDefaults.standard.array(forKey: browserPathDefaultsKey) as? [String],
              !folders.isEmpty
        else { return }
        browserPath = folders.map { BrowserRoute.folder(path: $0) }
    }

    private var disconnectedComputerScreen: some View {
        NavigationStack {
            ZStack {
                AppTheme.canvasGradient.ignoresSafeArea()
                VStack(spacing: 14) {
                    Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(AppTheme.textTertiary)
                    Text("Computer disconnected")
                        .font(AppTheme.serifFont(size: 26))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("Its folders are hidden on this phone. Link a computer to show folders again; files on the Relay machine were not deleted.")
                        .font(AppTheme.uiFont(size: 14))
                        .foregroundStyle(AppTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.horizontal, 28)
                    Button("Link a computer") {
                        selectedRootTab = .settings
                    }
                    .buttonStyle(RelayPrimaryButtonStyle())
                    .padding(.horizontal, 32)
                    .padding(.top, 8)
                }
            }
            .toolbar { secondaryCloseToolbar }
        }
    }

    private var machineName: String {
        nodeStore.pairedNode?.nodeName ?? RelayMachineLabel.fallback
    }

    /// Folders and Previews have nothing to show from a machine that is off:
    /// every listing and preview is read live from it. Say so and offer Start,
    /// instead of a spinner that would itself have woken the machine.
    private func machineDownScreen(title: String, purpose: String) -> some View {
        NavigationStack {
            ZStack {
                AppTheme.canvasGradient.ignoresSafeArea()
                RelayMachineDownView(powerModel: powerModel, machineName: machineName, purpose: purpose)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { secondaryCloseToolbar }
        }
    }

    private var foldersAreHiddenAfterComputerDisconnect: Bool {
        computerLinkStore.suppressesFolderAccess(for: accountStore.user?.id)
    }

    private func browserScreen(folderPath: String?, isRoot: Bool) -> some View {
        FileBrowserView(
            client: codexClient,
            folderPath: folderPath,
            isRoot: isRoot,
            machineLabel: isRoot ? nodeStore.pairedNode?.nodeName : nil,
            onOpenFolder: { path in
                browserPath.append(.folder(path: path))
            },
            onNavigateToFolder: { path in
                navigateBrowser(to: path)
            },
            onOpenFile: { entry in
                browserPath.append(.file(entry: entry))
            },
            onOpenChat: onOpenChat,
            onOpenConversation: onOpenConversation,
            onOpenTerminal: onOpenTerminal,
            onOpenDiagnostics: isRoot ? onOpenDiagnostics : nil
        )
        .toolbar { secondaryCloseToolbar }
    }

    @ToolbarContentBuilder
    private var secondaryCloseToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { selectedRootTab = .sessions } label: {
                Image(systemName: "xmark").foregroundStyle(AppTheme.textPrimary)
            }
            .accessibilityLabel("Back to chat")
        }
    }

    /// Breadcrumb taps move within the existing navigation stack when possible.
    /// A direct visual-test route may not have its ancestors in the stack, so that
    /// case starts a clean stack at the selected folder instead of pushing sideways
    /// from a deeper location.
    private func navigateBrowser(to folderPath: String?) {
        guard let folderPath else {
            browserPath.removeAll()
            return
        }

        if let index = browserPath.firstIndex(where: { route in
            guard case .folder(let path) = route else { return false }
            return path == folderPath
        }) {
            browserPath = Array(browserPath.prefix(through: index))
        } else {
            browserPath = [.folder(path: folderPath)]
        }
    }
}

/// The only top-level navigation: a quiet list of conversations beside the chat.
private struct RelayChatSidebar: View {
    @ObservedObject var feed: StatusFeedViewModel
    let onClose: () -> Void
    let onNewChat: () -> Void
    let onOpenChat: (CodexThreadFeedItem) -> Void
    let onHandoffs: () -> Void
    let onFolders: () -> Void
    let onPreviews: () -> Void
    let onSettings: () -> Void
    @State private var search = ""

    private var chats: [CodexThreadFeedItem] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return feed.feedItems }
        return feed.feedItems.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.workspaceLabel.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Relay").font(.title2.weight(.semibold))
                Spacer()
                Button(action: onClose) { Image(systemName: "sidebar.left").frame(width: 44, height: 44) }
                    .accessibilityLabel("Close sidebar")
            }
            .padding(.horizontal, 20)
            sidebarAction("New chat", icon: "square.and.pencil", action: onNewChat)
                .accessibilityIdentifier("relay-new-chat")
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(AppTheme.textSecondary)
                TextField("Search chats", text: $search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .font(.subheadline)
            .padding(12)
            .background(AppTheme.textPrimary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text("Recent chats")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textSecondary)
                        .padding(.horizontal, 20)
                        .padding(.top, 18)
                        .padding(.bottom, 8)
                    if chats.isEmpty {
                        Text(search.isEmpty ? "Your conversations will appear here." : "No matching chats")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(20)
                    }
                    ForEach(chats) { item in
                        Button { onOpenChat(item) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.title).font(.subheadline).lineLimit(2)
                                HStack(spacing: 6) {
                                    Text(item.workspaceLabel).lineLimit(1)
                                    if item.status == .waitingForApproval {
                                        Text("· Approval needed").foregroundStyle(AppTheme.statusWarn)
                                    } else if item.status?.isActive == true {
                                        Text("· Working")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("relay-recent-chat-\(item.id)")
                    }
                    if feed.isListStale {
                        Text("Showing saved chats")
                            .font(.caption)
                            .foregroundStyle(AppTheme.textSecondary)
                            .padding(20)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            Divider().overlay(AppTheme.hairline).padding(.horizontal, 20)
            VStack(spacing: 0) {
                sidebarAction("From desktop", icon: "desktopcomputer", action: onHandoffs)
                sidebarAction("Files", icon: "folder", action: onFolders)
                sidebarAction("Previews", icon: "rectangle.on.rectangle", action: onPreviews)
                sidebarAction("Settings", icon: "gearshape", action: onSettings)
            }
            .padding(.bottom, 8)
        }
        .foregroundStyle(AppTheme.textPrimary)
        .buttonStyle(.plain)
        .accessibilityIdentifier("relay-chat-sidebar")
    }

    private func sidebarAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
        }
    }
}

private struct RelayChatProjectPicker: View {
    let client: CodexClient
    var onBrowseAllFolders: (() -> Void)? = nil
    let onChoose: (CodexWorkspace) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme
    @State private var workspaces: [CodexWorkspace] = []
    @State private var error: String?
    @State private var loading = true
    @State private var search = ""

    private var filteredWorkspaces: [CodexWorkspace] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return workspaces }
        return workspaces.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.path?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Choose folder",
                subtitle: "Your draft stays with you",
                onClose: { dismiss() }
            )

            // Frosted capsule search bar
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                TextField(
                    "",
                    text: $search,
                    prompt: Text("Find a folder").foregroundStyle(theme.foregroundExtraMuted)
                )
                .font(RelayTheme.uiFont(15.5))
                .foregroundStyle(theme.foreground)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(theme.foregroundExtraMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 42)
            .background(theme.fieldFill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(theme.border.opacity(0.65), lineWidth: 0.5)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let onBrowseAllFolders {
                        RelaySettingsCard {
                            Button(action: onBrowseAllFolders) {
                                HStack(spacing: 14) {
                                    Image(systemName: "folder.badge.gearshape")
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundStyle(theme.accent)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Browse all folders")
                                            .font(RelayTheme.uiFont(16, weight: .medium))
                                            .foregroundStyle(theme.foreground)
                                        Text("Open any directory on your machine")
                                            .font(RelayTheme.footnoteFont)
                                            .foregroundStyle(theme.foregroundMuted)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(theme.foregroundExtraMuted)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .frame(minHeight: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                        }
                    }

                    RelaySettingsSection("Workspaces", flush: true) {
                        RelaySettingsCard {
                            if loading {
                                HStack(spacing: 12) {
                                    ProgressView().controlSize(.small).tint(theme.accent)
                                    Text("Loading folders…")
                                        .font(RelayTheme.uiFont(15))
                                        .foregroundStyle(theme.foregroundMuted)
                                }
                                .padding(.horizontal, 16)
                                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                            } else if let error {
                                Text(error)
                                    .font(RelayTheme.uiFont(14.5))
                                    .foregroundStyle(theme.statusDanger)
                                    .padding(16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if filteredWorkspaces.isEmpty {
                                Text(search.isEmpty
                                     ? "Tap Browse all folders to choose any directory on your computer."
                                     : "No matching folders.")
                                    .font(RelayTheme.uiFont(15))
                                    .foregroundStyle(theme.foregroundMuted)
                                    .padding(16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                ForEach(Array(filteredWorkspaces.enumerated()), id: \.element.id) { index, workspace in
                                    if index > 0 {
                                        RelaySettingsDivider().padding(.leading, 56)
                                    }
                                    Button { onChoose(workspace) } label: {
                                        HStack(spacing: 14) {
                                            Image(systemName: "folder.fill")
                                                .font(.system(size: 18, weight: .regular))
                                                .foregroundStyle(theme.accent.opacity(0.88))
                                                .frame(width: 26)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(workspace.name)
                                                    .font(RelayTheme.uiFont(16, weight: .medium))
                                                    .foregroundStyle(theme.foreground)
                                                    .lineLimit(1)
                                                if let path = workspace.path?.trimmedNonEmpty {
                                                    Text(RelaySidebarFolderHeading.abbreviated(path))
                                                        .font(RelayTheme.monoFont(12))
                                                        .foregroundStyle(theme.foregroundExtraMuted)
                                                        .lineLimit(1)
                                                        .truncationMode(.head)
                                                }
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(theme.foregroundExtraMuted)
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                        .frame(minHeight: 56)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .relaySheetChrome(detents: [.medium, .large])
        .task {
            do { workspaces = try await client.fetchCodexWorkspaces() }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}

struct RelayProviderPresentation {
    let title: String
    let assetName: String?
    let systemImage: String
    let accent: Color
    let permissionsTitle: String?
    let skillsTitle: String
}

extension CodexProvider {
    /// One provider identity map for every screen. Provider color is deliberately
    /// separate from status color: a failed Codex run remains red, while the Codex mark
    /// stays sea-glass; a waiting Claude Code run remains yellow, while its mark stays
    /// clay. Text + mark always accompany color for accessibility.
    var relayPresentation: RelayProviderPresentation {
        switch self {
        case .codex:
            return RelayProviderPresentation(
                title: "Codex",
                assetName: "ChatGPTMark",
                systemImage: "command",
                accent: Color(hex: 0x78B8B0),
                permissionsTitle: "Codex approvals",
                skillsTitle: "Codex skills"
            )
        case .claude:
            return RelayProviderPresentation(
                title: "Claude Code",
                assetName: "ClaudeMark",
                systemImage: "sparkles",
                accent: Color(hex: 0xD69A69),
                permissionsTitle: "Claude Code permissions",
                skillsTitle: "Claude Code skills"
            )
        case .antigravity:
            return RelayProviderPresentation(
                title: "Antigravity",
                assetName: nil,
                systemImage: "atom",
                accent: Color(hex: 0x6EA8FE),
                permissionsTitle: nil,
                skillsTitle: "Antigravity skills"
            )
        case .kimi:
            return RelayProviderPresentation(
                title: "Kimi K3",
                assetName: nil,
                systemImage: "moon.stars",
                accent: Color(hex: 0x71B7D6),
                permissionsTitle: nil,
                skillsTitle: "Kimi skills"
            )
        case .bedrock:
            return RelayProviderPresentation(
                title: "Bedrock",
                assetName: nil,
                systemImage: "cube.transparent",
                accent: Color(hex: 0xD4AA64),
                permissionsTitle: nil,
                skillsTitle: "Bedrock skills"
            )
        case .azure:
            return RelayProviderPresentation(
                title: "Azure",
                assetName: nil,
                systemImage: "cloud",
                accent: Color(hex: 0x78A9D8),
                permissionsTitle: nil,
                skillsTitle: "Azure skills"
            )
        case .unsupported:
            // Never offered; lists drop these items before any screen sees them.
            return RelayProviderPresentation(
                title: "Unsupported agent",
                assetName: nil,
                systemImage: "questionmark.circle",
                accent: AppTheme.textTertiary,
                permissionsTitle: nil,
                skillsTitle: "Skills"
            )
        }
    }

    /// Retained for existing callers/tests, but no longer aliases unrelated providers to
    /// the Codex or Claude artwork.
    var tabIconAssetName: String {
        relayPresentation.assetName ?? relayPresentation.systemImage
    }

    var activityTint: Color { relayPresentation.accent }

    var hasTaskPermissionControls: Bool { relayPresentation.permissionsTitle != nil }
}

enum RelayProviderBadgeStyle: Equatable {
    case plain
    case capsule
}

/// A provider's mark, drawn in the text colour. The glyph identifies the
/// provider; painting each one in its brand colour put teal and orange icons in
/// every list without saying anything the shape did not already say.
struct RelayProviderMark: View {
    let provider: CodexProvider
    var size: CGFloat = 15
    var tint: Color? = nil

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Group {
            if let assetName = provider.relayPresentation.assetName {
                Image(assetName)
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
            } else {
                Image(systemName: provider.relayPresentation.systemImage)
                    .resizable()
                    .scaledToFit()
            }
        }
        .foregroundStyle(tint ?? theme.foregroundMuted)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct RelayProviderBadge: View {
    let provider: CodexProvider
    var detail: String? = nil
    var style: RelayProviderBadgeStyle = .capsule
    var size: CGFloat = 10

    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            RelayProviderMark(provider: provider, size: max(12, size + 3))
            Text(label)
                .font(RelayTheme.uiFont(max(12, size + 2), weight: .medium))
                .foregroundStyle(theme.foregroundMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, style == .capsule ? 9 : 0)
        .padding(.vertical, style == .capsule ? 4 : 0)
        .background {
            if style == .capsule {
                Capsule().fill(theme.surface2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var label: String {
        let title = provider.relayPresentation.title
        guard var detail = detail?.trimmedNonEmpty else { return title }

        // Server labels sometimes already include the harness (for example
        // "Claude Code · Sonnet"). Keep the badge harness-first without repeating it.
        let aliases: [String]
        switch provider {
        case .claude:
            aliases = ["Claude Code", "Claude"]
        case .antigravity:
            aliases = ["Google Antigravity", "Antigravity", "agy"]
        case .codex, .kimi, .bedrock, .azure, .unsupported:
            aliases = [title]
        }
        for alias in aliases where detail.lowercased().hasPrefix(alias.lowercased()) {
            let suffix = String(detail.dropFirst(alias.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t·:-–—"))
            if !suffix.isEmpty { detail = suffix }
            break
        }
        return "\(title) · \(detail)"
    }
}

// StatusFeedViewModel — the Chats list's owner, snapshot seeding and
// merge-as-arrives refresh — lives in Views/RelayChatsFeedModel.swift.

private struct CodexStatusView: View {
    @ObservedObject var feedViewModel: StatusFeedViewModel
    @ObservedObject var identityStore: ClientIdentityStore
    @ObservedObject var nodeStore: RelayNodeStore
    @ObservedObject var powerModel: RelayMachinePowerModel
    let client: CodexClient
    let onOpenItem: (CodexThreadFeedItem) -> Void
    let onOpenNewSession: (String?) -> Void
    let onBrowseFiles: () -> Void
    @State private var searchText = ""
    @State private var providerFilter: CodexProvider?
    @State private var showingDiagnostics = false
    @State private var showingWorkspacePicker = false
    @State private var workspacePickerError: String?
    @State private var workspaces: [CodexWorkspace] = []
    @State private var isLoadingWorkspaces = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if powerModel.isDown {
                        // The saved list is still worth reading; the banner
                        // says why it is not moving and offers Start.
                        if !displayedItems.isEmpty || !displayedApprovals.isEmpty {
                            RelayMachineDownBanner(powerModel: powerModel, machineName: machineName)
                                .padding(.top, 4)
                        }
                    } else if powerModel.isWarmingUp && feedViewModel.errorMessage != nil {
                        connectingStatus
                    } else if let error = feedViewModel.errorMessage {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.statusError)
                            .padding(18)
                    }

                    // A refresh that fails with rows on screen keeps the rows;
                    // the only sign is this word.
                    if feedViewModel.isListStale && !powerModel.isDown {
                        staleListStatus
                    }

                    if !displayedApprovals.isEmpty {
                        sectionHeading("Needs your attention")
                        ForEach(displayedApprovals) { approval in
                            RelayApprovalCard(
                                approval: approval,
                                onOpen: { openApproval(approval) },
                                onDecision: { decision, answers in
                                    Task { await feedViewModel.decide(approval, decision, answers: answers) }
                                }
                            )
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
                        }
                    }

                    if displayedItems.isEmpty {
                        // Only when nothing is cached and the first answer is
                        // still pending; a refresh never swaps rows for this.
                        if powerModel.isDown {
                            if displayedApprovals.isEmpty {
                                RelayMachineDownView(
                                    powerModel: powerModel,
                                    machineName: machineName,
                                    purpose: "your chats"
                                )
                                .padding(.top, 96)
                            }
                        } else if feedViewModel.isAwaitingFirstList {
                            ProgressView("Loading chats…")
                                .frame(maxWidth: .infinity)
                                .padding(.top, 64)
                        } else if feedViewModel.errorMessage == nil {
                            emptyState
                        }
                    } else {
                        ForEach(RecentChatSection.allCases) { section in
                            let items = displayedItems.filter { section.contains($0) }
                            if !items.isEmpty {
                                sectionHeading(section.title)
                                ForEach(items) { item in
                                    Button {
                                        onOpenItem(item)
                                    } label: {
                                        RelayConversationRow(item: item)
                                            .padding(.horizontal, 18)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("relay-recent-chat-\(item.id)")
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 20)
            }
            .background(AppTheme.bgCanvas)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search chats and folders")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Agent", selection: $providerFilter) {
                            Text("All agents").tag(nil as CodexProvider?)
                            ForEach(availableProviders) { provider in
                                Text(provider.relayPresentation.title).tag(Optional(provider))
                            }
                        }
                        Divider()
                        Button {
                            showingDiagnostics = true
                        } label: {
                            Label("Diagnostics", systemImage: "stethoscope")
                        }
                    } label: {
                        Image(systemName: providerFilter == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .tint(AppTheme.textPrimary)
                    .accessibilityLabel(providerFilter.map { "Filter chats, \($0.relayPresentation.title)" } ?? "Filter chats, all agents")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingWorkspacePicker = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .tint(AppTheme.textPrimary)
                    .accessibilityLabel("New chat")
                    .accessibilityIdentifier("relay-new-chat")
                }
            }
            .refreshable {
                await feedViewModel.refresh()
            }
            .sheet(isPresented: $showingDiagnostics) {
                DiagnosticsView(identityStore: identityStore, nodeStore: nodeStore)
            }
            .sheet(isPresented: $showingWorkspacePicker) {
                SessionsWorkspacePickerSheet(
                    workspaces: workspaces,
                    isLoading: isLoadingWorkspaces,
                    errorMessage: workspacePickerError,
                    onSelect: { workspace in
                        showingWorkspacePicker = false
                        onOpenNewSession(workspace.id)
                    },
                    onBrowseFiles: {
                        showingWorkspacePicker = false
                        onBrowseFiles()
                    },
                    onRetry: {
                        Task { await loadWorkspacesForPicker() }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .onChange(of: showingWorkspacePicker) { _, isPresented in
                guard isPresented else { return }
                Task { await loadWorkspacesForPicker() }
            }
        }
        .preferredColorScheme(RelayThemeRuntime.palette.colorScheme)
    }

    private var machineName: String {
        nodeStore.pairedNode?.nodeName ?? RelayMachineLabel.fallback
    }

    /// Just started: relayd is still coming up behind EC2's "running", so the
    /// first refused polls are expected and not worth a line of red.
    private var connectingStatus: some View {
        HStack(spacing: 10) {
            RelayCapsLabel(text: "Connecting to \(RelayMachineLabel.inSentence(machineName))", color: AppTheme.textTertiary)
                .lineLimit(1)
            ProgressView()
                .controlSize(.small)
                .tint(AppTheme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .accessibilityIdentifier("relay-chats-connecting")
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13).weight(.medium))
            .foregroundStyle(AppTheme.textPrimary.opacity(0.65))
            .padding(.horizontal, 18)
            .padding(.top, 20)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    /// Typographic, never a dot (Editorial Ember rule 5): the warning word, then
    /// how old the rows on screen are.
    private var staleListStatus: some View {
        HStack(spacing: 8) {
            RelayCapsLabel(text: "Not updated", color: AppTheme.statusWarn)
            if let asOf = feedViewModel.staleListAsOf {
                RelayCapsLabel(text: staleStamp(asOf))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("relay-chats-not-updated")
    }

    private func staleStamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(searchText.isEmpty && providerFilter == nil ? "A place to pick up your work" : "No chats found")
                .font(.title3.weight(.medium))
                .foregroundStyle(AppTheme.textPrimary)
            Text(searchText.isEmpty && providerFilter == nil ? "Start a chat in one of your folders. Your conversations will appear here." : "Try a different title, folder, or agent.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.textPrimary.opacity(0.7))
                .multilineTextAlignment(.center)
            if searchText.isEmpty {
                Button("New chat") { showingWorkspacePicker = true }
                    .buttonStyle(RelayOutlineButtonStyle())
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 72)
    }

    @MainActor
    private func loadWorkspacesForPicker() async {
        // Listing folders would start the machine and keep the sheet spinning
        // until it is up; Start is one tap on the screen behind it.
        if powerModel.isDown {
            workspaces = []
            workspacePickerError = powerModel.status == .starting
                ? "\(machineName) is starting. Its folders appear once it is up."
                : "\(machineName) is off. Start it from Chats, then pick a folder."
            return
        }
        isLoadingWorkspaces = true
        workspacePickerError = nil
        defer { isLoadingWorkspaces = false }
        do {
            workspaces = try await client.fetchCodexWorkspaces()
        } catch {
            workspacePickerError = error.localizedDescription
            workspaces = []
        }
    }

    private var displayedItems: [CodexThreadFeedItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return feedViewModel.feedItems.filter { item in
            (providerFilter == nil || item.provider == providerFilter) &&
            (query.isEmpty || [item.title, item.workspaceLabel, item.provider.relayPresentation.title]
                .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    // Pending decisions stay visible even when searching conversation titles.
    private var displayedApprovals: [CodexApproval] {
        guard let providerFilter else { return feedViewModel.approvals }
        return feedViewModel.approvals.filter { $0.provider == providerFilter }
    }

    private var availableProviders: [CodexProvider] {
        let providers = Set(feedViewModel.feedItems.map(\.provider) + feedViewModel.approvals.map(\.provider))
        return CodexProvider.allCases.filter(providers.contains)
    }

    private func openApproval(_ approval: CodexApproval) {
        guard let item = feedViewModel.feedItems.first(where: { $0.jobID == approval.jobId }) else { return }
        onOpenItem(item)
    }
}

/// Local presentation grouping; the server's thread order and status semantics stay intact.
private enum RecentChatSection: String, CaseIterable, Identifiable {
    case active, today, yesterday, week, earlier
    var id: String { rawValue }
    var title: String {
        switch self {
        case .active: return "In progress"
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .week: return "Previous 7 days"
        case .earlier: return "Earlier"
        }
    }

    func contains(_ item: CodexThreadFeedItem) -> Bool {
        if item.isActive { return self == .active }
        guard let date = item.updatedAt else { return self == .earlier }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return self == .today }
        if calendar.isDateInYesterday(date) { return self == .yesterday }
        let weekStart = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: Date())) ?? .distantPast
        return self == (date >= weekStart ? .week : .earlier)
    }
}

/// Groups registered workspaces by parent folder so the new-chat picker reads as a
/// tree instead of a flat list of duplicated names and absolute paths.
enum RelayFolderPickerLayout {
    struct Group: Identifiable, Equatable {
        let title: String
        let folders: [Item]
        var id: String { title }
        var showsHeading: Bool { folders.count > 1 }
    }

    struct Item: Identifiable, Equatable {
        let workspace: CodexWorkspace
        let title: String
        let isNested: Bool
        var id: String { workspace.id }
    }

    static func groups(from workspaces: [CodexWorkspace]) -> [Group] {
        let roots = workspaces
            .filter { nearestParent(of: $0, in: workspaces) == nil }
            .sorted { displayTitle(for: $0, nested: false).localizedCaseInsensitiveCompare(displayTitle(for: $1, nested: false)) == .orderedAscending }
        return roots.map { root in
            let descendants = workspaces
                .filter { isDescendant($0, of: root) }
                .sorted { displayTitle(for: $0, nested: true).localizedCaseInsensitiveCompare(displayTitle(for: $1, nested: true)) == .orderedAscending }
            var folders = [Item(workspace: root, title: displayTitle(for: root, nested: false), isNested: false)]
            folders.append(contentsOf: descendants.map {
                Item(workspace: $0, title: displayTitle(for: $0, nested: true), isNested: true)
            })
            return Group(title: displayTitle(for: root, nested: false), folders: folders)
        }
    }

    private static func isDescendant(_ workspace: CodexWorkspace, of root: CodexWorkspace) -> Bool {
        guard workspace.id != root.id,
              let rootPath = normalizedPath(root),
              let childPath = normalizedPath(workspace)
        else { return false }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return childPath.hasPrefix(prefix)
    }

    private static func nearestParent(of workspace: CodexWorkspace, in workspaces: [CodexWorkspace]) -> CodexWorkspace? {
        guard let childPath = normalizedPath(workspace) else { return nil }
        return workspaces
            .compactMap { candidate -> (CodexWorkspace, Int)? in
                guard candidate.id != workspace.id, let parentPath = normalizedPath(candidate) else { return nil }
                let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
                guard childPath.hasPrefix(prefix) else { return nil }
                return (candidate, parentPath.count)
            }
            .max { $0.1 < $1.1 }?
            .0
    }

    private static func displayTitle(for workspace: CodexWorkspace, nested: Bool) -> String {
        if nested, let path = normalizedPath(workspace) {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if let name = workspace.name.trimmedNonEmpty {
            if nested {
                return name.split(separator: "/").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? name
            }
            return name
        }
        if let path = normalizedPath(workspace) {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return workspace.id
    }

    private static func normalizedPath(_ workspace: CodexWorkspace) -> String? {
        guard var path = workspace.path?.trimmedNonEmpty else { return nil }
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}

private struct SessionsWorkspacePickerSheet: View {
    let workspaces: [CodexWorkspace]
    let isLoading: Bool
    let errorMessage: String?
    let onSelect: (CodexWorkspace) -> Void
    let onBrowseFiles: () -> Void
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.relayTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            RelaySheetHeader(
                "Choose a folder",
                subtitle: "Start a new chat",
                onClose: { dismiss() }
            )

            Group {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView().tint(theme.accent)
                        Text("Loading folders…")
                            .font(RelayTheme.uiFont(14))
                            .foregroundStyle(theme.foregroundMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(errorMessage)
                            .font(RelayTheme.uiFont(14.5))
                            .foregroundStyle(theme.foregroundMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        RelayButton("Try again", variant: .secondary, isFullWidth: true, action: onRetry)
                        RelayButton("Browse files instead", variant: .primary, isFullWidth: true, action: onBrowseFiles)
                    }
                    .padding(20)
                } else if workspaces.isEmpty {
                    VStack(spacing: 16) {
                        RelayEmptyStateView(
                            "No folders available",
                            detail: "Browse your machine to open a directory.",
                            systemImage: "folder"
                        )
                        RelayButton("Browse files instead", variant: .primary, isFullWidth: true, action: onBrowseFiles)
                            .padding(.horizontal, 20)
                    }
                } else {
                    folderList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .relaySheetChrome(detents: [.medium, .large])
    }

    private var groupedFolders: [RelayFolderPickerLayout.Group] {
        RelayFolderPickerLayout.groups(from: workspaces)
    }

    private var folderList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(groupedFolders) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        if group.showsHeading {
                            Text(group.title)
                                .font(RelayTheme.sectionFont)
                                .foregroundStyle(theme.foregroundMuted)
                                .padding(.horizontal, 8)
                                .accessibilityAddTraits(.isHeader)
                        }

                        RelaySettingsCard {
                            ForEach(Array(group.folders.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 {
                                    RelaySettingsDivider().padding(.leading, item.isNested ? 68 : 56)
                                }
                                Button {
                                    onSelect(item.workspace)
                                } label: {
                                    HStack(spacing: 14) {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 18, weight: .regular))
                                            .foregroundStyle(theme.accent.opacity(0.88))
                                            .frame(width: 24)
                                        Text(item.title)
                                            .font(RelayTheme.uiFont(16, weight: .medium))
                                            .foregroundStyle(theme.foreground)
                                            .lineLimit(2)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(theme.foregroundExtraMuted)
                                    }
                                    .padding(.leading, item.isNested ? 32 : 16)
                                    .padding(.trailing, 16)
                                    .frame(minHeight: 54)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                                .accessibilityLabel(item.workspace.path ?? item.title)
                            }
                        }
                    }
                }

                RelayButton("Browse files instead", variant: .secondary, systemImage: "folder", isFullWidth: true, action: onBrowseFiles)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 28)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

// RelayApprovalCard moved to Views/RelayApprovalCard.swift — the chat transcript
// renders the same card, and two copies would drift.

private extension CodexThreadFeedItem {
    var provider: CodexProvider {
        switch source {
        case .thread(let thread):
            return thread.provider
        case .pendingJob(let job):
            return job.provider
        }
    }
}

/// Shared native row for recent chats and the folder-scoped Threads sheet.
struct RelayConversationRow: View {
    let item: CodexThreadFeedItem
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(CodexInlineMarkdown.title(item.title))
                    .font(.system(size: 16).weight(.medium))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize, let updatedAt = item.updatedAt {
                    Text(activityStamp(updatedAt))
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.textPrimary.opacity(0.6))
                        .fixedSize()
                }
            }
            HStack(spacing: 8) {
                providerTag
                if let attentionLabel = item.activityLabel { statusLabel(attentionLabel) }
                Text(item.workspaceLabel)
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.textPrimary.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var providerTag: some View {
        HStack(spacing: 5) {
            RelayProviderMark(provider: item.provider, size: 12)
            Text(item.provider.relayPresentation.title)
                .font(.system(size: 12).weight(.medium))
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.provider.relayPresentation.title)
    }

    private func activityStamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func statusLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12).weight(.medium))
            .foregroundStyle(item.status == .failed || item.status == .timeout ? AppTheme.statusError : AppTheme.accentBright)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// Compatibility names for the screens written before the theme system.
///
/// Every token resolves against the active `RelayThemePalette`, so those screens
/// draw in the same colours as the rest of the app whichever theme is selected —
/// they used to carry a fixed warm palette of their own, which is why some
/// screens looked like a different product. New code reads
/// `@Environment(\.relayTheme)` directly.
enum AppTheme {
    private static var palette: RelayThemePalette { RelayThemeRuntime.palette }

    // Canvas
    static var canvasTop: Color { palette.surface0 }
    static var canvasBottom: Color { palette.surface0 }
    /// Solid raised surface for sheets and fills.
    static var bgCanvas: Color { palette.surface1 }
    static var canvasGradient: Color { palette.surface0 }

    // Ink
    static var textPrimary: Color { palette.foreground }
    static var textSecondary: Color { palette.foregroundMuted }
    static var textTertiary: Color { palette.foregroundExtraMuted }
    static var textFaint: Color { palette.foregroundExtraMuted.opacity(0.6) }

    // Structure
    static var hairline: Color { palette.border }
    static var hairlineStrong: Color { palette.borderAccent }

    // Accent — the primary action only.
    static var accent: Color { palette.accent }
    static var accentBright: Color { palette.accentBright }
    static var accentDeep: Color { palette.accent }
    static var onEmber: Color { palette.accentForeground }
    static var accentGradient: Color { palette.accent }
    static var userBubbleGradient: Color { palette.accent }

    // Status text colours (words, not shapes).
    static var statusWarn: Color { palette.statusWarning }
    static var statusError: Color { palette.statusDanger }

    // Depth
    static var shadowColor: Color { Color.black.opacity(palette.isDark ? 0.35 : 0.10) }
    static var emberShadow: Color { Color.black.opacity(palette.isDark ? 0.25 : 0.08) }

    static func uiFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        RelayTheme.uiFont(size, weight: weight)
    }

    static func monoFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        RelayTheme.monoFont(size, weight: weight)
    }

    /// Editorial New York serif for welcoming headlines and display titles.
    static func serifFont(size: CGFloat, weight: Font.Weight = .medium) -> Font {
        RelayTheme.editorialSerif(size, weight: weight)
    }
}

/// Quiet info control. Explainer copy lives here, not as a footnote on the page
/// (Editorial Ember rule 6: copy earns its place).
struct RelayInfoButton: View {
    let title: String
    let message: String
    @State private var showing = false
    @Environment(\.relayTheme) private var theme

    var body: some View {
        Button {
            showing = true
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(theme.foregroundExtraMuted)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About \(title)")
        .accessibilityHint("Shows more information")
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(RelayTheme.editorialSerif(20, weight: .medium))
                    .foregroundStyle(theme.foreground)
                Text(message)
                    .font(RelayTheme.uiFont(14.5, weight: .regular))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(width: 300, alignment: .leading)
            .background(theme.surface1)
            .presentationCompactAdaptation(.popover)
            .preferredColorScheme(theme.colorScheme)
        }
    }
}

/// Recoverable feedback stays beside the content it describes, without a card
/// or alert border. Long copy and larger text can put the action on its own line.
struct RelayInlineNotice: View {
    let text: String
    var actionTitle: String? = nil
    var isWorking = false
    var action: (() -> Void)? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                message
                if action != nil { actionButton.fixedSize() }
            }
            VStack(alignment: .leading, spacing: 0) {
                message
                if action != nil { actionButton.padding(.leading, 24) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var message: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.circle")
                .font(AppTheme.uiFont(size: 14))
                .foregroundStyle(AppTheme.statusError)
                .accessibilityHidden(true)
            Text(text)
                .font(AppTheme.uiFont(size: 14))
                .foregroundStyle(AppTheme.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var actionButton: some View {
        Button(actionTitle ?? "Retry") { action?() }
            .font(AppTheme.uiFont(size: 14, weight: .medium))
            .foregroundStyle(AppTheme.accent)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .disabled(isWorking)
    }
}

/// Form section title plus an optional trailing info control.
struct RelayFormHeader: View {
    let title: String
    var infoTitle: String? = nil
    var info: String? = nil

    init(_ title: String, infoTitle: String? = nil, info: String? = nil) {
        self.title = title
        self.infoTitle = infoTitle
        self.info = info
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            if let info, !info.isEmpty {
                RelayInfoButton(title: infoTitle ?? title, message: info)
            }
        }
        .textCase(nil)
    }
}

/// Quiet sentence-case labels shared by status, bylines and section headings.
struct RelayCapsLabel: View {
    let text: String
    var color: Color = AppTheme.textTertiary
    var size: CGFloat = 10

    var body: some View {
        Text(text)
            .font(AppTheme.uiFont(size: max(size, 12), weight: .medium))
            .foregroundStyle(color)
    }
}

/// Primary action: full-chroma ember pill, one per screen at most.
/// Disabled state desaturates to cream — never dimmed ember (spec rule 3).
struct RelayPrimaryButtonStyle: ButtonStyle {
    var isEnabled = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTheme.uiFont(size: 16, weight: .semibold))
            .foregroundStyle(isEnabled ? AppTheme.onEmber : AppTheme.textTertiary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                isEnabled
                    ? AnyShapeStyle(AppTheme.accentGradient)
                    : AnyShapeStyle(AppTheme.textPrimary.opacity(0.04)),
                in: Capsule()
            )
            .overlay {
                if !isEnabled {
                    Capsule().stroke(AppTheme.hairline, lineWidth: 1)
                }
            }
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// Secondary action: a soft neutral pill, with the same readable type as chat.
struct RelayOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppTheme.uiFont(size: 15, weight: .medium))
            .foregroundStyle(AppTheme.textPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(AppTheme.textPrimary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}

enum AppConfiguration {
#if targetEnvironment(simulator)
    static let codexBaseURL = configuredURL(
        supportValue: supportConfig?.codexBaseURL,
        infoKey: "POCVaultCodexBaseURL",
        fallback: "http://127.0.0.1:8787"
    )
    static let authBaseURL = configuredURL(
        supportValue: supportConfig?.authBaseURL,
        infoKey: "RelayAuthBaseURL",
        fallback: "http://127.0.0.1:8790"
    )
    static let runtimeMode = "Simulator Preview"
#else
    /// A node URL is per-user — the owner's own machine, paired to this phone —
    /// so there is no correct global default and this fallback deliberately
    /// resolves to nothing. `.invalid` is reserved by RFC 2606 and is
    /// guaranteed never to resolve, so an unconfigured build fails at DNS,
    /// immediately and legibly.
    ///
    /// It used to fall back to `https://codex.pocs.conformal.live`, which is a
    /// *different, older* deployment — still live, still serving 200 on
    /// /healthz with a valid certificate as of 2026-08-13. That is worse than a
    /// dead host: an unconfigured build did not fail, it quietly talked to
    /// someone else's server. `hasConfiguredPersonalInstall` is the predicate
    /// that decides whether there is a machine at all, and it reads only
    /// `supportConfig` — never this fallback — so nothing downstream should
    /// reach this URL in the first place.
    static let codexBaseURL = configuredURL(
        supportValue: supportConfig?.codexBaseURL,
        infoKey: "POCVaultCodexBaseURL",
        fallback: "https://unconfigured.invalid"
    )
    // The control plane that owns accounts, node records, handoff and push.
    // Nothing on the critical path goes through it: a paired machine serves
    // files, chat and terminals whether or not this host is reachable.
    static let authBaseURL = configuredURL(
        supportValue: supportConfig?.authBaseURL,
        infoKey: "RelayAuthBaseURL",
        fallback: "https://relay.ai-rocket-experiments.com"
    )
    static let runtimeMode = "Relay Cloud"
#endif

    /// Watch dictation streams to Relay's own STT service, never to the speech
    /// provider directly: the provider key lives on that server and must not ship
    /// inside the app. iPhone dictation does not use it; it runs on the device
    /// (`RelaySpeechTranscriber`). Declared outside the build branches because
    /// the simulator and a device build both talk to the same hosted endpoint.
    static let sttStreamURL = configuredURL(
        supportValue: supportConfig?.sttStreamURL,
        infoKey: "RelaySTTStreamURL",
        fallback: "wss://relay.ai-rocket-experiments.com/v1/stt/stream"
    )

    /// Gates the shared STT service the watch relays through. Empty in a build
    /// nobody configured, which makes watch dictation report it is unconfigured.
    static let sttSharedSecret = configuredSecret(
        supportValue: supportConfig?.sttSharedSecret,
        infoKey: "RelaySTTSharedSecret"
    )

    /// True only when someone deliberately pointed this install at a personal
    /// machine, via `support/vault-config.json`.
    ///
    /// `codexBaseURL` always resolves to something, because the build setting
    /// is its last resort — so "we have a base URL" has never meant "we have a
    /// machine". A phone that unpairs reverts to that build default and the app
    /// then talks to whatever host happens to be baked in, reporting its
    /// failures as if the user's own machine were broken. It surfaced as
    /// `The server "codex.pocs.conformal.live" did not accept the certificate`
    /// against a host that had been decommissioned.
    ///
    /// Declared OUTSIDE the build branches, not inside `#else`: it reads only
    /// `supportConfig`, which both branches share, and `RelayNodeStore.hasMachine`
    /// references it unconditionally. Defined in one branch only, it compiled
    /// for the device and broke every simulator build — which is also the
    /// build the handoff states get exercised from.
    static let hasConfiguredPersonalInstall: Bool = {
        if (supportConfig?.codexBaseURL?.trimmedNonEmpty) != nil { return true }
        return isSimulatorFixtureRun
    }()

    /// True only when `ios/launch-simulator.sh` is driving this run: it exports
    /// `SIMCTL_CHILD_RELAY_SIM_FIXTURE=1`, which reaches the app as
    /// `RELAY_SIM_FIXTURE`, and it builds against the local fixture server. That
    /// run genuinely has a machine, so it belongs in
    /// `hasConfiguredPersonalInstall` rather than as a short-circuit inside
    /// `RelayNodeStore.hasMachine`.
    ///
    /// Both guards are load-bearing. The `#if` means no device build can be
    /// talked into claiming a machine by an environment variable. The env check
    /// means `xcodebuild test` — also a simulator build, and it sets none of
    /// these — sees the truth. The previous blanket
    /// `#if targetEnvironment(simulator) → true` made `hasMachine`
    /// unconditionally true wherever the tests run, so
    /// every machine-routing assertion asserted something that could not hold,
    /// and the build failed on Apple's side.
    ///
    /// Deliberately NOT derived from the Info.plist base URL. That value comes
    /// from a build setting, and a build setting always has *some* value, so
    /// "the plist has a URL" would be true of every build and mean nothing.
    /// `POC_VAULT_CODEX_BASE_URL` is now checked in empty for exactly this
    /// reason — it used to default to `https://codex.pocs.conformal.live`, an
    /// older deployment that is still live and still serving, so an
    /// unconfigured build reached a stranger's server rather than failing.
    static let isSimulatorFixtureRun: Bool = {
#if targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["RELAY_SIM_FIXTURE"] == "1"
#else
        false
#endif
    }()

    private static let supportConfig: SupportConfig? = {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let configURL = documentsURL.appendingPathComponent("support/vault-config.json")
        guard let data = try? Data(contentsOf: configURL) else {
            return nil
        }
        return try? JSONDecoder().decode(SupportConfig.self, from: data)
    }()

    private static func configuredURL(supportValue: String?, infoKey: String, fallback: String) -> URL {
        let infoValue = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String
        return resolveConfiguredURL(candidates: [supportValue, infoValue], fallback: fallback)
    }

    /// Picks the first genuinely configured candidate URL, else the in-code fallback.
    /// Internal (not private) so unit tests can exercise the resolution directly.
    static func resolveConfiguredURL(candidates: [String?], fallback: String) -> URL {
        let value = candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: isConfiguredURLValue) ?? fallback
        return URL(string: value) ?? URL(string: fallback)!
    }

    /// A candidate counts as configured only when the build actually injected a URL.
    /// Unset builds leak two placeholder shapes into Info.plist: the raw `$(VAR)` token
    /// (build setting undefined) and the checked-in `*.example.com` default (setting
    /// defined but never overridden). Both must lose to the in-code fallback — on the
    /// simulator that fallback is the local fixture, and letting the example.com
    /// placeholder win points a default xcodebuild install at a dead host. Real device
    /// builds keep working: the owner-injected live URL is neither shape and still wins.
    static func isConfiguredURLValue(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains("$(") else { return false }
        if let host = URL(string: value)?.host?.lowercased(),
           host == "example.com" || host.hasSuffix(".example.com") {
            return false
        }
        return true
    }

    /// Same placeholder discipline as `configuredURL`, minus the URL parsing: an
    /// unset build setting reaches Info.plist as the literal `$(VAR)` token, and
    /// treating that as a real secret would ship a control that fails on every tap.
    private static func configuredSecret(supportValue: String?, infoKey: String) -> String {
        let infoValue = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String
        return [supportValue, infoValue]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !$0.contains("$(") } ?? ""
    }

    private struct SupportConfig: Decodable {
        let codexBaseURL: String?
        let authBaseURL: String?
        let sttStreamURL: String?
        let sttSharedSecret: String?
    }
}
