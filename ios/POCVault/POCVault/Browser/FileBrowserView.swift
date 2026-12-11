import SwiftUI
import UIKit

private enum FileBrowserSection: String, CaseIterable, Hashable {
    case files
    case chats

    var title: String { self == .files ? "Files" : "Chats" }
    var systemImage: String { self == .files ? "doc.on.doc" : "bubble.left.and.bubble.right" }
}

private struct FileBrowserBreadcrumb: Identifiable {
    let id: String
    let label: String
    let path: String?
}

/// A phone-sized code explorer. Files stay in front while drilling through folders;
/// the folder's conversations remain one compact tab away instead of taking over each
/// newly pushed screen.
struct FileBrowserView: View {
    @StateObject private var viewModel: FileBrowserViewModel
    private let isRoot: Bool
    private let machineLabel: String?
    private let onOpenFolder: (String) -> Void
    private let onNavigateToFolder: (String?) -> Void
    private let onOpenFile: (CodexWorkspaceDirectoryEntry) -> Void
    private let onOpenChat: (_ folderPath: String?, _ workspaceID: String?) -> Void
    private let onOpenConversation: (CodexThreadFeedItem) -> Void
    private let onOpenTerminal: (_ workspaceID: String, _ workspaceName: String) -> Void
    private let onOpenDiagnostics: (() -> Void)?

