import SwiftUI

enum RemoteDirectoryPreviewSupport {
    static func previewItems(for item: RemoteDirectoryItem) -> [RemoteDirectoryItem] {
        Array(
            item.previewItems
                .filter { !$0.isPDFDocument }
                .prefix(4)
        )
    }

    @MainActor
    static func prefersLocalCache(
        for item: RemoteDirectoryItem,
        browsingService: RemoteServerBrowsingService
    ) -> Bool {
        guard let reference = try? browsingService.makeComicFileReference(from: item) else {
            return false
        }

        return browsingService.cachedAvailability(for: reference).hasLocalCopy
    }

    @MainActor
    static func seededCompositeImage(
        for item: RemoteDirectoryItem,
        browsingService: RemoteServerBrowsingService,
        targetSize: CGSize,
        scale: CGFloat
    ) -> UIImage? {
        let previewItems = previewItems(for: item)
        guard !previewItems.isEmpty else {
            return nil
        }

        let pixelSize = Int(max(targetSize.width, targetSize.height) * max(scale, 1))
        let images = previewItems.compactMap {
            RemoteComicThumbnailPipeline.shared.cachedImage(
                for: $0,
                browsingService: browsingService,
                maxPixelSize: pixelSize
            )
        }
        guard !images.isEmpty else {
            return nil
        }

        return compositeImage(
            from: images,
            size: targetSize,
            scale: max(scale, 1)
        )
    }

    @MainActor
    static func loadCompositeImage(
        for item: RemoteDirectoryItem,
        profile: RemoteServerProfile,
        browsingService: RemoteServerBrowsingService,
        targetSize: CGSize,
        scale: CGFloat,
        allowsRemoteFetch: Bool = true
    ) async -> UIImage? {
        let previewItems = previewItems(for: item)
        guard !previewItems.isEmpty else {
            return nil
        }

        let pixelSize = Int(max(targetSize.width, targetSize.height) * max(scale, 1))
        var images: [UIImage] = []

        for previewItem in previewItems {
            if Task.isCancelled {
                return nil
            }

            let pipelineImage = await RemoteComicThumbnailPipeline.shared.image(
                for: profile,
                item: previewItem,
                browsingService: browsingService,
                prefersLocalCache: prefersLocalCache(
                    for: previewItem,
                    browsingService: browsingService
                ),
                maxPixelSize: pixelSize,
                allowsRemoteFetch: allowsRemoteFetch
            )
            let image: UIImage?
            if let pipelineImage {
                image = pipelineImage
            } else if allowsRemoteFetch {
                image = await directThumbnail(
                    for: previewItem,
                    profile: profile,
                    browsingService: browsingService,
                    maxPixelSize: pixelSize
                )
            } else {
                image = nil
            }

            if let image {
                images.append(image)
            }
        }

        guard !images.isEmpty else {
            return nil
        }

        return compositeImage(
            from: images,
            size: targetSize,
            scale: max(scale, 1)
        )
    }

    @MainActor
    private static func directThumbnail(
        for item: RemoteDirectoryItem,
        profile: RemoteServerProfile,
        browsingService: RemoteServerBrowsingService,
        maxPixelSize: Int
    ) async -> UIImage? {
        guard let reference = try? browsingService.makeComicFileReference(from: item) else {
            return nil
        }

        return await browsingService.fetchDirectThumbnail(
            for: profile,
            reference: reference,
            maxPixelSize: maxPixelSize
        )
    }

    static func compositeImage(
        from images: [UIImage],
        size: CGSize,
        scale: CGFloat
    ) -> UIImage? {
        let limitedImages = Array(images.prefix(4))
        guard !limitedImages.isEmpty, size.width > 0, size.height > 0 else {
            return nil
        }

        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = true
        format.scale = max(scale, 1)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        return renderer.image { context in
            let bounds = CGRect(origin: .zero, size: size)
            UIColor.secondarySystemBackground.setFill()
            context.fill(bounds)

            for (image, frame) in zip(limitedImages, previewFrames(count: limitedImages.count, in: bounds)) {
                drawAspectFill(image, in: frame, context: context.cgContext)
            }
        }
    }

