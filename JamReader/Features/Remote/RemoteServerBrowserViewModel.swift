import Combine
import Foundation
import os

struct RemoteBrowserLoadIssue: Hashable {
    enum Kind: Hashable {
        case authentication
        case connection
        case shareUnavailable
        case remotePathUnavailable
        case accessDenied
        case generic
    }

    let kind: Kind
    let title: String
    let message: String
    let recoverySuggestion: String

    var showsManageServersAction: Bool {
        switch kind {
        case .authentication, .shareUnavailable, .accessDenied:
            return true
        case .connection, .remotePathUnavailable, .generic:
            return false
        }
    }

    var prefersPathRecoveryActions: Bool {
        switch kind {
        case .remotePathUnavailable, .accessDenied:
            return true
        case .authentication, .connection, .shareUnavailable, .generic:
            return false
        }
    }

    var allowsOfflineRecovery: Bool {
        switch kind {
        case .connection, .shareUnavailable, .authentication, .generic:
            return true
        case .remotePathUnavailable, .accessDenied:
            return false
        }
    }
}

struct RemoteBrowserProgressState: Equatable {
    let title: String
    let detail: String?
    let fraction: Double?
    let isCancellable: Bool

    var clampedFraction: Double? {
        guard let fraction else {
            return nil
        }

        return min(max(fraction, 0), 1)
    }
}

struct RemoteBrowserPathLevel: Identifiable, Equatable {
    let path: String
    let title: String

    var id: String { path }
}

@MainActor
final class RemoteServerBrowserViewModel: ObservableObject {
    private static let lastBrowsedPathKeyPrefix = "remoteServerBrowser.lastPath."

    private struct ProgressStateSnapshot {
        let progressByItemID: [String: RemoteComicReadingSession]
        let cacheAvailabilityByItemID: [String: RemoteComicCachedAvailability]
        let recentSessions: [RemoteComicReadingSession]
    }

    @Published private(set) var items: [RemoteDirectoryItem] = []
    @Published private(set) var progressByItemID: [String: RemoteComicReadingSession] = [:]
    @Published private(set) var cacheAvailabilityByItemID: [String: RemoteComicCachedAvailability] = [:]
    @Published private(set) var recentSessions: [RemoteComicReadingSession] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadIssue: RemoteBrowserLoadIssue?
    @Published private(set) var activeProgress: RemoteBrowserProgressState?
    @Published private(set) var isCurrentFolderSaved = false
    @Published var feedback: RemoteBrowserFeedbackState?
    @Published var alert: AppAlertState?

    let profile: RemoteServerProfile
    let currentPath: String
    let capabilities: RemoteServerBrowserCapabilities

    private let browsingService: RemoteServerBrowsingService
    private let readingProgressStore: RemoteReadingProgressStore
    private let remoteOfflineCopyStore: RemoteOfflineCopyStore
    private let remoteOfflineLibrarySnapshotStore: RemoteOfflineLibrarySnapshotStore
    private let importedComicsImportService: ImportedComicsImportService
    private let folderShortcutStore: RemoteFolderShortcutStore
    private let remoteBackgroundImportController: RemoteBackgroundImportController
    private let logger = AppLog.remote
    private let cacheLogger = AppLog.remoteCache
    private var hasLoaded = false
    private var progressRefreshTask: Task<Void, Never>?

    init(
        profile: RemoteServerProfile,
        currentPath: String? = nil,
        browsingService: RemoteServerBrowsingService,
        readingProgressStore: RemoteReadingProgressStore,
        remoteOfflineCopyStore: RemoteOfflineCopyStore,
        remoteOfflineLibrarySnapshotStore: RemoteOfflineLibrarySnapshotStore,
        importedComicsImportService: ImportedComicsImportService,
        folderShortcutStore: RemoteFolderShortcutStore,
        remoteBackgroundImportController: RemoteBackgroundImportController
    ) {
        self.profile = profile
        self.currentPath = Self.initialPath(for: profile, explicitPath: currentPath)
        self.capabilities = browsingService.capabilities(for: profile.providerKind)
        self.browsingService = browsingService
        self.readingProgressStore = readingProgressStore
        self.remoteOfflineCopyStore = remoteOfflineCopyStore
        self.remoteOfflineLibrarySnapshotStore = remoteOfflineLibrarySnapshotStore
        self.importedComicsImportService = importedComicsImportService
        self.folderShortcutStore = folderShortcutStore
        self.remoteBackgroundImportController = remoteBackgroundImportController
        self.isCurrentFolderSaved = folderShortcutStore.containsShortcut(
            for: profile.id,
            providerKind: profile.providerKind,
            providerRootIdentifier: profile.normalizedProviderRootIdentifier,
            path: Self.normalizedShortcutPath(currentPath ?? Self.initialPath(for: profile, explicitPath: currentPath))
        )
    }

    var navigationTitle: String {
        if currentPath.isEmpty || currentPath == "/" {
            return profile.name
        }

        return currentPath.split(separator: "/").last.map(String.init) ?? profile.name
    }

    var rootPath: String {
        profile.normalizedBaseDirectoryPath
    }

    var isAtRootPath: Bool {
        currentPath == rootPath
    }

    var parentPath: String? {
        let rootComponents = Self.pathComponents(for: rootPath)
        let currentComponents = Self.pathComponents(for: currentPath)
        guard currentComponents.count > rootComponents.count else {
            return nil
        }

        let parentComponents = Array(currentComponents.dropLast())
        if parentComponents.isEmpty {
            return ""
        }

        return "/" + parentComponents.joined(separator: "/")
    }

    var currentPathDisplayText: String {
        currentPath.isEmpty ? "/" : currentPath
    }

    /// The server's start folder, then each folder down to the current one.
    var pathLevels: [RemoteBrowserPathLevel] {
        let rootComponents = Self.pathComponents(for: rootPath)
        let currentComponents = Self.pathComponents(for: currentPath)
        var levels = [RemoteBrowserPathLevel(path: rootPath, title: profile.name)]
        guard currentComponents.count > rootComponents.count,
              Array(currentComponents.prefix(rootComponents.count)) == rootComponents else {
            return levels
        }

        for index in rootComponents.count..<currentComponents.count {
            levels.append(
                RemoteBrowserPathLevel(
                    path: "/" + currentComponents[...index].joined(separator: "/"),
                    title: currentComponents[index]
                )
            )
        }
        return levels
    }

    var directories: [RemoteDirectoryItem] {
        items.filter(\.isDirectory)
    }

    var comicFiles: [RemoteDirectoryItem] {
        items.filter(\.canOpenAsComic)
    }

    var canImportCurrentFolderRecursively: Bool {
        !comicFiles.isEmpty || !directories.isEmpty
    }

    var unsupportedFileCount: Int {
        items.reduce(into: 0) { count, item in
            if item.kind == .unsupportedFile {
                count += 1
            }
        }
    }

    var connectionDetailText: String {
        profile.connectionDisplayPath
    }

    var currentFolderShortcutTitle: String {
        if currentPath == rootPath || currentPath.isEmpty {
            return String(localized: "\(profile.name) Root")
        }

        return navigationTitle
    }

    var loadErrorMessage: String? {
        loadIssue?.message
    }

    var offlineRecoverySessions: [RemoteComicReadingSession] {
        recentSessions.filter {
            browsingService.cachedAvailability(
                for: $0.resolvedComicFileReference(for: profile)
            ).hasLocalCopy
        }
    }

    var recoverySession: RemoteComicReadingSession? {
        offlineRecoverySessions.first
    }

    var offlineRecoveryCount: Int {
        offlineRecoverySessions.count
    }

    var canCancelActiveImport: Bool {
        remoteBackgroundImportController.canCancelActiveImport
    }

    func loadIfNeeded() async {
        guard !hasLoaded else {
            return
        }

        hasLoaded = true
        await load()
    }

