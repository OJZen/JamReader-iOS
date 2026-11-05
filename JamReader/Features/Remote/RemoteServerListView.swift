import SwiftUI

struct RemoteServerListView: View {
    private enum LayoutMetrics {
        static let rowAccessoryReservedWidth = AppLayout.persistentRowActionReservedWidth
    }

    @Environment(\.appNavigator) private var appNavigator
    @Environment(\.appPresenter) private var appPresenter
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private let dependencies: AppDependencies

    @StateObject private var viewModel: RemoteServerListViewModel
    @State private var editorDraft: RemoteServerEditorDraft?
    @State private var containerWidth: CGFloat = 0
    @State private var pendingDestructiveAction: RemoteServerDestructiveAction?

    init(dependencies: AppDependencies) {
        self.dependencies = dependencies
        _viewModel = StateObject(
            wrappedValue: RemoteServerListViewModel(
                profileStore: dependencies.remoteServerProfileStore,
                folderShortcutStore: dependencies.remoteFolderShortcutStore,
                credentialStore: dependencies.remoteServerCredentialStore,
                browsingService: dependencies.remoteServerBrowsingService,
                readingProgressStore: dependencies.remoteReadingProgressStore,
                remoteOfflineCopyStore: dependencies.remoteOfflineCopyStore,
                remoteOfflineLibrarySnapshotStore: dependencies.remoteOfflineLibrarySnapshotStore,
                remoteBackgroundImportController: dependencies.remoteBackgroundImportController
            )
        )
    }