    private static func previewFrames(count: Int, in bounds: CGRect) -> [CGRect] {
        let inset: CGFloat = 2
        let gap: CGFloat = 2
        let innerBounds = bounds.insetBy(dx: inset, dy: inset)

        switch count {
        case 1:
            return [innerBounds]
        case 2:
            let cellWidth = (innerBounds.width - gap) / 2
            return [
                CGRect(x: innerBounds.minX, y: innerBounds.minY, width: cellWidth, height: innerBounds.height),
                CGRect(x: innerBounds.minX + cellWidth + gap, y: innerBounds.minY, width: cellWidth, height: innerBounds.height)
            ]
        case 3:
            let leadWidth = innerBounds.width * 0.58
            let trailingWidth = innerBounds.width - leadWidth - gap
            let trailingHeight = (innerBounds.height - gap) / 2
            return [
                CGRect(x: innerBounds.minX, y: innerBounds.minY, width: leadWidth, height: innerBounds.height),
                CGRect(x: innerBounds.minX + leadWidth + gap, y: innerBounds.minY, width: trailingWidth, height: trailingHeight),
                CGRect(x: innerBounds.minX + leadWidth + gap, y: innerBounds.minY + trailingHeight + gap, width: trailingWidth, height: trailingHeight)
            ]
        default:
            let cellWidth = (innerBounds.width - gap) / 2
            let cellHeight = (innerBounds.height - gap) / 2
            return [
                CGRect(x: innerBounds.minX, y: innerBounds.minY, width: cellWidth, height: cellHeight),
                CGRect(x: innerBounds.minX + cellWidth + gap, y: innerBounds.minY, width: cellWidth, height: cellHeight),
                CGRect(x: innerBounds.minX, y: innerBounds.minY + cellHeight + gap, width: cellWidth, height: cellHeight),
                CGRect(x: innerBounds.minX + cellWidth + gap, y: innerBounds.minY + cellHeight + gap, width: cellWidth, height: cellHeight)
            ]
        }
    }

    private static func drawAspectFill(_ image: UIImage, in rect: CGRect, context: CGContext) {
        guard rect.width > 0, rect.height > 0 else {
            return
        }

        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return
        }

        let scale = max(rect.width / imageSize.width, rect.height / imageSize.height)
        let scaledSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(
            x: rect.midX - scaledSize.width / 2,
            y: rect.midY - scaledSize.height / 2
        )
        context.saveGState()
        context.clip(to: rect)
        image.draw(in: CGRect(origin: origin, size: scaledSize))
        context.restoreGState()
    }
}

struct RemoteBrowserContextGlyph: View {
    let isRoot: Bool

    private var tint: Color {
        .appAccent
    }

    private var systemImage: String {
        isRoot ? "square.grid.2x2.fill" : "folder.fill"
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(tint.opacity(0.14))
            .frame(width: 48, height: 48)
            .overlay {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
            }
    }
}

struct RemoteBrowserQuickActionLabel: View {
    let title: String
    let systemImage: String
    var tint: Color = .appAccent

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(
                    tint.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.sm)
        .background(
            Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }
}

struct RemoteDirectoryItemListRow: View {
    let item: RemoteDirectoryItem
    let readingSession: RemoteComicReadingSession?
    let cacheAvailability: RemoteComicCachedAvailability
    let profile: RemoteServerProfile
    let browsingService: RemoteServerBrowsingService
    var heroSourceID: String? = nil
    var trailingAccessoryReservedWidth: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            leadingVisual

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                titleLine