    func load() async {
        guard !isLoading else {
            return
        }

        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        logger.info(
            "Remote browser load requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public)"
        )
        isLoading = true
        defer {
            isLoading = false
        }

        do {
            let loadedItems = try await browsingService.listDirectory(
                for: profile,
                path: currentPath
            )
            let sortedItems = await Self.sortBrowserItems(loadedItems)
            items = sortedItems
            loadIssue = nil
            Self.rememberLastBrowsedPath(currentPath, for: profile)
            refreshShortcutState()
            scheduleProgressStateRefresh()
            let directoryCount = sortedItems.filter(\.isDirectory).count
            let comicCount = sortedItems.filter(\.canOpenAsComic).count
            let unsupportedCount = sortedItems.count - directoryCount - comicCount
            logger.info(
                "Remote browser load completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) items=\(sortedItems.count) directories=\(directoryCount) comics=\(comicCount) unsupported=\(unsupportedCount)"
            )
        } catch is CancellationError {
            // The view left before loading finished; let its next appearance load again.
            hasLoaded = false
        } catch {
            progressRefreshTask?.cancel()
            progressRefreshTask = nil
            items = []
            progressByItemID = [:]
            cacheAvailabilityByItemID = [:]
            recentSessions = recentSessionsForProfile()
            loadIssue = makeLoadIssue(from: error)
            refreshShortcutState()
            logger.error(
                "Remote browser load failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
        }
    }

    func refreshProgressState() {
        let itemsSnapshot = items
        let profileSnapshot = profile

        progressRefreshTask?.cancel()
        progressRefreshTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let snapshot = await Self.loadProgressStateSnapshot(
                items: itemsSnapshot,
                profile: profileSnapshot,
                browsingService: self.browsingService,
                readingProgressStore: self.readingProgressStore,
                remoteOfflineCopyStore: self.remoteOfflineCopyStore
            )
            guard !Task.isCancelled else {
                return
            }

            self.progressByItemID = snapshot.progressByItemID
            self.cacheAvailabilityByItemID = snapshot.cacheAvailabilityByItemID
            self.recentSessions = snapshot.recentSessions
            self.progressRefreshTask = nil
        }
    }

    func refreshProgressState(for item: RemoteDirectoryItem) {
        recentSessions = recentSessionsForProfile()

        guard item.canOpenAsComic,
              let reference = try? browsingService.makeComicFileReference(from: item) else {
            progressByItemID.removeValue(forKey: item.id)
            cacheAvailabilityByItemID.removeValue(forKey: item.id)
            return
        }

        do {
            if let session = try readingProgressStore.loadProgress(for: reference) {
                progressByItemID[item.id] = session
            } else {
                progressByItemID.removeValue(forKey: item.id)
            }
        } catch {
            logger.warning(
                "Remote browser item progress fallback provider=\(self.profile.providerKind.rawValue, privacy: .public) serverID=\(self.profile.id.uuidString, privacy: .public) path=\(AppLogSanitizer.path(reference.path), privacy: .public) result=empty error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            progressByItemID.removeValue(forKey: item.id)
        }

        cacheAvailabilityByItemID[item.id] = Self.offlineCopyAvailability(
            browsingService.cachedAvailability(for: reference),
            isOfflineCopy: Self.offlineCopyKeys(
                in: remoteOfflineCopyStore,
                profile: profile
            ).contains(RemoteOfflineCopyStore.contentKey(for: reference))
        )
    }

    private func scheduleProgressStateRefresh() {
        progressRefreshTask?.cancel()
        progressRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else {
                return
            }

            self.refreshProgressState()
        }
    }