    var body: some View {
        List {
            if viewModel.profiles.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No Remote Servers",
                        systemImage: "server.rack",
                        description: Text("Add a server to browse comics.")
                    )
                    .padding(.vertical, 24)
                }
            } else {
                Section("Servers") {
                    AdaptiveCardListRows(
                        viewModel.profiles,
                        columnCount: adaptiveListColumnCount,
                        spacing: adaptiveListColumnSpacing,
                        appliesListRowStyling: false
                    ) { profile in
                        remoteServerRow(for: profile)
                    }
                }
            }
        }
        .navigationTitle("Remote Servers")
        .navigationBarTitleDisplayMode(.inline)
        .readContainerWidth(into: $containerWidth)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editorDraft = viewModel.makeCreateDraft()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Server")
            }
        }
        .task {
            viewModel.loadIfNeeded()
        }
        .onAppear {
            viewModel.load()
        }
        .refreshable {
            viewModel.load()
        }
        .background { presentationObservers }
        .confirmationDialog(
            pendingDestructiveAction?.title ?? String(localized: "Confirm Action"),
            isPresented: pendingDestructiveActionBinding,
            titleVisibility: .visible
        ) {
            if let pendingDestructiveAction {
                Button(pendingDestructiveAction.buttonTitle, role: .destructive) {
                    performDestructiveAction(pendingDestructiveAction)
                }
            }

            Button("Cancel", role: .cancel) {
                pendingDestructiveAction = nil
            }
        } message: {
            if let pendingDestructiveAction {
                Text(pendingDestructiveAction.message)
            }
        }
        .alert(item: $viewModel.alert) { alert in
            makeRemoteAlert(for: alert)
        }
    }

    private var showsPersistentRowActions: Bool {
        horizontalSizeClass == .regular
            && containerWidth >= AppLayout.regularInlineActionMinWidth
    }

    private var adaptiveListColumnCount: Int {
        AppLayout.adaptiveListColumnCount(
            horizontalSizeClass: horizontalSizeClass,
            containerWidth: containerWidth
        )
    }

    private var adaptiveListColumnSpacing: CGFloat {
        AppLayout.adaptiveListColumnSpacing(for: adaptiveListColumnCount)
    }

    private var persistentRowActionReservedWidth: CGFloat {
        showsPersistentRowActions ? LayoutMetrics.rowAccessoryReservedWidth : 0
    }

    @ViewBuilder
    private var presentationObservers: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: editorDraft?.id) { _, _ in
                presentEditorSheetIfNeeded()
            }
    }

    private func remoteServerRow(for profile: RemoteServerProfile) -> some View {
        Button {
            appNavigator?.navigate(.browse(.serverDetail(profile.id)))
        } label: {
            RemoteServerRow(
                profile: profile,
                recentHistoryCount: viewModel.recentSessions(for: profile).count,
                savedFolderCount: viewModel.shortcutCount(for: profile),
                offlineCopyCount: viewModel.offlineCopyCount(for: profile),
                trailingAccessoryReservedWidth: persistentRowActionReservedWidth
            )
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if showsPersistentRowActions {
                persistentActionMenu(for: profile)
                    .padding(.trailing, 8)
            }
        }
    }

    private func remoteServerEditor(
        for draft: RemoteServerEditorDraft
    ) -> some View {
        RemoteServerEditorSheet(draft: draft, onTestConnection: viewModel.testConnection(draft:)) { updatedDraft in
            let alertState = viewModel.save(draft: updatedDraft)
            if alertState == nil {
                editorDraft = nil
                appPresenter?.dismissSheet()
            }
            return alertState
        }
        .id(draft.id)
    }

    private func presentEditorSheetIfNeeded() {
        guard let editorDraft else {
            return
        }

        appPresenter?.presentSheet(
            .content(
                id: "remote.serverList.editor.\(editorDraft.id)",
                content: AnyView(remoteServerEditor(for: editorDraft)),
                onDismiss: {
                    self.editorDraft = nil
                }
            )
        )
    }

    @ViewBuilder
    private func remoteServerActionMenuContent(
        for profile: RemoteServerProfile
    ) -> some View {
        let savedFolderCount = viewModel.shortcutCount(for: profile)
        let offlineCopyCount = viewModel.offlineCopyCount(for: profile)
        let recentHistoryCount = viewModel.recentSessions(for: profile).count
        let cacheSummary = viewModel.cacheSummary(for: profile)

        Button {
            editorDraft = viewModel.makeEditDraft(for: profile)
        } label: {
            Label("Edit Server", systemImage: "square.and.pencil")
        }

        if savedFolderCount > 0 {
            Button {
                appNavigator?.navigate(.browse(.savedFolders(profile.id)))
            } label: {
                Label(
                    savedFolderCount == 1
                        ? String(localized: "Saved Folder")
                        : String(localized: "Saved Folders"),
                    systemImage: "star"
                )
            }
        }

        if offlineCopyCount > 0 {
            Button {
                appNavigator?.navigate(.browse(.offlineShelf(profile.id)))
            } label: {
                Label(
                    offlineCopyCount == 1
                        ? String(localized: "Offline Copy")
                        : String(localized: "Offline Shelf"),
                    systemImage: "arrow.down.circle"
                )
            }
        }

        if recentHistoryCount > 0 {
            Button(role: .destructive) {
                pendingDestructiveAction = .clearHistory(
                    profile,
                    count: recentHistoryCount
                )
            } label: {
                Label("Clear History", systemImage: "clock.arrow.circlepath")
            }
        }

        if cacheSummary.hasCachedComics {
            Button(role: .destructive) {
                pendingDestructiveAction = .clearDownloads(
                    profile,
                    count: cacheSummary.fileCount
                )
            } label: {
                Label("Clear Downloads", systemImage: "trash")
            }
        }

        if cacheSummary.hasOtherCacheData {
            Button(role: .destructive) {
                pendingDestructiveAction = .clearTemporaryCache(profile)
            } label: {
                Label("Clear Other Cache Data", systemImage: "trash.slash")
            }
        }

        Button(role: .destructive) {
            pendingDestructiveAction = .deleteServer(profile)
        } label: {
            Label("Delete Server", systemImage: "trash")
        }
    }

    private func persistentActionMenu(for profile: RemoteServerProfile) -> some View {
        Menu {
            remoteServerActionMenuContent(for: profile)
        } label: {
            PersistentRowActionButtonLabel()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Manage \(profile.displayTitle)")
    }

    private var pendingDestructiveActionBinding: Binding<Bool> {
        Binding(
            get: { pendingDestructiveAction != nil },
            set: { isPresented in
                if !isPresented {
                    pendingDestructiveAction = nil
                }
            }
        )
    }

    private func performDestructiveAction(_ action: RemoteServerDestructiveAction) {
        pendingDestructiveAction = nil
        AppHaptics.warning()

        switch action {
        case .clearHistory(let profile, _):
            viewModel.clearRecentHistory(for: profile)
        case .clearDownloads(let profile, _):
            viewModel.clearCache(for: profile)
        case .clearTemporaryCache(let profile):
            viewModel.clearOtherCache(for: profile)
        case .deleteServer(let profile):
            viewModel.delete(profile)
        }
    }
}