                RemoteInlineMetadataStrip(
                    items: supportingMetadataItems,
                    spacing: 8
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.xs)
        .padding(.trailing, trailingAccessoryReservedWidth)
        .contentShape(Rectangle())
    }

    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: item.titleSystemImageName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(titleTint)
                .offset(y: 1)

            Text(item.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    private var titleTint: Color {
        if item.isDirectory {
            return .appAccent
        }

        if item.canOpenAsComic {
            return .textSecondary
        }

        return .secondary
    }

    private var supportingMetadataItems: [RemoteInlineMetadataItem] {
        var items = [RemoteInlineMetadataItem]()

        if item.isDirectory {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "folder",
                    text: String(localized: "Folder"),
                    tint: .textSecondary
                )
            )

            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "clock",
                    text: item.modifiedAt?.formatted(date: .abbreviated, time: .omitted)
                        ?? String(localized: "Browse folder"),
                    tint: .secondary
                )
            )
            return items
        }

        if item.isComicDirectory {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "photo.on.rectangle",
                    text: item.pageCountHint.map { String(localized: "\($0) pages") }
                        ?? String(localized: "Image folder comic"),
                    tint: .secondary
                )
            )
        }

        if let readingSession {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "book.closed",
                    text: readingSession.progressText,
                    tint: readingSession.readingProgressTint
                )
            )
            return items
        }

        if let cacheStatus = cacheAvailability.statusBadgeStatus {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: cacheStatus.systemImage ?? "arrow.down.circle",
                    text: cacheStatus.title,
                    tint: cacheStatus.foregroundColor
                )
            )
            return items
        }

        if let fileSize = item.fileSize {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "internaldrive",
                    text: ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file),
                    tint: .secondary
                )
            )
        } else {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: item.isComicDirectory ? "photo.on.rectangle" : (item.canOpenAsComic ? "book.closed" : "doc"),
                    text: item.isComicDirectory
                        ? String(localized: "Image folder comic")
                        : (item.canOpenAsComic
                            ? String(localized: "Comic file")
                            : String(localized: "Remote file")),
                    tint: .secondary
                )
            )
        }

        if let modifiedAt = item.modifiedAt {
            items.append(
                RemoteInlineMetadataItem(
                    systemImage: "clock",
                    text: modifiedAt.formatted(date: .abbreviated, time: .omitted),
                    tint: .secondary
                )
            )
        }

        return items
    }

    @ViewBuilder
    private var leadingVisual: some View {
        if item.canOpenAsComic {
            RemoteComicThumbnailView(
                profile: profile,
                item: item,
                browsingService: browsingService,
                prefersLocalCache: item.isPDFDocument
                    ? cacheAvailability.kind == .current
                    : cacheAvailability.hasLocalCopy,
                heroSourceID: heroSourceID,
                width: 44,
                height: 62
            )
            .overlay(alignment: .bottomTrailing) {
                cacheStatusDot(size: 8)
            }
        } else {
            if item.isDirectory, !item.previewItems.isEmpty {
                RemoteDirectoryPreviewThumbnailView(
                    item: item,
                    profile: profile,
                    browsingService: browsingService,
                    width: 44,
                    height: 62
                )
            } else {
                RemoteDirectorySymbolTile(
                    systemImage: item.isDirectory ? "folder.fill" : "doc.richtext.fill",
                    tint: item.isDirectory ? .appAccent : .textTertiary,
                    width: 44,
                    height: 62
                )
            }
        }
    }

    @ViewBuilder
    private func cacheStatusDot(size: CGFloat) -> some View {
        switch cacheAvailability.kind {
        case .current:
            Image(systemName: "circle.fill")
                .font(.system(size: size))
                .foregroundStyle(Color.statusCached)
                .shadow(color: .black.opacity(0.25), radius: 1, x: 0, y: 0.5)
                .offset(x: Spacing.xxxs, y: Spacing.xxxs)
        case .stale:
            Image(systemName: "circle.fill")
                .font(.system(size: size))
                .foregroundStyle(Color.statusStale)
                .shadow(color: .black.opacity(0.25), radius: 1, x: 0, y: 0.5)
                .offset(x: Spacing.xxxs, y: Spacing.xxxs)
        case .unavailable:
            EmptyView()
        }
    }

}