    @State private var showingCreateFolder = false
    @State private var newFolderName = ""
    @State private var selectedSection = FileBrowserSection.files
    @FocusState private var filterIsFocused: Bool
    @AppStorage("relay.fileBrowser.showsHiddenFolders") private var showsHiddenFolders = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.relayTheme) private var theme

    init(
        client: CodexClient,
        folderPath: String?,
        isRoot: Bool,
        machineLabel: String? = nil,
        onOpenFolder: @escaping (String) -> Void,
        onNavigateToFolder: @escaping (String?) -> Void,
        onOpenFile: @escaping (CodexWorkspaceDirectoryEntry) -> Void,
        onOpenChat: @escaping (_ folderPath: String?, _ workspaceID: String?) -> Void,
        onOpenConversation: @escaping (CodexThreadFeedItem) -> Void,
        onOpenTerminal: @escaping (_ workspaceID: String, _ workspaceName: String) -> Void,
        onOpenDiagnostics: (() -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: FileBrowserViewModel(client: client, path: folderPath))
        self.isRoot = isRoot
        self.machineLabel = machineLabel
        self.onOpenFolder = onOpenFolder
        self.onNavigateToFolder = onNavigateToFolder
        self.onOpenFile = onOpenFile
        self.onOpenChat = onOpenChat
        self.onOpenConversation = onOpenConversation
        self.onOpenTerminal = onOpenTerminal
        self.onOpenDiagnostics = onOpenDiagnostics
    }

    var body: some View {
        ZStack {
            theme.surface0.ignoresSafeArea()
            VStack(spacing: 0) {
                explorerControls
                if activeSection == .chats {
                    conversationList
                } else {
                    listContent
                }
            }
        }
        .navigationTitle(isRoot ? "Folders" : viewModel.folderName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .toolbarBackground(theme.surface0, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .refreshable {
            await viewModel.refresh(includingConversations: activeSection == .chats)
        }
        .task { await viewModel.loadIfNeeded() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await viewModel.watchGitStatus()
        }
        .task(id: activeSection) {
            viewModel.isListingVisible = activeSection == .files
            guard activeSection == .chats else { return }
            while !Task.isCancelled {
                await viewModel.refreshConversations()
                try? await Task.sleep(for: FileBrowserViewModel.conversationPollInterval)
            }
        }
        .onChange(of: selectedSection) { _, _ in
            viewModel.searchText = ""
            filterIsFocused = false
        }
        .alert("New folder", isPresented: $showingCreateFolder) {
            TextField("folder-name", text: $newFolderName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Create") {
                let name = newFolderName
                newFolderName = ""
                Task { await viewModel.createFolder(named: name) }
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        } message: {
            Text("Create a folder inside \(viewModel.folderName).")
        }
    }

    private var activeSection: FileBrowserSection { isRoot ? .files : selectedSection }

    // MARK: - Explorer controls

    private var explorerControls: some View {
        VStack(spacing: 0) {
            contextBar
            if !isRoot { sectionSwitcher }
            filterField
        }
        .background(theme.surface0)
    }

    /// Unified single-row folder context strip: ancestor breadcrumb + inline git
    /// branch/diff summary + folder actions menu (replaces stacked multi-bar chrome).
    private var contextBar: some View {
        let current = breadcrumbs.last
        let ancestors = Array(breadcrumbs.dropLast())
        let locationLabel = current?.label.trimmedNonEmpty ?? "Workspaces"
        let pillLabel = HStack(spacing: 6) {
            Image(systemName: ancestors.isEmpty ? "folder.fill" : "arrow.turn.left.up")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(ancestors.isEmpty ? theme.accent : theme.foregroundMuted)
                .fixedSize()
            if let parent = ancestors.last {
                Text(parent.label.isEmpty ? "Workspaces" : parent.label)
                    .font(RelayTheme.uiFont(14, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .fixedSize()
            } else {
                Text(locationLabel)
                    .font(RelayTheme.uiFont(14, weight: .medium))
                    .foregroundStyle(theme.foregroundMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(theme.surface1, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.border.opacity(0.65), lineWidth: 0.5)
        }
        .frame(minHeight: RelayHitTarget.minimum)
        .contentShape(Rectangle())

        return HStack(spacing: 8) {
            if ancestors.isEmpty {
                pillLabel
                    .accessibilityLabel("Location: \(locationLabel)")
            } else {
                Menu {
                    ForEach(ancestors.reversed()) { crumb in
                        Button { onNavigateToFolder(crumb.path) } label: {
                            Label(crumb.label.isEmpty ? "Workspaces" : crumb.label, systemImage: "folder")
                        }
                    }
                } label: {
                    pillLabel
                }
                .accessibilityLabel("Location: \(locationLabel)")
            }

            if !isRoot, let branch = viewModel.gitStatus?.branchLabel {
                let added = viewModel.gitStatus?.added ?? 0
                let deleted = viewModel.gitStatus?.deleted ?? 0
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.accent)
                        .fixedSize()
                    Text(branch)
                        .font(RelayTheme.monoFont(12.5, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                    if added > 0 || deleted > 0 {
                        RelayDiffStatView(additions: added, deletions: deleted)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(theme.surface1, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.border.opacity(0.65), lineWidth: 0.5)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("relay-git-status")
                .accessibilityLabel(gitStatusAccessibilityLabel(branch: branch, added: added, deleted: deleted))
            }

            Spacer(minLength: 0)

            folderOptionsMenu
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 48)
    }

    private func gitStatusAccessibilityLabel(branch: String, added: Int, deleted: Int) -> String {
        var parts = ["Branch \(branch)"]
        if added > 0 { parts.append("\(added) lines added") }
        if deleted > 0 { parts.append("\(deleted) lines removed") }
        return parts.joined(separator: ", ")
    }

    private var sectionSwitcher: some View {
        RelaySegmentedControl(
            segments: FileBrowserSection.allCases.map { section in
                .init(
                    section,
                    section.title,
                    badge: itemCount(for: section).map(String.init),
                    accessibilityIdentifier: section == .files ? "relay-folder-files" : "relay-folder-chats"
                )
            },
            selection: selectedSection,
            height: 38,
            style: .pill
        ) { section in
            selectedSection = section
        }
        .sensoryFeedback(.selection, trigger: selectedSection)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var filterField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(filterIsFocused ? theme.accent : theme.foregroundMuted)
            TextField(
                "",
                text: $viewModel.searchText,
                prompt: Text(filterPrompt).foregroundStyle(theme.foregroundExtraMuted)
            )
                .font(RelayTheme.uiFont(15.5, weight: .regular))
                .foregroundStyle(theme.foreground)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($filterIsFocused)
                .submitLabel(.done)
                .onSubmit { filterIsFocused = false }
            if !viewModel.searchText.isEmpty {
                Button { viewModel.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(theme.foregroundExtraMuted)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, viewModel.searchText.isEmpty ? 14 : 6)
        .frame(height: 42)
        .background(theme.surface1, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(filterIsFocused ? theme.accent.opacity(0.45) : theme.border.opacity(0.65), lineWidth: 0.65)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var filterPrompt: String {
        activeSection == .chats ? "Search this folder’s chats" : "Filter this folder"
    }

    private var displayedEntries: [CodexWorkspaceDirectoryEntry] {
        viewModel.displayedEntries(showingHiddenFolders: showsHiddenFolders)
    }

    private var hiddenFoldersCountLabel: String {
        let count = viewModel.hiddenFolderCount
        return count == 1 ? "1 hidden folder" : "\(count) hidden folders"
    }

    private func itemCount(for section: FileBrowserSection) -> Int? {
        switch section {
        case .files:
            return viewModel.listing == nil ? nil : displayedEntries.count
        case .chats:
            return viewModel.conversationCount
        }
    }

    private var breadcrumbs: [FileBrowserBreadcrumb] {
        var result = [FileBrowserBreadcrumb(id: "browser-root", label: isRoot ? "Workspaces" : "", path: nil)]
        guard !isRoot else { return result }
        if let listing = viewModel.listing,
           let relativePath = listing.relativePath?.trimmedNonEmpty {
            var accumulatedPath = listing.rootPath
            for segment in relativePath.split(separator: "/").map(String.init) {
                accumulatedPath = URL(fileURLWithPath: accumulatedPath).appendingPathComponent(segment).path
                result.append(FileBrowserBreadcrumb(id: accumulatedPath, label: segment, path: accumulatedPath))
            }
        } else if let path = viewModel.path {
            result.append(FileBrowserBreadcrumb(id: path, label: viewModel.folderName, path: path))
        }
        return result
    }

    // MARK: - Chats

    private var conversationList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                // An error sits above whatever this folder last showed; it never
                // replaces a list that already loaded.
                if let error = conversationListError {
                    FileBrowserErrorBanner(text: error)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                    Button("Try again") {
                        Task {
                            await viewModel.loadIfNeeded()
                            await viewModel.refreshConversations()
                        }
                    }
                    .font(RelayTheme.uiFont(14, weight: .semibold))
                    .foregroundStyle(theme.statusDanger)
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                }
                if viewModel.showsConversationSpinner {
                    ProgressView("Loading chats…")
                        .tint(theme.accent)
                        .foregroundStyle(theme.foregroundMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 64)
                } else if viewModel.hasLoadedConversations {
                    if !filteredConversations.isEmpty {
                        RelaySettingsCard {
                            ForEach(Array(filteredConversations.enumerated()), id: \.element.id) { index, item in
                                if index > 0 {
                                    RelaySettingsDivider().padding(.leading, 16)
                                }
                                Button { onOpenConversation(item) } label: {
                                    RelayConversationRow(item: item).padding(.horizontal, 16)
                                }
                                .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    } else if conversationListError == nil {
                        conversationEmptyState
                    }
                }
            }
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var conversationListError: String? {
        viewModel.conversationError ?? viewModel.errorMessage
    }

    private var conversationEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: viewModel.searchText.isEmpty ? "bubble.left" : "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(theme.foregroundExtraMuted)
            Text(viewModel.searchText.isEmpty ? "No chats in this folder" : "No matching chats")
                .font(RelayTheme.editorialSerif(21, weight: .medium))
                .foregroundStyle(theme.foreground)
            if viewModel.searchText.isEmpty {
                RelayButton("Start a chat", variant: .secondary, size: .sm) {
                    onOpenChat(viewModel.path, viewModel.workspace?.id)
                }
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 58)
    }

    private var filteredConversations: [CodexThreadFeedItem] {
        guard let query = viewModel.searchText.trimmedNonEmpty else { return viewModel.conversations }
        return viewModel.conversations.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    // MARK: - Files

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let error = viewModel.errorMessage {
                    FileBrowserErrorBanner(text: error, actionTitle: "Retry") {
                        Task { await viewModel.refresh(includingConversations: false) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                }
                if displayedEntries.isEmpty {
                    if viewModel.showsListingSpinner {
                        ProgressView().tint(theme.accent).padding(.top, 64)
                    } else if viewModel.errorMessage == nil {
                        emptyState
                    }
                } else {
                    RelaySettingsCard {
                        ForEach(Array(displayedEntries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 {
                                RelaySettingsDivider().padding(.leading, 56)
                            }
                            entryRow(entry)
                        }
                        if showsHiddenFoldersFooter {
                            RelaySettingsDivider()
                            hiddenFoldersRow
                        }
                    }
                    .padding(.horizontal, 16)
                }
                if viewModel.showsTruncationBanner { truncationRow }
            }
            .padding(.top, 4)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func entryRow(_ entry: CodexWorkspaceDirectoryEntry) -> some View {
        Button { open(entry) } label: { FileBrowserRow(entry: entry) }
            .buttonStyle(RelayRowPressButtonStyle(highlight: theme.interactionHighlight))
            .contextMenu { contextMenuItems(for: entry) }
    }

    private func open(_ entry: CodexWorkspaceDirectoryEntry) {
        if entry.isDirectory {
            UISelectionFeedbackGenerator().selectionChanged()
            onOpenFolder(entry.path)
            return
        }
        guard !entry.readDenied else { return }
        onOpenFile(entry)
    }

    @ViewBuilder
    private func contextMenuItems(for entry: CodexWorkspaceDirectoryEntry) -> some View {
        if entry.isDirectory {
            Button {
                // A described dynamic id is not necessarily registered. The folder path
                // lets the chat register it safely on first use.
                onOpenChat(entry.path, entry.isRegistered ? entry.workspaceId : nil)
            } label: {
                Label("New chat in folder", systemImage: "square.and.pencil")
            }
        } else if !entry.readDenied {
            Button { onOpenFile(entry) } label: { Label("View", systemImage: "eye") }
        }
        Button { UIPasteboard.general.string = entry.path } label: {
            Label("Copy path", systemImage: "doc.on.doc")
        }
    }

    private var emptyState: some View {
        Group {
            if !viewModel.isShowingSearchResults && !showsHiddenFolders && viewModel.hiddenFolderCount > 0 {
                Button { showsHiddenFolders = true } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 27, weight: .light))
                            .foregroundStyle(theme.foregroundExtraMuted)
                        Text(hiddenFoldersCountLabel)
                            .font(RelayTheme.editorialSerif(21, weight: .medium))
                            .foregroundStyle(theme.foreground)
                        Text("Tap to show")
                            .font(RelayTheme.uiFont(14, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show \(hiddenFoldersCountLabel)")
                .accessibilityIdentifier("relay-folder-show-hidden-empty")
            } else {
                VStack(spacing: 10) {
                    Image(systemName: viewModel.isShowingSearchResults ? "magnifyingglass" : "folder")
                        .font(.system(size: 27, weight: .light))
                        .foregroundStyle(theme.foregroundExtraMuted)
                    Text(viewModel.isShowingSearchResults ? "No matches" : "Empty folder")
                        .font(RelayTheme.editorialSerif(21, weight: .medium))
                        .foregroundStyle(theme.foreground)
                    Text(viewModel.isShowingSearchResults
                         ? "Nothing here matches \u{201C}\(viewModel.searchText)\u{201D}."
                         : "Create a folder or ask an agent to add files here.")
                        .font(RelayTheme.uiFont(14, weight: .regular))
                        .foregroundStyle(theme.foregroundMuted)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 72)
    }

    private var showsHiddenFoldersFooter: Bool {
        !showsHiddenFolders
            && !viewModel.isShowingSearchResults
            && viewModel.hiddenFolderCount > 0
    }

    private var hiddenFoldersRow: some View {
        Button { showsHiddenFolders = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 15, weight: .medium))
                Text(hiddenFoldersCountLabel)
                    .font(RelayTheme.uiFont(13.5, weight: .medium))
            }
            .foregroundStyle(theme.foregroundMuted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(hiddenFoldersCountLabel)")
        .accessibilityIdentifier("relay-folder-show-hidden-footer")
    }

    private var truncationRow: some View {
        VStack(spacing: 8) {
            Text(viewModel.truncationLabel)
                .font(RelayTheme.uiFont(12))
                .foregroundStyle(theme.foregroundMuted)
            Button { Task { await viewModel.loadMore() } } label: {
                if viewModel.isLoadingMore {
                    ProgressView().controlSize(.small).tint(theme.accent)
                } else {
                    Text("Load more")
                        .font(RelayTheme.uiFont(14, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isLoadingMore)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .padding(.top, 6)
    }

    // MARK: - Actions

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(isRoot ? "Folders" : viewModel.folderName)
                    .font(RelayTheme.uiFont(17, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                    .lineLimit(1)
                if isRoot, let machineLabel {
                    Text(machineLabel)
                        .font(RelayTheme.uiFont(12))
                        .foregroundStyle(theme.foregroundMuted)
                        .lineLimit(1)
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { onOpenChat(viewModel.path, viewModel.workspace?.id) } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19.5, weight: .medium))
                    .foregroundStyle(theme.foreground)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("New chat in this folder")
            .accessibilityIdentifier("relay-open-chat")
        }
    }

    private var folderOptionsMenu: some View {
        Menu {
            if let workspace = viewModel.workspace {
                Button { onOpenTerminal(workspace.id, workspace.name) } label: {
                    Label("Open terminal", systemImage: "terminal")
                }
                .accessibilityIdentifier("relay-open-terminal")
            }
            Button {
                newFolderName = ""
                showingCreateFolder = true
            } label: {
                Label("New folder", systemImage: "folder.badge.plus")
            }
            Toggle("Show hidden folders", isOn: $showsHiddenFolders)
                .accessibilityIdentifier("relay-folder-show-hidden")
            if isRoot {
                Divider()
                if let onOpenDiagnostics {
                    Button { onOpenDiagnostics() } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(theme.foregroundMuted)
                .frame(width: 42, height: 38)
                .contentShape(Circle())
        }
        .accessibilityLabel("Folder options")
    }
}

/// Code explorer row: crisp optical-scale icons, clean typography, and tabular metadata.
private struct FileBrowserRow: View {
    let entry: CodexWorkspaceDirectoryEntry
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: entry.isDirectory ? "folder.fill" : entry.browserGlyph)
                .font(.system(size: 19.5, weight: .regular))
                .foregroundStyle(entry.isDirectory ? theme.accent : theme.foregroundMuted)
                .frame(width: 26)

            Text(entry.displayName)
                .font(RelayTheme.uiFont(16, weight: entry.isDirectory ? .medium : .regular))
                .foregroundStyle(theme.foreground)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            if entry.hasGit {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .accessibilityLabel("Git repository")
            } else if entry.readDenied {
                Text("Protected")
                    .font(RelayTheme.uiFont(12, weight: .medium))
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .accessibilityLabel("Not readable from the phone")
            } else if !dynamicTypeSize.isAccessibilitySize, !entry.isDirectory, let size = entry.sizeLabel {
                Text(size)
                    .font(RelayTheme.footnoteFont)
                    .monospacedDigit()
                    .foregroundStyle(theme.foregroundExtraMuted)
                    .lineLimit(1)
            }

            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundExtraMuted)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 58 : 54)
        .contentShape(Rectangle())
        .opacity(entry.readDenied ? 0.58 : 1)
        .accessibilityElement(children: .combine)
    }
}

private struct FileBrowserErrorBanner: View {
    let text: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var body: some View { RelayInlineNotice(text: text, actionTitle: actionTitle, action: action) }
}

extension CodexWorkspaceDirectoryEntry {
    /// Per-type SF Symbol used by browser rows and the file viewer.
    var browserGlyph: String {
        if isDirectory { return "folder" }
        if readDenied { return "lock.doc" }
        switch fileCategory {
        case .code: return "curlybraces"
        case .text: return "doc.text"
        case .markdown: return "doc.richtext"
        case .image: return "photo"
        case .pdf: return "doc.text.image"
        case .binary: return "doc"
        }
    }
}