struct RemoteServerRow: View {
    let profile: RemoteServerProfile
    let recentHistoryCount: Int
    let savedFolderCount: Int
    let offlineCopyCount: Int
    var trailingAccessoryReservedWidth: CGFloat = 0

    var body: some View {
        HStack(spacing: Spacing.sm) {
            ListIconBadge(
                systemImage: protocolSystemImage,
                tint: profile.providerKind.tintColor
            )

            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(profile.displayTitle)
                    .font(AppFont.body())
                    .foregroundStyle(Color.textPrimary)
                    .lineLimit(1)

                Text(connectionSummary)
                    .font(AppFont.footnote())
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)

                if let statusSummary {
                    Text(statusSummary)
                        .font(AppFont.caption())
                        .foregroundStyle(Color.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: Spacing.xs)

            Image(systemName: "chevron.right")
                .font(AppFont.caption2(.semibold))
                .foregroundStyle(Color.textTertiary)
        }
        .padding(.vertical, Spacing.xxs)
        .padding(.trailing, trailingAccessoryReservedWidth)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
    }

    private var protocolSystemImage: String {
        switch profile.providerKind {
        case .smb:
            return "externaldrive.connected.to.line.below"
        case .webdav:
            return "globe"
        }
    }

    private var connectionSummary: String {
        profile.endpointDisplaySummary.isEmpty
            ? profile.providerKind.title
            : profile.endpointDisplaySummary
    }

    private var statusSummary: String? {
        let segments = [
            savedFolderCount > 0 ? String(localized: "\(savedFolderCount) saved") : nil,
            offlineCopyCount > 0 ? String(localized: "\(offlineCopyCount) downloaded") : nil
        ]
        .compactMap { $0 }

        if !segments.isEmpty {
            return segments.joined(separator: " · ")
        }

        guard recentHistoryCount > 0 else {
            return nil
        }

        return recentHistoryCount == 1
            ? String(localized: "1 recent")
            : String(localized: "\(recentHistoryCount) recent")
    }
}

extension RemoteServerProfile {
    var endpointDisplaySummary: String {
        endpointDisplayHost
    }

    var shareDisplaySummary: String {
        providerRootDisplayPath
    }

    /// "192.168.1.20 · Comics": the host, then the share or start path.
    var addressSummary: String {
        let path = providerRootDisplayPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.isEmpty ? endpointDisplaySummary : "\(endpointDisplaySummary) · \(path)"
    }

    /// "WebDAV · 127.0.0.1:8088": the protocol, then the host.
    var protocolAddressSummary: String {
        endpointDisplaySummary.isEmpty
            ? providerKind.title
            : "\(providerKind.title) · \(endpointDisplaySummary)"
    }
}

/// SMB / WEBDAV in neutral gray: a type, not a status (`StatusBadge`).
struct RemoteProtocolTag: View {
    let kind: RemoteProviderKind

    var body: some View {
        Text(kind.title.uppercased())
            .font(AppFont.caption2(.semibold))
            .foregroundStyle(Color.textSecondary)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, 2)
            .background(Color(.systemFill), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}