extension RemoteDirectoryItemListRow: Equatable {
    static func == (lhs: RemoteDirectoryItemListRow, rhs: RemoteDirectoryItemListRow) -> Bool {
        lhs.item == rhs.item
            && lhs.readingSession == rhs.readingSession
            && lhs.cacheAvailability == rhs.cacheAvailability
            && lhs.profile.id == rhs.profile.id
            && lhs.heroSourceID == rhs.heroSourceID
            && lhs.trailingAccessoryReservedWidth == rhs.trailingAccessoryReservedWidth
    }
}

struct RemoteDirectoryGridCard: View {
    let item: RemoteDirectoryItem
    let readingSession: RemoteComicReadingSession?
    let cacheAvailability: RemoteComicCachedAvailability
    let profile: RemoteServerProfile
    let browsingService: RemoteServerBrowsingService
    var heroSourceID: String? = nil

    private var presentation: RemoteDirectoryItemPresentation {
        RemoteDirectoryItemPresentation(
            item: item,
            readingSession: readingSession,
            cacheAvailability: cacheAvailability
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            leadingVisual
                .frame(maxWidth: .infinity)
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: CornerRadius.card,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: CornerRadius.card
                    )
                )

            VStack(alignment: .leading, spacing: 3) {
                titleLine

                compactStatusLine
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xs)
        }
        .background(Color.surfaceSecondary)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
    }

    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: item.titleSystemImageName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(titleTint)
                .offset(y: 1)

            Text(item.name)
                .font(AppFont.footnote(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var titleTint: Color {
        if item.isDirectory {
            return .appAccent
        }

        if item.canOpenAsComic {
            return .textSecondary
        }

        return .secondary
    }

    @ViewBuilder
    private var compactStatusLine: some View {
        RemoteInlineMetadataLine(
            items: presentation.metadataItems,
            horizontalSpacing: Spacing.xs,
            verticalSpacing: Spacing.xxs
        )
    }

    @ViewBuilder
    private var supportingSummaryLine: some View {
        RemoteDirectorySupportingLine(
            systemImage: presentation.supportingSystemImage,
            text: presentation.supportingText,
            tint: presentation.supportingTint,
            lineLimit: 2
        )
    }

    @ViewBuilder
    private var leadingVisual: some View {
        GeometryReader { geo in
            let cardWidth = geo.size.width
            let imageHeight = cardWidth / AppLayout.coverAspectRatio

            if item.canOpenAsComic {
                RemoteComicThumbnailView(
                    profile: profile,
                    item: item,
                    browsingService: browsingService,
                    prefersLocalCache: item.isPDFDocument
                        ? cacheAvailability.kind == .current
                        : cacheAvailability.hasLocalCopy,
                    heroSourceID: heroSourceID,
                    width: cardWidth,
                    height: imageHeight
                )
                .frame(width: cardWidth, height: imageHeight)
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    gridCacheStatusBadge
                }
                .overlay(alignment: .bottom) {
                    readingProgressBar
                }
            } else {
                if item.isDirectory, !item.previewItems.isEmpty {
                    RemoteDirectoryPreviewThumbnailView(
                        item: item,
                        profile: profile,
                        browsingService: browsingService,
                        width: cardWidth,
                        height: imageHeight
                    )
                } else {
                    Color.surfaceSecondary
                    .frame(width: cardWidth, height: imageHeight)
                    .overlay {
                        Image(systemName: "folder.fill")
                            .font(.system(size: cardWidth * 0.22, weight: .semibold))
                            .foregroundStyle(Color.appAccent)
                    }
                }
            }
        }
        .aspectRatio(AppLayout.coverAspectRatio, contentMode: .fit)
    }

    @ViewBuilder
    private var readingProgressBar: some View {
        if let session = readingSession, session.hasBeenOpened, !session.read,
           let pageCount = session.pageCount, pageCount > 0 {
            GeometryReader { proxy in
                let progress = CGFloat(session.currentPage) / CGFloat(pageCount)
                Rectangle()
                    .fill(Color.appJam)
                    .frame(width: proxy.size.width * progress, height: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 3)
        }
    }

    @ViewBuilder
    private var gridCacheStatusBadge: some View {
        switch cacheAvailability.kind {
        case .current:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .background(Circle().fill(Color.statusCached).padding(-1))
                .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 1)
                .padding(Spacing.xs)
        case .stale:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .background(Circle().fill(Color.statusStale).padding(-1))
                .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 1)
                .padding(Spacing.xs)
        case .unavailable:
            EmptyView()
        }
    }

}

