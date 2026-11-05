import Combine
import Foundation
import os
import UIKit

@MainActor
final class LibrarySpecialCollectionViewModel: ObservableObject, LoadableViewModel {
    @Published private(set) var comics: [LibraryComic] = []
    @Published private(set) var isLoading = false
    @Published var alert: AppAlertState?

    let descriptor: LibraryDescriptor
    let kind: LibrarySpecialCollectionKind

    private let databaseReader: LibraryDatabaseReader
    private let databaseWriter: LibraryDatabaseWriter
    private let storageManager: LibraryStorageManager
    private let coverLocator: LibraryCoverLocator
    private let comicRemovalService: LibraryComicRemovalService
    private let remoteBackgroundImportController: RemoteBackgroundImportController

    private let databaseURL: URL
    private let metadataRootURL: URL
    private var accessSession: LibraryAccessSession?
    private var hasLoaded = false
    private var hasLoggedSourceRootResolutionFailure = false
    private var recentDays = LibraryRecentWindowOption.defaultOption.dayCount
    private let logger = AppLog.library

    init(
        descriptor: LibraryDescriptor,
        kind: LibrarySpecialCollectionKind,
        databaseReader: LibraryDatabaseReader,
        databaseWriter: LibraryDatabaseWriter,
        storageManager: LibraryStorageManager,
        coverLocator: LibraryCoverLocator,
        comicRemovalService: LibraryComicRemovalService,
        remoteBackgroundImportController: RemoteBackgroundImportController
    ) {
        self.descriptor = descriptor
        self.kind = kind
        self.databaseReader = databaseReader
        self.databaseWriter = databaseWriter
        self.storageManager = storageManager
        self.coverLocator = coverLocator
        self.comicRemovalService = comicRemovalService
        self.remoteBackgroundImportController = remoteBackgroundImportController
        self.databaseURL = storageManager.databaseURL(for: descriptor)
        self.metadataRootURL = storageManager.metadataRootURL(for: descriptor)
    }

    var navigationTitle: String {
        kind.title
    }

    var summaryText: String {
        kind.summaryText(count: comics.count)
    }

    var currentRecentDays: Int {
        recentDays
    }

    @Published private(set) var canRemoveComics = false

    func applyUpdatedComic(_ updatedComic: LibraryComic) {
        comics = comics.compactMap { comic in
            let resolvedComic = comic.id == updatedComic.id ? updatedComic : comic
            return resolvedComic.belongs(
                to: kind,
                recentDays: recentDays
            ) ? resolvedComic : nil
        }
    }