    private static func loadProgressStateSnapshot(
        items: [RemoteDirectoryItem],
        profile: RemoteServerProfile,
        browsingService: RemoteServerBrowsingService,
        readingProgressStore: RemoteReadingProgressStore,
        remoteOfflineCopyStore: RemoteOfflineCopyStore
    ) async -> ProgressStateSnapshot {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let offlineCopyKeys = offlineCopyKeys(in: remoteOfflineCopyStore, profile: profile)
                let sessions: [RemoteComicReadingSession]
                do {
                    sessions = try readingProgressStore.loadSessions()
                } catch {
                    AppLog.remote.warning(
                        "Remote browser progress snapshot fallback provider=\(profile.providerKind.rawValue, privacy: .public) serverID=\(profile.id.uuidString, privacy: .public) result=empty error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
                    )
                    sessions = []
                }
                let recentSessions = sessions.filter { $0.matches(profile: profile) }
                let sessionsByContentPath = sessions.reduce(into: [String: RemoteComicReadingSession]()) { result, session in
                    guard session.matches(profile: profile),
                          result.index(
                            forKey: "\(session.contentKind.rawValue)|\(session.path)"
                          ) == nil else {
                        return
                    }

                    result["\(session.contentKind.rawValue)|\(session.path)"] = session
                }

                var progressByItemID: [String: RemoteComicReadingSession] = [:]
                var cacheAvailabilityByItemID: [String: RemoteComicCachedAvailability] = [:]

                for item in items {
                    guard item.canOpenAsComic,
                          let reference = try? browsingService.makeComicFileReference(from: item) else {
                        continue
                    }

                    if let session = sessionsByContentPath["\(reference.contentKind.rawValue)|\(reference.path)"] {
                        progressByItemID[item.id] = session
                    }

                    cacheAvailabilityByItemID[item.id] = offlineCopyAvailability(
                        browsingService.cachedAvailability(for: reference),
                        isOfflineCopy: offlineCopyKeys.contains(RemoteOfflineCopyStore.contentKey(for: reference))
                    )
                }

                continuation.resume(
                    returning: ProgressStateSnapshot(
                        progressByItemID: progressByItemID,
                        cacheAvailabilityByItemID: cacheAvailabilityByItemID,
                        recentSessions: recentSessions
                    )
                )
            }
        }
    }

    /// A comic counts as stored on this device only when it was saved as an
    /// offline copy. A reading cache can be evicted by the download limit, so
    /// it gets no badge or local-copy actions (see components/StatusBadge).
    nonisolated static func offlineCopyAvailability(
        _ availability: RemoteComicCachedAvailability,
        isOfflineCopy: Bool
    ) -> RemoteComicCachedAvailability {
        isOfflineCopy ? availability : .unavailable
    }

    nonisolated static func offlineCopyKeys(
        in store: RemoteOfflineCopyStore,
        profile: RemoteServerProfile
    ) -> Set<String> {
        do {
            return try store.offlineCopyKeys(for: profile)
        } catch {
            AppLog.remote.warning(
                "Remote browser offline copy lookup fallback serverID=\(profile.id.uuidString, privacy: .public) result=empty error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            return []
        }
    }

    private static func sortBrowserItems(_ items: [RemoteDirectoryItem]) async -> [RemoteDirectoryItem] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let sortedItems = items.sorted { lhs, rhs in
                    if lhs.kind != rhs.kind {
                        return browserSortRank(for: lhs.kind) < browserSortRank(for: rhs.kind)
                    }

                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }

                continuation.resume(returning: sortedItems)
            }
        }
    }

    nonisolated private static func browserSortRank(for kind: RemoteDirectoryItemKind) -> Int {
        switch kind {
        case .directory:
            return 0
        case .comicFile, .comicDirectory:
            return 1
        case .unsupportedFile:
            return 2
        }
    }

    func progress(for item: RemoteDirectoryItem) -> RemoteComicReadingSession? {
        progressByItemID[item.id]
    }

    func cacheAvailability(for item: RemoteDirectoryItem) -> RemoteComicCachedAvailability {
        cacheAvailabilityByItemID[item.id] ?? .unavailable
    }

    func toggleCurrentFolderShortcut() {
        let normalizedPath = Self.normalizedShortcutPath(currentPath)
        let wasSaved = isCurrentFolderSaved
        let action = wasSaved ? "remove" : "save"
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(normalizedPath)
        logger.info(
            "Remote folder shortcut \(action, privacy: .public) requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public)"
        )

        do {
            if wasSaved {
                try folderShortcutStore.removeShortcut(
                    serverID: profile.id,
                    providerKind: profile.providerKind,
                    providerRootIdentifier: profile.normalizedProviderRootIdentifier,
                    path: normalizedPath
                )
            } else {
                try folderShortcutStore.upsertShortcut(
                    serverID: profile.id,
                    providerKind: profile.providerKind,
                    providerRootIdentifier: profile.normalizedProviderRootIdentifier,
                    path: normalizedPath,
                    title: currentFolderShortcutTitle
                )
            }
            refreshShortcutState()
            AppHaptics.light()
            feedback = RemoteBrowserFeedbackState(
                title: wasSaved
                    ? String(localized: "Folder Removed")
                    : String(localized: "Folder Saved"),
                message: wasSaved
                    ? String(localized: "This remote folder was removed from Saved Folders.")
                    : String(localized: "This folder now appears in Saved Folders on the Remote tab."),
                kind: .success,
                autoDismissAfter: 2.6
            )
            logger.info(
                "Remote folder shortcut \(action, privacy: .public) completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public)"
            )
        } catch {
            logger.error(
                "Remote folder shortcut \(action, privacy: .public) failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: isCurrentFolderSaved
                    ? String(localized: "Failed to Remove Shortcut")
                    : String(localized: "Failed to Save Shortcut"),
                message: error.userFacingMessage
            )
        }
    }

    func refreshShortcutState() {
        isCurrentFolderSaved = folderShortcutStore.containsShortcut(
            for: profile.id,
            providerKind: profile.providerKind,
            providerRootIdentifier: profile.normalizedProviderRootIdentifier,
            path: Self.normalizedShortcutPath(currentPath)
        )
    }

    func importComic(
        _ item: RemoteDirectoryItem,
        destinationSelection: LibraryImportDestinationSelection = .importedComics,
        cancellationController: RemoteImportCancellationController
    ) async {
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let itemPath = AppLogSanitizer.path(item.path)
        guard item.canOpenAsComic else {
            logger.warning(
                "Remote comic import rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=unsupportedItem"
            )
            alert = AppAlertState(
                title: String(localized: "Import Unavailable"),
                message: String(localized: "Only supported remote comics can be imported.")
            )
            return
        }

        guard let reference = try? browsingService.makeComicFileReference(from: item) else {
            logger.warning(
                "Remote comic import rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=referenceUnavailable"
            )
            alert = AppAlertState(
                title: String(localized: "Import Unavailable"),
                message: String(localized: "This remote comic could not be prepared for import.")
            )
            return
        }

        logger.notice(
            "Remote comic import requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public)"
        )
        setBackgroundImportProgress(
            title: String(localized: "Downloading Comic"),
            detail: item.name,
            fraction: 0,
            isCancellable: true
        )
        defer {
            clearBackgroundImportProgress()
        }

        do {
            let downloadResult = try await browsingService.downloadComicFile(
                for: profile,
                reference: reference,
                trimCacheAfterDownload: false,
                stageCacheReplacementForRollback: true,
                progressHandler: { [weak self] fraction in
                    guard let self else {
                        return
                    }

                    Task { @MainActor [self, itemName = item.name] in
                        self.setBackgroundImportProgress(
                            title: String(localized: "Downloading Comic"),
                            detail: itemName,
                            fraction: fraction,
                            isCancellable: true
                        )
                    }
                }
            )
            guard importUsesCurrentRemoteCopy(downloadResult) else {
                logger.warning(
                    "Remote comic import skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) source=\(Self.downloadSourceLogValue(downloadResult.source), privacy: .public)"
                )
                alert = AppAlertState(
                    title: String(localized: "Import Requires Current Remote Copy"),
                    message: importUnavailableMessage(for: downloadResult)
                )
                return
            }

            defer {
                cleanupTemporaryImportDownloads([(reference, downloadResult)])
            }

            let importResult = try await importedComicsImportService.importComicResourcesAsync(
                from: [downloadResult.localFileURL],
                traverseDirectories: false,
                accessSecurityScopedResources: false,
                destinationSelection: destinationSelection,
                consumeSourceURLs: downloadableImportSourceURLs(from: [downloadResult]),
                progressHandler: { [weak self] progress in
                    guard let self else {
                        return
                    }

                    Task { @MainActor [self, itemName = item.name] in
                        self.applyImportProgress(
                            progress,
                            contextTitle: itemName
                        )
                    }
                },
                cancellationCheck: cancellationController.checkCancelled
            )
            presentImportResult(
                importResult,
                extraFailedItemNames: [],
                successTitle: String(localized: "Imported to Library")
            )
            logger.info(
                "Remote comic import completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) imported=\(importResult.importedComicCount) unsupported=\(importResult.unsupportedItemNames.count) failed=\(importResult.failedItemNames.count)"
            )
        } catch is CancellationError {
            logger.notice(
                "Remote comic import canceled provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public)"
            )
            presentImportCancellationFeedback()
        } catch {
            logger.error(
                "Remote comic import failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Failed to Import Comic"),
                message: error.userFacingMessage
            )
        }
    }

    func importDirectory(
        _ item: RemoteDirectoryItem,
        destinationSelection: LibraryImportDestinationSelection = .importedComics,
        scope: RemoteDirectoryImportScope = .includeSubfolders,
        cancellationController: RemoteImportCancellationController
    ) async {
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let itemPath = AppLogSanitizer.path(item.path)
        guard item.isDirectory else {
            logger.warning(
                "Remote directory import rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=notDirectory"
            )
            alert = AppAlertState(
                title: String(localized: "Import Unavailable"),
                message: String(localized: "Only remote folders can be imported recursively.")
            )
            return
        }

        logger.notice(
            "Remote directory import requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) scope=\(scope.rawValue, privacy: .public)"
        )
        do {
            setBackgroundImportProgress(
                title: scope == .includeSubfolders
                    ? String(localized: "Scanning Remote Folder")
                    : String(localized: "Checking Folder"),
                detail: item.name,
                isCancellable: true
            )
            let importableItems = try await importableComicItems(
                at: item.path,
                scope: scope,
                progressName: item.name
            )
            guard !importableItems.isEmpty else {
                clearBackgroundImportProgress()
                logger.warning(
                    "Remote directory import skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) scope=\(scope.rawValue, privacy: .public) reason=noImportableItems"
                )
                alert = AppAlertState(
                    title: String(localized: "Nothing to Import"),
                    message: scope == .includeSubfolders
                        ? String(localized: "No supported remote comics were found in \(item.name) or its subfolders.")
                        : String(localized: "No supported remote comics were found directly inside \(item.name).")
                )
                return
            }

            await importComicItems(
                importableItems,
                progressPrefix: String(localized: "Importing \(item.name)"),
                successTitle: String(localized: "Folder Imported to Library"),
                destinationSelection: destinationSelection,
                cancellationController: cancellationController
            )
        } catch is CancellationError {
            clearBackgroundImportProgress()
            logger.notice(
                "Remote directory import canceled provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) scope=\(scope.rawValue, privacy: .public)"
            )
            presentImportCancellationFeedback()
        } catch {
            clearBackgroundImportProgress()
            logger.error(
                "Remote directory import failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) scope=\(scope.rawValue, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Folder Import Failed"),
                message: error.userFacingMessage
            )
        }
    }

    func importCurrentFolder(
        destinationSelection: LibraryImportDestinationSelection = .importedComics,
        scope: RemoteDirectoryImportScope = .includeSubfolders,
        cancellationController: RemoteImportCancellationController
    ) async {
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        guard canImportCurrentFolderRecursively else {
            logger.warning(
                "Remote current folder import rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) reason=noImportableState"
            )
            alert = AppAlertState(
                title: String(localized: "Nothing to Import"),
                message: String(localized: "There are no supported remote comics in this remote folder or its subfolders yet.")
            )
            return
        }

        logger.notice(
            "Remote current folder import requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) scope=\(scope.rawValue, privacy: .public)"
        )
        do {
            let importableItems: [RemoteDirectoryItem]
            switch scope {
            case .currentFolderOnly:
                setBackgroundImportProgress(
                    title: String(localized: "Checking Folder"),
                    detail: navigationTitle,
                    isCancellable: true
                )
                importableItems = comicFiles
            case .visibleResults:
                setBackgroundImportProgress(
                    title: String(localized: "Checking Visible Comics"),
                    detail: navigationTitle,
                    isCancellable: true
                )
                importableItems = comicFiles
            case .includeSubfolders:
                setBackgroundImportProgress(
                    title: String(localized: "Scanning Remote Folder"),
                    detail: navigationTitle,
                    isCancellable: true
                )
                importableItems = try await importableComicItems(
                    at: currentPath,
                    scope: scope,
                    progressName: navigationTitle
                )
            }
            guard !importableItems.isEmpty else {
                clearBackgroundImportProgress()
                logger.warning(
                    "Remote current folder import skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) scope=\(scope.rawValue, privacy: .public) reason=noImportableItems"
                )
                alert = AppAlertState(
                    title: String(localized: "Nothing to Import"),
                    message: scope == .includeSubfolders
                        ? String(localized: "No supported remote comics were found in this remote folder or its subfolders.")
                        : String(localized: "No supported remote comics were found directly inside this remote folder.")
                )
                return
            }

            await importComicItems(
                importableItems,
                progressPrefix: String(localized: "Importing \(navigationTitle)"),
                successTitle: String(localized: "Folder Imported to Library"),
                destinationSelection: destinationSelection,
                cancellationController: cancellationController
            )
        } catch is CancellationError {
            clearBackgroundImportProgress()
            logger.notice(
                "Remote current folder import canceled provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) scope=\(scope.rawValue, privacy: .public)"
            )
            presentImportCancellationFeedback()
        } catch {
            clearBackgroundImportProgress()
            logger.error(
                "Remote current folder import failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) scope=\(scope.rawValue, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Folder Import Failed"),
                message: error.userFacingMessage
            )
        }
    }

    func importVisibleComics(
        _ items: [RemoteDirectoryItem],
        destinationSelection: LibraryImportDestinationSelection = .importedComics,
        cancellationController: RemoteImportCancellationController
    ) async {
        let visibleComics = items.filter(\.canOpenAsComic)
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        guard !visibleComics.isEmpty else {
            logger.warning(
                "Remote visible comics import rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) reason=noVisibleComics"
            )
            alert = AppAlertState(
                title: String(localized: "Nothing to Import"),
                message: String(localized: "There are no visible supported remote comics in the current browser results.")
            )
            return
        }

        logger.notice(
            "Remote visible comics import requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) count=\(visibleComics.count)"
        )
        await importComicItems(
            visibleComics,
            progressPrefix: String(localized: "Importing visible comics"),
            successTitle: String(localized: "Visible Comics Imported"),
            destinationSelection: destinationSelection,
            cancellationController: cancellationController
        )
    }

    func saveComicForOffline(
        _ item: RemoteDirectoryItem,
        forceRefresh: Bool = false
    ) async {
        feedback = nil
        guard beginStorageMaintenance() else {
            return
        }
        defer {
            remoteBackgroundImportController.endExclusiveStorageMaintenance()
        }

        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let itemPath = AppLogSanitizer.path(item.path)

        guard item.canOpenAsComic else {
            cacheLogger.warning(
                "Remote offline save rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=unsupportedItem"
            )
            alert = AppAlertState(
                title: String(localized: "Offline Save Unavailable"),
                message: String(localized: "Only supported remote comics can be saved for offline reading.")
            )
            return
        }

        guard let reference = try? browsingService.makeComicFileReference(from: item) else {
            cacheLogger.warning(
                "Remote offline save rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=referenceUnavailable"
            )
            alert = AppAlertState(
                title: String(localized: "Offline Save Unavailable"),
                message: String(localized: "This remote comic could not be prepared for offline reading.")
            )
            return
        }

        cacheLogger.notice(
            "Remote offline save requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) forceRefresh=\(forceRefresh)"
        )
        setActiveProgress(
            title: forceRefresh
                ? String(localized: "Refreshing Downloaded Copy")
                : String(localized: "Saving Offline Copy"),
            detail: item.name,
            fraction: 0
        )
        defer {
            clearActiveProgress()
        }

        do {
            let result = try await browsingService.downloadComicFile(
                for: profile,
                reference: reference,
                forceRefresh: forceRefresh,
                trimCacheAfterDownload: false,
                stageCacheReplacementForRollback: true,
                progressHandler: { [weak self] fraction in
                    guard let self else {
                        return
                    }

                    Task { @MainActor [self, itemName = item.name] in
                        self.setActiveProgress(
                            title: forceRefresh
                                ? String(localized: "Refreshing Downloaded Copy")
                                : String(localized: "Saving Offline Copy"),
                            detail: itemName,
                            fraction: fraction
                        )
                    }
                }
            )
            let persistenceCandidate = RemoteOfflineCopyPersistenceCandidate(
                reference: reference,
                result: result
            )
            try RemoteOfflineCopyPersistenceCoordinator.persist(
                candidates: [persistenceCandidate],
                persistRecords: {
                    try remoteOfflineCopyStore.recordDownloadedCopy(for: reference)
                },
                commitDownloadedCache: { candidate in
                    try browsingService.commitDownloadedComicCache(
                        for: candidate.reference,
                        result: candidate.result
                    )
                },
                rollbackDownloadedCache: { candidate in
                    try browsingService.rollbackDownloadedComicCache(
                        for: candidate.reference,
                        result: candidate.result
                    )
                },
                rollbackFailureHandler: { [cacheLogger = self.cacheLogger] reference, error in
                    cacheLogger.warning(
                        "Remote offline save rollback failed serverID=\(reference.serverID.uuidString, privacy: .public) path=\(AppLogSanitizer.path(reference.path), privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
                    )
                }
            )
            remoteOfflineLibrarySnapshotStore.invalidate()
            refreshProgressState()
            feedback = RemoteBrowserFeedbackState(
                title: forceRefresh
                    ? String(localized: "Downloaded Copy Updated")
                    : String(localized: "Saved for Offline"),
                message: offlineSaveMessage(for: item, result: result, forceRefresh: forceRefresh),
                kind: .success,
                autoDismissAfter: 3.2
            )
            cacheLogger.info(
                "Remote offline save completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) source=\(Self.downloadSourceLogValue(result.source), privacy: .public)"
            )
        } catch {
            cacheLogger.error(
                "Remote offline save failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Save Offline Copy"),
                message: error.userFacingMessage
            )
        }
    }

    func saveComicsForOffline(_ items: [RemoteDirectoryItem]) async {
        feedback = nil
        guard beginStorageMaintenance() else {
            return
        }
        defer {
            remoteBackgroundImportController.endExclusiveStorageMaintenance()
        }

        let comics = items.filter(\.canOpenAsComic)
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        guard !comics.isEmpty else {
            cacheLogger.warning(
                "Remote batch offline save rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) reason=noComics"
            )
            alert = AppAlertState(
                title: String(localized: "Nothing to Save"),
                message: String(localized: "There are no supported remote comics in the current results yet.")
            )
            return
        }

        cacheLogger.notice(
            "Remote batch offline save requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) count=\(comics.count)"
        )
        setActiveProgress(
            title: String(localized: "Saving Visible Comics"),
            detail: String(localized: "Preparing downloads"),
            fraction: 0
        )
        defer {
            clearActiveProgress()
        }

        var failedNames: [String] = []
        let preparedDownloads = comics.compactMap { item -> (RemoteDirectoryItem, RemoteComicFileReference)? in
            guard let reference = try? browsingService.makeComicFileReference(from: item) else {
                failedNames.append(item.name)
                return nil
            }

            return (item, reference)
        }

        do {
            let downloadProgressTracker = RemoteBatchProgressTracker(
                totalCount: max(preparedDownloads.count, 1)
            )
            let outcomes = try await browsingService.downloadComicFiles(
                for: profile,
                references: preparedDownloads.map { $0.1 },
                trimCacheAfterDownload: false,
                stageCacheReplacementForRollback: true,
                progressHandler: { [weak self] reference, fraction in
                    guard let self else {
                        return
                    }

                    Task { [self] in
                        let snapshot = await downloadProgressTracker.update(
                            referenceID: reference.id,
                            fraction: fraction
                        )
                        await MainActor.run { [self] in
                            self.setActiveProgress(
                                title: String(localized: "Saving Visible Comics"),
                                detail: String(localized: "Downloaded \(snapshot.completedCount) of \(snapshot.totalCount)"),
                                fraction: snapshot.fraction
                            )
                        }
                    }
                }
            )
            let itemNameByReferenceID = Dictionary(
                uniqueKeysWithValues: preparedDownloads.map { ($0.1.id, $0.0.name) }
            )

            var savedCount = 0
            var refreshedCount = 0
            var persistenceCandidates: [RemoteOfflineCopyPersistenceCandidate] = []

            for outcome in outcomes {
                if let result = outcome.result {
                    persistenceCandidates.append(
                        RemoteOfflineCopyPersistenceCandidate(
                            reference: outcome.reference,
                            result: result
                        )
                    )
                    switch result.source {
                    case .downloaded:
                        savedCount += 1
                    case .cachedCurrent, .cachedFallback:
                        refreshedCount += 1
                    }
                } else {
                    failedNames.append(itemNameByReferenceID[outcome.reference.id] ?? outcome.reference.fileName)
                }
            }

            try RemoteOfflineCopyPersistenceCoordinator.persist(
                candidates: persistenceCandidates,
                persistRecords: {
                    try remoteOfflineCopyStore.recordDownloadedCopies(
                        for: persistenceCandidates.map(\.reference)
                    )
                },
                commitDownloadedCache: { candidate in
                    try browsingService.commitDownloadedComicCache(
                        for: candidate.reference,
                        result: candidate.result
                    )
                },
                rollbackDownloadedCache: { candidate in
                    try browsingService.rollbackDownloadedComicCache(
                        for: candidate.reference,
                        result: candidate.result
                    )
                },
                rollbackFailureHandler: { [cacheLogger = self.cacheLogger] reference, error in
                    cacheLogger.warning(
                        "Remote batch offline save rollback failed serverID=\(reference.serverID.uuidString, privacy: .public) path=\(AppLogSanitizer.path(reference.path), privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
                    )
                }
            )
            remoteOfflineLibrarySnapshotStore.invalidate()
            refreshProgressState()

            guard savedCount > 0 || refreshedCount > 0 else {
                cacheLogger.warning(
                    "Remote batch offline save completed with no saved copies provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) failed=\(failedNames.count)"
                )
                alert = AppAlertState(
                    title: String(localized: "Offline Save Failed"),
                    message: String(localized: "No visible comics could be saved for offline reading.")
                )
                return
            }

            var segments: [String] = []
            if savedCount > 0 {
                segments.append(
                    savedCount == 1
                        ? String(localized: "Saved 1 comic to this device.")
                        : String(localized: "Saved \(savedCount) comics to this device.")
                )
            }
            if refreshedCount > 0 {
                segments.append(
                    refreshedCount == 1
                        ? String(localized: "Kept 1 existing downloaded copy ready offline.")
                        : String(localized: "Kept \(refreshedCount) existing downloaded copies ready offline.")
                )
            }
            if !failedNames.isEmpty {
                segments.append(
                    failedNames.count == 1
                        ? String(localized: "Failed to save 1 item.")
                        : String(localized: "Failed to save \(failedNames.count) items.")
                )
            }

            feedback = RemoteBrowserFeedbackState(
                title: String(localized: "Offline Copies Ready"),
                message: segments.joined(separator: " "),
                kind: .success
            )
            cacheLogger.info(
                "Remote batch offline save completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) saved=\(savedCount) reused=\(refreshedCount) failed=\(failedNames.count)"
            )
        } catch {
            cacheLogger.error(
                "Remote batch offline save failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Offline Save Failed"),
                message: error.userFacingMessage
            )
        }
    }

    func removeOfflineCopy(for item: RemoteDirectoryItem) {
        feedback = nil
        guard beginStorageMaintenance() else {
            return
        }
        defer {
            remoteBackgroundImportController.endExclusiveStorageMaintenance()
        }

        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let itemPath = AppLogSanitizer.path(item.path)

        guard item.canOpenAsComic else {
            cacheLogger.warning(
                "Remote offline copy remove skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=unsupportedItem"
            )
            return
        }

        guard let reference = try? browsingService.makeComicFileReference(from: item) else {
            cacheLogger.warning(
                "Remote offline copy remove rejected provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) reason=referenceUnavailable"
            )
            alert = AppAlertState(
                title: String(localized: "Remove Offline Copy Failed"),
                message: String(localized: "This remote comic could not be matched to a downloaded copy.")
            )
            return
        }

        cacheLogger.notice(
            "Remote offline copy remove requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public)"
        )
        do {
            try browsingService.clearCachedComic(for: reference)
            try remoteOfflineCopyStore.removeCopy(for: reference)
            remoteOfflineLibrarySnapshotStore.invalidate()
            refreshProgressState()
            feedback = RemoteBrowserFeedbackState(
                title: String(localized: "Downloaded Copy Removed"),
                message: String(localized: "\(item.name) was removed from this device."),
                kind: .info,
                autoDismissAfter: 2.6
            )
            cacheLogger.info(
                "Remote offline copy remove completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public)"
            )
        } catch {
            cacheLogger.error(
                "Remote offline copy remove failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(itemPath, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Remove Offline Copy Failed"),
                message: error.userFacingMessage
            )
        }
    }

    func removeOfflineCopies(for items: [RemoteDirectoryItem]) {
        feedback = nil
        guard beginStorageMaintenance() else {
            return
        }
        defer {
            remoteBackgroundImportController.endExclusiveStorageMaintenance()
        }

        let comics = items.filter(\.canOpenAsComic)
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        guard !comics.isEmpty else {
            cacheLogger.warning(
                "Remote batch offline copy remove skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) reason=noComics"
            )
            return
        }

        cacheLogger.notice(
            "Remote batch offline copy remove requested provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) count=\(comics.count)"
        )
        var removedCount = 0
        var failedNames: [String] = []
        var removedReferences: [RemoteComicFileReference] = []

        for item in comics {
            guard let reference = try? browsingService.makeComicFileReference(from: item) else {
                failedNames.append(item.name)
                continue
            }

            guard browsingService.cachedAvailability(for: reference).hasLocalCopy else {
                continue
            }

            do {
                try browsingService.clearCachedComic(for: reference)
                removedCount += 1
                removedReferences.append(reference)
            } catch {
                failedNames.append(item.name)
            }
        }

        do {
            try remoteOfflineCopyStore.removeCopies(for: removedReferences)
            remoteOfflineLibrarySnapshotStore.invalidate()
        } catch {
            cacheLogger.error(
                "Remote batch offline copy record removal failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) removed=\(removedReferences.count, privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Remove Downloaded Copies Failed"),
                message: error.userFacingMessage
            )
            refreshProgressState()
            return
        }

        refreshProgressState()

        guard removedCount > 0 else {
            if !failedNames.isEmpty {
                cacheLogger.warning(
                    "Remote batch offline copy remove completed with no removals provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) failed=\(failedNames.count)"
                )
                alert = AppAlertState(
                    title: String(localized: "Remove Downloaded Copies Failed"),
                    message: String(localized: "No downloaded copies could be removed from this device.")
                )
            }
            if failedNames.isEmpty {
                cacheLogger.info(
                    "Remote batch offline copy remove completed with no cached copies provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) checked=\(comics.count)"
                )
            }
            return
        }

        var message = removedCount == 1
            ? String(localized: "Removed 1 downloaded copy from this device.")
            : String(localized: "Removed \(removedCount) downloaded copies from this device.")
        if !failedNames.isEmpty {
            let failureMessage = failedNames.count == 1
                ? String(localized: "Failed to remove 1 item.")
                : String(localized: "Failed to remove \(failedNames.count) items.")
            message += " \(failureMessage)"
        }

        feedback = RemoteBrowserFeedbackState(
            title: String(localized: "Downloaded Copies Removed"),
            message: message,
            kind: .info,
            autoDismissAfter: 3.0
        )
        cacheLogger.info(
            "Remote batch offline copy remove completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) removed=\(removedCount) failed=\(failedNames.count)"
        )
    }

    static func lastBrowsedPath(for profile: RemoteServerProfile) -> String {
        initialPath(for: profile, explicitPath: nil)
    }

    static func clearRememberedPath(for profile: RemoteServerProfile) {
        UserDefaults.standard.removeObject(forKey: lastBrowsedPathStorageKey(for: profile))
    }

    func dismissFeedback() {
        feedback = nil
    }

    private func beginStorageMaintenance() -> Bool {
        guard remoteBackgroundImportController.beginExclusiveStorageMaintenance() else {
            alert = AppAlertState(
                title: String(localized: "Remote Task in Progress"),
                message: String(localized: "Wait for the current remote task to finish.")
            )
            return false
        }

        return true
    }

    private static func initialPath(for profile: RemoteServerProfile, explicitPath: String?) -> String {
        if let explicitPath {
            return normalizedPath(explicitPath)
        }

        let rootPath = normalizedPath(profile.normalizedBaseDirectoryPath)
        let scopedKey = lastBrowsedPathStorageKey(for: profile)
        let legacyKey = "\(lastBrowsedPathKeyPrefix)\(profile.id.uuidString)"
        let storedPath = normalizedPath(
            UserDefaults.standard.string(forKey: scopedKey)
                ?? UserDefaults.standard.string(forKey: legacyKey)
                ?? rootPath
        )

        guard isPath(storedPath, withinRootPath: rootPath) else {
            return rootPath
        }

        return storedPath
    }

    private static func rememberLastBrowsedPath(_ path: String, for profile: RemoteServerProfile) {
        UserDefaults.standard.set(
            normalizedPath(path),
            forKey: lastBrowsedPathStorageKey(for: profile)
        )
    }

    private static func isPath(_ path: String, withinRootPath rootPath: String) -> Bool {
        let rootComponents = pathComponents(for: rootPath)
        let pathComponents = pathComponents(for: path)

        guard pathComponents.count >= rootComponents.count else {
            return false
        }

        return Array(pathComponents.prefix(rootComponents.count)) == rootComponents
    }

    private static func normalizedPath(_ rawPath: String) -> String {
        let collapsedPath = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
            .joined(separator: "/")

        guard !collapsedPath.isEmpty else {
            return ""
        }

        return "/" + collapsedPath
    }

    private static func normalizedShortcutPath(_ rawPath: String) -> String {
        normalizedPath(rawPath)
    }

    private static func pathComponents(for path: String) -> [String] {
        normalizedPath(path)
            .split(separator: "/")
            .map(String.init)
    }

    private static func lastBrowsedPathStorageKey(for profile: RemoteServerProfile) -> String {
        "\(lastBrowsedPathKeyPrefix)\(profile.id.uuidString)|\(profile.remoteScopeKey)"
    }

    private func presentImportResult(
        _ result: ImportedComicsImportResult,
        extraFailedItemNames: [String],
        successTitle: String
    ) {
        let messageLines = result.completionMessageLines(
            extraFailedItemNames: extraFailedItemNames
        )

        guard !messageLines.isEmpty else {
            return
        }

        let primaryAction: AppAlertAction? = (result.createdLibrary || result.hasImportedAnyComics)
            ? .openLibrary(result.importedDestinationID, 1)
            : nil
        let hasIndexingWarning = result.importedComicCount > 0
            && result.scanSummary == nil
            && result.scanErrorMessage != nil

        if result.importedComicCount > 0 {
            if !hasIndexingWarning {
                AppHaptics.success()
            }
            remoteBackgroundImportController.presentFeedback(
                RemoteBrowserFeedbackState(
                    title: hasIndexingWarning
                        ? String(localized: "Imported with Indexing Warning")
                        : successTitle,
                    message: importFeedbackMessage(
                        from: result,
                        extraFailedItemNames: extraFailedItemNames
                    ),
                    kind: hasIndexingWarning ? .info : .success,
                    primaryAction: primaryAction
                )
            )
            return
        }

        remoteBackgroundImportController.presentFeedback(
            RemoteBrowserFeedbackState(
                title: String(localized: "Import Finished with Warnings"),
                message: messageLines.joined(separator: "\n"),
                kind: .info,
                primaryAction: primaryAction
            )
        )
    }

    private func recentSessionsForProfile() -> [RemoteComicReadingSession] {
        do {
            return try readingProgressStore.loadSessions().filter { $0.matches(profile: profile) }
        } catch {
            logger.warning(
                "Remote browser recent sessions fallback provider=\(self.profile.providerKind.rawValue, privacy: .public) serverID=\(self.profile.id.uuidString, privacy: .public) result=empty error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            return []
        }
    }

    private func makeLoadIssue(from error: Error) -> RemoteBrowserLoadIssue {
        let normalizedError = error as? RemoteServerBrowsingError

        switch normalizedError {
        case .authenticationFailed:
            return RemoteBrowserLoadIssue(
                kind: .authentication,
                title: String(localized: "Sign-in Failed"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "Open the server settings and verify the username or password, then try again.")
            )
        case .connectionFailed:
            return RemoteBrowserLoadIssue(
                kind: .connection,
                title: String(localized: "Server Unreachable"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "Make sure this device can reach the remote server on the current network. You can still try opening a recently cached comic below.")
            )
        case .insecureTransportBlocked:
            return RemoteBrowserLoadIssue(
                kind: .connection,
                title: String(localized: "Insecure HTTP Blocked"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "This WebDAV server is using HTTP, and iOS blocked the connection. Switch the server to HTTPS or update the app to explicitly allow insecure HTTP for this endpoint.")
            )
        case .certificateNotTrusted:
            return RemoteBrowserLoadIssue(
                kind: .connection,
                title: String(localized: "Certificate Not Trusted"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "Install a certificate that iOS trusts, provide the full TLS certificate chain, or connect using a hostname covered by the certificate.")
            )
        case .secureConnectionFailed:
            return RemoteBrowserLoadIssue(
                kind: .connection,
                title: String(localized: "Secure Connection Failed"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "Check the server's TLS setup, certificate chain, and hostname, then try again.")
            )
        case .shareUnavailable:
            return RemoteBrowserLoadIssue(
                kind: .shareUnavailable,
                title: String(localized: "Location Unavailable"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "The saved remote root may have changed or gone offline. Review the server settings, then refresh.")
            )
        case .remotePathUnavailable:
            return RemoteBrowserLoadIssue(
                kind: .remotePathUnavailable,
                title: String(localized: "Folder Not Found"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "This folder may have been moved or deleted on the server. Try going up one level or return to the saved root folder.")
            )
        case .accessDenied:
            return RemoteBrowserLoadIssue(
                kind: .accessDenied,
                title: String(localized: "Access Denied"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "The current credentials or permissions do not allow this folder. Try a different location or review the saved server settings.")
            )
        case .invalidProfile, .providerIntegrationUnavailable, .unsupportedComicFile,
             .missingCredentials, .cacheMaintenanceFailed, .operationFailed, .none:
            return RemoteBrowserLoadIssue(
                kind: .generic,
                title: String(localized: "Remote Browser Not Ready Yet"),
                message: error.userFacingMessage,
                recoverySuggestion: String(localized: "Try refreshing this folder again. If the problem keeps coming back, return to the server list and review the saved connection.")
            )
        }
    }

    private func importComicItems(
        _ items: [RemoteDirectoryItem],
        progressPrefix: String,
        successTitle: String,
        destinationSelection: LibraryImportDestinationSelection,
        cancellationController: RemoteImportCancellationController
    ) async {
        let provider = profile.providerKind.rawValue
        let serverID = profile.id.uuidString
        let pathForLog = AppLogSanitizer.path(currentPath)
        var seenPaths = Set<String>()
        let uniqueItems = items.filter { item in
            seenPaths.insert(Self.normalizedPath(item.path)).inserted
        }
        let sortedItems = uniqueItems.sorted { lhs, rhs in
            lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        logger.info(
            "Remote batch import preparing provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) requested=\(items.count) unique=\(sortedItems.count)"
        )

        var failedDownloadNames: [String] = []
        var stagedResultsForImport: [(RemoteComicFileReference, RemoteComicDownloadResult)] = []
        defer {
            clearBackgroundImportProgress()
            cleanupTemporaryImportDownloads(stagedResultsForImport)
        }

        let preparedDownloads = sortedItems.compactMap { item -> (RemoteDirectoryItem, RemoteComicFileReference)? in
            guard let reference = try? browsingService.makeComicFileReference(from: item) else {
                failedDownloadNames.append(item.name)
                return nil
            }

            return (item, reference)
        }

        let downloadedFileURLs: [URL]
        do {
            let downloadProgressTracker = RemoteBatchProgressTracker(
                totalCount: max(preparedDownloads.count, 1)
            )
            setBackgroundImportProgress(
                title: progressPrefix,
                detail: preparedDownloads.isEmpty
                    ? String(localized: "Preparing downloads")
                    : String(localized: "Downloaded 0 of \(preparedDownloads.count)"),
                fraction: preparedDownloads.isEmpty ? nil : 0,
                isCancellable: true
            )
            let outcomes = try await browsingService.downloadComicFiles(
                for: profile,
                references: preparedDownloads.map { $0.1 },
                trimCacheAfterDownload: false,
                stageCacheReplacementForRollback: true,
                progressHandler: { [weak self] reference, fraction in
                    guard let self else {
                        return
                    }

                    Task { [self] in
                        let snapshot = await downloadProgressTracker.update(
                            referenceID: reference.id,
                            fraction: fraction
                        )
                        await MainActor.run { [self] in
                            self.setBackgroundImportProgress(
                                title: progressPrefix,
                                detail: String(localized: "Downloaded \(snapshot.completedCount) of \(snapshot.totalCount)"),
                                fraction: snapshot.fraction,
                                isCancellable: true
                            )
                        }
                    }
                }
            )
            let itemNameByReferenceID = Dictionary(
                uniqueKeysWithValues: preparedDownloads.map { ($0.1.id, $0.0.name) }
            )

            downloadedFileURLs = outcomes.compactMap { outcome in
                if let result = outcome.result {
                    guard importUsesCurrentRemoteCopy(result) else {
                        failedDownloadNames.append(itemNameByReferenceID[outcome.reference.id] ?? outcome.reference.fileName)
                        return nil
                    }

                    stagedResultsForImport.append((outcome.reference, result))
                    return result.localFileURL
                }

                failedDownloadNames.append(itemNameByReferenceID[outcome.reference.id] ?? outcome.reference.fileName)
                return nil
            }
        } catch is CancellationError {
            logger.notice(
                "Remote batch import canceled during download provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) prepared=\(preparedDownloads.count)"
            )
            presentImportCancellationFeedback()
            return
        } catch {
            logger.error(
                "Remote batch import download failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) prepared=\(preparedDownloads.count) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Folder Import Failed"),
                message: error.userFacingMessage
            )
            return
        }

        guard !downloadedFileURLs.isEmpty else {
            logger.warning(
                "Remote batch import skipped provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) reason=noDownloadedFiles failedDownloads=\(failedDownloadNames.count)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Folder Import Failed"),
                message: String(localized: "No remote comics could be downloaded for import.")
            )
            return
        }

        do {
            let importResult = try await importedComicsImportService.importComicResourcesAsync(
                from: downloadedFileURLs,
                traverseDirectories: false,
                accessSecurityScopedResources: false,
                destinationSelection: destinationSelection,
                consumeSourceURLs: downloadableImportSourceURLs(
                    from: stagedResultsForImport.map(\.1)
                ),
                progressHandler: { [weak self] progress in
                    guard let self else {
                        return
                    }

                    Task { @MainActor [self, successTitle] in
                        self.applyImportProgress(
                            progress,
                            contextTitle: successTitle
                        )
                    }
                },
                cancellationCheck: cancellationController.checkCancelled
            )
            presentImportResult(
                importResult,
                extraFailedItemNames: failedDownloadNames,
                successTitle: successTitle
            )
            logger.info(
                "Remote batch import completed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) downloaded=\(downloadedFileURLs.count) imported=\(importResult.importedComicCount) unsupported=\(importResult.unsupportedItemNames.count) failed=\(importResult.failedItemNames.count + failedDownloadNames.count)"
            )
        } catch is CancellationError {
            logger.notice(
                "Remote batch import canceled during library import provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) downloaded=\(downloadedFileURLs.count)"
            )
            presentImportCancellationFeedback()
        } catch {
            logger.error(
                "Remote batch import library import failed provider=\(provider, privacy: .public) serverID=\(serverID, privacy: .public) path=\(pathForLog, privacy: .public) downloaded=\(downloadedFileURLs.count) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            presentImportFailureFeedback(
                title: String(localized: "Folder Import Failed"),
                message: error.userFacingMessage
            )
        }
    }

    private func importableComicItems(
        at path: String,
        scope: RemoteDirectoryImportScope,
        progressName: String
    ) async throws -> [RemoteDirectoryItem] {
        switch scope {
        case .visibleResults:
            if path == currentPath {
                return comicFiles
            }
            return try await browsingService
                .listDirectory(for: profile, path: path)
                .filter(\.canOpenAsComic)
        case .currentFolderOnly:
            if path == currentPath {
                return comicFiles
            }
            return try await browsingService
                .listDirectory(for: profile, path: path)
                .filter(\.canOpenAsComic)
        case .includeSubfolders:
            return try await browsingService.listComicFilesRecursively(
                for: profile,
                path: path,
                progressHandler: { [weak self] discoveredCount, currentPath in
                    guard let self else {
                        return
                    }

                    let detail = if let currentPath {
                        String(localized: "Found \(discoveredCount) comics · \(currentPath)")
                    } else {
                        String(localized: "Found \(discoveredCount) comics")
                    }
                    Task { @MainActor [self, detail, progressName] in
                        self.setBackgroundImportProgress(
                            title: String(localized: "Scanning \(progressName)"),
                            detail: detail,
                            isCancellable: true
                        )
                    }
                }
            )
        }
    }

    private func importFeedbackMessage(
        from result: ImportedComicsImportResult,
        extraFailedItemNames: [String]
    ) -> String {
        var segments: [String] = []

        if result.createdLibrary {
            segments.append(String(localized: "Added \(result.importedDestinationDisplayName)."))
        }

        segments.append(
            result.importedComicCount == 1
                ? String(localized: "Imported 1 comic into \(result.importedDestinationDisplayName).")
                : String(localized: "Imported \(result.importedComicCount) comics into \(result.importedDestinationDisplayName).")
        )

        if let scanSummary = result.scanSummary {
            segments.append(scanSummary.libraryTotalLine)
        } else if result.scanErrorMessage != nil {
            segments.append(String(localized: "Open the library and run Refresh to finish indexing the new files."))
        }

        if !result.unsupportedItemNames.isEmpty {
            segments.append(
                result.unsupportedItemNames.count == 1
                    ? String(localized: "Skipped 1 unsupported item.")
                    : String(localized: "Skipped \(result.unsupportedItemNames.count) unsupported items.")
            )
        }

        let failedCount = Set(result.failedItemNames + extraFailedItemNames).count
        if failedCount > 0 {
            segments.append(
                failedCount == 1
                    ? String(localized: "Failed to import 1 item.")
                    : String(localized: "Failed to import \(failedCount) items.")
            )
        }

        return segments.joined(separator: " ")
    }

    private func importUsesCurrentRemoteCopy(_ result: RemoteComicDownloadResult) -> Bool {
        switch result.source {
        case .downloaded, .cachedCurrent:
            return true
        case .cachedFallback:
            return false
        }
    }

    nonisolated private static func downloadSourceLogValue(_ source: RemoteComicDownloadResult.Source) -> String {
        switch source {
        case .downloaded:
            return "downloaded"
        case .cachedCurrent:
            return "cachedCurrent"
        case .cachedFallback:
            return "cachedFallback"
        }
    }

    private func importUnavailableMessage(for result: RemoteComicDownloadResult) -> String {
        switch result.source {
        case .downloaded, .cachedCurrent:
            return String(localized: "The selected remote comic is ready to import.")
        case .cachedFallback(let message):
            return String(localized: "The latest remote copy could not be fetched, so importing an older downloaded copy into the library was skipped to keep library data in sync.\n\n\(message)")
        }
    }

    private func cleanupTemporaryImportDownloads(
        _ stagedResults: [(RemoteComicFileReference, RemoteComicDownloadResult)]
    ) {
        for (reference, result) in stagedResults {
            guard result.cacheMutation.requiresFinalization else {
                continue
            }

            do {
                try browsingService.rollbackDownloadedComicCache(
                    for: reference,
                    result: result
                )
            } catch {
                cacheLogger.warning(
                    "Remote import staged download cleanup failed provider=\(reference.providerKind.rawValue, privacy: .public) serverID=\(reference.serverID.uuidString, privacy: .public) path=\(AppLogSanitizer.path(reference.path), privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
                )
            }
        }
    }

    private func offlineSaveMessage(
        for item: RemoteDirectoryItem,
        result: RemoteComicDownloadResult,
        forceRefresh: Bool
    ) -> String {
        switch result.source {
        case .downloaded:
            return forceRefresh
                ? String(localized: "Downloaded the latest copy of \(item.name) to this device.")
                : String(localized: "Saved \(item.name) to this device for offline reading.")
        case .cachedCurrent:
            return String(localized: "\(item.name) is already saved on this device and ready offline.")
        case .cachedFallback:
            return String(localized: "A downloaded copy of \(item.name) is already available on this device.")
        }
    }

    private func setActiveProgress(
        title: String,
        detail: String? = nil,
        fraction: Double? = nil,
        isCancellable: Bool = false
    ) {
        activeProgress = RemoteBrowserProgressState(
            title: title,
            detail: detail,
            fraction: fraction,
            isCancellable: isCancellable
        )
    }

    private func clearActiveProgress() {
        activeProgress = nil
    }

    private func applyImportProgress(
        _ progress: ImportedComicsImportProgress,
        contextTitle: String
    ) {
        switch progress.phase {
        case .transferring:
            let detail: String
            if let totalCount = progress.totalCount {
                if let currentItemName = progress.currentItemName {
                    detail = String(localized: "Prepared \(progress.completedCount) of \(totalCount) · \(currentItemName)")
                } else {
                    detail = String(localized: "Prepared \(progress.completedCount) of \(totalCount)")
                }
                setBackgroundImportProgress(
                    title: String(localized: "Adding to Library"),
                    detail: detail,
                    fraction: totalCount > 0 ? Double(progress.completedCount) / Double(totalCount) : nil,
                    isCancellable: true
                )
            } else {
                detail = progress.currentItemName ?? contextTitle
                setBackgroundImportProgress(
                    title: String(localized: "Adding to Library"),
                    detail: detail,
                    isCancellable: true
                )
            }
        case .indexing:
            if let totalCount = progress.totalCount, totalCount > 0 {
                let detail: String
                if let currentItemName = progress.currentItemName {
                    detail = String(localized: "Indexed \(min(progress.completedCount, totalCount)) of \(totalCount) · \(currentItemName)")
                } else {
                    detail = String(localized: "Indexed \(min(progress.completedCount, totalCount)) of \(totalCount)")
                }
                setBackgroundImportProgress(
                    title: String(localized: "Indexing Library"),
                    detail: detail,
                    fraction: Double(min(progress.completedCount, totalCount)) / Double(totalCount),
                    isCancellable: true
                )
            } else {
                setBackgroundImportProgress(
                    title: progress.scanProgress?.title ?? String(localized: "Indexing Library"),
                    detail: progress.scanProgress?.detailLine ?? String(localized: "Updating imported comics"),
                    isCancellable: true
                )
            }
        }
    }

    private func presentImportCancellationFeedback() {
        remoteBackgroundImportController.presentFeedback(
            RemoteBrowserFeedbackState(
                title: String(localized: "Import Canceled"),
                message: String(localized: "The current remote import was stopped. Finished downloads stay available for reuse."),
                kind: .info,
                autoDismissAfter: 3
            )
        )
    }

    private func presentImportFailureFeedback(title: String, message: String) {
        remoteBackgroundImportController.presentFeedback(
            RemoteBrowserFeedbackState(
                title: title,
                message: message,
                kind: .info
            )
        )
    }

    private func setBackgroundImportProgress(
        title: String,
        detail: String? = nil,
        fraction: Double? = nil,
        isCancellable: Bool = false
    ) {
        remoteBackgroundImportController.setActiveProgress(
            title: title,
            detail: detail,
            fraction: fraction,
            isCancellable: isCancellable
        )
    }

    private func clearBackgroundImportProgress() {
        remoteBackgroundImportController.clearActiveProgress()
    }

    private func downloadableImportSourceURLs(
        from results: [RemoteComicDownloadResult]
    ) -> Set<URL> {
        // Keep remote import staging files in place until the whole import finishes,
        // then clean them up in one pass. This avoids source files disappearing
        // mid-import while the library transfer is still in progress.
        _ = results
        return []
    }
}

private actor RemoteBatchProgressTracker {
    struct Snapshot {
        let completedCount: Int
        let totalCount: Int
        let fraction: Double
    }

    private let totalCount: Int
    private var fractionsByReferenceID: [String: Double] = [:]

    init(totalCount: Int) {
        self.totalCount = totalCount
    }

    func update(referenceID: String, fraction: Double) -> Snapshot {
        let clampedFraction = min(max(fraction, 0), 1)
        let previousFraction = fractionsByReferenceID[referenceID] ?? 0
        fractionsByReferenceID[referenceID] = max(previousFraction, clampedFraction)

        let allFractions = fractionsByReferenceID.values
        let sum = allFractions.reduce(0, +)
        let completedCount = allFractions.filter { $0 >= 0.999 }.count
        let normalizedFraction = totalCount > 0
            ? min(max(sum / Double(totalCount), 0), 1)
            : 1

        return Snapshot(
            completedCount: completedCount,
            totalCount: totalCount,
            fraction: normalizedFraction
        )
    }
}