extension RemoteDirectoryGridCard: Equatable {
    static func == (lhs: RemoteDirectoryGridCard, rhs: RemoteDirectoryGridCard) -> Bool {
        lhs.item == rhs.item
            && lhs.readingSession == rhs.readingSession
            && lhs.cacheAvailability == rhs.cacheAvailability
            && lhs.profile.id == rhs.profile.id
            && lhs.heroSourceID == rhs.heroSourceID
    }
}

private struct RemoteDirectoryItemPresentation {
    let metadataItems: [RemoteInlineMetadataItem]
    let supportingText: String
    let supportingSystemImage: String
    let supportingTint: Color

    init(
        item: RemoteDirectoryItem,
        readingSession: RemoteComicReadingSession?,
        cacheAvailability: RemoteComicCachedAvailability
    ) {
        var metadataItems = [RemoteInlineMetadataItem]()
        var overviewSegments: [String] = []
        let supportingText: String
        let supportingSystemImage: String

        if item.isComicDirectory, let pageCountHint = item.pageCountHint {
            metadataItems.append(
                RemoteInlineMetadataItem(
                    systemImage: "photo.on.rectangle",
                    text: String(localized: "\(pageCountHint) pages"),
                    tint: .secondary
                )
            )
        }

        if let readingSession {
            metadataItems.append(
                RemoteInlineMetadataItem(
                    systemImage: "book.closed",
                    text: readingSession.progressText,
                    tint: readingSession.readingProgressTint
                )
            )
        }

        if let cacheStatus = cacheAvailability.statusBadgeStatus {
            metadataItems.append(
                RemoteInlineMetadataItem(
                    systemImage: cacheStatus.systemImage ?? "arrow.down.circle",
                    text: cacheStatus.title,
                    tint: cacheStatus.foregroundColor
                )
            )
        }

        if let fileSize = item.fileSize, item.canOpenAsComic {
            metadataItems.append(
                RemoteInlineMetadataItem(
                    systemImage: "internaldrive",
                    text: ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file),
                    tint: .secondary
                )
            )
            overviewSegments.append(
                ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            )
        }

        if let modifiedAt = item.modifiedAt {
            overviewSegments.append(
                modifiedAt.formatted(date: .abbreviated, time: .omitted)
            )
        }

        self.metadataItems = metadataItems
        if overviewSegments.isEmpty {
            if item.isDirectory {
                supportingText = String(localized: "Browse this folder")
            } else if item.isComicDirectory {
                supportingText = item.pageCountHint.map { String(localized: "\($0) image pages") }
                    ?? String(localized: "Image folder comic")
            } else if item.canOpenAsComic {
                supportingText = String(localized: "Open comic")
            } else {
                supportingText = String(localized: "Remote file")
            }
        } else {
            supportingText = overviewSegments.joined(separator: " · ")
        }
        self.supportingText = supportingText

        if item.isDirectory {
            supportingSystemImage = "folder.fill"
        } else if item.isComicDirectory {
            supportingSystemImage = "photo.on.rectangle.fill"
        } else if item.canOpenAsComic {
            supportingSystemImage = "book.closed.fill"
        } else {
            supportingSystemImage = "doc.fill"
        }
        self.supportingSystemImage = supportingSystemImage
        self.supportingTint = .textSecondary
    }
}

private struct RemoteDirectorySupportingLine: View {
    let systemImage: String
    let text: String
    let tint: Color
    var lineLimit = 1

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.xs) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
                .padding(.top, Spacing.xxxs)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 0)
        }
    }
}