    func toggleFavorite(for comic: LibraryComic) {
        let updatedValue = !comic.isFavorite
        AppHaptics.medium()

        do {
            try databaseWriter.setFavorite(
                updatedValue,
                for: comic.id,
                in: databaseURL
            )
            applyUpdatedComic(comic.updatingFavorite(updatedValue))
            logger.info(
                "Library special collection favorite updated libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) value=\(updatedValue)"
            )
        } catch {
            logger.error(
                "Library special collection favorite update failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) value=\(updatedValue) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Update Favorites"),
                message: error.userFacingMessage
            )
        }
    }

    func setFavorite(_ isFavorite: Bool, for comicIDs: [Int64]) -> Bool {
        let selectedComicIDs = Set(comicIDs)
        guard !selectedComicIDs.isEmpty else {
            return true
        }

        AppHaptics.medium()

        do {
            try databaseWriter.setFavorite(
                isFavorite,
                for: Array(selectedComicIDs),
                in: databaseURL
            )

            let now = Date()
            comics = comics.compactMap { comic in
                let updatedComic = selectedComicIDs.contains(comic.id) ? comic.updatingFavorite(isFavorite) : comic
                return updatedComic.belongs(
                    to: kind,
                    recentDays: recentDays,
                    now: now
                ) ? updatedComic : nil
            }

            logger.info(
                "Library special collection favorite batch updated libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) count=\(selectedComicIDs.count) value=\(isFavorite)"
            )
            return true
        } catch {
            logger.error(
                "Library special collection favorite batch update failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) count=\(selectedComicIDs.count) value=\(isFavorite) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Update Favorites"),
                message: error.userFacingMessage
            )
            return false
        }
    }

    func toggleReadStatus(for comic: LibraryComic) {
        let updatedValue = !comic.read
        AppHaptics.light()

        do {
            try databaseWriter.setReadStatus(
                updatedValue,
                for: comic.id,
                in: databaseURL
            )
            applyUpdatedComic(comic.updatingReadState(updatedValue))
            logger.info(
                "Library special collection read status updated libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) value=\(updatedValue)"
            )
        } catch {
            logger.error(
                "Library special collection read status update failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) value=\(updatedValue) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Update Read Status"),
                message: error.userFacingMessage
            )
        }
    }

    func setRating(_ rating: Int, for comic: LibraryComic) {
        let normalizedRating = min(max(rating, 0), 5)
        let ratingValue = normalizedRating > 0 ? Double(normalizedRating) : nil
        let currentRating = min(max(Int((comic.rating ?? 0).rounded()), 0), 5)
        guard currentRating != normalizedRating else {
            return
        }

        AppHaptics.selection()

        do {
            try databaseWriter.setRating(
                ratingValue,
                for: comic.id,
                in: databaseURL
            )
            applyUpdatedComic(comic.updatingRating(ratingValue))
            logger.info(
                "Library special collection rating updated libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) rating=\(normalizedRating)"
            )
        } catch {
            logger.error(
                "Library special collection rating update failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) rating=\(normalizedRating) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Update Rating"),
                message: error.userFacingMessage
            )
        }
    }

    func setReadStatus(_ isRead: Bool, for comicIDs: [Int64]) -> Bool {
        let selectedComicIDs = Set(comicIDs)
        guard !selectedComicIDs.isEmpty else {
            return true
        }

        AppHaptics.light()

        do {
            try databaseWriter.setReadStatus(
                isRead,
                for: Array(selectedComicIDs),
                in: databaseURL
            )

            let now = Date()
            comics = comics.compactMap { comic in
                let updatedComic = selectedComicIDs.contains(comic.id)
                    ? comic.updatingReadState(isRead, lastOpenedAt: now)
                    : comic

                return updatedComic.belongs(
                    to: kind,
                    recentDays: recentDays,
                    now: now
                ) ? updatedComic : nil
            }

            logger.info(
                "Library special collection read status batch updated libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) count=\(selectedComicIDs.count) value=\(isRead)"
            )
            return true
        } catch {
            logger.error(
                "Library special collection read status batch update failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) count=\(selectedComicIDs.count) value=\(isRead) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Update Read Status"),
                message: error.userFacingMessage
            )
            return false
        }
    }

    func removeComic(_ comic: LibraryComic) -> Bool {
        guard beginExclusiveLibraryStorageOperation() else {
            return false
        }
        defer {
            remoteBackgroundImportController.endExclusiveStorageMaintenance()
        }

        logger.info(
            "Library special collection remove comic requested libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id)"
        )

        do {
            try comicRemovalService.removeComic(comic, from: descriptor)
            AppHaptics.warning()
            load()
            logger.info(
                "Library special collection remove comic completed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id)"
            )
            return true
        } catch {
            logger.error(
                "Library special collection remove comic failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) comicID=\(comic.id) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Remove Comic"),
                message: error.userFacingMessage
            )
            return false
        }
    }

    private func beginExclusiveLibraryStorageOperation() -> Bool {
        guard remoteBackgroundImportController.beginExclusiveStorageMaintenance() else {
            alert = AppAlertState(
                title: String(localized: "Library Busy"),
                message: String(localized: "Finish the current import or storage task, then try again.")
            )
            return false
        }

        return true
    }

    func loadIfNeeded() {
        guard !hasLoaded else {
            return
        }

        hasLoaded = true
        load()
    }

    func setRecentDays(_ days: Int) {
        let normalizedDays = max(1, days)
        guard recentDays != normalizedDays else {
            return
        }

        recentDays = normalizedDays

        guard hasLoaded, kind == .recent else {
            return
        }

        load()
    }

    func load() {
        guard !isLoading else {
            return
        }

        canRemoveComics = comicRemovalService.canRemoveComics(from: descriptor)
        isLoading = true
        defer {
            isLoading = false
        }

        do {
            comics = try databaseReader.loadSpecialListComics(
                databaseURL: databaseURL,
                kind: kind,
                recentDays: recentDays
            )
            logger.info(
                "Library special collection loaded libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) count=\(self.comics.count) recentDays=\(self.recentDays)"
            )
        } catch {
            comics = []
            logger.error(
                "Library special collection load failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) recentDays=\(self.recentDays) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
            )
            alert = AppAlertState(
                title: String(localized: "Failed to Load Collection"),
                message: error.userFacingMessage
            )
        }
    }

    func coverURL(for comic: LibraryComic) -> URL? {
        coverLocator.coverURL(for: comic, metadataRootURL: metadataRootURL)
    }

    func coverSource(for comic: LibraryComic) -> LocalComicCoverSource? {
        guard let sourceRootURL = resolvedSourceRootURLIfAvailable() else {
            return nil
        }
        return LocalComicCoverSource(
            fileURL: resolveComicFileURL(for: comic, sourceRootURL: sourceRootURL),
            cacheURL: coverLocator.plannedCoverURL(for: comic, metadataRootURL: metadataRootURL)
        )
    }

    func heroSourceID(for comic: LibraryComic) -> String {
        "library-special-comic-\(descriptor.id.uuidString)-\(comic.id)"
    }

    func cachedTransitionImage(for comic: LibraryComic) -> UIImage? {
        LocalCoverTransitionCache.shared.image(for: heroSourceID(for: comic))
    }

    private func resolveComicFileURL(
        for comic: LibraryComic,
        sourceRootURL: URL
    ) -> URL {
        let relativePath = {
            let rawPath = comic.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if rawPath.isEmpty {
                return comic.fileName
            }

            return rawPath
        }()

        if relativePath.hasPrefix("/") {
            return sourceRootURL.appendingPathComponent(String(relativePath.dropFirst()))
        }

        return sourceRootURL.appendingPathComponent(relativePath)
    }

    private func resolvedSourceRootURLIfAvailable() -> URL? {
        do {
            if accessSession == nil {
                accessSession = try storageManager.makeAccessSession(for: descriptor)
            }

            if let sourceURL = accessSession?.sourceURL {
                return sourceURL
            }

            return try storageManager.restoreSourceURL(for: descriptor)
        } catch {
            logSourceRootResolutionFailureOnce(error: error)
            return nil
        }
    }

    private func logSourceRootResolutionFailureOnce(error: Error) {
        guard !hasLoggedSourceRootResolutionFailure else {
            return
        }

        hasLoggedSourceRootResolutionFailure = true
        logger.warning(
            "Library special collection source root resolution failed libraryID=\(self.descriptor.id.uuidString, privacy: .public) kind=\(self.kind.rawValue, privacy: .public) libraryKind=\(self.descriptor.kind.rawValue, privacy: .public) root=\(AppLogSanitizer.path(self.descriptor.rootPath), privacy: .public) error=\(AppLogSanitizer.errorDescription(error), privacy: .public)"
        )
    }
}