private struct RemoteDirectorySymbolTile: View {
    let systemImage: String
    let tint: Color
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(tint.opacity(0.14))
            .frame(width: width, height: height)
            .overlay {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(tint.opacity(0.10), lineWidth: 1)
            }
    }
}

private struct RemoteDirectoryPreviewThumbnailView: View {
    let item: RemoteDirectoryItem
    let profile: RemoteServerProfile
    let browsingService: RemoteServerBrowsingService
    let width: CGFloat
    let height: CGFloat

    private var previewItems: [RemoteDirectoryItem] {
        RemoteDirectoryPreviewSupport.previewItems(for: item)
    }

    var body: some View {
        let previewItems = self.previewItems

        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))

            if previewItems.isEmpty {
                Image(systemName: "folder.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.appAccent)
            } else {
                previewGrid(previewItems)
                    .padding(4)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func previewGrid(_ previewItems: [RemoteDirectoryItem]) -> some View {
        switch previewItems.count {
        case 1:
            previewCover(previewItems[0], width: width - 8, height: height - 8)
        case 2:
            HStack(spacing: 4) {
                previewCover(previewItems[0], width: (width - 12) / 2, height: height - 8)
                previewCover(previewItems[1], width: (width - 12) / 2, height: height - 8)
            }
        case 3:
            HStack(spacing: 4) {
                previewCover(previewItems[0], width: (width - 12) * 0.58, height: height - 8)
                VStack(spacing: 4) {
                    previewCover(previewItems[1], width: (width - 12) * 0.42 - 4, height: (height - 12) / 2)
                    previewCover(previewItems[2], width: (width - 12) * 0.42 - 4, height: (height - 12) / 2)
                }
            }
        default:
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    previewCover(previewItems[0], width: (width - 12) / 2, height: (height - 12) / 2)
                    previewCover(previewItems[1], width: (width - 12) / 2, height: (height - 12) / 2)
                }
                HStack(spacing: 4) {
                    previewCover(previewItems[2], width: (width - 12) / 2, height: (height - 12) / 2)
                    previewCover(previewItems[3], width: (width - 12) / 2, height: (height - 12) / 2)
                }
            }
        }
    }

    private func previewCover(
        _ previewItem: RemoteDirectoryItem,
        width: CGFloat,
        height: CGFloat
    ) -> some View {
        RemoteComicThumbnailView(
            profile: profile,
            item: previewItem,
            browsingService: browsingService,
            prefersLocalCache: RemoteDirectoryPreviewSupport.prefersLocalCache(
                for: previewItem,
                browsingService: browsingService
            ),
            width: width,
            height: height
        )
    }
}

struct RemoteBrowserImportProgressView: View {
    let progress: RemoteBrowserProgressState
    var onCancel: (() -> Void)? = nil

    var body: some View {
        RemoteBrowserOverlaySurface {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                    Text(progress.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)

                    Spacer(minLength: 0)

                    if let fraction = progress.clampedFraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .stateChangeNumericText()
                    }
                }

                if let detail = progress.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .stateChangeNumericText()
                }

                if let fraction = progress.clampedFraction {
                    ProgressView(value: fraction)
                        .tint(.appJam)
                } else {
                    HStack(spacing: Spacing.sm) {
                        ProgressView()
                            .controlSize(.small)

                        Text("Working…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let onCancel {
                    Button("Cancel Import", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 44)
                        .padding(.top, Spacing.xxxs)
                }
            }
            // The bar interpolates and counts roll; each update retargets.
            .animation(AppAnimation.stateChange, value: progress)
        }
    }
}

struct RemoteBrowserCollapsibleImportProgressView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    let progress: RemoteBrowserProgressState
    @Binding var isExpanded: Bool
    var onCancel: (() -> Void)? = nil

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if isExpanded {
                expandedCard
                    .transition(expandedTransition)
            } else {
                compactButton
                    .transition(compactTransition)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(
            accessibilityReduceMotion ? AppAnimation.quickFade : AppAnimation.overlayPop,
            value: isExpanded
        )
    }

    private var expandedCard: some View {
        RemoteBrowserOverlaySurface {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                            Text(progress.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)

                            Spacer(minLength: 0)

                            if let fraction = progress.clampedFraction {
                                Text("\(Int((fraction * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .stateChangeNumericText()
                            }
                        }

                        if let detail = progress.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .stateChangeNumericText()
                        }
                    }

                    Button {
                        withAnimation(accessibilityReduceMotion ? AppAnimation.quickFade : AppAnimation.overlayPop) {
                            isExpanded = false
                        }
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Collapse Import")
                }

                if let fraction = progress.clampedFraction {
                    ProgressView(value: fraction)
                        .tint(.appJam)
                } else {
                    HStack(spacing: Spacing.sm) {
                        ProgressView()
                            .controlSize(.small)

                        Text("Working…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let onCancel {
                    Button("Cancel Import", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 44)
                        .padding(.top, Spacing.xxxs)
                }
            }
            .animation(AppAnimation.stateChange, value: progress)
        }
        .frame(maxWidth: 360, alignment: .trailing)
    }

    private var compactButton: some View {
        Button {
            withAnimation(accessibilityReduceMotion ? AppAnimation.quickFade : AppAnimation.overlayPop) {
                isExpanded = true
            }
        } label: {
            RemoteBrowserImportOrb(
                progress: progress,
                size: 60,
                lineWidth: 5,
                contentMode: .percentage
            )
            .animation(AppAnimation.stateChange, value: progress)
            .background(
                Circle()
                    .fill(Color.white.opacity(0.08))
            )
            .shadow(color: .black.opacity(0.16), radius: 18, x: 0, y: 8)
            .padding(.horizontal, Spacing.md)
            .padding(.bottom, Spacing.xxs)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expand Import")
        .accessibilityValue(
            progress.clampedFraction.map {
                String(localized: "\(Int(($0 * 100).rounded())) percent")
            } ?? String(localized: "In progress")
        )
    }

    private var expandedTransition: AnyTransition {
        guard !accessibilityReduceMotion else {
            return .opacity
        }

        return .asymmetric(
            insertion: .scale(scale: 0.82, anchor: .bottomTrailing).combined(with: .opacity),
            removal: .scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity)
        )
    }

    private var compactTransition: AnyTransition {
        guard !accessibilityReduceMotion else {
            return .opacity
        }

        return .asymmetric(
            insertion: .scale(scale: 0.78, anchor: .bottomTrailing).combined(with: .opacity),
            removal: .scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity)
        )
    }
}

struct RemoteBrowserFeedbackCard: View {
    let feedback: RemoteBrowserFeedbackState
    let onPrimaryAction: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        RemoteBrowserOverlaySurface {
            HStack(alignment: .top, spacing: Spacing.sm) {
                Image(systemName: iconName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(iconTint)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(feedback.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)

                    if let message = feedback.message, !message.isEmpty {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let onPrimaryAction,
                       let primaryAction = feedback.primaryAction {
                        Button(primaryAction.title, action: onPrimaryAction)
                            .buttonStyle(.borderedProminent)
                            .tint(.appJam)
                            .controlSize(.small)
                            .frame(minHeight: 44)
                    }
                }

                Spacer(minLength: 12)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
    }

    private var iconName: String {
        switch feedback.kind {
        case .success:
            return "checkmark.circle.fill"
        case .info:
            return "info.circle.fill"
        }
    }

    private var iconTint: Color {
        switch feedback.kind {
        case .success:
            return .appSuccess
        case .info:
            return .appAccent
        }
    }
}

private struct RemoteBrowserImportOrb: View {
    enum ContentMode {
        case symbol
        case percentage
    }

    let progress: RemoteBrowserProgressState
    let size: CGFloat
    let lineWidth: CGFloat
    var contentMode: ContentMode = .symbol

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
            Circle()
                .fill(Color.white.opacity(0.18))
            Circle()
                .stroke(Color.white.opacity(0.26), lineWidth: 1)

            Circle()
                .stroke(Color.white.opacity(0.18), lineWidth: lineWidth)

            if let fraction = progress.clampedFraction {
                Circle()
                    .trim(from: 0, to: max(fraction, 0.04))
                    .stroke(
                        AngularGradient(
                            colors: [
                                Color.white.opacity(0.88),
                                .appJam,
                                Color.white.opacity(0.88)
                            ],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            } else {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.appJam)
                    .scaleEffect(max(0.65, size / 72))
            }

            switch contentMode {
            case .symbol:
                Image(systemName: "square.and.arrow.down.fill")
                    .font(.system(size: max(12, size * 0.3), weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.92))
            case .percentage:
                Text(compactPercentageLabel)
                    .font(.system(size: max(12, size * 0.22), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary.opacity(0.94))
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
                    .stateChangeNumericText()
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var compactPercentageLabel: String {
        guard let fraction = progress.clampedFraction else {
            return "..."
        }

        return "\(Int((fraction * 100).rounded()))%"
    }
}

private struct RemoteBrowserOverlaySurface<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            .ultraThinMaterial,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.16))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.12), radius: 16, x: 0, y: 6)
        .padding(.horizontal, Spacing.md)
        .padding(.bottom, Spacing.xxs)
    }
}

/// Pinned above a remote folder: "Server › … › Folder", then the folder's
/// counts with the sort menu on the right. Every level but the current one
/// is a button, replacing the old Up One Level / Go to Root menu items.
struct RemoteBrowserLocationBar: View {
    let levels: [RemoteBrowserPathLevel]
    let status: String?
    let sortMode: RemoteDirectorySortMode
    let showsSort: Bool
    let onSelectLevel: (RemoteBrowserPathLevel) -> Void
    let onSelectSortMode: (RemoteDirectorySortMode) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            breadcrumb
                .font(AppFont.subheadline())
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Location"))

            if status != nil || showsSort {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                        statusText
                        Spacer(minLength: 0)
                        sortMenu
                    }

                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        statusText
                        sortMenu
                    }
                }
                .font(AppFont.footnote())
            }
        }
        .containerHorizontalMargins()
        .padding(.top, Spacing.xxs)
        .padding(.bottom, Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar, ignoresSafeAreaEdges: .top)
    }

    @ViewBuilder
    private var breadcrumb: some View {
        if dynamicTypeSize.isAccessibilitySize {
            WrappingHStack(horizontalSpacing: Spacing.xxs, verticalSpacing: Spacing.xxs) {
                levelItems
            }
        } else {
            // Short paths sit at the leading edge; long ones scroll, showing the current folder.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.xxs) {
                    levelItems
                }
                .lineLimit(1)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.xxs) {
                        levelItems
                    }
                    .lineLimit(1)
                }
                .defaultScrollAnchor(.trailing)
            }
        }
    }

    @ViewBuilder
    private var levelItems: some View {
        ForEach(levels.dropLast()) { level in
            HStack(spacing: Spacing.xxs) {
                Button(level.title) {
                    onSelectLevel(level)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.appAccent)

                Image(systemName: "chevron.forward")
                    .font(AppFont.caption2(.semibold))
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
        }

        if let current = levels.last {
            Text(current.title)
                .foregroundStyle(Color.textSecondary)
                .accessibilityAddTraits(.isStaticText)
        }
    }

    @ViewBuilder
    private var statusText: some View {
        if let status {
            Text(status)
                .foregroundStyle(Color.textSecondary)
        }
    }

    @ViewBuilder
    private var sortMenu: some View {
        if showsSort {
            Menu {
                Picker("Sort", selection: Binding(get: { sortMode }, set: onSelectSortMode)) {
                    ForEach(RemoteDirectorySortMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.systemImageName)
                            .tag(mode)
                    }
                }
            } label: {
                Label(sortMode.title, systemImage: "arrow.up.arrow.down")
                    .foregroundStyle(Color.appAccent)
            }
            .accessibilityLabel(Text("Sort"))
            .accessibilityValue(Text(sortMode.title))
        }
    }
}
